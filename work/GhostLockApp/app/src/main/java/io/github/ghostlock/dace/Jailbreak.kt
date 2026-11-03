package io.github.ghostlock.dace

import android.content.Context
import android.util.Log
import java.io.File

/**
 * Jailbreak session state -- deliberately in DEVICE-PROTECTED storage.
 *
 * The whole flow hinges on acting BEFORE the user unlocks: at BFU (before first
 * unlock) credential-encrypted storage, including the normal SharedPreferences
 * directory and the app's normal filesDir, is not readable.  Anything the boot
 * receiver needs must therefore live in the device-protected context, which is
 * available from the first moment the app can run.
 *
 * The state machine is intentionally tiny and persisted, because the process
 * does not survive the reboot that arms it:
 *
 *   IDLE --(user: "reboot to jailbreak")--> ARMED
 *   ARMED --(reboot; BootReceiver; locked)--> RUNNING
 *   RUNNING --(payload reports root+magisk)--> SUCCESS
 *   SUCCESS --(next boot, or "disarm")--> IDLE
 */
object Jailbreak {
    private const val PREFS = "ghostlock.jailbreak"

    const val KEY_ARMED = "armed"
    const val KEY_SELINUX_RESTORE = "selinux_restore"
    const val KEY_PROTECT_BOOT = "protect_boot"
    /**
     * Rehearsal switch: run the whole boot chain but hand the runner
     * `--dry-run`, which selects offsets and reads /proc/slabinfo only --
     * "no kernel writes attempted".  Lets the user SEE the flow (notification,
     * screen wake, service, log) without risking a permissive device.
     */
    const val KEY_DRY_RUN = "dry_run"

    /**
     * true = light the screen up when the run starts.  DEFAULT IS NOW FALSE:
     * the wake lock (FULL_WAKE_LOCK|ACQUIRE_CAUSES_WAKEUP) lights the display,
     * and across an unattended multi-boot session that is exactly what burns
     * the OLED in.  Measured 2026-10-10: screen damage after such a session.
     * Unattended runs must never wake the screen; a user who wants to watch can
     * still opt in with `--ez wake_screen true`.
     */
    const val KEY_WAKE_SCREEN = "wake_screen"

    const val KEY_SOFT_REBOOT = "soft_reboot"
    const val KEY_BUNDLE = "bundle_id"
    const val KEY_DONE_BOOT = "done_this_boot"
    const val KEY_BOOT_ID = "boot_id"
    const val KEY_RESULT = "result"
    const val KEY_STAGE = "stage"

    /** Boot the [KEY_STAGE] token was written in; see [stageFromThisBoot]. */
    const val KEY_STAGE_BOOT = "stage_boot_id"

    fun sp(ctx: Context) = ctx.createDeviceProtectedStorageContext()
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** filesDir that is readable at BFU. */
    fun deviceFilesDir(ctx: Context) =
        ctx.createDeviceProtectedStorageContext().filesDir

    fun armed(ctx: Context) = sp(ctx).getBoolean(KEY_ARMED, false)
    fun setArmed(ctx: Context, v: Boolean) = sp(ctx).edit().putBoolean(KEY_ARMED, v).apply()

    /** true = restore enforcing after the run (default), false = keep permissive. */
    fun selinuxRestore(ctx: Context) = sp(ctx).getBoolean(KEY_SELINUX_RESTORE, true)
    fun setSelinuxRestore(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_SELINUX_RESTORE, v).apply()

    /**
     * true = freeze boot/init_boot/vbmeta/dtbo with `blockdev --setro` as soon
     * as we have root.  That is the anti-brick measure: the only way this
     * device dies is a write to one of those partitions, which is exactly what
     * the Magisk manager's Install / Uninstall does.  Default ON -- the user
     * asked for the manager to be hijacked, and the honest way to "hijack"
     * without touching the signed APK is to make the destructive operation
     * impossible at the kernel level.
     */
    fun protectBoot(ctx: Context) = sp(ctx).getBoolean(KEY_PROTECT_BOOT, true)
    fun setProtectBoot(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_PROTECT_BOOT, v).apply()

    fun dryRun(ctx: Context) = sp(ctx).getBoolean(KEY_DRY_RUN, false)
    fun setDryRun(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_DRY_RUN, v).apply()

    const val KEY_CUES = "cues"

    /** See [KEY_CUES].  Sound + vibration cues, ON by default: with no adb and no
     *  PC attached they are the ONLY way to follow a run (see [Cues]). */
    fun cuesEnabled(ctx: Context) = sp(ctx).getBoolean(KEY_CUES, true)
    fun setCuesEnabled(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_CUES, v).apply()

    /** DEFAULT FALSE — an unattended run must never light the screen (see [KEY_WAKE_SCREEN]). */
    fun wakeScreen(ctx: Context) = sp(ctx).getBoolean(KEY_WAKE_SCREEN, false)
    fun setWakeScreen(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_WAKE_SCREEN, v).apply()

    /** See [KEY_SOFT_REBOOT]. Default ON for BFU app-domain route (restarts Zygote under permissive to drop seccomp filter). */
    fun softRebootAfterRun(ctx: Context) = sp(ctx).getBoolean(KEY_SOFT_REBOOT, true)
    fun setSoftRebootAfterRun(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_SOFT_REBOOT, v).apply()

    /**
     * "Keep the ADB port open" -- the port written into `persist.adb.tcp.port`.
     *
     * WHY IT SITS NEXT TO THE SOFT REBOOT: `ctl.restart zygote` kills the
     * Shizuku server (a uid-2000 process) but leaves the kernel and adbd alone.
     * With adbd listening on TCP, the next run can start the server itself
     * through that port (see [AdbTcp]) instead of asking for a PC.
     *
     * 0 means "not configured" -- the switch is off and nothing is written.
     * [ADB_TCP_PORT_DEFAULT] is what a first tap applies.
     */
    const val KEY_ADB_TCP_PORT = "adb_tcp_port"
    const val ADB_TCP_PORT_DEFAULT = 7272

    fun adbTcpPort(ctx: Context) = sp(ctx).getInt(KEY_ADB_TCP_PORT, 0)
    fun setAdbTcpPort(ctx: Context, v: Int) = sp(ctx).edit().putInt(KEY_ADB_TCP_PORT, v).apply()

    /**
     * How many EXTRA boots may be spent retrying after a boot whose run never
     * reached a terminal stage (i.e. the kernel panicked mid-exploit).
     *
     * Why this exists: the exploit's residual failure classes (`reclaim miss`,
     * `PI-chain inconsistency`) end in a kernel panic, which reboots the device
     * before anything can be reported.  Downstream, a panic is therefore just
     * "this attempt did not land" -- and the only way to turn a per-attempt
     * lottery into a reliable OUTCOME is to ride it out across boots.  It is
     * bounded on purpose: an unbounded re-arm is how a permissive-related
     * system_server crash loop becomes an infinite reboot loop (see
     * BootReceiver's note about 2026-10-03 13:23).  0 = do not retry.
     */
    const val KEY_RETRY_BUDGET = "retry_budget"
    /**
     * DEFAULT 0 — REVERTED 2026-10-13 00:5x after a live BFU boot loop.
     *
     * I briefly baked 3 in here to make "install and tap once" self-contained.
     * That was WRONG: the retry re-arms on `LOCKED_BOOT_COMPLETED`, i.e. at BFU,
     * and BFU forces the **app-domain** route (the Shizuku server cannot be up
     * before first unlock).  The app domain cannot reach root (inherited seccomp
     * -> needs W3), so each retry is a guaranteed-useless shot that ALSO writes
     * `enforce=0` and then panics -> reboot -> re-arm.  Measured on the device:
     *   `boot: previous run never finished (stage='preparing') -- failure cue`
     *   `boot: retry budget 1 -> 0; re-arming for one more attempt`
     *   `boot: firing ... -- arm consumed`   (x N boots)
     * = the bounded-reboot-loop hazard the BootReceiver note (2026-10-03 13:23)
     * explicitly warns about.
     *
     * Retry only makes sense on the **AFU** path (shell domain, where a shot can
     * actually land) AND only if the Shizuku server survives the reboot.  Until
     * both hold, the correct default is 0.
     */
    fun retryBudget(ctx: Context) = sp(ctx).getInt(KEY_RETRY_BUDGET, 0)
    fun setRetryBudget(ctx: Context, v: Int) = sp(ctx).edit().putInt(KEY_RETRY_BUDGET, v).apply()

    /**
     * Battery floor for an unattended attempt.  Learned 2026-10-10: the
     * exploit is heavy (foreground service + a ~1000-block order-2 spray +
     * a kernel panic/reboot per miss), and EIGHT attempts drained a full
     * battery even while the watch sat on a PC USB port (~500 mA, which the
     * run outdraws).  The watch died mid-session and fell off USB entirely.
     *
     * So an attempt must not start unless the battery can plausibly finish it.
     * When the level is below the floor the arm is NOT consumed -- it is kept
     * for a later boot, so charging and re-plugging resumes the session
     * instead of losing it.  Default 30%: below that, wait for charge.
     */
    const val KEY_MIN_BATTERY = "min_battery_pct"
    fun minBattery(ctx: Context) = sp(ctx).getInt(KEY_MIN_BATTERY, 30)
    fun setMinBattery(ctx: Context, v: Int) = sp(ctx).edit().putInt(KEY_MIN_BATTERY, v).apply()

    // ---- single runner -------------------------------------------------------
    //
    // There is exactly ONE native runner (ExploitService.RUNNER_NAME).  The shell
    // and app domains differ only by seccomp, so a second "upstream" runner
    // selected by a preference was a defect, not a feature.  It made shell-vs-app
    // comparisons meaningless and silently moved the shell path onto a native that
    // never landed on this device.  Do not reintroduce a per-domain binary.


    /** Level (0..100) and whether external power is connected, right now. */
    data class PowerState(val level: Int, val plugged: Boolean) {
        val describe: String get() = "level=$level% plugged=$plugged"
    }

    fun powerState(ctx: Context): PowerState {
        val bm = ctx.getSystemService(Context.BATTERY_SERVICE) as? android.os.BatteryManager
        val level = bm?.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: 100
        val i = ctx.registerReceiver(
            null, android.content.IntentFilter(android.content.Intent.ACTION_BATTERY_CHANGED)
        )
        val plugged = (i?.getIntExtra(android.os.BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0
        return PowerState(level, plugged)
    }

    /** True when it is safe to START an attempt (battery above the floor). */
    fun powerOk(ctx: Context): Boolean = powerState(ctx).level >= minBattery(ctx)

    /**
     * Which Magisk source the payload assembles from.
     *
     * A REAL manager on the device always wins: it is the user's own signed APK,
     * `magisk_from_app.sh` reads it without modifying it, and nothing has to be shipped
     * inside this APK at all.  The bundled copy (assets/magisk, 3.7 MB) is only the
     * fallback for a device with no non-stub manager -- measured 2026-10-25: the only
     * com.topjohnwu.magisk on this unit was the 70 KB stub (versionCode 1), which carries
     * no magisk binary, so every run was unpacking the bundle.
     */
    fun bundle(ctx: Context): String? =
        MagiskBundles.installedMagisk(ctx)?.let { MagiskBundles.APP_PREFIX + it }
            ?: sp(ctx).getString(KEY_BUNDLE, null)
    fun setBundle(ctx: Context, id: String?) =
        sp(ctx).edit().putString(KEY_BUNDLE, id).apply()

    fun doneThisBoot(ctx: Context) = sp(ctx).getBoolean(KEY_DONE_BOOT, false)
    fun setDoneThisBoot(ctx: Context, v: Boolean) =
        sp(ctx).edit().putBoolean(KEY_DONE_BOOT, v).apply()

    /** Kernel boot id, so "already handled this boot" cannot outlive its boot. */
    fun bootId(ctx: Context) = sp(ctx).getString(KEY_BOOT_ID, null)
    fun setBootId(ctx: Context, id: String) =
        sp(ctx).edit().putString(KEY_BOOT_ID, id).apply()

    fun stage(ctx: Context) = sp(ctx).getString(KEY_STAGE, "") ?: ""

    /**
     * Write the stage token AND the boot it belongs to, atomically.
     *
     * A stage token is a claim about a RUN, and a run's only durable product is
     * a root session -- which the kernel throws away at reboot.  The token
     * itself does not get thrown away (device-protected prefs survive), so an
     * unstamped "done" outlives its own truth.  Measured 2026-10-08 14:42: the
     * home screen reported "✓ 已越狱" on a device whose /data/local/tmp/su did
     * not exist and whose channel did not answer.  The beacon half of that
     * mistake is fixed in RootProbe; this is the other half.
     */
    fun setStage(ctx: Context, s: String) {
        val e = sp(ctx).edit().putString(KEY_STAGE, s)
        BootScope.bootId()?.let { e.putString(KEY_STAGE_BOOT, it) }
        e.apply()
    }

    /** Was [stage] recorded in THIS boot?  Unstamped or foreign => no. */
    fun stageFromThisBoot(ctx: Context): Boolean =
        BootScope.isCurrent(sp(ctx).getString(KEY_STAGE_BOOT, null))

    fun result(ctx: Context) = sp(ctx).getString(KEY_RESULT, null)
    fun setResult(ctx: Context, s: String?) = sp(ctx).edit().putString(KEY_RESULT, s).apply()

    /** Called by BootReceiver as soon as this boot has been handled. */
    fun markBootHandled(ctx: Context) {
        val e = sp(ctx).edit()
        e.putBoolean(KEY_DONE_BOOT, true)
        e.apply()
    }

    // ---- runner environment -------------------------------------------------

    private const val KEY_RUNNER_ENV = "runner_env"
    private const val RECIPE_ASSET = "ghostlock/recipe.env"
    private const val TAG = "GhostLock"

    /**
     * The runtime RECIPE.  Single source of truth is `work/recipe/dace-5.15.144.env`,
     * shipped verbatim as `assets/ghostlock/recipe.env` by `work/recipe/sync.sh`.
     *
     * The app only TRANSPORTS these values and must not invent them here.  The map
     * this replaced had silently diverged from the recipe the archived `wear` app
     * validated on 2026-09-30 -- most damagingly by dropping
     * `GHOSTLOCK_W2_SECOND=realcred` (the same-page second shot, i.e. upstream's
     * stash/activate prebuilt page) in favour of `W2_SECOND_FRESH=1`, which opens a
     * whole extra stage.  Measured cost: with realcred the chain reached
     * `[GLROOT] payload: doors open` and both W3 writes routed; with FRESH=1 the
     * child died at `_exit(3)` ("cred pair never closed").
     * See work/round112-why-we-keep-regressing.md.
     *
     * Runtime overrides are merged ON TOP of the recipe (no rebuild needed):
     *
     *   adb shell am start -n io.github.ghostlock.dace/.MainActivity \
     *        --es runner_env "GHOSTLOCK_MCAST_STAMP=upstream"
     */
    fun recipe(ctx: Context): Map<String, String> {
        val parsed = runCatching {
            ctx.assets.open(RECIPE_ASSET).bufferedReader().useLines { lines ->
                lines.mapNotNull { raw ->
                    val line = raw.substringBefore('#').trim()
                    if (line.isEmpty()) return@mapNotNull null
                    val i = line.indexOf('=')
                    if (i <= 0) return@mapNotNull null
                    line.substring(0, i).trim() to line.substring(i + 1).trim()
                }.toMap()
            }
        }.getOrNull()
        if (!parsed.isNullOrEmpty()) {
            Log.i(TAG, "recipe: ${parsed.size} keys from $RECIPE_ASSET")
            return parsed
        }
        Log.w(TAG, "recipe asset unreadable; using the compiled-in fallback")
        return RECIPE_FALLBACK
    }

    /**
     * Mirrors work/recipe/dace-5.15.144.env.  Used ONLY when the asset cannot be
     * read; if the two ever disagree, the .env file wins.
     */
    private val RECIPE_FALLBACK = mapOf(
        "GHOSTLOCK_CE" to "locked",
        "GHOSTLOCK_TASK_LEAK" to "1",
        "GHOSTLOCK_OWNER_POOL" to "1",
        "GHOSTLOCK_LEAKS" to "6",
        "GHOSTLOCK_FORCE_W1" to "1",
        "GHOSTLOCK_W2_SECOND" to "realcred",
        "GHOSTLOCK_W2_SECOND_FRESH" to "0",
        // PRESTEAL/FLUSH must keep the PAYLOAD's defaults (1 / 3), not the app's.
        //
        // Measured 2026-10-22: with these pinned to 0 the app domain never ran
        // presteal_pool() at all -- there is no "[spray] order-2 pool:" line and
        // the reclaim reports `flush_poked(pre=0 post=0) pool(held=0 rel_pairs=0)`,
        // while the shell domain (which gets the defaults) reports
        // `held 1040 frag blocks across 40 pairs` and
        // `flush_poked(pre=8 post=8) pool(held=1040 rel_pairs=40)`.
        // presteal is what makes "this order-2 block is ours" deterministic, so
        // pinning it to 0 left every app-domain PI walk gambling on page
        // ownership.  Flipping the two keys through runner_env reproduced the
        // shell numbers exactly (run a18), so this is a config divergence, not a
        // domain limitation.
        "GHOSTLOCK_PRESTEAL" to "1",
        "GHOSTLOCK_FLUSH" to "3",
        "GHOSTLOCK_PAIRS" to "48",
        "GHOSTLOCK_PRESTEAL_PAIRS" to "40",
        "GHOSTLOCK_KEEP_PERMISSIVE" to "1",
        "GHOSTLOCK_MCAST_ATTEMPTS" to "3",
        "GHOSTLOCK_UID_BEACON" to "1",
        "GHOSTLOCK_SETTLE" to "1",
        "GHOSTLOCK_SETTLE_MINMS" to "3000",
        "GHOSTLOCK_SETTLE_MAXMS" to "20000",
        "GHOSTLOCK_SETTLE_QUIET" to "3",
        "GHOSTLOCK_SETTLE_WINDOW" to "5000",
        "GHOSTLOCK_CHILD_EXIT_SECS" to "45",
        "GHOSTLOCK_MAX_ATTEMPTS" to "5",
    )

    /**
     * CE storage available marker (true = user has unlocked at least once since boot).
     */
    fun ceAvailable(ctx: Context): Boolean = runCatching {
        val um = ctx.getSystemService(android.os.UserManager::class.java)
        um?.isUserUnlocked ?: false
    }.getOrDefault(false)

    fun runnerEnvOverrides(ctx: Context): Map<String, String> {
        val raw = sp(ctx).getString(KEY_RUNNER_ENV, null) ?: return emptyMap()
        return raw.split(';').mapNotNull { kv ->
            val i = kv.indexOf('=')
            if (i <= 0) null else kv.substring(0, i).trim() to kv.substring(i + 1).trim()
        }.toMap()
    }

    fun setRunnerEnvOverrides(ctx: Context, raw: String?) =
        sp(ctx).edit().putString(KEY_RUNNER_ENV, raw).apply()

    /**
     * The recipe, then the app's DERIVED keys, then the explicit overrides LAST
     * so that an override ALWAYS wins.
     *
     * The ordering is load-bearing for A/B.  It used to be
     *     recipe + overrides + derived
     * which made the derived keys unbeatable -- and the derived set contains
     * GHOSTLOCK_FLUSH=1 (right for BFU, wrong for the AFU recipe, which pins 0).
     * Measured 2026-10-12 11:51: with the app route the W1 route won and the
     * store never landed (`enforce=1` at every checkpoint -> "Write 1 failed"),
     * and there was NO way to test FLUSH=0 from the driver because the derived
     * key was applied after the override.  An operator override is a deliberate
     * decision; a convenience default must not be able to veto it.
     *
     * GHOSTLOCK_CE is only a label in the payload's `state ... ce=…` line, but a
     * wrong label is worse than none: the recipe ships `locked` (the BFU
     * recipe), the Shizuku route runs after first unlock by construction, and a
     * BFU label on an AFU run is exactly how a regime gets mis-attributed in a
     * write-up later.  So it is derived here rather than shipped.
     */
    fun runnerEnv(ctx: Context): Map<String, String> {
        val overrides = runnerEnvOverrides(ctx)
        val derived = linkedMapOf(
            "GHOSTLOCK_CE" to if (ceAvailable(ctx)) "unlocked" else "locked",
            // ---- ALL OTHER KEYS MOVED TO THE PAYLOAD'S config.h --------------
            // This map used to derive nine tuning keys -- FLUSH, MAX_ATTEMPTS,
            // LOCK_MM, WITNESS_GATE, SKIP_W2B, SKIP_FINAL_EXEC, W2_SECOND,
            // W2_SECOND_FRESH -- which silently OVERRODE recipe.env, because the
            // merge order is recipe + derived + overrides and the derived map is
            // last.  Nothing recorded that a load-bearing value had been inverted,
            // and on 2026-10-13 the two setters were found to disagree on SEVEN
            // keys with a real measurement cited on each side.
            //
            // They now live in  tools/ghostlock-app/src/core/config.h , together
            // with the evidence for each choice and for each unresolved
            // disagreement.  The payload no longer reads them from the
            // environment, so an --es runner_env override cannot flip them any
            // more; changing one is an edit + a rebuild, which is the point.
        )
        return recipe(ctx) + derived + overrides
    }
}
