package io.github.ghostlock.dace

import android.app.Service
import android.content.Intent
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import android.os.Process
import android.system.Os
import android.util.Log
import io.github.vvb2060.magica.lib.MagicaRoot
import java.io.File

/**
 * Runs in an isolated process forked from our app zygote
 * (android:isolatedProcess + android:useAppZygote).
 *
 * Because libmagica neutered capset(), the capability drop that normally
 * accompanies this fork does not happen, so MagicaRoot.root() can raise
 * CAP_SETUID and call setresuid(0,0,0). Result: uid 0, in memory only --
 * nothing on /system, nothing in persist, bootloader untouched.
 */
class RootService : Service() {

    override fun onBind(intent: Intent): IBinder {
        logStatus("pre-root")
        try {
            MagicaRoot.root()
        } catch (t: Throwable) {
            Log.e(TAG, "MagicaRoot.root() threw", t)
        }
        logStatus("post-root")
        Log.i(TAG, "RootService: id -> ${exec("id")}")
        return ExecBinder()
    }

    /**
     * The two numbers that decide whether Magica can work here at all:
     *   CapEff  -- non-zero means the capset() PLT hook kept the capabilities
     *              zygote would normally drop when forking us.
     *   Seccomp -- 2 means the app filter is live; the runner probe showed
     *              setresuid() is NOT filtered on this device (EPERM, not
     *              SIGSYS), so the filter is not the blocker -- caps are.
     */
    private fun logStatus(phase: String) {
        val want = setOf("CapEff", "CapPrm", "CapBnd", "NoNewPrivs", "Seccomp", "Seccomp_filters")
        val sb = StringBuilder()
        try {
            File("/proc/self/status").forEachLine { line ->
                val k = line.substringBefore(':')
                if (k in want) sb.append("$k=${line.substringAfter(':').trim()} ")
            }
        } catch (t: Throwable) {
            sb.append("status unreadable: $t")
        }
        Log.i(TAG, "RootService[$phase] uid=${Process.myUid()} euid=${Os.geteuid()} $sb")
    }

    private fun exec(cmd: String): String = try {
        val p = Runtime.getRuntime().exec(arrayOf("sh", "-c", cmd))
        val out = p.inputStream.bufferedReader().readText()
        val err = p.errorStream.bufferedReader().readText()
        val rc = p.waitFor()
        "uid=${Process.myUid()} euid=${Os.geteuid()} rc=$rc\n$out$err"
    } catch (t: Throwable) {
        "exec failed: $t"
    }

    private inner class ExecBinder : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            if (code != EXEC) return super.onTransact(code, data, reply, flags)
            val cmd = data.readString() ?: "id"
            reply?.writeString(exec(cmd))
            return true
        }
    }

    companion object {
        /** Binder transaction code: args = String command, result = String output. */
        const val EXEC = 1
        private const val TAG = "GhostLock"
    }
}
