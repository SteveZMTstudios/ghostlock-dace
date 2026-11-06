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
        val cmd = buildCommand(ctx, home, enable, asm, apk, managerUid)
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

    /**
     * The whole bring-up as one sh command string.  It is shared by both
     * routes on purpose: the gh route feeds it to the payload's root channel,
     * the df route writes it into a script that a root child of init execs.
     * Duplicating it would mean the two routes drift, and this string has
     * already been debugged twice (the `&;` parse error, the missing manager
     * UID).
     */
    /**
     * Rows the df route adds on top of the shared command string.
     *
     * EMPTY on the shell/Shizuku route -- that route's string must stay exactly
     * what it was, because it is the one that works and the one I broke once
     * already tonight by editing a statement that both routes share.
     */
    private fun EXTRA_UIDS(ctx: Context): List<Int> =
        if (ctx.applicationInfo.uid > 0) listOf(ctx.applicationInfo.uid) else emptyList()

    private fun buildCommand(
        ctx: Context,
        home: File,
        enable: File,
        asm: File?,
        apk: String?,
        managerUid: Int?,
        extraUids: List<Int> = emptyList(),
    ): String {
        val q = { s: String -> "'" + s.replace("'", "'\\''") + "'" }
        val transcript = File(home, "magisk-handoff.log")
        return buildString {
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
            // (0) runtime from the INSTALLED manager, every run.  from_app.sh
            //     compares the APK's own MAGISK_VER with `magisk -c` and exits
            //     immediately when they already match, so "every run" costs one
            //     exec rather than a re-extract.
            //
            //     The old guard was `[ ! -x "$M/magiskpolicy" ]`, i.e. assemble
            //     only when the runtime looked absent.  That pinned the set to the
            //     FIRST extraction for ever: update, downgrade or swap the manager
            //     and nothing here noticed -- the stale binaries kept serving, and
            //     the first thing that breaks is the su client.  Reported by Steve
            //     on 2026-11-06 as "magisk 一更新/更换版本就 GG".
            append("; echo '-- (0) runtime from the installed manager --'")
            append("; if [ -n \"\$APK\" ] && [ -f \"\$APK\" ] && [ -n \"\$ASM\" ]; then ")
            append("MAGISKBIN=\"\$M\" MAGISK_DEPLOY_LOG=\"\$H/magisk-deploy.log\" sh \"\$ASM\" --apk \"\$APK\"")
            append("; else echo '!! no manager apk path -- cannot assemble'; fi")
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
            // The manager's own su policy (Allow = 2; v30.7's enum is
            // Query=0 Deny=1 Allow=2 Restrict=3, and until=0 never expires).
            // magisk-enable.sh tries this with `dumpsys package`, which cannot
            // work in this context, so the UID comes from the app domain.
            //
            // DO NOT TOUCH THIS STATEMENT.  It is byte-for-byte what the
            // shell/Shizuku route ran for 7 consecutive successes, and that route
            // is the one that works.  Anything the df route needs goes below, as a
            // separate statement.
            //
            // The rows themselves are written by magisk-enable.sh, NOT here.
            //
            // This string used to carry the INSERT with a fixed column list
            // (uid,policy,until,logging,notification).  That is a version
            // assumption: a Magisk whose `policies` table lacks `notification`
            // rejects the whole statement, a rejected INSERT raises nothing, and
            // the result looks exactly like "this device has no root" -- the chip
            // reported 未越狱 for sessions that answered `su` from a shell.  The
            // script tries the full row and falls back to (uid,policy), and prints
            // which form it used, so the transcript names the schema.
            //
            // It also removes the duplicate: the same INSERT existed here and in
            // magisk-enable.sh, i.e. two places to fix for every Magisk version.
            val policyUids = (listOfNotNull(managerUid?.takeIf { it > 0 }) + extraUids)
                .filter { it > 0 }
                .distinct()
            if (policyUids.isNotEmpty()) {
                append("; echo '-- (2b) su policy rows --'")
                append("; sh \"\$EN\" --policy ").append(policyUids.joinToString(" "))
                append("; echo \"policy_rc=\$?\"")
            }
            // 4d. verdict, in the terms the milestone used.
            //
            // EVERY line here is bounded if `timeout` exists.  2026-10-27: with
            // the old unbounded `su -c id`, one HEAD shot's handoff had still
            // not returned after 90 s (same payload, s33: 9.5 s) and the app had
            // no partial transcript, so the slow step was invisible.  A timeout
            // turns "never" into "timed out at N", which is diagnosable.
            append("; T=; command -v timeout >/dev/null 2>&1 && T='timeout 8'")
            append("; echo '-- (3) verdict --'")
            append("; echo \"magiskd=\$(\$T ps -A -o NAME,LABEL 2>/dev/null | grep -c magiskd)\"")
            append("; \$T \"\$M/magisk\" -v")
            append("; \$T su -c id 2>&1 | head -1")
            append("; } >\"\$L\" 2>&1; tail -c 900 \"\$L\"")
            // POST-STEPS, DETACHED -- AND AFTER THE GROUP CLOSES.
            //
            // `cmd &; }` is a SYNTAX ERROR in sh: a brace group is parsed as a
            // unit, so a stray `;` after `&` made the WHOLE handoff command
            // unparseable -- nothing ran, not even the first echo, and the
            // transcript silently kept the previous run's content (shot g1,
            // 2026-10-27 12:01; Steve spotted the unexpected semicolon).  The
            // `&` therefore belongs at the very end, outside the group.
            //
            // 2b (12 synchronous `blockdev --setro`) and 2c (`setenforce 1`) do
            // not produce root, and 2c flips SELinux in the window where the
            // payload has already zeroed `selinux_state.initialized`; keeping
            // them behind the verdict keeps the measurement honest.
            append("; ( echo '-- (2b) freezing boot partitions --'")
            if (Jailbreak.protectBoot(ctx)) {
                append("; for part in boot init_boot vbmeta vbmeta_system dtbo recovery; do ")
                append("for dev in /dev/block/by-name/\$part /dev/block/bootdevice/by-name/\$part; do ")
                append("[ -e \"\$dev\" ] || continue; ")
                append("\$T blockdev --setro \"\$dev\" 2>&1 && echo \"  RO: \$dev\" || echo \"  FAIL: \$dev\"; ")
                append("done; done")
                append("; echo \"boot_ro=\$(blockdev --getro /dev/block/by-name/boot 2>&1)\"")
                // 2b2. THE RO FLAG ALONE IS NOT ENOUGH, AND THAT IS MEASURED,
                //      NOT ASSUMED.  Magisk's own flash_image() clears it before
                //      writing: util_functions.sh:416 `blockdev --setrw "$2"`,
                //      then it re-reads --getro only to decide whether to abort,
                //      then cats the image in.  A bit root can clear is not a lock.
                //
                //      What it CANNOT clear is a target that is too small. Point
                //      by-name/{boot,init_boot,vendor_boot} at a 512-byte loop
                //      device and flash_image() exits on its own first guard,
                //      `[ "$img_sz" -gt "$blk_sz" ] && return 1`, having written
                //      nothing.  Note this deliberately keeps the path a BLOCK
                //      device: if the node is simply deleted, the function falls
                //      into its `else` branch ("Not block or char device, storing
                //      image"), cats the whole image into /dev -- tmpfs, i.e. RAM
                //      -- and still returns 0.  Deleting the partition was tried
                //      on boot (BLKPG_DEL) and rejected for exactly that reason.
                //
                //      Destroy nothing: real nodes are untouched, the loop is
                //      backed by a 512-byte file in the payload home, and a
                //      reboot lets ueventd recreate the symlinks.
                append("; echo '-- (2b2) pinning install targets --'")
                append("; for part in boot init_boot vendor_boot; do ")
                append("for dev in /dev/block/by-name/\$part /dev/block/bootdevice/by-name/\$part; do ")
                append("[ -L \"\$dev\" ] || continue; ")
                append("real=\$(readlink -f \"\$dev\" 2>/dev/null); ")
                append("case \"\$real\" in /dev/block/loop*) echo \"  PIN-SKIP: \$dev\"; continue;; esac; ")
                append("tf=\"\$H/.pin_\$part\"; \$T dd if=/dev/zero of=\"\$tf\" bs=512 count=1 2>/dev/null; ")
                append("lp=\$(\$T losetup -f 2>/dev/null); ")
                append("[ -n \"\$lp\" ] || { echo '  PIN-FAIL: no free loop'; continue; }; ")
                append("\$T losetup \"\$lp\" \"\$tf\" 2>/dev/null || { echo \"  PIN-FAIL: losetup \$lp\"; continue; }; ")
                append("\$T blockdev --setro \"\$real\" 2>/dev/null; ")
                append("\$T ln -sfn \"\$lp\" \"\$dev\" && echo \"  PIN: \$dev -> \$lp\"")
                // The `; ` in front is not cosmetic.  Without it the words
                // become `..."  PIN: $dev -> $lp"done`, which sh concatenates
                // into a single argument: the echo still prints, the `done`
                // silently disappears, the for-loop is left open, and the only
                // symptom is `syntax error: unexpected ')'` at the very END of
                // the command -- three statements away from the cause.
                // Measured 2026-11-05 23:58 by the df route's `sh -n` gate; the
                // gl route has been shipping this since the step was written.
                append("; done; done")
                append("; echo \"pin_boot=\$(readlink /dev/block/by-name/boot 2>&1) size=\$(blockdev --getsize64 /dev/block/by-name/boot 2>&1)\"")
            } else {
                append("; echo '  (disabled by pref)'")
            }
            append("; echo '-- (2c) restore SELinux --'; echo \"enforce_before=\$(getenforce)\"")
            append("; setenforce 1 2>&1 || echo 1 > /sys/fs/selinux/enforce 2>&1")
            append("; echo \"enforce_after=\$(getenforce)\"")
            append(" ) >>\"\$H/protect.log\" 2>&1 &")
        }
    }


    /**
     * The df route's hand-off: everything [run] does, but written to a script
     * instead of pushed through a root channel.
     *
     * The payload execs this file with a *baked-in* path, so the name and the
     * directory are part of an ABI: `work/df32/payload32.S` has
     * /data/user_de/0/io.github.ghostlock.dace/files/dfh.sh in it.  Renaming it
     * here changes nothing until the blob is rebuilt.
     *
     * Everything the script needs is staged into the same device-protected
     * directory first: it runs as uid 0, so it can read files this app wrote,
     * and root needs no help with /data/adb's 0700.
     *
     * PATH is set explicitly because the payload passes envp = NULL; without it
     * `date`, `id`, `ps` and `grep` are simply not found and the transcript is
     * one line long.
     */
    /**
     * What writeDfScript produced.  [nonce] is the fix for a race that cost a
     * whole shot on 2026-11-06 01:37: the caller used to poll the transcript for
     * `dfh-end`, but the file still held the PREVIOUS run's transcript (pid=6820,
     * from an hour earlier), so the poll returned after 1 s and the caller
     * restored libc++.so while the payload was still executing out of the page it
     * reverted.  The module had loaded, the script never ran, and enforcing was
     * left at 0.  A per-run token cannot be satisfied by an old file.
     */
    data class Script(val path: String, val log: String, val nonce: String)

    fun writeDfScript(ctx: Context): Script? {
        val home = ctx.createDeviceProtectedStorageContext().filesDir
        home.mkdirs()
        val enable = stage(ctx, "ghostlock/magisk-enable.sh", home, "magisk-enable.sh") ?: return null
        val asm = stage(ctx, "ghostlock/from_app.sh", home, "magisk_from_app.sh")
        val pkg = runCatching { MagiskBundles.installedMagisk(ctx) }.getOrNull()
        val apk = pkg?.let { p ->
            runCatching { ctx.packageManager.getPackageInfo(p, 0).applicationInfo?.sourceDir }.getOrNull()
        }
        val managerUid = pkg?.let { p ->
            runCatching { ctx.packageManager.getApplicationInfo(p, 0).uid }.getOrNull()
        }

        val cmd = buildCommand(ctx, home, enable, asm, apk, managerUid, EXTRA_UIDS(ctx))
        val log = File(home, "df-handoff.log")
        // The transcript is append-free but its previous content survives until
        // the script's own `exec >` truncates it, i.e. until the script starts.
        // Removing it here closes that window as well as the nonce does.
        runCatching { log.delete() }
        val nonce = java.util.UUID.randomUUID().toString().replace("-", "").take(10)
        val f = File(home, "dfh.sh")
        f.writeText(
            buildString {
                append("#!/system/bin/sh\n")
                append("export PATH=/system/bin:/system/xbin:/vendor/bin\n")
                append("exec > ").append(log.absolutePath).append(" 2>&1\n")
                append("echo \"dfh start nonce=").append(nonce)
                append(" uid=\$(id -u) enforce=\$(getenforce) pid=\$\$ ppid=\$PPID\"\n")
                append("echo \"dfh home=").append(home.absolutePath).append("\"\n")
                append(cmd).append("\n")
                append("echo dfh-end:").append(nonce).append("\n")
            }
        )
        f.setReadable(true, false)
        f.setExecutable(true, true)
        Log.i(TAG, "df-script: ${f.absolutePath} (${f.length()} B) apk=$apk uid=$managerUid")
        return Script(f.absolutePath, log.absolutePath, nonce)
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
                ctx.assets.open(asset).use { input ->
                    FileOutputStream(dst).use { out ->
                        // STRIP CR while copying.  Everything staged here is a
                        // shell script, and mksh treats a trailing \r as an option
                        // character: `set -u\r` fails with "set: -: unknown option"
                        // at the FIRST line of the script, nowhere near the cause.
                        // Measured 2026-11-06 15:30: a Windows-side edit rewrote
                        // both assets with CRLF and the assembler died instantly.
                        //
                        // `sh -n` cannot catch this -- `set -u\r` is syntactically
                        // valid, it only explodes when executed -- so the fix has to
                        // be here rather than in a syntax gate.  Stripping makes the
                        // whole class impossible no matter how the file was saved.
                        val buf = ByteArray(8192)
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            var w = 0
                            for (k in 0 until n) {
                                val b = buf[k]
                                if (b != 0x0D.toByte()) buf[w++] = b
                            }
                            if (w > 0) out.write(buf, 0, w)
                        }
                    }
                }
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
