/*
 * 32-bit JNI shim -> execs the 64-bit GhostLock runner.
 *
 * WHY NOT JUST COMPILE THE PoC AS 32-BIT
 *   dace runs a 32-bit userspace on an arm64 kernel:
 *       ro.zygote=zygote32, ro.product.cpu.abilist=armeabi-v7a,armeabi
 *   Two things break if we recompile the PoC for armeabi-v7a:
 *     1. The payload is full of 64-bit kernel virtual addresses; uintptr_t is
 *        32-bit there and they do not fit.
 *     2. Every stack offset we measured (off=0x60, entry depth 0x1F0, ...) is
 *        for the *64-bit* syscall entry path. A 32-bit caller enters through
 *        el0t_32_sync + __arm64_compat_sys_*, which has different frame sizes,
 *        so the whole geometry would shift.
 *   The kernel is arm64, so a 64-bit ELF still executes fine. Therefore the APK
 *   ships the runner as a "native library" purely so PackageManager extracts
 *   it, and this shim execs it. Geometry is identical to the proven adb-shell
 *   runs.
 *
 * The runner is a plain printf program.  This shim points its stdout either at
 * $GHOSTLOCK_PAYLOAD_LOG (when the payload does NOT mirror its own log) or at
 * /dev/null (when it does -- see the ONE WRITER note in runExploit), and tails
 * the log file to forward every line to logcat under the PoC's own tag
 * ("google_poc_app").  There is deliberately NO pipe: a pipe backs up on a
 * chatty payload and that backpressure lands inside the PI race window.
 */
#include <jni.h>
#include <android/log.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/wait.h>

#define LOG_TAG "GhostLock"
#define POC_TAG "google_poc_app"

extern char **environ;

/*
 * DURABLE COPY OF THE PAYLOAD LOG.
 *
 * logcat lives in RAM, so the interesting part of a run is destroyed by the
 * very failure we are trying to diagnose: measured 2026-10-03 15:18, the
 * app-domain chain died in the kernel (rt_mutex_adjust_prio_chain+0xfa8) and
 * the reboot took every line of payload output with it -- we could not even
 * tell which stage had crashed.
 *
 * So every line is also appended to $GHOSTLOCK_PAYLOAD_LOG, which the app sets
 * to a file in its DEVICE-PROTECTED dir.  That file survives a panic/reboot and
 * is readable afterwards (`run-as <pkg> cat .../jailbreak/payload.log` once the
 * device is unlocked).
 *
 * fsync is COARSE (at most once a second) on purpose: the payload is sensitive
 * to f2fs writeback churn inside the W1/W2 route window (see the log_sync()
 * warning in main.c:385), and a syscall-per-line would perturb exactly the
 * thing we are measuring.  Losing the last second is fine; losing the stage is
 * not.
 */
static int g_logfd = -1;
static int g_log_tried = 0;
static time_t g_log_last_sync = 0;

static void persist_open(void) {
  if (g_log_tried) return;
  g_log_tried = 1;
  /* The payload writes the log by itself when this is set (see gl_log_mirror in
   * util.c): one writer, and its write() lands in the page cache so a kernel
   * panic cannot eat the tail.  Two O_APPEND writers on one path produced
   * interleaved and truncated lines (2026-10-04 22:06). */
  if (getenv("GHOSTLOCK_PAYLOAD_LOG_SELF")) return;
  const char *p = getenv("GHOSTLOCK_PAYLOAD_LOG");
  if (!p || !*p) return;
  g_logfd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0644);
  __android_log_print(ANDROID_LOG_INFO, LOG_TAG,
                      "payload log -> %s (fd=%d%s)", p, g_logfd,
                      g_logfd < 0 ? " -- FAILED, logcat only" : "");
}

static void persist(const char *line) {
  persist_open();
  if (g_logfd < 0) return;
  size_t n = strlen(line);
  if (n) (void)!write(g_logfd, line, n);
  (void)!write(g_logfd, "\n", 1);
  time_t now = time(NULL);
  if (now != g_log_last_sync) {
    g_log_last_sync = now;
    fsync(g_logfd);
  }
}

static void emit(const char *line) {
  __android_log_print(ANDROID_LOG_INFO, POC_TAG, "%s", line);
  persist(line);
}

JNIEXPORT jint JNICALL
Java_io_github_ghostlock_dace_NativeBridge_runExploit(JNIEnv *env,
                                                      jclass cls __unused,
                                                      jstring jrunner,
                                                      jstring jmode) {
  const char *runner = jrunner ? (*env)->GetStringUTFChars(env, jrunner, NULL) : NULL;
  const char *m = jmode ? (*env)->GetStringUTFChars(env, jmode, NULL) : NULL;

  char flag[32] = "--w1-only";
  int has_flag = 1;
  /* UPSTREAM MODE.  mode == "upgl=<profile-path>" execs the mature upstream
   * C++ native (shipped as libglup64.so) with its file-prebuilt-profile
   * entrypoint: argv = {runner, "--load-prebuilt-profile", <path>}.  This exists
   * because the port's app-domain write path depends on a kernel-task "owner
   * pool" that collapses to init_task before W1 in the app domain
   * (perf_event_open is denied), which crashes W1 itself -- a mechanism upstream
   * does not have (see work/round140-*.md).  Driving the upstream native from the
   * app is the "align with upstream" step.  The trailing text after "upgl=" is
   * the profile path; if it is empty the native falls back to its stdin entry. */
  const char *upgl_profile = NULL;
  if (m && !strncmp(m, "upgl=", 5)) upgl_profile = m + 5;
  if (m && !upgl_profile) {
    if (!strcmp(m, "dry")) snprintf(flag, sizeof(flag), "--dry-run");
    else if (!strcmp(m, "spray")) snprintf(flag, sizeof(flag), "--spray-only");
    else if (!strcmp(m, "w1")) snprintf(flag, sizeof(flag), "--w1-only");
    else if (!strcmp(m, "seccomp")) snprintf(flag, sizeof(flag), "--seccomp-probe");
    else if (!strcmp(m, "gidprobe")) snprintf(flag, sizeof(flag), "--gidprobe");
    else if (!strcmp(m, "sigsysexec")) snprintf(flag, sizeof(flag), "--sigsysexec");
    /* "jailbreak"/"full" = the whole chain (W1 -> W2 -> payload).  It takes no
     * flag at all, so pass a bare argv: the exploit's main() treats "no known
     * mode" as a full run, but an unknown *word* as an error. */
    else if (!strcmp(m, "jailbreak") || !strcmp(m, "full")) has_flag = 0;
    else snprintf(flag, sizeof(flag), "%s", m);
  }
  if (!runner) {
    __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, "no runner path given");
    return -1000;
  }

  __android_log_print(ANDROID_LOG_INFO, LOG_TAG, "exec %s %s (uid=%d pid=%d)",
                      runner,
                      upgl_profile ? "--load-prebuilt-profile (upstream)"
                                   : (has_flag ? flag : "(full chain)"),
                      (int)getuid(), (int)getpid());

  /* ONE WRITER.  The payload mirrors its own log when GHOSTLOCK_PAYLOAD_LOG_SELF
   * is set (ExploitService.prepareEnv always sets it; see gl_log_mirror() in
   * util.c) and its mirror opens the path O_APPEND.  Pointing the child's stdout
   * at the SAME path -- as this used to, with O_TRUNC and offset 0 -- makes two
   * writers with different open modes overwrite each other: measured 2026-10-09
   * on the BFU app-domain run, every line appeared 2-4 times with its first
   * bytes cut off (`ot1 owner == ...` was really `[!] slot1 owner == ...`).
   * So: a self-mirroring payload gets stdout/stderr -> /dev/null, and otherwise
   * the bridge stays the only writer and the redirect is what captures the log.
   * The tailer below runs either way: it is what puts the payload's lines on
   * logcat, which is the only payload view `adb logcat` has on this route. */
  const char *log_path = getenv("GHOSTLOCK_PAYLOAD_LOG");
  int self_log = 0;
  {
    const char *s = getenv("GHOSTLOCK_PAYLOAD_LOG_SELF");
    if (s && *s && strcmp(s, "0") != 0) self_log = 1;
  }
  int log_fd = -1;
  if (self_log) {
    log_fd = open("/dev/null", O_WRONLY);
    __android_log_print(ANDROID_LOG_INFO, LOG_TAG,
                        "payload mirrors its own log -> child stdout to /dev/null");
  } else if (log_path && *log_path) {
    log_fd = open(log_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  }
  if (log_fd < 0) {
    log_fd = open("/dev/null", O_WRONLY);
  }

  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  if (log_fd >= 0) {
    posix_spawn_file_actions_adddup2(&fa, log_fd, STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, log_fd, STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, log_fd);
  }

  char *argv[5];
  int ai = 0;
  argv[ai++] = (char *)runner;
  if (upgl_profile) {
    argv[ai++] = (char *)"--load-prebuilt-profile";
    argv[ai++] = (char *)upgl_profile;   /* "" => native falls back to stdin */
  } else if (has_flag) {
    argv[ai++] = flag;
  }
  argv[ai] = NULL;

  pid_t pid = -1;
  int err = posix_spawn(&pid, runner, &fa, NULL, argv, environ);
  posix_spawn_file_actions_destroy(&fa);
  if (log_fd >= 0) close(log_fd);

  if (err != 0) {
    __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, "posix_spawn(%s) failed: %s",
                        runner, strerror(err));
    if (runner) (*env)->ReleaseStringUTFChars(env, jrunner, runner);
    if (m) (*env)->ReleaseStringUTFChars(env, jmode, m);
    return -1002 - err;
  }

  /* Non-blocking tailing of log_path while child runs: avoids 64K pipe backpressure on PI race */
  long log_offset = 0;
  int status = 0;
  int child_done = 0;

  while (!child_done) {
    pid_t w = waitpid(pid, &status, WNOHANG);
    if (w == pid) {
      child_done = 1;
    } else if (w < 0 && errno != EINTR) {
      break;
    }

    if (log_path && *log_path) {
      FILE *rf = fopen(log_path, "r");
      if (rf) {
        if (fseek(rf, log_offset, SEEK_SET) == 0) {
          char *line = NULL;
          size_t cap = 0;
          ssize_t n;
          long last_good_pos = log_offset;
          while ((n = getline(&line, &cap, rf)) > 0) {
            int has_newline = (line[n - 1] == '\n' || line[n - 1] == '\r');
            if (!has_newline && !child_done) {
              /* Incomplete line; defer until next iteration when full line is flushed */
              break;
            }
            while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = '\0';
            if (n > 0) {
              __android_log_print(ANDROID_LOG_INFO, POC_TAG, "%s", line);
            }
            last_good_pos = ftell(rf);
          }
          log_offset = last_good_pos;
          free(line);
        }
        fclose(rf);
      }
    }

    if (!child_done) {
      usleep(100000); /* 100 ms */
    }
  }

  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
  }

  int rc = -1;
  if (WIFEXITED(status)) rc = WEXITSTATUS(status);
  else if (WIFSIGNALED(status)) rc = -2000 - WTERMSIG(status);

  {
    char tail[96];
    snprintf(tail, sizeof(tail), "[bridge] runner exited rc=%d (raw status %d)", rc, status);
    __android_log_print(ANDROID_LOG_INFO, LOG_TAG, "runner exited rc=%d (raw status %d)", rc, status);
    persist(tail);
    if (g_logfd >= 0) fsync(g_logfd);
  }

  if (runner) (*env)->ReleaseStringUTFChars(env, jrunner, runner);
  if (m) (*env)->ReleaseStringUTFChars(env, jmode, m);
  return rc;
}

/* -1 if selinuxfs is unreadable (e.g. enforcing + untrusted_app denial). */
JNIEXPORT jint JNICALL
Java_io_github_ghostlock_dace_NativeBridge_getEnforce(JNIEnv *env __unused,
                                                      jclass cls __unused) {
  int fd = open("/sys/fs/selinux/enforce", O_RDONLY);
  if (fd < 0) {
    /* sepolicy has no rule letting untrusted_app read selinuxfs, so while
     * ENFORCING this open fails with EACCES.  That failure is itself the
     * answer: in permissive mode the very same denial is only audited and the
     * open succeeds.  Reporting "unknown" here (what this used to do) hid the
     * one signal the app can always observe. */
    if (errno == EACCES) {
      __android_log_print(ANDROID_LOG_INFO, LOG_TAG,
                          "selinuxfs read denied by sepolicy -> ENFORCING");
      return 1;
    }
    __android_log_print(ANDROID_LOG_INFO, LOG_TAG, "open selinux/enforce: %s",
                        strerror(errno));
    return -1;
  }
  char buf[8] = {0};
  ssize_t n = read(fd, buf, sizeof(buf) - 1);
  close(fd);
  if (n <= 0) return -1;
  return atoi(buf);
}

JNIEXPORT jstring JNICALL
Java_io_github_ghostlock_dace_NativeBridge_getContext(JNIEnv *env,
                                                      jclass cls __unused) {
  /* /proc/self/attr/current is readable from any domain, so unlike selinuxfs
   * it also works while enforcing -- useful to show how far we got. */
  int fd = open("/proc/self/attr/current", O_RDONLY);
  if (fd < 0) return (*env)->NewStringUTF(env, "(unreadable)");
  char buf[256] = {0};
  ssize_t n = read(fd, buf, sizeof(buf) - 1);
  close(fd);
  if (n <= 0) return (*env)->NewStringUTF(env, "(empty)");
  while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\0')) buf[--n] = '\0';
  return (*env)->NewStringUTF(env, buf);
}

JNIEXPORT jint JNICALL
Java_io_github_ghostlock_dace_NativeBridge_getUid(JNIEnv *env __unused,
                                                  jclass cls __unused) {
  return (jint)getuid();
}

JNIEXPORT jint JNICALL
Java_io_github_ghostlock_dace_NativeBridge_getEuid(JNIEnv *env __unused,
                                                   jclass cls __unused) {
  return (jint)geteuid();
}
