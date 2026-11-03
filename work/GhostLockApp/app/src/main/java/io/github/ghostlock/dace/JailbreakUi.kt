package io.github.ghostlock.dace

import android.content.Context
import android.content.Intent
import android.os.Process
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * ===========================================================================
 * THE UI CONTRACT -- everything a screen needs, and nothing else.
 * ===========================================================================
 *
 * This file exists so the UI can be rewritten as pure layout.  A screen should
 * only ever need three things from the rest of the app:
 *
 *   1. render  JailbreakState.state   (a StateFlow<JailbreakUiState>)
 *   2. call    JailbreakActions.*     (start / arm / stop)
 *   3. nothing else -- no ExploitService internals, no JVM/JNI, no file paths.
 *
 * What is guaranteed to the UI:
 *   * `stage`/`result` survive a process kill (they live in device-protected
 *     prefs / the payload's status file), because the interesting part happens
 *     at BFU where the activity may never appear at all.
 *   * `logTail` is the payload's own stdout mirror (the same text the harness
 *     reads), so the on-screen log and the adb log cannot disagree.
 *   * every call is safe to make from any lifecycle state; failures are logged,
 *     never thrown.
 *
 * What the UI must NOT do: start the JNI payload directly, change what
 * `ExploitService` is handed, or invent its own device-state reads -- SELinux has
 * exactly three values and [Selinux] is the one place that decides which.
 */
data class JailbreakUiState(
    /** The user asked for exactly one jailbreak, and it has not run yet. */
    val armed: Boolean = false,
    /** The payload looks like it is running right now (log file is fresh). */
    val running: Boolean = false,
    val dryRun: Boolean = false,
    val protectBoot: Boolean = true,
    val selinuxRestore: Boolean = true,
    val wakeScreen: Boolean = false,
    val cuesEnabled: Boolean = true,
    val softRebootAfterRun: Boolean = true,
    val retryBudget: Int = 0,
    /** "boot: starting", "preparing", "done", "failed", "dry-run", or "". */
    val stage: String = "",
    /** Human-readable outcome, or null while unknown. */
    val result: String? = null,
    val jailbroken: Boolean = false,
    /**
     * The strongest root evidence actually available right now (see
     * [RootProbe]).  [jailbroken] is derived from this, so an OUT-OF-BAND root
     * -- one obtained by a harness or by another app -- is reported just as
     * truthfully as one this app obtained itself.
     */
    val rootState: RootProbe.State = RootProbe.State.UNKNOWN,
    /** One line explaining [rootState]; rendered verbatim so it can be checked. */
    val rootEvidence: String = "",
    /**
     * SELinux state, from [Selinux] -- now the single authority.
     *
     * SELinux has exactly three states and all three are decidable without root
     * (see [Selinux] for the argument): [SelinuxMode.DISABLED] (已停用),
     * [SelinuxMode.PERMISSIVE] (宽容模式), [SelinuxMode.ENFORCING] (强制执行).
     * null means genuinely unreadable, and [selinuxEvidence] then says why.
     *
     * WARNING (measured 2026-10-08): while ENFORCING this app's domain cannot read
     * /sys/fs/selinux/enforce even though that file is 0644 -- the refusal is a
     * MAC denial, so it is the ENFORCING signal itself.  This field used to be
     * filled by a second, disagreeing implementation that rendered the same
     * refusal as "?" and threw the fact away.
     */
    val selinux: SelinuxMode? = null,
    /** One line saying how [selinux] was established; rendered so it can be checked. */
    val selinuxEvidence: String = "",
    /** The payload's `key=value` status lines (magisk_ver, ...). */
    val status: Map<String, String> = emptyMap(),
    /** Last lines of the payload log, oldest first. */
    val logTail: List<String> = emptyList(),
    val logLines: Int = 0,
)

object JailbreakState {
    private const val TAG = "GhostLock"

    /**
     * Poll period.  Was 700 ms; measured on this unit, the main screen showed
     * 95th-percentile frames of 2150 ms (dumpsys gfxinfo, 31 frames, 35% janky)
     * because every tick that produced a different state re-composed the whole
     * 400-line WearMainContent.  Nothing on this screen changes faster than a
     * human can read, so 1500 ms is still responsive and halves the work.
     */
    private const val POLL_MS = 1500L
    private const val TAIL = 200
    /** Ask the channel for a LIVE answer every N polls (~15 s at 1500 ms). */
    private const val LIVE_EVERY = 10L

    /**
     * payload.log cache.
     *
     * read() used to run logFile.readLines() on EVERY tick.  Once a run starts,
     * that file grows to hundreds of KB, and readLines() allocates a String per
     * line and then the StateFlow comparison walks all 200 tail lines again --
     * every 700 ms, on a watch, next to a Compose tree that re-composes when the
     * result differs.  Keyed on (path, size, mtime), which is exact here: this
     * file is append-only, so identical size AND mtime means identical content.
     */
    private var logCachePath: String? = null
    private var logCacheSize = -1L
    private var logCacheMtime = -1L
    private var logCacheLines: List<String> = emptyList()

    /**
     * Every token that means "the run has stopped".  "ready" (Shizuku path) and
     * "done" (app-domain path) are both successes; they used to be compared
     * against different constants in different files, so neither screen could
     * see both routes.
     */
    private val TERMINAL_TOKENS = setOf("done", "ready", "rooted", "failed", "dry-run")

    private val _state = MutableStateFlow(JailbreakUiState())
    val state: StateFlow<JailbreakUiState> = _state.asStateFlow()

    private var job: Job? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /**
     * WHO is currently watching, by name.
     *
     * WHY A SET AND NOT A BOOLEAN (root cause of "the log screen never
     * updates", 2026-11-03): this object is a process-wide singleton, and BOTH
     * activities called start()/stop() unconditionally.  Navigating from
     * MainActivity into RunActivity runs in this order -- RunActivity.onStart
     * (sees an existing job, returns immediately) and only THEN
     * MainActivity.onStop (cancels the job).  The poller was therefore dead
     * from the first frame of the log screen, and the screen rendered the one
     * snapshot it had: `stage=starting`, `result=route=shizuku dry=false` --
     * literally "only the launch parameters", with an empty log below.
     *
     * A refcount keyed by owner is the smallest correct fix: the last one out
     * cancels, and a repeated onStart for the same owner cannot leak a count.
     */
    private val owners: MutableSet<String> =
        java.util.Collections.newSetFromMap(java.util.concurrent.ConcurrentHashMap<String, Boolean>())

    /**
     * Polls actually executed since the process started.  Exposed so a
     * diagnostic can prove the loop is alive instead of inferring it from a
     * screen that might just be idle.
     */
    @Volatile
    var ticks: Long = 0L
        private set

    /** Idempotent per owner: call from Activity.onStart(), [stop] from onStop(). */
    fun start(owner: String, ctx: Context) {
        owners.add(owner)
        if (job != null) return
        val app = ctx.applicationContext
        job = scope.launch {
            var tick = 0L
            while (true) {
                // NEVER let a transient failure kill the poller.
                //
                // read() touches selinuxfs, /proc and -- every LIVE_EVERY ticks --
                // runs a real channel command.  Any of those can throw or stall
                // while the payload is mid-run, and before this guard ONE throw
                // ended the loop for good: the screen froze on its last line while
                // payload.log kept growing.  Measured 2026-10-13 01:27 on dace --
                // UI stuck at "<b> binding UserService", file already at 37 lines
                // and climbing.  Swallowing the exception keeps the view live.
                runCatching {
                    // DO NOT run the LIVE probe from the poll loop.
                    //
                    // read(live=true) executes a real command over the root
                    // channel.  As soon as the payload publishes its channel files
                    // hasChannelFiles() flips true -- i.e. exactly while the payload
                    // is still in `settle` and NOT answering -- so the probe costs
                    // its whole timeout, every LIVE_EVERY ticks, and the poll
                    // coroutine stops returning.  Symptom (measured on dace,
                    // 2026-10-13 01:33): the screen froze on "<b> binding
                    // UserService" while payload.log grew to 47 lines, and the
                    // exception guard never fired because a BLOCK is not a throw.
                    //
                    // The log view only needs the file; the live/root answer is an
                    // on-demand measurement and is still available via
                    // read(ctx, live = true) on resume / button press.
                    val newState = read(app, live = false)
                    if (newState != _state.value) {
                        _state.value = newState
                    }
                }.onFailure { Log.w(TAG, "poll: read() failed (still polling): $it") }
                tick++
                ticks++
                delay(POLL_MS)
            }
        }
    }

    fun stop(owner: String) {
        owners.remove(owner)
        // Somebody else is still looking at the state: keep polling.
        if (owners.isNotEmpty()) return
        job?.cancel()
        job = null
    }

    /**
     * One-shot read, also useful for a UI that prefers its own timer.
     *
     * @param live pass true for an on-demand refresh (resume, button press) so
     *   the state is measured instead of inferred.
     */
    fun read(ctx: Context, live: Boolean = false): JailbreakUiState {
        val status = runCatching {
            val f = ExploitService.statusFile(ctx)
            if (f.exists()) ExploitService.readStatusMap(f) else emptyMap()
        }.getOrDefault(emptyMap())

        val logFile = runCatching { ExploitService.payloadLogFile(ctx) }.getOrNull()
        // Cached: see logCache* above.  A miss costs one readLines(); a hit costs
        // two stat() calls, which is what makes this run every 1.5 s affordable.
        var all = runCatching {
            if (logFile != null && logFile.exists()) {
                val size = logFile.length()
                val mtime = logFile.lastModified()
                if (logFile.path != logCachePath || size != logCacheSize || mtime != logCacheMtime) {
                    logCacheLines = logFile.readLines()
                    logCachePath = logFile.path
                    logCacheSize = size
                    logCacheMtime = mtime
                }
                logCacheLines
            } else {
                emptyList()
            }
        }.getOrDefault(emptyList())

        // Two sources, and taking the WRONG one silently truncates the pane:
        //   * the file  -- emit() appends every line it forwards (complete history);
        //   * the ring  -- the in-process copy, which starts EMPTY on every launch and
        //                  therefore only ever holds what has arrived since.
        // My first cut preferred the ring whenever it was non-empty, which replaced a
        // 100+ line file with the three pre-payload lines and froze the pane at
        // "<b> binding UserService".  Use whichever is LONGER, so a ring that is still
        // filling up cannot hide the file, while a file that could not be written still
        // falls back to the ring.
        val fromRing = ShizukuJailbreak.UiLog.snapshot()
        if (fromRing.size > all.size) all = fromRing

        val stage = status["stage"] ?: Jailbreak.stage(ctx)
        val result = status["result"] ?: Jailbreak.result(ctx)
        // "ready" is the Shizuku path's success token, "done" the app-domain
        // one.  Both are terminal successes and must be treated identically --
        // they were not, which is why each screen only ever believed one route.
        val terminal = stage in TERMINAL_TOKENS
        // "Fresh" is a 5 s mtime window, and it is only ONE of two liveness
        // signals.  The payload goes quiet for tens of seconds on purpose
        // ([settle] waits ~65 s), and on the mtime alone the screen declared the
        // run idle and stopped the blinking dots -- which is exactly the shape of
        // a real freeze, so the ONE signal the operator relies on became a lie.
        // A live runner job is authoritative: it exists for the whole run and
        // dies with the process.
        val fresh = logFile != null && logFile.exists() &&
            System.currentTimeMillis() - logFile.lastModified() < 5000
        val liveRun = ShizukuJailbreak.isBusy() || fresh

        val root = RootProbe.probe(ctx, live)
        val sel = Selinux.read()

        return JailbreakUiState(
            armed = Jailbreak.armed(ctx),
            running = !terminal && liveRun,
            dryRun = Jailbreak.dryRun(ctx),
            protectBoot = Jailbreak.protectBoot(ctx),
            selinuxRestore = Jailbreak.selinuxRestore(ctx),
            wakeScreen = Jailbreak.wakeScreen(ctx),
            cuesEnabled = Jailbreak.cuesEnabled(ctx),
            softRebootAfterRun = Jailbreak.softRebootAfterRun(ctx),
            retryBudget = Jailbreak.retryBudget(ctx),
            stage = stage,
            result = result,
            jailbroken = root.rooted,
            rootState = root.state,
            rootEvidence = root.evidence,
            selinux = sel.mode,
            selinuxEvidence = sel.evidence,
            status = status,
            logTail = if (all.size > TAIL) all.subList(all.size - TAIL, all.size) else all,
            logLines = all.size,
        )
    }
}

object JailbreakActions {
    private const val TAG = "GhostLock"

    /**
     * Run one command through `su`.
     *
     * After a successful handoff this is the ONLY path that still works: the
     * payload's file channel dies with the run, and the payload's own SELinux
     * restore fails on dace ("SELinux restore through root FAILED (enforce=0
     * checkreqprot=1)"), while `su` is u:r:magisk:s0 and can do both.
     * Null means "su is not usable right now".
     */
    fun suExec(cmd: String, timeoutMs: Long = 8000): String? = runCatching {
        val p = Runtime.getRuntime().exec(arrayOf("su", "-c", cmd))
        runCatching { p.outputStream.close() }
        val out = p.inputStream.bufferedReader().readText()
        runCatching { p.errorStream.close() }
        if (!p.waitFor(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)) {
            p.destroyForcibly()
            null
        } else {
            out
        }
    }.getOrNull()

    /**
     * Start the payload NOW, in this process, without rebooting.
     *
     * This is the flow the UI should offer by default: the watch is already
     * locked (BFU) and the payload is configured for exactly that state
     * (GHOSTLOCK_CE=locked), so a reboot buys nothing except a 90-120 s wait and
     * a screen with nothing on it -- after a reboot the BootReceiver cannot
     * bring an activity up at BFU, which is why the reboot flow shows no log.
     * Keep [armAndReboot] for the case where a demonstrably fresh boot is wanted.
     */
    fun runNow(ctx: Context, dry: Boolean = false) {
        Jailbreak.setDryRun(ctx, dry)
        if (Jailbreak.wakeScreen(ctx)) ScreenWake.turnOn(ctx)
        val mode = if (dry) ExploitService.MODE_DRY else ExploitService.MODE_JAILBREAK
        val i = Intent(ctx, ExploitService::class.java)
            .putExtra(ExploitService.EXTRA_MODE, mode)
            .putExtra(ExploitService.EXTRA_BUNDLE, Jailbreak.bundle(ctx) ?: MagiskBundles.resolve(ctx))
            .putExtra(ExploitService.EXTRA_SELINUX_RESTORE, Jailbreak.selinuxRestore(ctx))
        try {
            ctx.startForegroundService(i)
        } catch (t: Throwable) {
            Log.e(TAG, "runNow failed", t)
        }
    }

    /**
     * Arm for the next boot.  The reboot itself is best effort: an app cannot
     * call PowerManager.reboot() without the signature REBOOT permission, so if
     * this fails the UI must tell the user to reboot the watch by hand.
     */
    fun armAndReboot(ctx: Context): Boolean {
        Jailbreak.setArmed(ctx, true)
        return runCatching {
            Runtime.getRuntime().exec(arrayOf("reboot")).waitFor()
            true
        }.getOrDefault(false)
    }

    fun disarm(ctx: Context) = Jailbreak.setArmed(ctx, false)

    /**
     * Stop everything.  The payload runs as a CHILD OF THIS PROCESS, so killing
     * the process is the only reliable stop; leaving it alive would keep a
     * threads/task spray running against a device that may be left permissive.
     */
    fun stopEverything(ctx: Context) {
        runCatching { ctx.stopService(Intent(ctx, ExploitService::class.java)) }
        Process.killProcess(Process.myPid())
    }

    /**
     * SOFT REBOOT -- restart the Android runtime, keep the root.
     *
     * `setprop ctl.restart zygote` makes init restart zygote, which takes
     * system_server and every app down with it.  Nothing else is touched: the
     * KERNEL is not rebooted, so the root session survives, and the payload's
     * file-channel listener is a `setsid()`'d process reparented to init, so it
     * survives too.  That is the whole point -- a normal reboot would throw the
     * root session away and force another exploit run.
     *
     * The command is backgrounded on the device on purpose: restarting zygote
     * kills THIS app mid-call, so the `sh -c` must answer before the framework
     * goes down and the actual restart must happen a moment later.
     *
     * Returns true when the channel accepted the command.  A true return does
     * NOT prove the framework came back -- observe the watch for that.
     */
    fun softReboot(ctx: Context): Boolean {
        val cmd = "(sleep 1; setprop ctl.restart zygote) >/dev/null 2>&1 &"
        // TRY `su` FIRST.  The channel only exists while the payload is alive,
        // and the payload exits (rc=0) as soon as the run is over -- which is
        // exactly when the user presses this button.  That is why it used to
        // answer "no root channel" and do nothing at all.
        suExec(cmd, 4_000)?.let {
            Log.i(TAG, "softReboot: accepted via su")
            return true
        }
        val r = RootChannel.exec(ctx, cmd, 6_000)
        Log.i(TAG, "softReboot: accepted=${r != null} rc=${r?.rc} out=${r?.out?.trim()}")
        return r != null
    }

    /** Live probe, for a UI refresh that must not trust a cached verdict. */
    fun rootedNow(ctx: Context): Boolean = RootProbe.probe(ctx, live = true).rooted

    /** Open the Magisk manager so the user can see su/deny lists. */
    fun openMagisk(ctx: Context) {
        for (pkg in listOf("com.topjohnwu.magisk", "io.github.huskydg.magisk")) {
            val i = ctx.packageManager.getLaunchIntentForPackage(pkg) ?: continue
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            runCatching { ctx.startActivity(i) }
            return
        }
        Log.w(TAG, "openMagisk: no manager installed")
    }
}
