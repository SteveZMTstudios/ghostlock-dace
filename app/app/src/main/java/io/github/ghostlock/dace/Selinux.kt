package io.github.ghostlock.dace

import android.util.Log
import java.io.File

/**
 * ============================================================================
 * SELINUX HAS EXACTLY THREE STATES -- AND ALL THREE ARE DECIDABLE WITHOUT ROOT.
 * ============================================================================
 *
 * The home screen used to render "SELinux: ?" whenever its read failed, which is
 * almost always on this device.  That was not a missing capability, it was a
 * BUG: two different implementations disagreed about the same fact.  The native
 * one (jni_bridge.c, Java_..._getEnforce) already knew the trick -- it returns
 * ENFORCING on EACCES, with the comment "in permissive mode the very same denial
 * is only audited and the open succeeds" -- while JailbreakState.readEnforce()
 * read the file from Kotlin, swallowed the failure and reported -2.  The UI then
 * believed -2.
 *
 * So there is one authority now, and here is the argument it rests on.  Measured
 * on this unit 2026-10-08 14:49, from the app's own domain:
 *
 *     drwxr-xr-x /sys/fs/selinux          <- DAC allows everyone to traverse
 *     -rw-r--r-- /sys/fs/selinux/enforce  <- DAC allows everyone to READ
 *     run-as io.github.ghostlock.dace cat /sys/fs/selinux/enforce
 *         -> Permission denied
 *
 * The file is world-readable, so a refusal cannot come from DAC.  It can only
 * come from the LSM -- and a MAC denial only *binds* while enforcing; under
 * permissive the same denial is merely audited and the read succeeds.  Therefore:
 *
 *     selinuxfs mounted  + readable    + "0"  => PERMISSIVE
 *     selinuxfs mounted  + readable    + "1"  => ENFORCING
 *     selinuxfs mounted  + readable    + "2"  => DISABLED   (selinuxfs's own value)
 *     selinuxfs mounted  + NOT readable       => ENFORCING  (MAC denial, as above)
 *     selinuxfs NOT mounted                   => DISABLED   (no policy at all)
 *
 * "/proc/self/mounts is readable from this domain" is measured too (grep -c
 * selinuxfs = 1, rc=0), which is what makes the DISABLED branch decidable rather
 * than guessed.  The only genuinely unknown outcome is an unparsable value, and
 * that is reported as such instead of being rendered as a state.
 */
enum class SelinuxMode(val code: Int, val label: String) {
    /** No policy loaded: selinuxfs is absent, or the kernel reports 2. */
    DISABLED(2, "已停用"),

    /** Policy loaded, denials audited but not enforced. The working state here. */
    PERMISSIVE(0, "宽容模式"),

    /** Policy loaded and enforced. */
    ENFORCING(1, "强制执行");

    /**
     * Whether the payload's file channel can be reached from this domain.  Only
     * ENFORCING is left out: that is the state whose MAC rules refuse an
     * untrusted_app the read/write on the channel files.
     */
    val isWorkingState: Boolean get() = this != ENFORCING
}

object Selinux {
    private const val TAG = "GhostLock"
    private const val ENFORCE_FILE = "/sys/fs/selinux/enforce"
    private const val MOUNTS = "/proc/self/mounts"

    data class Reading(val mode: SelinuxMode?, val evidence: String)

    @Volatile private var lastLogged: String? = null

    fun read(): Reading {
        val r = readDetailed()
        // Log on change only: this is the evidence channel an operator reads over
        // adb, and a line that repeats every poll is noise.
        val line = "${r.mode} ${r.evidence}"
        if (line != lastLogged) {
            lastLogged = line
            Log.i(TAG, "selinux: ${r.mode?.label ?: "unknown"} -- ${r.evidence}")
        }
        return r
    }

    private fun readDetailed(): Reading {
        // 1. The kernel's own value, if we are allowed to see it.
        val raw = runCatching { File(ENFORCE_FILE).readText().trim() }.getOrNull()
        if (raw != null) {
            return when (raw) {
                "0" -> Reading(SelinuxMode.PERMISSIVE, "$ENFORCE_FILE reads 0")
                "1" -> Reading(SelinuxMode.ENFORCING, "$ENFORCE_FILE reads 1")
                // selinuxfs reports 2 for "disabled"; 3 (not loaded) never appears
                // on a device that boots with SELinux support compiled in.
                "2" -> Reading(SelinuxMode.DISABLED, "$ENFORCE_FILE reads 2 (disabled)")
                else -> Reading(null, "$ENFORCE_FILE reads '$raw', which is not a SELinux state")
            }
        }

        // 2. Not readable.  Is there even a policy to enforce?
        when (selinuxfsMounted()) {
            false -> return Reading(SelinuxMode.DISABLED, "selinuxfs is not mounted at all")
            null -> return Reading(
                null,
                "cannot read $ENFORCE_FILE and cannot read $MOUNTS either"
            )
            true -> Unit
        }
        return Reading(
            SelinuxMode.ENFORCING,
            "read of $ENFORCE_FILE refused while selinuxfs is mounted; the file is " +
                "0644, so the refusal is a MAC denial -- which only binds while enforcing"
        )
    }

    /** true / false / null when /proc/self/mounts itself cannot be read. */
    private fun selinuxfsMounted(): Boolean? {
        val dir = File("/sys/fs/selinux")
        if (dir.exists() && dir.isDirectory) return true
        return runCatching {
            File(MOUNTS).useLines { lines -> lines.any { it.contains(" selinuxfs ") } }
        }.getOrNull()
    }

    /** Short label for the three-state chip: "已停用" / "宽容模式" / "强制执行". */
    fun label(mode: SelinuxMode?): String = mode?.label ?: "读取失败"
}
