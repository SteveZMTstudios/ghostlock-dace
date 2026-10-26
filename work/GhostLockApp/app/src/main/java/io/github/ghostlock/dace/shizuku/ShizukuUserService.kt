package io.github.ghostlock.dace.shizuku

import android.content.Context
import android.os.Process
import android.util.Log
import androidx.annotation.Keep
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The payload's executor, living INSIDE the Shizuku process.
 *
 * Shizuku constructs this class reflectively with our app's Context, but the
 * process it runs in belongs to Shizuku and runs as **uid 2000 (shell)**.  That
 * is the entire point of the rewrite: measured on this device,
 *
 *     uid=2000(shell) context=u:r:shell:s0   Seccomp: 0   Seccomp_filters: 0
 *
 * so the seccomp-lifting write W3 (0/59 -- the only blocker the app-domain route
 * ever had) does not exist here, and neither do the phantom-process limiter, the
 * INTERNET requirement for the multicast route, or the BFU/background-activity
 * contortions.
 *
 * TWO HARD-WON RULES, both taken from upstream's implementation:
 *
 *  1. NEVER let the child write to a pipe.  Reading the pipe here applied
 *     backpressure inside the PI race window (every line also costs a binder
 *     round trip), which stalled the route and ended in a kernel panic.
 *     The child writes to a FILE; a tailer thread forwards lines.
 *  2. Assets the child needs are extracted HERE, not by the app: this process is
 *     uid 2000 and can write /data/local/tmp, while the app (untrusted_app)
 *     cannot.  It reads them through our own Context, which is exactly why the
 *     UserService is handed a Context at all.
 */
@Keep
class ShizukuUserService(private val context: Context) : IShizukuUserService.Stub() {

    private val running = AtomicBoolean(false)

    /**
     * Did the payload's own log reach a terminal token?
     *
     * Needed by [waitBounded]: the doors-open path leaves the payload process
     * alive (measured 2026-10-12 15:24, 3m39s and counting), so the exit code
     * can no longer be the verdict.  `doors open` / `exploit complete` are.
     */
    @Volatile private var sawTerminalToken = false

    /** When the last payload log line arrived -- the idle test in [waitBounded]. */
    @Volatile private var lastLineAt = System.currentTimeMillis()

    override fun destroy() {
        Process.killProcess(Process.myPid())
    }

    override fun runJailbreak(
        argv: Array<out String>?,
        envBlob: String?,
        workDirPath: String?,
        callback: IShizukuCallback?,
        statusCallback: IShizukuStatusCallback?,
    ) {
        if (callback == null) return
        if (!running.compareAndSet(false, true)) {
            callback.onLog("<s> error: a jailbreak is already running in this UserService")
            callback.onComplete(1)
            return
        }
        Thread({
            val code = runCatching {
                execute(argv.orEmpty(), envBlob.orEmpty(), workDirPath, callback, statusCallback)
            }.getOrElse { t ->
                runCatching { callback.onLog("<s> error: ${t.message}") }
                1
            }
            running.set(false)
            runCatching { callback.onComplete(code) }
        }, "ghostlock-shizuku").start()
    }

    private fun execute(
        argv: Array<out String>,
        envBlob: String,
        workDirPath: String?,
        callback: IShizukuCallback,
        status: IShizukuStatusCallback?,
    ): Int {
        // ---- the two preconditions that make this whole path worth it --------
        val uid = Process.myUid()
        check(uid == Process.SHELL_UID) {
            "Shizuku UserService uid=$uid, expected ${Process.SHELL_UID} (shell)"
        }
        val procStatus = File("/proc/self/status").readText()
        val seccomp = Regex("(?m)^Seccomp:\\s*(\\d+)\\s*$").find(procStatus)?.groupValues?.get(1)
        check(seccomp == "0") { "Shizuku UserService is still seccomp-filtered (Seccomp=$seccomp)" }
        status?.onStatus("shizuku", "uid=$uid seccomp=0")

        val wd = File(workDirPath?.takeIf { it.isNotBlank() } ?: DEFAULT_WORKDIR).apply {
            check(isDirectory || mkdirs()) { "cannot create work dir $absolutePath" }
        }
        callback.onLog("<s> Shizuku ready: uid=$uid Seccomp=0 context=u:r:shell:s0")
        callback.onLog("<s> workDir=${wd.absolutePath}")

        // ---- extract the shell-side assets (only this process may write here) --
        val extracted = extractTools(wd)
        if (extracted.isNotEmpty()) callback.onLog("<s> extracted: ${extracted.joinToString(" ")}")

        // The payload resolves its Magisk binary as "$HOME_DIR/magisk", but the asset
        // tree carries the shim as `magisk.sh`.  Plant a copy under the name the payload
        // looks for (a copy, not a symlink: $HD then resolves beside it, where the
        // assembler and the recipe already sit).
        runCatching {
            val shim = File(wd, "magisk")
            val sh = File(wd, "magisk.sh")
            if (sh.isFile && !shim.isFile) {
                sh.copyTo(shim, overwrite = true)
                shim.setExecutable(true, false)
                callback.onLog("<s> shim named: magisk.sh -> magisk")
            }
        }.onFailure { callback.onLog("<s> shim naming failed: $it") }

        if (argv.isEmpty()) {
            callback.onLog("<s> error: empty argv")
            return 1
        }
        val bin = File(argv[0])
        check(bin.isFile) { "payload is not a file: ${bin.absolutePath}" }
        status?.onStatus("payload", "starting")

        // ---- environment ------------------------------------------------------
        val env = HashMap<String, String>()
        for (line in envBlob.split('\n')) {
            val t = line.trim()
            if (t.isEmpty() || t.startsWith("#") || !t.contains('=')) continue
            env[t.substringBefore('=')] = t.substringAfter('=')
        }
        // The child must treat the work dir as its home: the payload resolves its
        // post-root script as "$HOME_DIR/magisk", and Magisk's own scripts use HOME
        // and TMPDIR.
        env["GHOSTLOCK_HOME"] = wd.absolutePath
        env["HOME"] = wd.absolutePath
        env["TMPDIR"] = wd.absolutePath

        // Ask the payload's post-root script to hand off to session-level Magisk.  The
        // shim at $HOME_DIR/magisk does the bring-up (assemble from the installed manager
        // -> the verified magisk-enable.sh recipe).  These are the keys that depend on
        // the work dir THIS process chose; the rest (HANDOFF, MAGISK_HOME, FROM_APP,
        // PROTECT_BOOT) come from the recipe.
        env["GHOSTLOCK_HANDOFF"] = "magisk"
        env["GHOSTLOCK_MAGISK_HOME"] = "/data/adb/magisk"
        env["GHOSTLOCK_MAGISK_APPLY_POLICY"] = "1"
        env["GHOSTLOCK_MAGISK_ASSEMBLER"] = File(wd, "magisk_from_app.sh").absolutePath
        env["GHOSTLOCK_MAGISK_ENABLE"] = File(wd, "magisk-enable.sh").absolutePath

        // ---- trim the buddy pool IMMEDIATELY before the payload runs ----------
        // A/B SWITCH (2026-10-06 22:2x, ultragoal S0#3): the HOST-side `am
        // kill-all` was disproven as a lever (adb route with a pre-fire kill-all
        // landed W1 4/6, same ballpark as the 9/10 baseline), but THIS one -- the
        // only trim that actually runs on the Shizuku route -- had never been
        // A/B'd.  GHOSTLOCK_UITRIM=0 disables it.  Note it can also HURT: with
        // nothing left to kill, `am` is itself an ART process and MemFree went
        // 18,596 -> 10,100 kB (measured 21:1x).
        if (env["GHOSTLOCK_UITRIM"]?.trim() == "0") {
            callback.onLog("<s> trim: DISABLED (GHOSTLOCK_UITRIM=0)")
        } else {
            trimMemory(callback)
        }

        // ---- spawn: output goes to a FILE, never a pipe ----------------------
        val logFile = File(wd, NATIVE_LOG)
        logFile.writeText("")            // fresh per run
        val pb = ProcessBuilder(argv.toList())
            .directory(wd)
            .redirectErrorStream(true)
            .redirectOutput(logFile)
        pb.environment().putAll(env)

        // Say WHICH keys the payload will actually see.  A silent env mismatch is
        // how this whole layer spent a session being wrong: the app computed
        // GHOSTLOCK_STATUS_FILE / GHOSTLOCK_PAYLOAD_LOG, the blob never carried
        // them, and the only symptom was an absent file (measured 2026-10-12).
        callback.onLog("<s> env applied: ${env.size} keys; " +
            listOf("GHOSTLOCK_HOME", "GHOSTLOCK_STATUS_FILE", "GHOSTLOCK_PAYLOAD_LOG")
                .joinToString(" ") { "$it=${env[it] ?: "<UNSET>"}" })

        callback.onLog("<b> exec ${argv.joinToString(" ")}")
        val proc = pb.start()
        // NOTE: java.lang.Process.pid() is a Java 9 API and is NOT on Android's
        // compile classpath, so the child pid is read from the log/ps instead.
        status?.onStatus("payload", "running")

        val tailer = Thread({ forward(logFile, callback, status) }, "ghostlock-tailer").apply {
            isDaemon = true
            start()
        }
        // ---- THE LAST MILE, run HERE ---------------------------------------
        // The handoff used to fire only from the app's process.  If that process
        // was not alive when the channel came up, nothing wrote `.glreq` and the
        // handoff silently never happened: measured 2026-10-26 twice -- 02:16
        // worked (magisk-handoff.log 02:20), 11:2x did not (all three channel
        // files still 02:23) although the payload had already printed
        // `exploit complete` + `root channel USABLE`.  THIS process owns the
        // payload for the whole run, so it is the only one guaranteed to be
        // there at `doors open`.
        val handoffOnce = java.util.concurrent.atomic.AtomicBoolean(false)
        // WAIT ON A STAT, NOT ON THE LOG.  Reading the payload's log from a
        // second thread during the run is exactly the perturbation this port
        // bans (see main.c:2110-2116: the beacon thread was disabled because
        // "deep syscalls ... land right in the route window").  `.glstate` is
        // written by the channel listener the moment it binds -- i.e. the same
        // event as `doors open` -- and a stat costs nothing.  mtime must be
        // from THIS run: the file survives from the previous one.
        val stateFile = java.io.File(workDirPath ?: "/data/local/tmp", ".glstate")
        val runStartMs = System.currentTimeMillis()
        Thread({
            val deadline = runStartMs + 900_000L
            while (!handoffOnce.get() && System.currentTimeMillis() < deadline) {
                Thread.sleep(3_000L)
                if (handoffOnce.get()) break
                if (stateFile.isFile && stateFile.lastModified() >= runStartMs) {
                    if (handoffOnce.compareAndSet(false, true)) {
                        callback.onLog("<s> service handoff: the channel is up, summoning Magisk")
                        val out = runCatching {
                            io.github.ghostlock.dace.MagiskHandoff.runFromService(
                                workDirPath ?: "/data/local/tmp",
                                env["GHOSTLOCK_MANAGER_APK"],
                                env["GHOSTLOCK_MANAGER_UID"]?.toIntOrNull(),
                            )
                        }.getOrNull()
                        callback.onLog("<s> service handoff: " + (out?.takeLast(240) ?: "no answer"))
                        val up = out?.contains("u:r:magisk:s0") == true
                        status?.onStatus("magisk", if (up) "up" else "failed")
                    }
                }
            }
        }, "ghostlock-handoff").apply {
            isDaemon = true
            start()
        }
        // ---- BOUNDED WAIT, and this is not a nicety --------------------------
        // The payload does NOT exit once the doors are open.  Measured
        // 2026-10-12 15:24 on the app route: `[GLROOT] payload: doors open` at
        // T+37s, `[T+44384ms] exploit complete`, and the payload process is then
        // still alive 3m39s later (state=S, wchan=__arm64_sys_nanosleep),
        // parented to THIS service.  `proc.waitFor()` therefore blocks forever,
        // `running` is never cleared (see runJailbreak), and every later tap is
        // answered with "a jailbreak is already running in this UserService" --
        // permanently, until the device reboots or Shizuku restarts.
        //
        // But the ceiling must NOT be a wall-clock guess at how long the exploit
        // takes: measured 15:47-16:04 the same run spent 175 s+ in its `[settle]`
        // gate, so a 120 s ceiling cut a perfectly healthy run off mid-exploit
        // (and the app then reported `exit=1` for it).  The right question is
        // "is the payload still MAKING PROGRESS", so this waits on IDLE:
        //   * exit                       -> the real exit code
        //   * the terminal token appears  -> 0 (the event this app exists for)
        //   * no new log line for 180 s   -> give up and free the service
        //   * 15 min absolute             -> give up and free the service
        // We never kill it: the channel listener is a separate setsid'd process
        // and the payload may still be finishing.
        // idleMs must exceed settle_max (180 s) + the first stretch of the chain,
        // because "no new log line" means "the tailer stopped reading", NOT
        // "the payload died": the tailer holds a stream that the payload
        // truncates at the start of every run.  Measured 2026-10-26 01:20 with
        // 180 s -- a healthy payload was released mid-spray (T+36 s of the
        // chain, ~216 s wall clock) and the run ended as `exited=1`.
        val rc = waitBounded(proc, timeoutMs = 900_000L, idleMs = 420_000L, tailer = tailer)
        // let the tailer drain what the child wrote last
        Thread.sleep(250)
        tailer.interrupt()
        tailer.join(1000)

        callback.onLog("<b> payload exited code=$rc")
        status?.onStatus("payload", "exit=$rc")
        return rc
    }

    /**
     * [java.lang.Process.waitFor] with a ceiling, and an IDLE test.
     *
     * Returns the real exit code when the child exits; 0 as soon as the log
     * carries the payload's terminal token (doors open -- the whole point of
     * this app, and the payload is not going to exit); 0/1 when it goes idle or
     * hits [timeoutMs], depending on whether that token was ever seen.
     *
     * `java.lang.Process` is spelled out on purpose: this file imports
     * `android.os.Process` for killProcess/myPid, and that name wins here.
     */
    private fun waitBounded(
        proc: java.lang.Process,
        timeoutMs: Long,
        idleMs: Long,
        tailer: Thread,
    ): Int {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            runCatching { return proc.exitValue() }
            // The event this app exists for has happened; nothing about the
            // payload's later life should keep this service locked.
            if (sawTerminalToken) {
                Log.i(TAG, "terminal token seen -- releasing the service while the payload lives on")
                return 0
            }
            if (!tailer.isAlive) break
            if (System.currentTimeMillis() - lastLineAt > idleMs) {
                Log.w(TAG, "no payload output for ${idleMs / 1000}s -- releasing the service")
                break
            }
            try {
                Thread.sleep(200)
            } catch (_: InterruptedException) {
                break
            }
        }
        val done = sawTerminalToken
        Log.i(
            TAG,
            "releasing the service (exit=${runCatching { proc.exitValue() }.getOrNull()}, " +
                "terminal token seen=$done); the root window is not affected",
        )
        return if (done) 0 else 1
    }

    // ------------------------------------------------------------------ helpers

    /**
     * `am kill-all` from INSIDE the shell-uid service, right before exec.
     *
     * Why here and not in the host script: killing cached processes lifts
     * MemFree a lot but the system refills within seconds, so the trim has to
     * happen as late as possible before the spray.  The host can only reach
     * ~4-6 s before the trigger (plus the payload's settle gate); this reaches
     * ~1 s before exec.
     *
     * Deliberately best-effort: a failure here must never abort the run.
     * Also deliberately NOT piped -- the child's output goes to /dev/null, per
     * the same rule that bans pipes for the payload (backpressure + binder
     * round trips inside the PI race window).
     */
    private fun trimMemory(callback: IShizukuCallback) {
        try {
            val before = readMemFreeKb()
            val p = ProcessBuilder(listOf("/system/bin/sh", "-c", "am kill-all"))
                .redirectErrorStream(true)
                .redirectOutput(File("/dev/null"))
                .start()
            p.waitFor()
            Thread.sleep(TRIM_SETTLE_MS)
            val after = readMemFreeKb()
            callback.onLog(
                "<s> trim: am kill-all (uid=${Process.myUid()}) " +
                    "MemFree ${before} -> ${after} kB",
            )
        } catch (t: Throwable) {
            callback.onLog("<s> trim: am kill-all failed (${t.message}) -- continuing")
        }
    }

    /** MemFree in kB, or -1 when unreadable.  Never throws. */
    private fun readMemFreeKb(): Long = try {
        File("/proc/meminfo").readLines()
            .firstOrNull { it.startsWith("MemFree:") }
            ?.let { Regex("(\\d+)").find(it)?.groupValues?.get(1)?.toLong() }
            ?: -1L
    } catch (_: Throwable) {
        -1L
    }

    /**
     * Copies the ghostlock asset subtree into the work dir so the SHELL-side
     * payload can read them.  The app cannot do this itself: /data/local/tmp is
     * shell_data_file and an untrusted_app cannot write it.
     */
    private fun extractTools(wd: File): List<String> {
        val out = ArrayList<String>()
        try {
            copyAssetTree(TOOLS_ROOT, wd, out)
        } catch (t: Throwable) {
            Log.w(TAG, "asset extraction failed", t)
        }
        return out
    }

    private fun copyAssetTree(assetPath: String, dst: File, out: MutableList<String>) {
        val children = context.assets.list(assetPath) ?: emptyArray()
        if (children.isEmpty()) {
            dst.parentFile?.mkdirs()
            context.assets.open(assetPath).use { input ->
                FileOutputStream(dst).use { output -> input.copyTo(output) }
            }
            if (dst.name.endsWith(".sh")) dst.setExecutable(true, false)
            out.add(dst.name)
            return
        }
        for (c in children) copyAssetTree("$assetPath/$c", File(dst, c), out)
    }

    /**
     * Forwards complete lines from the child's log file.  Reads only what is new
     * (keeps its own offset) so it never rewinds, and never blocks on a pipe.
     */
    private fun forward(logFile: File, callback: IShizukuCallback, status: IShizukuStatusCallback?) {
        var offset = 0L
        var headSig = 0L
        var partial = StringBuilder()
        // Coalescing buffer -- see LOG_BATCH_LINES for why this exists.
        val pending = ArrayList<String>()
        fun flushBatch() {
            if (pending.isEmpty()) return
            val batch = pending.joinToString("\n")
            pending.clear()
            runCatching { callback.onLog(batch) }
        }
        val raf = try {
            RandomAccessFile(logFile, "r")
        } catch (t: Throwable) {
            return
        }
        raf.use { f ->
            while (!Thread.currentThread().isInterrupted) {
                try {
                    val len = f.length()
                    // TRUNCATION / REPLACEMENT.  The payload (and the app's own
                    // run prologue) reopen this file with O_TRUNC, and a reader
                    // that only ever waits for len > offset then waits FOREVER:
                    // measured 2026-10-12 15:42 (appshot-f0-1012_153947), the
                    // app's log stopped at `mcast route won walk#2` while the
                    // payload's own mirror had already gone on to `doors open`
                    // and `exploit complete`.  Every line after the truncation
                    // was lost, which also made the doors-open trigger miss.
                    // The length test below alone MISSES the fast case: the
                    // payload truncates and immediately rewrites far past our old
                    // offset, so `len < offset` never becomes true and the reader
                    // sits on a stale offset forever.  Measured 2026-10-26: every
                    // run's screen stopped at `[settle]` while the payload had
                    // already printed `doors open` + `exploit complete`, and this
                    // same stall tripped the service's "no payload output for
                    // 180 s" release.  Probing the first 64 bytes catches a
                    // replacement no matter how fast the rewrite is.
                    if (len >= 64L) {
                        f.seek(0L)
                        val hb = ByteArray(64)
                        val hn = f.read(hb)
                        var h = 0L
                        for (i in 0 until hn) h = h * 31 + hb[i]
                        if (headSig != 0L && h != headSig) {
                            offset = 0L
                            partial = StringBuilder()
                        }
                        headSig = h
                    }
                    if (len < offset) {
                        offset = 0L
                        partial = StringBuilder()
                    }
                    if (len > offset) {
                        f.seek(offset)
                        val buf = ByteArray((len - offset).toInt())
                        val n = f.read(buf)
                        if (n > 0) {
                            offset += n
                            partial.append(String(buf, 0, n, Charsets.UTF_8))
                            var idx = partial.indexOf("\n")
                            while (idx >= 0) {
                                val line = partial.substring(0, idx)
                                partial = StringBuilder(partial.substring(idx + 1))
                                if (isMilestone(line)) {
                                    // Release what is buffered FIRST, so the milestone
                                    // cannot be overtaken by lines that arrived earlier.
                                    flushBatch()
                                    emit(line, callback, status)
                                } else {
                                    pending.add(line)
                                    if (pending.size >= LOG_BATCH_LINES) flushBatch()
                                }
                                idx = partial.indexOf("\n")
                            }
                        }
                    } else {
                        // Nothing new: the natural place to release the buffer, so a
                        // quiet window costs at most one binder call per 120 ms.
                        flushBatch()
                        Thread.sleep(120)
                    }
                } catch (_: InterruptedException) {
                    return
                } catch (t: Throwable) {
                    Thread.sleep(200)
                }
            }
        }
    }

    private fun emit(line: String, callback: IShizukuCallback, status: IShizukuStatusCallback?) {
        lastLineAt = System.currentTimeMillis()
        runCatching { callback.onLog(line) }
        // Cheap, deterministic progress markers the watch UI can rely on.
        val t = line.trim()
        when {
            t.contains("write LANDED") -> status?.onStatus("w1", "landed")
            t.contains("doors open") -> {
                sawTerminalToken = true
                status?.onStatus("root", "doors open")
            }
            t.contains("exploit complete") -> sawTerminalToken = true
            t.contains("skipping W3") -> status?.onStatus("w3", "skipped (shell domain)")
            t.contains("FAULT") || t.contains("panic") -> status?.onStatus("fault", t.take(60))
        }
    }

    /**
     * Lines that must not wait for the coalescing buffer: exactly the strings
     * JailbreakState keys its stage on, plus the two the root handoff fires from.
     */
    private fun isMilestone(line: String): Boolean =
        line.contains("write LANDED") || line.contains("doors open") ||
            line.contains("exploit complete") || line.contains("skipping W3") ||
            line.contains("FAULT") || line.contains("mcast route won") ||
            line.contains("Write 1 complete") || line.contains("payload exited")

    /**
     * How many ordinary log lines travel in one binder call.
     *
     * WHY (measured 2026-10-25 13:3x): every line used to cost one SYNCHRONOUS binder
     * call into the untrusted_app process.  W1's race window prints ~20 lines, so that
     * process was woken ~20 times on cpu0 -- the same cpu the consumer thread is pinned
     * to by GHOSTLOCK_CORE=3.  The payload's own log shows the damage through the
     * `[ckpt] t+` samples, which count how long the walk took: 1 in 11 of 12 good runs,
     * but 6-7 in the runs whose write never landed (W1 then retried and the retry died).
     * Batching sends the same text for one wake-up per window instead of one per line.
     */
    private val LOG_BATCH_LINES = 40

    private companion object {
        const val TAG = "GhostLockSvc"
        const val TOOLS_ROOT = "ghostlock"
        const val NATIVE_LOG = ".ghostlock_native.log"

        /**
         * How long to let the reclaim settle after `am kill-all`, before exec.
         * Long enough for the freed pages to actually reach the buddy/PCP
         * allocator, short enough not to eat the effect (it decays in ~5 s).
         */
        const val TRIM_SETTLE_MS = 800L

        /**
         * Shell can write here, an untrusted_app cannot; survives BFU (it is in
         * /data).  It MUST be /data/local/tmp itself -- the payload hardcodes
         * `/data/local/tmp/glstage.sh` and looks for the Magisk runtime in
         * /data/adb/magisk or /data/local/tmp.
         */
        const val DEFAULT_WORKDIR = "/data/local/tmp"
    }
}
