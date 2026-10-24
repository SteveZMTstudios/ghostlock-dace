package io.github.ghostlock.dace

import android.content.Context
import android.os.Build
import android.provider.Settings
import android.util.Log
import java.io.File

/**
 * Android 12's "phantom process" limiter, and why it decides whether the app
 * form factor works at all.
 *
 * Measured 2026-10-03 13:11 on dace (TicWatch Pro 5, Android 13): the exploit
 * ran from the app and was killed 212 times over by
 *   ActivityManager: Killing PhantomProcessRecord {...:libghostlock64.so/u0a89}:
 *   Trimming phantom processes
 * and the runner came back as `runner exited rc=-2009 (raw status 9)` -- SIGKILL
 * -- before it printed a single line.  The cause is not lmkd and not the
 * foreground service: since Android 12 an app may not keep more than
 * `max_phantom_processes` (default 32) child processes that have no binder
 * connection, and the multi-child design of this exploit blows past that in the
 * first second.  A shell-driven run is not subject to it, which is exactly why
 * the shell flow worked and the app flow did not.
 *
 * Two global knobs lift it, both reachable from adb once:
 *   settings put global settings_enable_monitor_phantom_procs false
 *   device_config put activity_manager max_phantom_processes 2147483647
 * The app can write them itself only with WRITE_SECURE_SETTINGS, which on a
 * release build must be granted once over adb (debug builds: `pm grant`).  Read
 * [state] before a run; if it says the limiter is on, the jailbreak will be
 * killed and the honest thing is to say so instead of looking like a crash.
 */
object PhantomProcs {
    private const val TAG = "GhostLock"
    private const val KEY_MONITOR = "settings_enable_monitor_phantom_procs"

    /** false = limiter disabled, true = on, null = key absent (default is on). */
    fun monitorEnabled(ctx: Context): Boolean? = try {
        when (Settings.Global.getString(ctx.contentResolver, KEY_MONITOR)) {
            null, "" -> null
            "0", "false" -> false
            else -> true
        }
    } catch (t: Throwable) {
        Log.w(TAG, "phantom: cannot read $KEY_MONITOR: $t")
        null
    }

    fun canWriteSecure(ctx: Context): Boolean = try {
        ctx.checkSelfPermission("android.permission.WRITE_SECURE_SETTINGS") ==
            android.content.pm.PackageManager.PERMISSION_GRANTED
    } catch (_: Throwable) {
        false
    }

    /** @return true if the limiter is now off (either already was, or we set it). */
    fun disable(ctx: Context): Boolean {
        if (monitorEnabled(ctx) == false) return true
        return try {
            Settings.Global.putString(ctx.contentResolver, KEY_MONITOR, "false")
            Log.i(TAG, "phantom: set $KEY_MONITOR=false")
            monitorEnabled(ctx) == false
        } catch (t: Throwable) {
            Log.w(TAG, "phantom: cannot write $KEY_MONITOR (need WRITE_SECURE_SETTINGS): $t")
            false
        }
    }

    /** One-line state for the log / the self-check. */
    fun describe(ctx: Context): String {
        val mon = when (monitorEnabled(ctx)) {
            true -> "ON"
            false -> "off"
            null -> "unset (system default: ON, limit 32)"
        }
        val bid = Build.VERSION.SDK_INT
        return "phantomMon=($mon) sid=$bid canWriteSecure=${canWriteSecure(ctx)}"
    }

    /** Readable without any permission on this device; used to detect a new boot. */
    fun bootId(): String = try {
        File("/proc/sys/kernel/random/boot_id").readText().trim()
    } catch (_: Throwable) {
        ""
    }
}
