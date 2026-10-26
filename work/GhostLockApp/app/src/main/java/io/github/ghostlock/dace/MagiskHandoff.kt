package io.github.ghostlock.dace

import android.content.Context
import android.util.Log
import java.io.File
import java.io.FileOutputStream

/**
 * ============================================================================
 * "SUMMON MAGISK" -- the ONE step that turns a root window into a Magisk session.
 * ============================================================================
 *
 * A root window ("doors open") is uid 0 and nothing else.  It is NOT Magisk:
 * no daemon, no `su` served, no modules, no root manager.  This object closes
 * that last gap, and it exists as its own file because BOTH routes need it and
 * the two copies had already drifted (ExploitService had a private
 * `runHandoffViaChannel`, the Shizuku route had none at all -- so the route
 * that actually reaches doors never handed off).
 *
 * ---------------------------------------------------------------------------
 * THE STEP THAT WAS MISSING (measured 2026-10-12, and again 2026-10-10)
 * ---------------------------------------------------------------------------
 * `magisk-enable.sh` ends in `runcon u:r:magisk:s0 magisk --post-fs-data`.  The
 * `magisk` DOMAIN DOES NOT EXIST in dace's stock policy -- Magisk creates it at
 * boot by patching sepolicy from magiskinit, and this device was never
 * boot-integrated.  Running the enable script alone therefore fails at exactly
 * that line:
 *
 *     runcon: Could not set context to u:r:magisk:s0: Invalid argument
 *
 * and magiskd never starts.  The fix is one command, run while the window is
 * still permissive:
 *
 *     magiskpolicy --magisk --live
 *
 * Measured on dace 2026-10-12, over a live channel:
 *   before: runcon u:r:magisk:s0 /system/bin/true -> rc=1 (Invalid argument)
 *   after : runcon u:r:magisk:s0 /system/bin/true -> rc=0
 *
 * The 2026-10-10 shim log has the same two lines, which is why that session
 * reached Magisk and every later hand-run of the enable script did not.
 *
 * ---------------------------------------------------------------------------
 * WHERE THE RUNTIME COMES FROM
 * ---------------------------------------------------------------------------
 * The APK the USER installed (`com.topjohnwu.magisk` 30.7), never a bundled
 * one: `from_app.sh` reads its `lib/armeabi-v7a/` + `assets/` and installs into
 * /data/adb/magisk.  That is the only source that is version-correct for the
 * device, and it means this app carries no second copy of Magisk.
 *
 * The app resolves the APK PATH ITSELF and passes it as `--apk`.  It has to:
 * the handoff runs in the payload's kernel-domain root child, and THAT context
 * cannot reach the `package` binder service --
 *
 *     cmd: Can't find service: package      (rc=20, ug:r:kernel:s0)
 *
 * so `pm path <pkg>` fails there while `PackageManager` works fine here
 * (measured 2026-10-12 14:41).
 *
 * Everything this file runs is "the same script the payload's own do_handoff()
 * would have run" (main.c:1487-1510), invoked over the payload's OWN file
 * channel -- plain 0666 file I/O, which is the only door an untrusted_app has.
 */
object MagiskHandoff {
    private const val TAG = "GhostLock"

    /** Where the runtime is installed on the device. */
    const val MAGISK_HOME = "/data/adb/magisk"

    /** Channel command budget. The enable script has its own 90 s stage timeout. */
    private const val CHANNEL_TIMEOUT_MS = 120_000L
    private const val PROBE_TIMEOUT_MS = 4_000L

    data class Outcome(
        val ok: Boolean,
        /** The channel home the handoff ran in, when one answered. */
        val home: File?,
        /** Human-readable evidence; goes to logcat and the status file. */
        val detail: String,
    )

    /** Verdict line the UI reads back ("已召唤 Magisk 30.7"). */
    private const val VERSION_KEY = "magisk_ver"

    // ---------------------------------------------------------------- verdict

    /**
     * Is a Magisk session ALREADY serving, right now?
     *
     * Asks the running daemon through the root channel rather than testing for
     * a file: `/data/adb` is 0700 root and this app cannot read it, so a file
     * test here would always answer "no".  Costs one channel round trip.
     */
    fun sessionUp(ctx: Context): String? {
        val r = RootChannel.exec(
            ctx,
            "$MAGISK_HOME/magisk -v 2>/dev/null || /debug_ramdisk/magisk -v 2>/dev/null",
            PROBE_TIMEOUT_MS,
        )
        val out = r?.out?.trim().orEmpty()
        return if (out.contains("MAGISK")) out.lines().first().trim() else null
    }

    // ------------------------------------------------------------------- run

    /**
     * Bring Magisk up over the payload's file channel.  Blocking (up to
     * [CHANNEL_TIMEOUT_MS]); call it off the main thread.
     *
     * Best effort by design: a failed handoff must never turn a live root
     * window into a reported failure.  The caller decides what to say.
     */
    fun run(ctx: Context): Outcome {
        // 1. A live channel is the precondition, and it must be ROOT.  Probing
        //    with `id` (not with a file test) is the only honest check: the
        //    channel files survive the listener's death.
        val live = RootChannel.execHome(ctx, "id", PROBE_TIMEOUT_MS)
            ?: return Outcome(false, null, "no live root channel (payload listener not answering)")
        val home = live.first
        if (!live.second.uid0) {
            return Outcome(false, home, "channel answered but is not root: ${live.second.out.trim().take(64)}")
        }

        // 2. Stage the two scripts the handoff needs into the channel's home.
        //    The home is the SHIZUKU WORK DIR on the app route (/data/local/tmp)
        //    -- it has to be, the payload runs as uid 2000 and cannot write the
        //    app's 0700 dir -- and it is 0777, so we can plant here.
        val enable = stage(ctx, "ghostlock/magisk-enable.sh", home, "magisk-enable.sh")
        val asm = stage(ctx, "ghostlock/from_app.sh", home, "magisk_from_app.sh")
        // Rescue entry point.  Inert while the channel is torn down (there is no
        // .glstate to talk to); with GHOSTLOCK_CHANNEL_TEARDOWN=0 it is the way
        // back in after the payload exits.  stage() already deals with a stale
        // shell-owned copy, which is what made ./debug_su fail with EACCES.
        stage(ctx, "ghostlock/debug_su", home, "debug_su")?.setExecutable(true, false)
        stage(ctx, "ghostlock/rescue_daemon.sh", home, "rescue_daemon.sh")
        // Root is the only one that can chmod a shell-owned leftover, and the
        // handoff below runs as root: make debug_su executable there too.

        if (enable == null) {
            return Outcome(false, home, "cannot stage magisk-enable.sh into ${home.absolutePath}")
        }

        // 3. Resolve the manager APK HERE, where PackageManager works.  See the
        //    class comment: the kernel-domain child cannot reach the package
        //    service, so `pm path` on the far side returns nothing.
        val pkg = runCatching { MagiskBundles.installedMagisk(ctx) }.getOrNull()
        val apk = pkg?.let { p ->
            runCatching { ctx.packageManager.getPackageInfo(p, 0).applicationInfo?.sourceDir }
                .getOrNull()
        }
        // Same story for the manager's UID: magisk-enable.sh asks for it with
        // `dumpsys package <pkg>`, which is a package-service call, so on dace
        // it returns nothing and the manager never gets an su policy.  Resolve
        // it here and hand it over.  Without this the session serves `su` to
        // uid 2000 only -- the Magisk app itself stays denied.
        val managerUid = pkg?.let { p ->
            runCatching { ctx.packageManager.getApplicationInfo(p, 0).uid }.getOrNull()
        }
        Log.i(
            TAG,
            "handoff: home=$home pkg=$pkg uid=$managerUid apk=${apk ?: "<none>"} asm=${asm?.absolutePath}",
        )

        // 4. One channel command does the whole bring-up, so the transcript is a
        //    single file and there is no per-step round-trip latency.
        val q = { s: String -> "'" + s.replace("'", "'\\''") + "'" }
        val transcript = File(home, "magisk-handoff.log")
        val cmd = buildString {
            append("H=").append(q(home.absolutePath))
            append("; M=").append(MAGISK_HOME)
            append("; L=").append(q(transcript.absolutePath))
            append("; EN=").append(q(enable.absolutePath))
            append("; ASM=").append(q(asm?.absolutePath ?: ""))
            append("; APK=").append(q(apk ?: ""))
            append("; { ")
            append("echo \"== handoff $(date +%H:%M:%S) uid=$(id -u) enforce=$(getenforce) ==\"")
            // 4a. runtime: only if this device has none yet.  from_app.sh reads
            //     the user's signed Magisk APK and installs its armeabi-v7a set.
            append("; if [ ! -x \"\$M/magiskpolicy\" ]; then ")
            append("echo '-- (0) assembling runtime from the installed manager --'")
            append("; if [ -n \"\$APK\" ] && [ -f \"\$APK\" ] && [ -n \"\$ASM\" ]; then ")
            append("MAGISKBIN=\"\$M\" MAGISK_DEPLOY_LOG=\"\$H/magisk-deploy.log\" sh \"\$ASM\" --apk \"\$APK\"")
            append("; else echo '!! no manager apk path -- cannot assemble'; fi")
            append("; else echo '-- (0) runtime already present --'; fi")
            // 4b. THE STEP.  Creates u:r:magisk:s0.
            append("; echo '-- (1) sepolicy patch: magiskpolicy --magisk --live --'")
            append("; \"\$M/magiskpolicy\" --magisk --live; echo \"policy_rc=\$?\"")
            append("; echo \"runcon_now=$(runcon u:r:magisk:s0 /system/bin/true 2>&1; echo rc=\$?)\"")
            // 4c. the VERIFIED bring-up: /debug_ramdisk tmpfs, WORKERDIR mount,
            //     applet symlinks, --post-fs-data/--service/--boot-complete, and
            //     the Allow=2 su policy.  This is what makes the magic-mount
            //     inodes match, without which magiskd rejects every client.
            append("; echo '-- (2) bring-up: magisk-enable.sh --'")
            append("; GHOSTLOCK_MAGISK_HOME=\"\$M\" sh \"\$EN\"; echo \"enable_rc=\$?\"")
            // (2b) FREEZE THE BOOT PARTITIONS, HERE.
            //
            // from_app.sh already implements this, but it only runs when the
            // runtime is ABSENT (`if [ ! -x $M/magiskpolicy ]`).  Once Magisk is
            // installed the assembler is skipped for ever, so --protect-boot
            // never executed: magisk-deploy.log is 0 bytes and every boot
            // partition stayed writable.  This must not depend on the assembler.
            if (Jailbreak.protectBoot(ctx)) {
                append("; echo '-- (2b) freezing boot partitions --'")
                append("; for part in boot init_boot vbmeta vbmeta_system dtbo recovery; do ")
                append("for dev in /dev/block/by-name/\$part /dev/block/bootdevice/by-name/\$part; do ")
                append("[ -e \"\$dev\" ] || continue; ")
                append("blockdev --setro \"\$dev\" 2>&1 && echo \"  RO: \$dev\" || echo \"  FAIL: \$dev\"; ")
                append("done; done")
                append("; echo \"boot_ro=\$(blockdev --getro /dev/block/by-name/boot 2>&1)\"")
            }
            // The manager's own su policy (Allow = 2; v30.7's enum is
            // Query=0 Deny=1 Allow=2 Restrict=3, and until=0 never expires).
            // magisk-enable.sh tries this with `dumpsys package`, which cannot
            // work in this context, so the UID comes from the app domain.
            if (managerUid != null && managerUid > 0) {
                append("; MAGISKTMP=/debug_ramdisk \"\$M/magisk\" --sqlite ")
                append("\"INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) ")
                append("VALUES ($managerUid,2,0,1,1);\" 2>&1 | tail -1; echo \"manager_policy_rc=\$?\"")
            }
            // 4d. verdict, in the terms the milestone used.
            // (2c) RESTORE SELINUX HERE, INSIDE THE CHANNEL COMMAND.
            // This runs as root through the payload's channel.  Doing it from the
            // app with `su` does NOT work: Magisk's policy table is per-UID and
            // the handoff only writes the manager's UID, so `su` from our own
            // untrusted_app is denied silently (measured 17:38: su -c getenforce
            // from adb = Permissive, and the app's restore never took effect).
            append("; echo '-- (2c) restore SELinux --'")
            append("; echo \"enforce_before=\$(getenforce)\"")
            append("; setenforce 1 2>&1 || echo 1 > /sys/fs/selinux/enforce 2>&1")
            append("; echo \"enforce_after=\$(getenforce)\"")
            append("; chmod 755 \"\$H/debug_su\" 2>/dev/null; echo \"debug_su_chmod=\$?\"")
            append("; echo '-- (3) verdict --'")
            append("; echo \"magiskd=$(ps -A -o NAME,LABEL 2>/dev/null | grep -c magiskd)\"")
            append("; \"\$M/magisk\" -v")
            append("; su -c id 2>&1 | head -1")
            append("; } >\"\$L\" 2>&1; tail -c 900 \"\$L\"")
        }
        val r = RootChannel.execIn(home, cmd, CHANNEL_TIMEOUT_MS)
            ?: return Outcome(false, home, "channel did not answer the handoff command")

        val out = r.out.trim()
        val ver = Regex("""(\d+\.\d+):MAGISK:(\S+)""").find(out)?.value
        val suOk = Regex("""\buid=0\b.*context=u:r:magisk:s0""").containsMatchIn(out)
        // `magisk -v` prints the version stored in the binary/DB and does so even
        // when magiskd is dead, so it must not be able to declare success on its
        // own (it used to: `ok = suOk || ver != null`).  A live session needs
        // BOTH: the daemon is running AND it actually serves root.
        val magiskd = Regex("""magiskd=(\d+)""").find(out)?.groupValues?.get(1)?.toIntOrNull() ?: 0
        val ok = magiskd >= 1 && suOk
        // Tell the UI in the same vocabulary the run's own status uses, so the
        // chip and the screens need no special case.
        if (ok) {
            Jailbreak.setStage(ctx, "magisk-up")
            Jailbreak.setResult(ctx, "已召唤 Magisk ${ver ?: ""}".trim())
            // The SELinux restore is NOT done here: it runs inside the channel
            // command as step (2c), as root.  Doing it from the app with `su`
            // cannot work -- Magisk's policy table is per-UID and only the
            // manager's UID is written, so our own untrusted_app is denied
            // silently (measured 17:38).
        }
        Log.i(TAG, "handoff: ok=$ok ver=$ver rc=${r.rc} :: ${out.replace('\n', '|').take(300)}")
        return Outcome(ok, home, out)
    }

    // ------------------------------------------------------------- staging

    private fun stage(ctx: Context, asset: String, home: File, name: String): File? {
        // WHY THIS IS NOT A ONE-LINER.  /data/local/tmp is 0777 but NOT sticky,
        // and it is shared with the adb shell: a copy of these scripts left
        // there by an earlier push is owned by `shell`, so this app cannot
        // truncate it and FileOutputStream fails with EACCES -- measured
        // 2026-10-12 14:58, and it read as "the handoff is broken" when only the
        // staging path was.  Escalation, cheapest first:
        //   1. the canonical name (what the shim/assembler also expect)
        //   2. unlink the stale one (allowed: no sticky bit) and rewrite
        //   3. a private subdirectory this app owns
        //   4. a per-call unique name, which cannot collide with anything
        val stamp = "${android.os.Process.myPid()}.${System.currentTimeMillis() % 100000L}"
        val candidates = listOf(
            File(home, name),
            File(home, name),
            File(home, ".ghostlock-tools/$name"),
            File(home, "$name.$stamp"),
        )
        candidates.forEachIndexed { i, dst ->
            // attempt 1 must not destroy a working copy owned by someone else
            if (i == 1) {
                runCatching { if (dst.exists() && !dst.canWrite()) dst.delete() }
            }
            val ok = runCatching {
                dst.parentFile?.mkdirs()
                ctx.assets.open(asset).use { input -> FileOutputStream(dst).use { input.copyTo(it) } }
                dst.setReadable(true, false)
                dst.setExecutable(true, false)
            }
            if (ok.isSuccess && dst.isFile) {
                if (i > 0) Log.i(TAG, "staged $asset -> ${dst.absolutePath} (fallback #$i)")
                return dst
            }
        }
        Log.w(TAG, "cannot stage $asset into ${home.absolutePath} (tried ${candidates.size} paths)")
        return null
    }
}
