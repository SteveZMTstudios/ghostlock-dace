package io.github.ghostlock.dace

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * Starts the jailbreak on the first boot after the user armed it.
 *
 * Registered for both BOOT_COMPLETED and LOCKED_BOOT_COMPLETED, and declared
 * directBootAware, because the whole point is to run while the device is still
 * BFU -- that is the state in which the exploit is reliable, and it is also the
 * state in which the user does not have to interact with a 466px round screen.
 *
 * Design note, learned the hard way: the WORK is done by the foreground service,
 * never by the UI.  But "the UI is best effort" must not mean "the user sees
 * nothing": at BFU an activity start is refused, so the first thing this
 * receiver does is post a FULL-SCREEN-INTENT notification, which is allowed to
 * take over the screen and wakes the display (see Notif).
 */
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(ctx: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_LOCKED_BOOT_COMPLETED
        ) return

        Log.i(TAG, "boot: $action locked=${!isUserUnlocked(ctx)} armed=${Jailbreak.armed(ctx)}")

        // ---- AFU GATE (2026-10-13): DO NOTHING AT BFU ------------------------
        // The delivery premise is AFTER FIRST UNLOCK.  Firing at BFU is not just
        // less effective, it is the wrong route: Shizuku's server (uid 2000)
        // cannot be up before first unlock -- its binder is only pushed when a
        // process comes to the foreground, and BFU has no activity -- so
        // RunActivity's `useShizuku` falls back to the APP domain (uid 10087).
        // The app domain cannot reach root (inherited seccomp -> needs W3) yet it
        // still writes selinux_state.enforcing=0 and then panics -> reboot.  With
        // a retry budget armed that is a self-inflicted reboot loop (measured
        // 2026-10-13 00:47: `retry budget 1 -> 0; re-arming` -> `firing` -> panic).
        //
        // Returning here keeps the arm intact for the BOOT_COMPLETED that follows
        // the first unlock, so the ONE run that matters happens in the shell
        // domain, where it can actually land.
        if (action == Intent.ACTION_LOCKED_BOOT_COMPLETED || !isUserUnlocked(ctx)) {
            Log.i(TAG, "boot: $action at BFU (user locked) -- NOT firing; delivery is AFU, waiting for BOOT_COMPLETED")
            return
        }

        // ---- OUTCOME OF THE PREVIOUS BOOT (cue it, then clean up) ------------
        // A run that panicked the kernel cannot report anything: the machine is
        // gone before the service can write a terminal stage, and the reboot
        // destroys the RAM log too.  THIS boot is therefore the first moment the
        // failure is knowable at all -- which is exactly why the failure cue
        // belongs here.  Read the stage BEFORE the cleanup below wipes it.
        // "done"/"dry-run" mean the previous run reached its own end and cued
        // for itself already; "" means there was no previous attempt.
        val prev = Jailbreak.stage(ctx)
        if (prev.isNotEmpty() && prev !in TERMINAL_TOKENS) {
            Log.w(TAG, "boot: previous run never finished (stage='$prev') -- failure cue")
            Cues.fail(ctx)
            // ---- BOUNDED RETRY ACROSS BOOTS ----------------------------------
            // A residual failure (reclaim miss / PI-chain inconsistency) ends in
            // a kernel panic, which reboots the machine before the run can
            // report anything -- so "the previous boot did not reach a terminal
            // stage" IS the failure report, and this boot is the first moment it
            // is knowable.  Ride the per-attempt lottery out, but ONLY as far as
            // the operator's budget allows: the counter strictly decreases here
            // and a successful run resets it, so this can never become the
            // unbounded re-arm that turned permissive trouble into a reboot loop
            // (see the arm-consumption note below).
            val budget = Jailbreak.retryBudget(ctx)
            if (budget > 0) {
                Jailbreak.setRetryBudget(ctx, budget - 1)
                Jailbreak.setArmed(ctx, true)
                Log.w(TAG, "boot: retry budget $budget -> ${budget - 1}; re-arming for one more attempt")
            }
        }

        // A jailbreak is session-scoped: Magisk was deployed into the RUNNING
        // kernel, so a reboot puts us back on stock.  Clear the per-boot state
        // here, which is also what makes "jailbroken" mean "jailbroken NOW".
        runCatching { ExploitService.statusFile(ctx).delete() }
        Jailbreak.setResult(ctx, null)
        Jailbreak.setStage(ctx, "")

        // The "already handled this boot" guard exists to collapse the two
        // broadcasts (LOCKED_BOOT_COMPLETED then BOOT_COMPLETED) into one run.
        // It must NOT survive the boot it belongs to: after a run that failed
        // `armed` stayed true while the flag stayed set, so the next boot used to
        // skip the retry entirely.  Keying it on the kernel's boot id fixes that.
        val bid = PhantomProcs.bootId()
        if (bid.isNotEmpty() && Jailbreak.bootId(ctx) != bid) {
            Jailbreak.setBootId(ctx, bid)
            Jailbreak.setDoneThisBoot(ctx, false)
        }

        if (!Jailbreak.armed(ctx)) {
            Jailbreak.setDoneThisBoot(ctx, false)
            return
        }
        if (Jailbreak.doneThisBoot(ctx)) {
            Log.i(TAG, "boot: already handled this boot, ignoring")
            return
        }

        // ---- POWER GATE (before spending the arm) ----------------------------
        // Do not start an attempt the battery cannot finish.  Measured
        // 2026-10-10: eight attempts drained a full battery while the watch sat
        // on a PC USB port, and it died mid-session.  Below the floor we KEEP
        // the arm (do not consume it), so charging and rebooting resumes the
        // session instead of losing it.
        val power = Jailbreak.powerState(ctx)
        if (!Jailbreak.powerOk(ctx)) {
            Log.w(TAG, "boot: power gate: ${power.describe} < ${Jailbreak.minBattery(ctx)}% -- not firing, arm kept")
            Notif.post(ctx, "电量不足，暂不越狱（${power.describe}）——充电后再开机", fullScreen = false)
            return
        }
        Log.i(TAG, "boot: power gate ok (${power.describe})")

        // ---- CONSUME THE ARM BEFORE DOING ANYTHING ELSE ----------------------
        // "Armed" means "the user asked for exactly ONE jailbreak", so it is
        // spent the moment the attempt begins, not when it ends.  Measured
        // 2026-10-03 13:23..13:51: the app-domain run flips SELinux permissive
        // and then CANNOT restore it (the restore needs root), system_server
        // dies, Android reboots ITSELF -- and with `armed` still true every boot
        // fired the exploit again.  The user sees that as "设备在循环崩溃".
        // Consuming the arm here makes a reboot mid-run inert, and a retry
        // requires a fresh, deliberate arm.
        Jailbreak.setArmed(ctx, false)
        Jailbreak.markBootHandled(ctx)

        val dry = Jailbreak.dryRun(ctx)
        val bundle = MagiskBundles.resolve(ctx)
        Jailbreak.setBundle(ctx, bundle)
        Jailbreak.setResult(ctx, null)
        Jailbreak.setStage(ctx, "boot: starting")
        Log.i(TAG, "boot: firing (dry=$dry bundle=$bundle) -- arm consumed")

        // Sound/haptics now: the payload is about to run and the screen wake
        // below is not something a user can be expected to notice (see Cues).
        Cues.start(ctx)

        // 1. FIRST get in front of the user.  The activity start below is
        //    refused at BFU, and the full-screen intent is dropped by Wear OS
        //    there too -- so the thing that actually lights the display is the
        //    wake lock (see ScreenWake for the measurements).
        if (Jailbreak.wakeScreen(ctx)) ScreenWake.turnOn(ctx)
        Notif.post(
            ctx,
            if (dry) "GhostLock 试跑开始（不写内核）"
            else "GhostLock 越狱开始（开机未解锁时触发）",
            fullScreen = true
        )

        // 2. the authoritative path: headless foreground service
        try {
            val i = Intent(ctx, ExploitService::class.java)
                .putExtra(ExploitService.EXTRA_MODE, if (dry) ExploitService.MODE_DRY else ExploitService.MODE_JAILBREAK)
                .putExtra(ExploitService.EXTRA_BUNDLE, bundle)
                .putExtra(ExploitService.EXTRA_SELINUX_RESTORE, Jailbreak.selinuxRestore(ctx))
            if (android.os.Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i) else ctx.startService(i)
            Log.i(TAG, "boot: ExploitService started")
        } catch (t: Throwable) {
            Log.e(TAG, "boot: cannot start ExploitService", t)
            Jailbreak.setResult(ctx, "boot: service start failed: $t")
            Notif.post(ctx, "越狱无法启动：$t", fullScreen = false)
        }

        // 3. best effort: bring the activity up as well (usually refused at BFU)
        val ui = Intent(ctx, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .putExtra(MainActivity.EXTRA_SHOW_LOG, true)
        try {
            ctx.startActivity(ui)
            Log.i(TAG, "boot: MainActivity started")
        } catch (t: Throwable) {
            Log.w(TAG, "boot: startActivity refused ($t) -- the full-screen notification is the way in")
        }
    }

    private fun isUserUnlocked(ctx: Context): Boolean {
        val um = ctx.getSystemService(android.os.UserManager::class.java)
        return um?.isUserUnlocked ?: true
    }

    companion object {
        private const val TAG = "GhostLock"

        /** Stage tokens that mean the run reached its own end (success or a
         *  clean failure).  Anything else means the machine went away mid-run. */
        private val TERMINAL_TOKENS = setOf("done", "ready", "rooted", "dry-run", "failed")
    }
}
