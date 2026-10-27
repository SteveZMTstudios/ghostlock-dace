#include <jni.h>
#include <cstring>
#include <cerrno>
#include <unistd.h>
#include <fcntl.h>
#include <sys/capability.h>
#include <lsplt.hpp>
#include "logging.h"
#include "android_filesystem_config.h"

#define arraysize(array) (sizeof(array)/sizeof(array[0]))

static void print_cap() {
    ssize_t length;
    cap_t cap_d = cap_get_proc();
    if (cap_d == nullptr) {
        LOGE("Failed to get cap: %s", strerror(errno));
    } else {
        char *result = cap_to_text(cap_d, &length);
        LOGI("Capabilities: %s\n", result);
        cap_free(result);
        result = nullptr;
        cap_free(cap_d);
    }
}

static void change_cap(cap_flag_value_t flag) {
    cap_t working = cap_get_proc();
    cap_flag_value_t status = CAP_CLEAR;
    cap_get_flag(working, CAP_SETPCAP, CAP_EFFECTIVE, &status);
    if (status == CAP_SET) {
        const cap_value_t raise_cap[] = {CAP_SETGID, CAP_SETUID, CAP_SETPCAP};
        cap_set_flag(working, CAP_EFFECTIVE, arraysize(raise_cap), raise_cap, flag);
        cap_set_flag(working, CAP_PERMITTED, arraysize(raise_cap), raise_cap, flag);
        cap_set_flag(working, CAP_INHERITABLE, arraysize(raise_cap), raise_cap, flag);
        if (cap_set_proc(working)) {
            PLOGE("change_cap: %d", flag);
        }
    } else {
        LOGI("Skip change_cap: %d", flag);
    }
    cap_free(working);
}

static int skip_capset(cap_user_header_t header __unused, cap_user_data_t data __unused) {
    LOGI("Skip capset");
    print_cap();
    return 0;
}

/* Upstream only ever tries setresuid().  On an isolated app process Android
 * stacks three seccomp filters (APP_ZYGOTE + APP + isolated) and setresuid()
 * traps SIGSYS through them, while setuid()/setreuid() are separate syscall
 * numbers and may not be filtered.  Walk the ladder instead of giving up.
 *
 * A filtered call does not kill us: the filter action is SECCOMP_RET_TRAP, so
 * SIGSYS is delivered, the handler runs and the call simply returns an error. */
/* A filtered call CANNOT be trusted to report failure.  Android's app filters
 * use SECCOMP_RET_TRAP: the syscall is skipped, SIGSYS is delivered, and the
 * thread resumes with the filter's return data -- which is 0 on this build, so
 * setresuid() came back "successful" while the uid never moved.  Verify the
 * actual credentials after every attempt. */
static bool is_uid0() { return getuid() == AID_ROOT && geteuid() == AID_ROOT; }
static bool is_gid0() { return getgid() == AID_ROOT && getegid() == AID_ROOT; }

static bool try_uid0() {
    setresuid(AID_ROOT, AID_ROOT, AID_ROOT);
    if (is_uid0()) { LOGI("uid0 via setresuid"); return true; }
    PLOGE("setresuid (or filtered -- uid still %d)", (int)getuid());

    setuid(AID_ROOT);
    if (is_uid0()) { LOGI("uid0 via setuid"); return true; }
    PLOGE("setuid (or filtered -- uid still %d)", (int)getuid());

    setreuid(AID_ROOT, AID_ROOT);
    if (is_uid0()) { LOGI("uid0 via setreuid"); return true; }
    PLOGE("setreuid (or filtered -- uid still %d)", (int)getuid());

    /* Last resort: only the effective uid has to move for DAC checks. */
    setreuid((uid_t) -1, AID_ROOT);
    if (geteuid() == AID_ROOT) { LOGI("euid0 via setreuid(-1,0)"); return true; }
    PLOGE("setreuid(-1,0) (or filtered -- euid still %d)", (int)geteuid());
    return false;
}

static bool try_gid0() {
    setresgid(AID_ROOT, AID_ROOT, AID_ROOT);
    if (is_gid0()) { LOGI("gid0 via setresgid"); return true; }
    setgid(AID_ROOT);
    if (is_gid0()) { LOGI("gid0 via setgid"); return true; }
    setregid(AID_ROOT, AID_ROOT);
    if (is_gid0()) { LOGI("gid0 via setregid"); return true; }
    setregid((gid_t) -1, AID_ROOT);
    if (getegid() == AID_ROOT) { LOGI("egid0 via setregid(-1,0)"); return true; }
    return false;
}

static void root(JNIEnv *env  __unused, jclass clazz __unused) {
    change_cap(CAP_SET);
    print_cap();
    if (!try_uid0()) {
        /* Nothing in the ladder worked -- restore the pre-escalation state so
         * the process is left exactly as zygote handed it to us. */
        if (getuid() % AID_USER_OFFSET >= AID_ISOLATED_START) {
            change_cap(CAP_CLEAR);
            print_cap();
        }
    } else if (geteuid() == AID_ROOT) {
        LOGI("We Are Root!!!");
        if (!try_gid0()) {
            LOGW("gid stayed at %d (setresgid/setgid/setregid all filtered)",
                 (int)getgid());
        }
        gid_t groups[] = {AID_SYSTEM, AID_ADB, AID_LOG, AID_INPUT, AID_INET,
                          AID_NET_BT, AID_NET_BT_ADMIN, AID_SDCARD_R, AID_SDCARD_RW,
                          AID_NET_BW_STATS, AID_READPROC, AID_UHID, AID_EXT_DATA_RW,
                          AID_EXT_OBB_RW};
        if (setgroups(arraysize(groups), groups)) {
            PLOGE("setgroups");
        }
    }
}

static void signal_handler(int sig) {
    if (sig != SIGSYS) return;
    /* Only log.  Upstream dropped the capabilities here, which would abort the
     * uid ladder in root() after the very first filtered call.  The ladder now
     * decides when to give up and restore state. */
    LOGW("SIGSYS: a uid/gid syscall was filtered here");
}

jint JNI_OnLoad(JavaVM *jvm, void *v __unused) {
    JNIEnv *env;
    jclass clazz;

    if (jvm->GetEnv((void **) &env, JNI_VERSION_1_6) != JNI_OK) {
        return JNI_ERR;
    }

    if ((clazz = env->FindClass("io/github/vvb2060/magica/lib/MagicaRoot")) == nullptr) {
        return JNI_ERR;
    }

    JNINativeMethod methods[] = {{"root", "()V", (void*)root}};
    if (env->RegisterNatives(clazz, methods, 1) < 0) {
        return JNI_ERR;
    }

    signal(SIGSYS, signal_handler);
    print_cap();

    auto maps = lsplt::MapInfo::Scan();
    bool hook_registered = false;
    for (const auto &map : maps) {
        if (map.path.find("libandroid_runtime.so") != std::string::npos) {
            LOGI("Found libandroid_runtime.so: dev=%lu, inode=%lu, path=%s",
                 (unsigned long)map.dev, (unsigned long)map.inode, map.path.c_str());
            if (lsplt::RegisterHook(map.dev, map.inode, "capset", (void*)skip_capset, nullptr)) {
                hook_registered = true;
                LOGI("Hook registered successfully");
                break;
            } else {
                LOGE("Failed to register hook for capset");
            }
        }
    }

    if (hook_registered) {
        if (!lsplt::CommitHook()) {
            PLOGE("lsplt CommitHook failed");
        }
    } else {
        LOGE("libandroid_runtime.so not found or hook registration failed");
    }

    return JNI_VERSION_1_6;
}
