#pragma once

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>  
#include <err.h>  
#include <stdio.h>  
#include <sys/mman.h>  
#include <sched.h>
#include <time.h>
#include <string.h>
#include <sys/resource.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <inttypes.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/prctl.h>

#ifdef ANDROID_APP_NO_LKM
#include <android/log.h>
#endif

#ifndef HIDEMINMAX
#define MAX(X,Y) (((X) > (Y)) ? (X) : (Y))
#define MIN(X,Y) (((X) < (Y)) ? (X) : (Y))
#endif

// #define DEBUG
// #define PANIC

/* ANSI colours are opt-in at RUNTIME (g_ansi_on, set once in main()).
 *
 * Why not a compile-time constant any more: this binary's stdout is normally a
 * pipe -- the Wear app reads it line by line into a TextView, and every harness
 * grep (bfu_hunt.sh, fbe_trial.sh) matches plain substrings.  Escape bytes that
 * reach something that is not a terminal are pure noise; measured 2026-09-30,
 * the watch UI displayed literal "\x1b[33m[*]" text and the first FBE classifier
 * silently mis-scored four runs because of them.  A real terminal still gets
 * colour, because main() enables it from isatty(1) -- so `adb shell ./gl` looks
 * exactly as before.  NO_COLOR / GHOSTLOCK_NO_COLOR force it off anywhere. */
extern int g_ansi_on;
#define COLOR_GREEN   (g_ansi_on ? "\033[32m" : "")
#define COLOR_RED     (g_ansi_on ? "\033[31m" : "")
#define COLOR_YELLOW  (g_ansi_on ? "\033[33m" : "")
#define COLOR_DEFAULT (g_ansi_on ? "\033[0m"  : "")

#define SYSCHK(x) ({ \
        typeof(x) __res = (x); \
        if (__res == (typeof(x))-1) \
            pr_error("SYSCHK(" #x "): %m\n"); \
        __res; \
    })
#define SYSCHK_pr(x, fmt) ({ \
        typeof(x) __res = (x); \
        if (__res == (typeof(x))-1) \
            pr_error(fmt); \
        __res; \
    })

/* Crash-survivable log sink (util.c): the ACTIVE pr_* branch
 * mirrors every line straight to $GHOSTLOCK_PAYLOAD_LOG. */
void gl_log_mirror(const char *line);

#ifdef PANIC
#define PR_ASSERT pr_error
#else
#define PR_ASSERT pr_warning
#endif

#define ASSERT(cond) do { \
        if (!!(cond) == 0) \
            PR_ASSERT("[detected] assert(" #cond ")\n"); \
    } while (0)
#define ASSERT_pr(cond, fmt, ...) do { \
        if (!!(cond) == 0) \
            PR_ASSERT("[detected] assert(%s): " fmt, #cond, ##__VA_ARGS__); \
    } while (0)

#ifdef DEBUG
#ifdef ANDROID_APP_NO_LKM
#define pr_error(fmt, ...) do { \
        __android_log_print(ANDROID_LOG_ERROR, "google_poc_app", "[!] %s:%d " fmt, __FILE__, __LINE__, ##__VA_ARGS__); \
        exit(-1); \
    } while (0)
#define pr_warning(fmt, ...) do { \
        __android_log_print(ANDROID_LOG_WARN, "google_poc_app", "[-] %s:%d " fmt, __FILE__, __LINE__, ##__VA_ARGS__); \
    } while (0)
#define pr_info(fmt, ...) do { \
        __android_log_print(ANDROID_LOG_INFO, "google_poc_app", "[*] %s:%d " fmt, __FILE__, __LINE__, ##__VA_ARGS__); \
    } while (0)
#define pr_success(fmt, ...) do { \
        __android_log_print(ANDROID_LOG_INFO, "google_poc_app", "[+] %s:%d " fmt, __FILE__, __LINE__, ##__VA_ARGS__); \
    } while (0)
#else
#define pr_error(fmt, ...) do { \
        printf("%s[!] %s%s:%d " fmt, COLOR_RED, COLOR_DEFAULT, __FILE__, __LINE__, ##__VA_ARGS__); \
        exit(-1); \
    } while (0)
#define pr_warning(fmt, ...) do { \
        printf("%s[-] %s%s:%d " fmt, COLOR_RED, COLOR_DEFAULT, __FILE__, __LINE__, ##__VA_ARGS__); \
    } while (0)
#define pr_info(fmt, ...) do { \
        printf("%s[*] %s%s:%d " fmt, COLOR_YELLOW, COLOR_DEFAULT, __FILE__, __LINE__, ##__VA_ARGS__); \
    } while (0)
#define pr_success(fmt, ...) do { \
        printf("%s[+] %s%s:%d " fmt, COLOR_GREEN, COLOR_DEFAULT, __FILE__, __LINE__, ##__VA_ARGS__); \
    } while (0)
#endif
#else
#ifdef ANDROID_APP_NO_LKM
/* CRASH-SURVIVABLE LOGGING (2026-10-04).
 *
 * These macros used to go to logcat ONLY.  The app mirrors logcat into
 * $GHOSTLOCK_PAYLOAD_LOG through jni_bridge.c, which fsyncs at most once a
 * second -- and logcat itself lives in RAM, so a kernel panic takes both the
 * unread ring and the last second of file writes with it.  Every "the run died
 * right here" conclusion therefore had a blind window of ~1 s plus a ring
 * buffer that the failure itself destroys (measured 2026-10-04 20:48: the file
 * ended mid-spray while the oops showed a thread whose tid never appears in the
 * log at all).  That is how a microsecond-scale race looks like luck.
 *
 * So every line now ALSO goes straight to the log file, from inside the payload,
 * with a plain write() (page cache: survives the panic).  One extra write per
 * line, and only when the app asked for a log file. */
#define GL_LOG_BOTH(prio, tag, fmt, ...) do { \
        char _glb[1024]; \
        snprintf(_glb, sizeof _glb, fmt, ##__VA_ARGS__); \
        __android_log_print(prio, tag, "%s", _glb); \
        gl_log_mirror(_glb); \
    } while (0)
#define pr_error(fmt, ...) do { \
        GL_LOG_BOTH(ANDROID_LOG_ERROR, "google_poc_app", "[!] " fmt, ##__VA_ARGS__); \
        exit(-1); \
    } while (0)
#define pr_warning(fmt, ...) do { \
        GL_LOG_BOTH(ANDROID_LOG_WARN, "google_poc_app", "[-] " fmt, ##__VA_ARGS__); \
    } while (0)
#define pr_info(fmt, ...) do { \
        GL_LOG_BOTH(ANDROID_LOG_INFO, "google_poc_app", "[*] " fmt, ##__VA_ARGS__); \
    } while (0)
#define pr_success(fmt, ...) do { \
        GL_LOG_BOTH(ANDROID_LOG_INFO, "google_poc_app", "[+] " fmt, ##__VA_ARGS__); \
    } while (0)
#else
/* THE ACTIVE BRANCH (build_runner.sh deliberately omits -DANDROID_APP_NO_LKM,
 * so the runner is a plain printf-on-stdout binary).  Every line is flushed into
 * the STDOUT PIPE, and the app's jni_bridge drains that pipe into
 * $GHOSTLOCK_PAYLOAD_LOG with an fsync that is at most once a second -- so the
 * log's tail is a property of the READER, not of the run.  Measured
 * 2026-10-04 21:13: the collected file stopped mid-spray while the payload was
 * still alive and working 30 s later (avc denials for /proc/modules at 441 s,
 * oops at 447 s), and the crashing tid never appeared in the log at all.  So
 * each line is ALSO written straight to the log file, from inside the payload,
 * where a plain write() lands in the page cache and survives the panic. */
#define pr_error(fmt, ...) do { \
        char _glb[1024]; \
        snprintf(_glb, sizeof _glb, fmt, ##__VA_ARGS__); \
        printf("%s[!] %s%s", COLOR_RED, COLOR_DEFAULT, _glb); \
        fflush(stdout); \
        gl_log_mirror(_glb); \
        exit(-1); \
    } while (0)
#define pr_warning(fmt, ...) do { \
        char _glb[1024]; \
        snprintf(_glb, sizeof _glb, fmt, ##__VA_ARGS__); \
        printf("%s[-] %s%s", COLOR_RED, COLOR_DEFAULT, _glb); \
        fflush(stdout); \
        gl_log_mirror(_glb); \
    } while (0)
#define pr_info(fmt, ...) do { \
        char _glb[1024]; \
        snprintf(_glb, sizeof _glb, fmt, ##__VA_ARGS__); \
        printf("%s[*] %s%s", COLOR_YELLOW, COLOR_DEFAULT, _glb); \
        fflush(stdout); \
        gl_log_mirror(_glb); \
    } while (0)
#define pr_success(fmt, ...) do { \
        printf("%s[+] %s" fmt, COLOR_GREEN, COLOR_DEFAULT, ##__VA_ARGS__); \
        fflush(stdout); \
    } while (0)
#endif
#endif

#define wait_input(fmt, ...) do { \
        pr_info(fmt, ##__VA_ARGS__); getchar(); \
    } while (0)

#ifndef PAGE_SIZE
#define PAGE_SIZE 4096
#endif

/* This wearable parks cores dynamically: sched_getaffinity() returns
 * cpus_mask & cpu_active_mask, which shrinks to a single CPU when idle. A
 * requested core that is currently parked makes sched_setaffinity() return
 * EINVAL and, via SYSCHK, aborts the whole exploit before any write. So pinning
 * must (a) self-heal by remapping to a currently active core and (b) never be
 * fatal for a transient park. */
static inline int pin_to_core_allowed(size_t core) {
    cpu_set_t allowed;
    CPU_ZERO(&allowed);
    if (sched_getaffinity(0, sizeof(allowed), &allowed) != 0)
        return (int)core; /* cannot query; try as requested */
    if (CPU_ISSET(core, &allowed))
        return (int)core;
    for (int c = 0; c < CPU_SETSIZE; c++)
        if (CPU_ISSET(c, &allowed)) return c; /* lowest active core */
    return (int)core; /* nothing active?! leave as requested */
}

static inline void pin_to_core(size_t core)
{
    int c = pin_to_core_allowed(core);
    cpu_set_t cpuset;
    CPU_ZERO(&cpuset);
    CPU_SET(c, &cpuset);
    int rc = sched_setaffinity(0, sizeof(cpu_set_t), &cpuset);
    if (rc != 0) {
        pr_warning("pin_to_core(%zu): sched_setaffinity -> cpu%d failed "
                   "errno=%d; leaving affinity unchanged\n", core, c, errno);
        return; /* NON-FATAL */
    }
}

/* Pin to an active core that is NOT `avoid`. The wearable parks cores
 * dynamically, so the active set shifts over time; this re-samples the live
 * mask up to a few times and picks the first distinct active core. The race
 * needs main and consumer on DISTINCT cores, so the consumer must never fall
 * back onto `avoid` (that would silently recreate the same-core starvation
 * that left consumer_calls at 0 on dace). Returns the chosen core, or -1 if no
 * distinct active core is available (caller leaves affinity unchanged). */
/* Set by the platform layer (main.c) to ensure_active_cpus().
 *
 * Why this hook exists: ensure_active_cpus() was only ever run ONCE, from
 * init_cpu_config() at startup.  But cpu_active_mask shrinks again as soon as
 * the system goes idle, and the exploit's SECOND W2 route runs seconds later
 * (T+8s), after the first route's load has died down.  Measured 2026-10-02
 * 21:5x (gl151 / fire7.log): the second route could no longer find a distinct
 * core -- pin_to_core_other() emitted 587 warnings, the consumer thread fell
 * back onto main's core ("consumer thread tid=9865 cpu=0 (target=-1)") and that
 * route degenerated into a kernel panic at rt_mutex_adjust_prio_chain+0x1b0.
 * The first route in the very same run had zero warnings.  So pin_to_core_other
 * must be able to heal a mid-run park too. */
static void (*g_pin_wake_hook)(void) __attribute__((unused));

static inline int pin_to_core_other(int avoid)
{
    /* On dace the main thread pins itself to CORE (cpu0) before spawning us, so
     * we inherit a single-core affinity; and sched_getaffinity() here reflects
     * cpus_mask & cpu_active_mask, which collapses to {0} when idle. Reading our
     * own (inherited {0}) mask would never reveal a distinct core. Broaden our
     * own mask first (the cpuset clamps it to the allowed set, e.g. {0,2,3})
     * so we can SEE and pick a distinct active core; we then pin EXCLUSIVELY to
     * it, so later pin_to_core(CORE) calls remap onto it instead of back to 0.
     * Best-effort: if broadening is refused we just fall through to the loop. */
    cpu_set_t broad;
    memset(&broad, 0xff, sizeof(cpu_set_t));
    sched_setaffinity(0, sizeof(cpu_set_t), &broad);

    int woke = 0;
    for (int attempt = 0; attempt < 16; attempt++) {
        cpu_set_t allowed;
        CPU_ZERO(&allowed);
        if (sched_getaffinity(0, sizeof(allowed), &allowed) != 0)
            break; /* cannot query; give up, leave affinity as-is */
        int chosen = -1;
        for (int c = 0; c < CPU_SETSIZE; c++) {
            if (c != avoid && CPU_ISSET(c, &allowed)) { chosen = c; break; }
        }
        if (chosen >= 0) {
            cpu_set_t cpuset;
            CPU_ZERO(&cpuset);
            CPU_SET(chosen, &cpuset);
            if (sched_setaffinity(0, sizeof(cpu_set_t), &cpuset) == 0)
                return chosen;
            /* pin failed (core just parked); loop re-samples the mask */
            continue;
        }
        /* No distinct active core right now: the mask shrank because the system
         * went idle.  Wake a parked core once (the same burst the startup path
         * uses), then yield and let the mask settle. */
        if (!woke && g_pin_wake_hook) { g_pin_wake_hook(); woke = 1; }
        sched_yield();
    }
    pr_warning("pin_to_core_other(%d): no distinct active core; "
               "cross-core separation degraded\n", avoid);
    return -1;
}

static inline void reset_cpu_pin(void)
{
    cpu_set_t cpuset;
    memset(&cpuset, 0xff, sizeof(cpu_set_t));
    int rc = sched_setaffinity(0, sizeof(cpu_set_t), &cpuset);
    if (rc != 0)
        pr_warning("reset_cpu_pin: sched_setaffinity(broad) failed errno=%d; "
                   "ignored\n", errno);
}

/* Pin to `preferred` (must differ from `avoid`), waking a parked core once
 * before giving up; only then fall back to the plain scan.
 *
 * Why a preference at all: pin_to_core_other() picks the LOWEST active core
 * that is not `avoid`, so the consumer's core is decided by whichever core the
 * wearable's idle governor happens to have parked.  Measured 2026-10-13 on
 * dace across four AFU shots: the consumer landed on cpu1 in the three shots
 * that won every walk (walk#1/#2/#3) and reached session Magisk, and on cpu2 in
 * the one shot where the W2 route panicked at
 *     rt_mutex_adjust_prio_chain+0x1b0   (ldar w8,[x27] with x27 == 0)
 * i.e. the walk dereferenced a waiter->lock that read 0.  utils.h:241-247
 * recorded the same signature for gl151/fire7.log.  cpu1 is not parked in the
 * steady state, so pin_to_core_other() *looks* deterministic -- until the mask
 * shrinks for one route and the fallback silently changes the core.
 *
 * The startup path already computes the right core (init_cpu_config picks
 * g_core_main + 1 and remaps only if that core is genuinely inactive), so the
 * consumer now honours it instead of re-deriving one. */
static inline int pin_to_core_pref(int avoid, int preferred)
{
    cpu_set_t broad;
    memset(&broad, 0xff, sizeof(cpu_set_t));
    sched_setaffinity(0, sizeof(cpu_set_t), &broad);

    for (int attempt = 0; attempt < 16; attempt++) {
        cpu_set_t allowed;
        CPU_ZERO(&allowed);
        if (sched_getaffinity(0, sizeof(allowed), &allowed) != 0)
            break; /* cannot query; fall back to the scan */
        if (preferred != avoid && CPU_ISSET(preferred, &allowed)) {
            cpu_set_t cpuset;
            CPU_ZERO(&cpuset);
            CPU_SET(preferred, &cpuset);
            if (sched_setaffinity(0, sizeof(cpu_set_t), &cpuset) == 0)
                return preferred;
            continue; /* core parked between the query and the pin; retry */
        }
        /* Preferred core not active right now. Wake parked cores on the first
         * few attempts -- the hook is a 250 ms load burst, so four of them
         * bound the wait at ~1 s -- and only then fall back to the scan.
         *
         * A bare sched_yield() CANNOT bring a parked core back: measured
         * 2026-10-13 (shot base3) the old `attempt == 0` line spent one
         * microsecond of yields, the core stayed parked, the consumer landed
         * on cpu2, and walk#1 died reading waiter->lock == 0.  (Both shots
         * whose preferred core WAS active won.)  Upstream offers no guidance
         * here: runtime_config.cpp only validates against sched_getaffinity and
         * falls back to 0/1 -- it never waits for a core, because none of its
         * targets park cores.  This wait is dace-specific. */
        if (attempt < 4 && g_pin_wake_hook) { g_pin_wake_hook(); continue; }
        sched_yield();
    }
    pr_warning("pin_to_core_pref(avoid=%d, preferred=%d): preferred core "
               "unavailable; falling back to the scan\n", avoid, preferred);
    return pin_to_core_other(avoid);
}

static inline void set_limit(void)
{
    struct rlimit r;
    SYSCHK(getrlimit(RLIMIT_NOFILE, &r));
    r.rlim_cur = r.rlim_max;
    SYSCHK(setrlimit(RLIMIT_NOFILE, &r));
    SYSCHK(getrlimit(RLIMIT_NPROC, &r));
    r.rlim_cur = r.rlim_max;
    SYSCHK(setrlimit(RLIMIT_NPROC, &r));
}

static inline void set_unbuffer(void)
{
    SYSCHK(setvbuf(stdin,  NULL, _IONBF, 0));
    SYSCHK(setvbuf(stdout, NULL, _IONBF, 0));
    SYSCHK(setvbuf(stderr, NULL, _IONBF, 0));
}

static inline void set_proc_name(const char *name)
{
    SYSCHK(prctl(PR_SET_NAME, name, 0, 0, 0));
}

static inline size_t gettime_ns(void)
{
    struct timespec t;
    SYSCHK(clock_gettime(CLOCK_MONOTONIC, &t));
    return t.tv_nsec + t.tv_sec*1000000000ULL;
}

static void write_file(const char *path, const char *data)
{
    int fd = SYSCHK(open(path, O_WRONLY));
    if (write(fd, data, strlen(data)) != (ssize_t)strlen(data))
        pr_error("write(%s): %m\n", path);
    close(fd);
}


static inline void set_user_namespace(void)
{
    uid_t uid = getuid();
    gid_t gid = getgid();

    SYSCHK(unshare(CLONE_NEWUSER | CLONE_NEWNET));

    write_file("/proc/self/setgroups", "deny");

    char map[128];
    snprintf(map, sizeof(map), "0 %d 1\n", uid);
    write_file("/proc/self/uid_map", map);

    snprintf(map, sizeof(map), "0 %d 1\n", gid);
    write_file("/proc/self/gid_map", map);
}

static inline void hexdump(const void* data, size_t size)
{
    char ascii[17];
    size_t i, j;
    ascii[16] = '\0';
    for (i = 0; i < size; ++i) {
        printf("%02X ", ((unsigned char*)data)[i]);
        if (((unsigned char*)data)[i] >= ' ' && ((unsigned char*)data)[i] <= '~') {
            ascii[i % 16] = ((unsigned char*)data)[i];
        } else {
            ascii[i % 16] = '.';
        }
        if ((i+1) % 8 == 0 || i+1 == size) {
            printf(" ");
            if ((i+1) % 16 == 0) {
                printf("|  %s \n", ascii);
            } else if (i+1 == size) {
                ascii[(i+1) % 16] = '\0';
                if ((i+1) % 16 <= 8) {
                    printf(" ");
                }
                for (j = (i+1) % 16; j < 16; ++j) {
                    printf("   ");
                }
                printf("|  %s \n", ascii);
            }
        }
    }
}

static inline unsigned long parse_ul(const char *s, const char *name)
{
    char *end = NULL;
    unsigned long v;

    errno = 0;
    v = strtoul(s, &end, 0);
    if (!(errno == 0 && end && *end == '\0'))
        pr_error("invalid %s: %s\n", name, s);
    return v;
}

static inline unsigned long parse_xl(const char *s, const char *name)
{
    char *end = NULL;
    unsigned long v;

    errno = 0;
    v = strtoul(s, &end, 16);
    if (!(errno == 0 && end && *end == '\0'))
        pr_error("invalid %s: %s\n", name, s);
    return v;
}
