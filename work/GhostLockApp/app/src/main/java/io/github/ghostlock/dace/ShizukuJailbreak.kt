package io.github.ghostlock.dace

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.util.Log
import io.github.ghostlock.dace.shizuku.ShizukuRunner
import io.github.ghostlock.dace.shizuku.ShizukuStatus
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import rikka.shizuku.Shizuku
import java.io.File

/**
 * The SHELL-domain route to a root session.
 *
 * Same payload, same recipe, same post-root script -- only the process that
 * exec()s it changes: instead of running in this app's own (untrusted_app)
 * domain via AppZygote + the Magica capset hook, it runs inside Shizuku's
 * UserService, which is uid 2000 in the shell domain.  Measured on this device
 * that domain has `Seccomp: 0 / Seccomp_filters: 0`, so:
 *
 *   * W3 (the seccomp-lifting write, 0/59 -- the app route's only blocker) is
 *     not needed at all; the payload prints "skipping W3" and carries on;
 *   * the phantom-process limiter, the multicast route's INTERNET requirement,
 *     the WRITE_SECURE_SETTINGS dead end and the BFU/background-activity
 *     contortions all disappear with it.
 *
 * This object writes to the SAME status/log files the app-domain path uses
 * ([ExploitService.statusFile] / [ExploitService.payloadLogFile]), so
 * [JailbreakState] and both screens render either route without changes.
 */
object ShizukuJailbreak {

    private const val TAG = "GhostLock"

    /**
     * The payload's stdout as the UI can actually see it.
     *
     * WHY THIS EXISTS (measured 2026-10-25 13:2x): on this route the payload writes
     * `/data/local/tmp/jailbreak/payload.log` as uid 2000 (10,225,302 bytes were sitting
     * there after shot6), while the UI polls
     * `/data/user_de/0/<pkg>/files/jailbreak/payload.log` as uid 10096 -- a different
     * file that does not even exist on this route.  The binder tailer DOES receive every
     * line, but its callback only forwarded them to logcat, so the log pane stayed empty
     * and it read as "the log is not live".  It was never arriving anywhere visible.
     *
     * A bounded in-process ring holds the last 400 lines; JailbreakState prefers it over
     * the file when it is non-empty.  No extra IO, no extra binder traffic -- these lines
     * were already being delivered.
     */
    object UiLog {
        private const val CAP = 400
        private val lines = ArrayDeque<String>(CAP)

        @Synchronized
        fun add(line: String) {
            // The bridge coalesces ordinary lines into one binding call joined by '\n',
            // so split here: the pane wants one entry per line, not one giant one.
            for (l in line.split('\n')) {
                if (l.isEmpty()) continue
                if (lines.size >= CAP) lines.removeFirst()
                lines.addLast(l)
            }
        }

        @Synchronized
        fun clear() = lines.clear()

        @Synchronized
        fun snapshot(): List<String> = ArrayList(lines)
    }
    /** How long to wait for the server's binder push after a process start. */
    private const val BINDER_WAIT_MS = 20_000L
    private const val POLL_MS = 500L

    /** Channel watchdog: ask the channel directly instead of trusting the log. */
    private const val WATCHDOG_POLL_MS = 5_000L
    private const val WATCHDOG_MS = 900_000L
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var job: Job? = null

    fun isBusy(): Boolean = job?.isActive == true

    /** Fire-and-forget wrapper for UI/intent callers. */
    fun launch(ctx: Context, dry: Boolean = false): Boolean {
        if (isBusy()) {
            Log.w(TAG, "shizuku run already in flight")
            return false
        }
        // A new run means a new log; the ring must not carry the previous shot's tail.
        UiLog.clear()
        val app = ctx.applicationContext
        job = scope.launch {
            runCatching { run(app, dry) }
                .onFailure { Log.e(TAG, "shizuku run failed", it) }
        }
        return true
    }

    /**
     * One payload invocation through Shizuku.  Returns the payload's exit code
     * (or a negative class of failure from [ShizukuRunner.run]).
     */
    suspend fun run(ctx: Context, dry: Boolean): Int {
        // ---- THE HOME MUST BE DECIDED BEFORE THE PAYLOAD ENV IS DERIVED -------
        // ExploitService.payloadEnvFor() turns payloadHome into the payload's
        // GHOSTLOCK_HOME / STATUS_FILE / PAYLOAD_LOG, and this assignment used to
        // sit ~135 lines further down -- so on the RunActivity path (which never
        // calls prepareEnv) the payload was handed paths derived from a stale or
        // null home.  The app's OWN log/status are no longer derived from it at
        // all (they are app-private, see ExploitService.appPath); this is about
        // the ROOT side's files, which must land where uid 2000 and root can
        // write them.
        ExploitService.payloadHome = ShizukuRunner.DEFAULT_WORKDIR

        val logFile = ExploitService.payloadLogFile(ctx)
        val statusFile = ExploitService.statusFile(ctx)
        logFile.parentFile?.mkdirs()
        logFile.writeText("")

        // ONE lock for both writers, and an EXPLICIT one: @Synchronized is not
        // defined for local functions, and these two are now called from the
        // log callback's thread AND from the handoff coroutine.  A torn status
        // line is not cosmetic -- the UI parses it.
        val io = Any()

        fun stage(s: String, result: String? = null) = synchronized(io) {
            runCatching {
                statusFile.parentFile?.mkdirs()
                statusFile.writeText(
                    buildString {
                        append("stage=").append(s).append('\n')
                        if (result != null) append("result=").append(result).append('\n')
                    },
                )
            }
            Unit
        }

        // Serialised: onLog is invoked on the tailer thread, and the log tail is
        // also what the UI polls -- so a torn line must not be possible.
        fun emit(line: String) = synchronized(io) {
            // mkdirs, ALWAYS: a missing parent silently swallowed a whole run's
            // log on 2026-10-12 (the write went to a path nobody read).
            runCatching { logFile.parentFile?.mkdirs() }
            runCatching { logFile.appendText(line + "\n") }
            Log.i(TAG, "GL| $line")
        }

        stage("starting", "route=shizuku dry=$dry")
        // Evidence should not depend on the logcat buffer: it rotates (a whole
        // run's app-side log was lost that way), and a full `logcat` capture is
        // itself device load -- which the payload's settle gate then measures.
        exposeToShell(logFile)
        exposeToShell(statusFile)

        val runner = ShizukuRunner(ctx)
        try {
            val payload = runner.payloadPath()
            emit("<s> route=shizuku dry=$dry")
            emit("<s> payload=${payload.absolutePath} exists=${payload.isFile}")
            if (!payload.isFile) {
                stage("failed", "payload missing at ${payload.absolutePath}")
                return -1
            }

            // The Shizuku binder is PUSHED to us by the server, and the server's
            // ProcessObserver only fires when our process goes foreground
            // (server BinderSender.onForegroundActivitiesChanged).  Right after a
            // process start the binder is therefore legitimately absent, and a
            // one-shot pingBinder() races with the push -- measured 2026-10-05
            // 23:36: we checked 2 s BEFORE the activity was displayed and gave up
            // with "Shizuku is not ready"; the binder arrived afterwards.
            // Wait for it instead.
            //
            // BUT say WHICH of the two problems it is, and this matters: measured
            // 2026-10-08 19:50, the manager app was running and the permission was
            // granted, while NO server process existed.  Waiting 20 s in that state
            // is a dead end, so detect it up front and say what to do.
            //
            // HOW THE SERVER IS STARTED (corrected 2026-10-08 20:38 -- the earlier
            // note here claimed "only the manager can start it" and that a hand
            // start is rejected with "unable to find token".  That was my error:
            // I was invoking the server CLASS by hand with a made-up token.
            // The supported entry point is the STARTER BINARY the APK ships,
            // /data/app/<pkg>/lib/arm/libshizuku.so: executed as uid 2000 (adb
            // shell, or the manager's own "ADB 启动" page) it kills any old
            // server, resolves the apk path, spawns `shizuku_server` and exits 0.
            // Verified: `adb shell <that path>` ->
            //   "info: starter begin / starting server... / shizuku_server pid is
            //    2893 / shizuku_starter exit with 0" and `shizuku_server` appears
            //   with Uid 2000, PPid 1.
            // So the app cannot start it (it is untrusted_app and cannot exec as
            // shell) -- but adb shell and the manager's ADB page can, with no
            // token, no broadcast and no exported activity involved.
            var reportedDown = false
            var waitedMs = 0L
            while (true) {
                val st = status()
                if (st == ShizukuStatus.READY) break
                if (st == ShizukuStatus.NOT_RUNNING && !reportedDown) {
                    reportedDown = true
                    emit(
                        "<s> Shizuku 服务端没有运行（权限已授予也没用）。" +
                            "启动方式：把 Shizuku 的 starter 当程序跑一次 —— " +
                            "adb shell <apk>/lib/arm/libshizuku.so（或在 Shizuku 应用里点“通过 ADB 启动”）。" +
                            " 服务端不在时无法用 shell 域跑载荷。"
                    )
                }
                if (st == ShizukuStatus.PERMISSION_REQUIRED) {
                    emit("<s> Shizuku binder is up but the permission is not granted -- requesting")
                    requestPermission()
                    break
                }
                if (waitedMs >= BINDER_WAIT_MS) {
                    emit("<s> error: the Shizuku binder did not arrive within ${BINDER_WAIT_MS / 1000}s")
                    break
                }
                if (waitedMs == 0L) {
                    emit("<s> waiting for the Shizuku binder (push follows our foreground transition)...")
                }
                delay(POLL_MS)
                waitedMs += POLL_MS
            }

            val argv = ArrayList<String>(2)
            argv.add(payload.absolutePath)
            if (dry) argv.add("--dry-run")

            // ---- THE ENV MUST TRAVEL, BECAUSE THE RUNNER IS EXEC'D ELSEWHERE ----
            // The payload runs inside the SHIZUKU USERSERVICE process (uid 2000),
            // so everything ExploitService.prepareEnv() sets with Os.setenv() in
            // the APP process is invisible to it.  Whatever the payload must see
            // has to be carried in envBlob -- and this blob used to be built from
            // Jailbreak.runnerEnv() ALONE.
            //
            // Measured 2026-10-12 12:36 (the first app-route run that reached
            // doors): the root channel was published into /data/local/tmp -- the
            // payload's own default home -- instead of the app's device-protected
            // files dir, and neither files/jailbreak/status nor
            // files/jailbreak/payload.log was ever created.  The exploit worked;
            // every app-side interface that depends on those paths was inert
            // (runAsRoot() looks for $HOME/su, the FGS polls STATUS_FILE).
            //
            // Read them from ExploitService.payloadEnv -- NOT from System.getenv():
            // Os.setenv() is the native setenv and does not update the JVM's cached
            // environment (measured 12:49: every key read back null).  An explicit
            // app value wins over a recipe value.
            //
            // (payloadHome is already set, at the TOP of this function: it has to
            // be assigned before the FIRST path is derived, not merely before
            // payloadEnvFor().  See the comment there.)

            val env = LinkedHashMap<String, String>()
            // recipe + the app's derived keys + explicit overrides ...
            env.putAll(Jailbreak.runnerEnv(ctx))
            // ... and the payload env the app is responsible for (paths, handoff).
            // payloadEnvFor() is the SINGLE definition; the FGS's own recording
            // overlays it if that service ran in this process (it does not on the
            // RunActivity path, which is why the shared function exists).
            env.putAll(
                ExploitService.payloadEnvFor(
                    ctx,
                    Jailbreak.bundle(ctx),
                    Jailbreak.selinuxRestore(ctx),
                )
            )
            env.putAll(ExploitService.payloadEnv)
            // PER-RUN OVERRIDES MUST WIN, and this route never applied them:
            // runnerEnvOverrides() was only used by runnerEnv() (the app route),
            // so `--es runner_env 'KEY=VALUE'` was silently ignored on the
            // shizuku route.  Measured 2026-10-26 18:19: GHOSTLOCK_CHANNEL_
            // TEARDOWN=0 passed here had no effect while the same key works on
            // the app route.  Applied AFTER the preferences for that reason.
            runCatching { env.putAll(Jailbreak.runnerEnvOverrides(ctx)) }
            // Status/log live in the APP's private dir: the payload (root) can
            // write there and the app can read it without the log tailer, which
            // stalls when the payload truncates its log -- measured 2026-10-26:
            // 11 shots reached `exploit complete`, 0 reached `magiskd=1`.
            run {
                val st = ExploitService.statusFile(ctx)
                env["GHOSTLOCK_STATUS_FILE"] = st.absolutePath
                env["GHOSTLOCK_PAYLOAD_LOG"] =
                    java.io.File(st.parentFile, "payload.log").absolutePath
            }
            val envBlob = buildString {
                for ((k, v) in env) append(k).append('=').append(v).append('\n')
            }
            emit("<s> recipe keys=${env.size} (app env forwarded=${ExploitService.payloadEnv.size})")

            // Set by the payload's own `doors open` line.  The runner's exit code
            // is NOT a sufficient signal that a window is open: a shot can open
            // the doors and then die, and that window is still usable.
            var sawDoors = false
            // The handoff, once fired, is owned by this Job.  It is fired from
            // the LOG callback rather than after runner.run() returns, because
            // runner.run() CAN BLOCK FOREVER AFTER THE DOORS ARE OPEN: the
            // payload prints `[T+44384ms] exploit complete` and then does not
            // exit, so `proc.waitFor()` never returns and every statement after
            // it is dead code.  Measured 2026-10-12 14:50 on the app route: the
            // run reached DOORS-OPEN, the channel in /data/local/tmp was live
            // and answering uid=0, and NOT ONE handoff line was ever logged --
            // no `<b> payload exited code=` either, which is the same fact.
            val fired = java.util.concurrent.atomic.AtomicBoolean(false)
            val rescueFired = java.util.concurrent.atomic.AtomicBoolean(false)
            // The per-run override must win here too: reading only the stored
            // preference is why the first attempt never started the daemon
            // (measured 21:31: exploit complete logged, no .dbgpid).
            val rescueWanted = (Jailbreak.runnerEnvOverrides(ctx)["GHOSTLOCK_CHANNEL_TEARDOWN"]
                ?: if (Jailbreak.channelTeardown(ctx)) "1" else "0") == "0"
            var handoffJob: Job? = null
            val fireHandoff = {
                if (!dry && fired.compareAndSet(false, true)) {
                    handoffJob = scope.launch {
                        emit("<s> root window open -- summoning the Magisk session")
                        stage("magisk", "handoff")
                        val h = runCatching { MagiskHandoff.run(ctx) }.getOrNull()
                    // RESCUE daemon: spawned only AFTER the handoff command has
                    // returned.  The first version spawned it at `doors open`,
                    // i.e. deep syscalls (a .glreq write + a poll loop) inside
                    // the exact window W1/W2 just opened -- the perturbation this
                    // port bans, and the only delta between the 6-0 run and the
                    // PANIC/TERMINAL streak that followed.
                    if (rescueWanted && rescueFired.compareAndSet(false, true)) {
                        val cmd = "(setsid sh " + ShizukuRunner.DEFAULT_WORKDIR +
                            "/rescue_daemon.sh >/dev/null 2>&1 &)"
                        val r = runCatching { RootChannel.exec(ctx, cmd, 6_000) }.getOrNull()
                        emit("<s> rescue daemon: started=" + (r != null))
                    }
                        if (h != null) {
                            emit("<s> magisk handoff ok=${h.ok} home=${h.home?.absolutePath ?: "-"}")
                            h.detail.lines().filter { it.isNotBlank() }.takeLast(16)
                                .forEach { emit("[m] $it") }
                            stage(
                                if (h.ok) "magisk-up" else "magisk-failed",
                                h.detail.lines().firstOrNull { it.contains("MAGISK") }?.trim(),
                            )
                        } else {
                            emit("<s> magisk handoff threw -- see logcat (tag GhostLock)")
                            stage("magisk-failed", "exception")
                        }
                    }
                }
            }

            // THE TRIGGER THAT DOES NOT DEPEND ON ANY PLUMBING.
            //
            // The log callback above is the fastest signal, but it is not a
            // RELIABLE one: the payload's log reaches us through a tailer thread
            // reading a file the payload itself truncates and rewrites, and when
            // that reader falls behind a truncation it stalls silently --
            // measured 2026-10-12 15:42 (appshot-f0-1012_153947): the app's log
            // ended at `mcast route won walk#2` while the payload had already
            // printed `doors open` and `exploit complete` into its own mirror,
            // and the doors-open trigger therefore never fired.
            //
            // The channel is the ground truth, and asking it is cheap: one
            // `id` round trip every 5 s.  A pre-existing session answers too,
            // which is correct -- it IS a live root window.
            val watchdog = scope.launch {
                val deadline = System.currentTimeMillis() + WATCHDOG_MS
                while (isActive && !fired.get() && System.currentTimeMillis() < deadline) {
                    delay(WATCHDOG_POLL_MS)
                    if (fired.get()) break
                    val r = runCatching { RootChannel.exec(ctx, "id", 2_000) }.getOrNull()
                    if (r != null && r.uid0) {
                        emit("<s> channel answers uid=0 (asked directly, not read from the log)")
                        fireHandoff()
                        break
                    }
                }
            }

            val rc = runner.run(
                argv = argv,
                envBlob = envBlob,
                workDir = ShizukuRunner.DEFAULT_WORKDIR,
                onLog = { line ->
                    // The service batches up to LOG_BATCH_LINES lines into ONE
                    // callback (onLog(batch.joinToString("\n"))).  Handing that
                    // to UiLog as a single entry is exactly why the screen looked
                    // frozen at `[settle]` while logcat had the entire run: one
                    // row per batch instead of one row per line.  Split first;
                    // the `when` below keeps matching on the whole batch, which
                    // is fine because it uses contains(), not equals().
                    // Split ONLY for the UI.  emit() is logcat, and one write
                    // PER LINE is exactly what LOG_BATCH_LINES exists to
                    // prevent ("woken ~20 times on cpu0 -- the same cpu the
                    // consumer thread is pinned to", 6-7 of 12 runs dying
                    // there).  Splitting both was my regression: the screen
                    // needs per-line entries, logcat must stay batched.
                    line.split('\n').forEach { if (it.isNotEmpty()) UiLog.add(it) }
                    emit(line)
                    // Deterministic progress markers, same strings the UI uses.
                    when {
                        line.contains("skipping W3") -> stage("w3-skipped")
                        line.contains("doors open") -> {
                            sawDoors = true
                            stage("rooted")
                            // THE LAST MILE, fired from HERE.  A root window is
                            // uid 0 and nothing else: no daemon, no `su`, no
                            // modules, no root manager.  This route used to stop
                            // at the exit code, and the route that actually
                            // reaches doors therefore never handed off.
                            fireHandoff()
                        }
                        line.contains("FAULT") -> stage("fault", line.take(120))
                    }
                },
                onStatus = { step, s -> stage("$step:$s") },
            )

            // A landing consumes the retry budget: the remaining attempts
            // were only ever meant to cover attempts that did NOT land.
            if (rc == 0) Jailbreak.setRetryBudget(ctx, 0)

            // Belt and braces: if the exit code DID come back (or the log line
            // was missed), still fire -- the AtomicBoolean makes it a no-op
            // when the callback already did.
            if (rc == 0 || sawDoors) fireHandoff()

            // The soft reboot restarts zygote and kills this process, so the
            // handoff has to be FINISHED first -- otherwise a one-tap run would
            // routinely cut off its own last mile.
            watchdog.cancel()
            runCatching { withTimeoutOrNull(240_000L) { handoffJob?.join() } }

            // ---- TERMINAL TOKEN, then the optional soft reboot ---------------
            // `ready` is only correct when the run actually reached its own end.
            // A doors-open shot whose process then hung still left a USABLE
            // window, and that is worth reporting as `rooted` (the handoff, if
            // it landed, has already written `magisk-up` over it).
            val window = rc == 0 || sawDoors || fired.get()
            if (rc == 0) {
                stage("ready", "exit=0")
            } else if (window) {
                stage("rooted", "exit=$rc (window open; payload process did not exit)")
            } else {
                stage("failed", "exit=$rc")
            }
            if (window && Jailbreak.softRebootAfterRun(ctx)) {
                // The framework comes back up with the kernel root still live.
                // Done AFTER the terminal token, so the reboot cannot race the
                // status write -- and AFTER the handoff join above, so it cannot
                // cut the last mile off.
                emit("<s> soft reboot requested by the setting (kernel root kept)")
                JailbreakActions.softReboot(ctx)
            }
            emit("<b> finished rc=$rc")
            return rc
        } finally {
            runner.close()
        }
    }

    // ---- status, for the screens (no ShizukuRunner instance needed) ----------

    /**
     * FALSIFIED INSTRUMENT (kept for the verdict it prints).
     *
     * Idea: make the app's device-protected log readable from `adb shell` so
     * evidence never depends on logcat.  Measurement, 2026-10-06 00:13:
     *
     *     perm .../jailbreak/payload.log  mode=644
     *     perm .../jailbreak/status       mode=644
     *     adb shell cat .../status      -> Permission denied
     *     (ancestors also chmod'ed o+x)
     *
     * ⇒ the Unix bits are correct and it STILL fails, so the blocker is SELinux:
     * under enforcing, the `shell` domain may not read `app_data_file`.  Same
     * wall as every other "let shell read the app's private files" idea on this
     * device.  Do not spend more time here -- the app-side evidence channel is a
     * TAG-FILTERED `adb logcat` capture on the host (small volume, so it does not
     * rotate, and it does not add the churn a full logcat stream would).
     */
    private fun exposeToShell(f: File) {
        runCatching {
            var d: File? = f.parentFile
            while (d != null && d.absolutePath.startsWith("/data/user_de/0/")) {
                d.setExecutable(true, false)
                d = d.parentFile
            }
            if (f.isFile) f.setReadable(true, false)
        }
        // Report the ACTUAL resulting modes: if they are 0755/0644 and `adb shell`
        // still gets EACCES, the blocker is SELinux (shell may not read
        // app_data_file in enforcing), not these bits -- and this whole approach
        // is a dead end that should not be pursued further.
        runCatching {
            val st = android.system.Os.stat(f.absolutePath)
            val mode = (st.st_mode and 0x1FF)
            Log.i(TAG, "perm ${f.absolutePath} mode=${Integer.toOctalString(mode)}")
        }
    }

    fun status(): ShizukuStatus = runCatching {
        when {
            !Shizuku.pingBinder() -> ShizukuStatus.NOT_RUNNING
            Shizuku.getUid() != Process.SHELL_UID -> ShizukuStatus.NOT_RUNNING
            Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED ->
                ShizukuStatus.PERMISSION_REQUIRED
            else -> ShizukuStatus.READY
        }
    }.getOrDefault(ShizukuStatus.NOT_RUNNING)

    /**
     * True when the Shizuku manager APK is installed.
     *
     * [status] cannot answer this on its own: Shizuku.pingBinder() returns false
     * both when the server is stopped AND when the manager is not installed at
     * all, and those two need completely different UI (open the app vs. go and
     * install it).
     */
    fun isInstalled(ctx: Context): Boolean = runCatching {
        ctx.packageManager.getPackageInfo(ShizukuRunner.SHIZUKU_PKG, 0)
        true
    }.getOrDefault(false)

    /** [status] with the install check folded in, for the UI. */
    fun status(ctx: Context): ShizukuStatus =
        if (!isInstalled(ctx)) ShizukuStatus.NOT_INSTALLED else status()

    /**
     * Bring the Shizuku manager to the foreground so the user can start its
     * server (or grant the permission).  Returns false when there is nothing to
     * open, which is the NOT_INSTALLED case.
     */
    fun openManager(ctx: Context): Boolean = runCatching {
        val i = ctx.packageManager.getLaunchIntentForPackage(ShizukuRunner.SHIZUKU_PKG)
            ?: return false
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(i)
        Log.i(TAG, "opened the Shizuku manager")
        true
    }.getOrDefault(false)

    /** Where to send a user whose watch has no Shizuku at all. */
    const val DOWNLOAD_URL = "https://shizuku.rikka.app/"

    /**
     * Open the Shizuku download page.
     *
     * On Wear OS an ACTION_VIEW intent with no browser on the watch is handed off
     * to the paired phone, which is exactly what is wanted here: the user cannot
     * meaningfully install an APK on a watch, and the download page carries the
     * APK plus the "start via wireless debugging" instructions the phone needs.
     */
    fun openDownloadPage(ctx: Context): Boolean = runCatching {
        val i = Intent(Intent.ACTION_VIEW, Uri.parse(DOWNLOAD_URL))
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(i)
        Log.i(TAG, "opened $DOWNLOAD_URL (handoff to the phone browser)")
        true
    }.getOrDefault(false)

    fun label(): String = when (status()) {
        ShizukuStatus.READY -> "Shizuku: 就绪 (shell)"
        ShizukuStatus.PERMISSION_REQUIRED -> "Shizuku: 需授权"
        ShizukuStatus.NOT_RUNNING -> "Shizuku: 未运行"
        ShizukuStatus.NOT_INSTALLED -> "Shizuku: 未安装"
    }

    /** Ask the manager; harmless (and a no-op) when the server is not running. */
    fun requestPermission() {
        runCatching {
            if (Shizuku.pingBinder() &&
                Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED
            ) {
                Shizuku.requestPermission(ShizukuRunner.PERMISSION_REQUEST)
            }
        }
    }

    /** Diagnostics for the self-check chip. */
    fun describe(ctx: Context): String {
        val runner = ShizukuRunner(ctx)
        return try {
            (listOf("route=shizuku", "status=${status()}") + runner.info() +
                runner.payloadHint()).joinToString(" ")
        } catch (t: Throwable) {
            "shizuku probe failed: $t"
        } finally {
            runner.close()
        }
    }

    /** Where the payload lands, for logging before a run. */
    fun payloadHint(ctx: Context): String = ShizukuRunner(ctx).let {
        try {
            it.payloadHint()
        } finally {
            it.close()
        }
    }
}
