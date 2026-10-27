package io.github.ghostlock.dace

import android.app.ZygotePreload
import android.content.pm.ApplicationInfo
import android.os.Process
import android.system.Os
import android.util.Log
import io.github.vvb2060.magica.lib.MagicaRoot
import java.io.File

/**
 * Loaded inside the per-app zygote (see android:zygotePreloadName).
 *
 * This process is forked straight from the real zygote and has not specialised
 * yet, so it still holds the full capability set. Loading libmagica here lets
 * JNI_OnLoad install the capset() PLT hook before Android forks any isolated
 * service out of this zygote -- which is what stops the capability drop.
 */
class AppZygote : ZygotePreload {

    override fun doPreload(appInfo: ApplicationInfo) {
        Log.i(TAG, "AppZygote.doPreload uid=${Process.myUid()} pkg=${appInfo.packageName}")
        try {
            System.loadLibrary("magica")
        } catch (t: Throwable) {
            Log.e(TAG, "System.loadLibrary(\"magica\") failed", t)
            return
        }

        // This process is the app zygote: seccomp gave it only the APP_ZYGOTE
        // filter (1 layer), whereas an isolated service forked out of it
        // inherits 3 and gets setresuid() killed with SIGSYS.  Trying the
        // escalation right here tells us which filter is the blocker, and if it
        // works we are root before any child is forked.
        //
        // Escalate HERE, in the app zygote, not in a forked child.
        //
        // Measured filter counts: app zygote = 2, isolated child = 3, plain app
        // process = 1.  In the isolated child every uid syscall traps SIGSYS; in
        // a plain app process setresuid() is reachable but CapEff is 0 because
        // capset() was never hooked at fork time.  The app zygote is the only
        // context that has BOTH the capabilities (setresuid needs CAP_SETUID and
        // it has CapEff=0x1c0) and a filter stack short enough to maybe let the
        // call through.  This run tells us which way it goes.
        logStatus("pre-root")
        try {
            MagicaRoot.root()
        } catch (t: Throwable) {
            Log.e(TAG, "MagicaRoot.root() in app zygote threw", t)
        }
        logStatus("post-root")
    }

    private fun logStatus(phase: String) {
        val want = setOf("CapEff", "CapPrm", "NoNewPrivs", "Seccomp", "Seccomp_filters")
        val sb = StringBuilder()
        try {
            File("/proc/self/status").forEachLine { line ->
                val k = line.substringBefore(':')
                if (k in want) sb.append("$k=${line.substringAfter(':').trim()} ")
            }
        } catch (t: Throwable) {
            sb.append("status unreadable: $t")
        }
        Log.i(TAG, "AppZygote[$phase] uid=${Process.myUid()} euid=${Os.geteuid()} $sb")
    }

    companion object {
        private const val TAG = "GhostLock"
    }
}
