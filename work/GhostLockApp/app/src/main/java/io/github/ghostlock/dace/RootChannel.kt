package io.github.ghostlock.dace

import android.content.Context
import android.util.Log
import java.io.File
import java.util.concurrent.atomic.AtomicLong

/**
 * ============================================================================
 * THE APP'S SIDE OF THE PAYLOAD'S FILE-BASED ROOT CHANNEL.
 * ============================================================================
 *
 * The payload needs no socket to serve us.  A unix socket in the home directory
 * cannot be used by the `shell` domain while SELinux is enforcing -- the
 * `{ write }` check lands on the socket FILE, so the listener's identity does
 * not matter -- while REGULAR FILES in the same directory are granted.  The
 * payload therefore publishes a file protocol (main.c, `gl_file_channel_loop`):
 *
 *     client  : writes  "<nonce>\n<command>\n"  into <home>/.glreq   (0666)
 *     payload : polls .glreq, runs `sh -c <command>` with stdout+stderr
 *               redirected to <home>/.glout, then publishes
 *               <home>/.glstate = "<nonce> <rc>"
 *     client  : waits for .glstate to name ITS nonce, then reads .glout
 *
 * Everything here is plain file I/O, and that is exactly why the APP can use
 * it.  An untrusted_app cannot execve() the published `su` -- measured on this
 * unit, `run-as io.github.ghostlock.dace /data/local/tmp/su -c id` returns
 * "Permission denied" -- but it CAN read and write those 0666 channel files
 * once the jailbreak has left the device permissive, which is the supported
 * post-jailbreak state (GHOSTLOCK_KEEP_PERMISSIVE=1).
 *
 * So this object is BOTH:
 *   * the honest "rooted RIGHT NOW" probe: it does not read a status file the
 *     app wrote for itself, it asks the kernel what uid the command ran as; and
 *   * the app's actual root channel -- which is what the soft reboot needs,
 *     since restarting zygote from inside the app would otherwise be impossible.
 */
object RootChannel {
    private const val TAG = "GhostLock"
    private const val POLL_MS = 50L
    private val seq = AtomicLong(0)

    /** Result of one command: exit status plus combined stdout/stderr. */
    data class Exec(val rc: Int, val out: String) {
        val ok: Boolean get() = rc == 0

        /**
         * Did the command actually run as uid 0?  `id` prints
         * `uid=0(root) gid=0(root) ...`, so require the field, not a substring
         * that "uid=1000" would also satisfy.
         */
        val uid0: Boolean get() = Regex("""\buid=0\b""").containsMatchIn(out)
    }

    /**
     * Where a payload may have published its door.
     *
     * The app-route payload uses the app's own device-protected files dir
     * (GHOSTLOCK_HOME); a payload started from adb -- the sweep harness, or an
     * operator running `gl --connect` -- publishes to /data/local/tmp
     * (GHOSTLOCK_PUBLISH_DIR).  Both are tried, app home first, so the app can
     * see a door opened by EITHER route.
     */
    fun homes(ctx: Context): List<File> {
        val out = ArrayList<File>(2)
        runCatching { out.add(Jailbreak.deviceFilesDir(ctx)) }
        out.add(File("/data/local/tmp"))
        return out.distinctBy { it.absolutePath }
    }

    /**
     * Run one command through whichever home answers first.
     *
     * Returns null when NO home answered within [timeoutMs].  That is the
     * honest "there is no live root channel right now" -- not an error to hide,
     * and not a "no".
     */
    fun exec(ctx: Context, cmd: String, timeoutMs: Long = 4000): Exec? =
        execHome(ctx, cmd, timeoutMs)?.second

    /**
     * Same as [exec], but also reports WHICH home answered.
     *
     * Needed by any caller that must PLANT something for the far side (the
     * Magisk handoff stages its scripts next to the channel): the home is a
     * property of where the listener actually published, and on this device
     * that is the Shizuku work dir, not the app's own files dir.
     */
    fun execHome(ctx: Context, cmd: String, timeoutMs: Long = 4000): Pair<File, Exec>? {
        for (home in homes(ctx)) {
            execIn(home, cmd, timeoutMs)?.let { return home to it }
        }
        return null
    }

    /** [execIn] is used directly by callers that already know the home. */
    internal fun execIn(home: File, cmd: String, timeoutMs: Long): Exec? {
        val req = File(home, ".glreq")
        val out = File(home, ".glout")
        val state = File(home, ".glstate")
        // No state file => this home never hosted a listener; skip without
        // burning the timeout.
        if (!state.isFile) return null
        // The payload ignores a repeat of the previous nonce, so it must be
        // unique per request even inside one second from one process.
        val nonce = "${System.currentTimeMillis() / 1000}.${android.os.Process.myPid()}." +
            "${seq.incrementAndGet()}"
        try {
            req.writeText("$nonce\n$cmd\n")
        } catch (t: Throwable) {
            Log.w(TAG, "root-channel: cannot write ${req.absolutePath}: $t")
            return null
        }
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            val line = runCatching { state.readText() }.getOrDefault("")
            val sp = line.indexOf(' ')
            if (sp > 0 && line.substring(0, sp).trim() == nonce) {
                val rc = line.substring(sp + 1).trim().toIntOrNull() ?: -1
                val body = runCatching { out.readText() }.getOrDefault("")
                return Exec(rc, body)
            }
            try {
                Thread.sleep(POLL_MS)
            } catch (_: InterruptedException) {
                return null
            }
        }
        return null
    }

    /** Cheap: is any home even publishing channel files?  No command executed. */
    fun hasChannelFiles(ctx: Context): Boolean =
        homes(ctx).any { File(it, ".glstate").isFile || File(it, ".glreq").isFile }
}

/**
 * WHICH BOOT ARE WE IN? -- the field every root verdict has to be tied to.
 *
 * Root is per-boot: the exploit produces a root session in the RUNNING kernel
 * and a reboot ends it.  The artefacts that RECORD it are not per-boot -- the
 * payload's beacon lives in /data/local/tmp (never wiped) and the app's stage
 * token lives in device-protected prefs (it survives on purpose, because a run
 * finishes at BFU before any activity exists).  An untied verdict therefore
 * outlives its own truth.
 *
 * Measured 2026-10-08 14:42 on this unit, from this app's own log:
 *     root-probe: ROOTED (rooted=true) -- beacon(tmp): lead_uid=0
 * while /data/local/tmp/su did not exist, no payload process was running and the
 * file channel did not answer.  The beacon was four days old.
 *
 * /proc/sys/kernel/random/boot_id is the tie.  It is world-readable -- verified
 * from THIS app's domain, unlike /proc/uptime, which returns EACCES -- and it is
 * constant for the life of a boot.
 */
object BootScope {
    private var cachedId: String? = null

    /** Wall-clock instant this boot started, derived from the app's own clocks. */
    private val bootWallMs: Long by lazy {
        System.currentTimeMillis() - android.os.SystemClock.elapsedRealtime()
    }

    /** The kernel's boot id, or null when unreadable -- and then nothing is trusted. */
    fun bootId(): String? {
        cachedId?.let { return it }
        val t = runCatching { File("/proc/sys/kernel/random/boot_id").readText().trim() }
            .getOrNull()
        if (!t.isNullOrEmpty()) cachedId = t
        return cachedId
    }

    fun isCurrent(id: String?): Boolean {
        val now = bootId() ?: return false
        return !id.isNullOrBlank() && id == now
    }

    /**
     * Fallback for artefacts that carry no boot stamp: was [f] written during
     * THIS boot?  mtime is wall-clock, so it is compared against the wall-clock
     * start of the boot; the 5 s slack absorbs a clock sync just after boot.
     */
    fun fileFromThisBoot(f: File): Boolean {
        val t = runCatching { f.lastModified() }.getOrDefault(0L)
        return t > 0L && t >= bootWallMs - 5_000L
    }

    /** One line saying WHY an artefact was rejected -- rendered as evidence. */
    fun whyStale(f: File, id: String?): String {
        // COARSE ON PURPOSE.  This string lands in JailbreakUiState, and a
        // per-second value made the state differ on EVERY poll: logcat showed
        // 'root-probe: UNKNOWN ... written 3474s ago' then 3475, 3476 ... one
        // line per 1.5 s, forever, on a screen that had nothing to say.  Each of
        // those "changes" re-composed the whole main screen, which is why the
        // scrolling frame test showed 28% janky even with the IO already cached.
        // Buckets cannot tick, so an idle device now produces an identical state
        // and Compose skips the work entirely.
        val ageMin = runCatching { (System.currentTimeMillis() - f.lastModified()) / 60_000L }
            .getOrDefault(-1L)
        val part = when {
            ageMin < 0L -> "mtime unreadable"
            ageMin < 60L -> "written over a minute ago"
            ageMin < 1440L -> "written over an hour ago"
            else -> "written over a day ago"
        }
        return if (id != null) "boot_id=$id, $part" else "no boot_id in it, $part"
    }
}

/**
 * "Is this device rooted RIGHT NOW?" -- answered from evidence, never from a
 * token the app wrote for itself.
 *
 * The ladder, strongest first:
 *   LIVE   : a command just ran as uid 0 through the payload's channel.
 *   BEACON : the payload's own uid beacon says the exploited task is uid 0.
 *   STAGE  : a run's status file says it finished (weakest: self-reported, and
 *            exactly the signal that used to lie in BOTH directions -- the
 *            Shizuku path wrote "ready" while the app-domain path wrote "done",
 *            so each screen believed only one of the two routes).
 */
object RootProbe {
    private const val TAG = "GhostLock"

    enum class State { ROOTED, NOT_ROOTED, UNKNOWN }

    data class Result(val state: State, val evidence: String) {
        val rooted: Boolean get() = state == State.ROOTED
    }

    /**
     * How long a LIVE verdict stays authoritative.  It must outlast the poll
     * cadence that produces it (JailbreakState asks for a live probe every
     * ~7 s), otherwise the cheap paths get a turn in between and the chip
     * flickers between "已越狱" and "未越狱" on a device that is plainly rooted.
     */
    private const val FULL_TTL_MS = 12_000L

    @Volatile private var cached: Result = Result(State.UNKNOWN, "")
    @Volatile private var cachedAt = 0L
    @Volatile private var lastLogged = ""

    /**
     * @param live when true, actually run `id` through the channel first.
     *   Blocking (up to ~4 s per home), so call it off the main thread.
     */
    fun probe(ctx: Context, live: Boolean = false): Result {
        // UNKNOWN means THE PROBE FAILED, not "the device is not rooted".
        // compute() always answers; only a throw here is genuinely unknowable.
        val r = try {
            compute(ctx, live)
        } catch (t: Throwable) {
            Result(State.UNKNOWN, "probe failed: ${t.javaClass.simpleName}: ${t.message}")
        }
        // Log only on change: this is the evidence channel.  A verdict that
        // flips has to leave a trace an operator can read back over adb
        // (`adb logcat -s GhostLock`), because the watch's own screen is often
        // locked while the interesting part happens.
        val line = "${r.state} ${r.evidence}"
        if (line != lastLogged) {
            lastLogged = line
            Log.i(TAG, "root-probe: ${r.state} (rooted=${r.rooted}) -- ${r.evidence}")
        }
        return r
    }

    private fun compute(ctx: Context, live: Boolean): Result {
        if (live) {
            val r = RootChannel.exec(ctx, "id", 4_000)
            if (r != null) {
                val res = if (r.uid0) {
                    Result(State.ROOTED, "live: ${r.out.trim().take(72)}")
                } else {
                    Result(State.NOT_ROOTED, "channel is not root: ${r.out.trim().take(64)}")
                }
                record(res)
                return res
            }
        }
        if (cached.rooted && fresh()) return cached
        // Every remaining rung is a FILE, and files outlive the session they
        // describe.  So each rung must prove it belongs to THIS boot before it
        // may speak, and one that refuses is reported as the reason rather than
        // silently dropped: a probe that hides its weakest link is exactly how
        // this reported "ROOTED" on a device with no root at all.
        val notes = ArrayList<String>(3)
        beacon(ctx, notes)?.let { return it }
        token(ctx, notes)?.let { return it }
        // LAST RUNG, and the only one that can see a DirtyFrag session.
        suRung(ctx, notes)?.let { return it }
        // Every rung was evaluated and none of them claims root FOR THIS BOOT.
        // That is an answer, not the absence of one: a channel that does not
        // exist and a beacon that belongs to a previous boot are exactly what
        // "not rooted right now" looks like.  Reporting UNKNOWN here is what
        // made the home screen say 异常（证据过期）on a watch that was plainly
        // not rooted -- UNKNOWN is reserved for the probe itself failing, see
        // probe().
        return Result(State.NOT_ROOTED, notes.firstOrNull() ?: "no root evidence in this boot")
    }

    /**
     * `su -c id` from this app.
     *
     * The two rungs above are the GhostLock payload's own artefacts: a file
     * channel and a uid beacon.  A DirtyFrag run produces neither -- it hands
     * root to Magisk and exits -- so on that route the chip said 未越狱 for a
     * session that was serving root to `adb shell`, which is the kind of lie
     * that makes every later measurement suspect.
     *
     * Magisk's policy table is per-UID, so this answers ROOTED only if the
     * hand-off wrote a row for THIS app's uid (MagiskHandoff.buildCommand does).
     * That is deliberate: the rung tests the thing the user cares about -- can
     * this app act as root -- rather than the existence of a daemon somewhere.
     *
     * It runs last because it costs a fork+exec (tens of ms) and because on a
     * device with no `su` at all it fails immediately with ENOENT.
     */
    private fun suRung(ctx: Context, notes: MutableList<String>): Result? {
        // HARD GATE: only a DirtyFrag session leaves /dev/df behind.  Without
        // this the rung forked `su` on EVERY probe of every route -- and a
        // `su` that magisk has not authorised yet raises a grant dialog on the
        // watch, i.e. my status fix would have interfered with the shell route
        // it is not even meant for.  The shell route must keep working exactly
        // as it did before this rung existed.
        if (!java.io.File("/dev/df").exists()) return null
        val out = runCatching { JailbreakActions.suExec("id", 3_000) }.getOrNull()
        if (out.isNullOrBlank()) {
            notes.add("su: no answer")
            return null
        }
        val text = out.trim()
        if (Regex("""\buid=0\b""").containsMatchIn(text)) {
            val res = Result(State.ROOTED, "su: ${text.take(72)}")
            record(res)
            return res
        }
        notes.add("su: not root (${text.take(48)})")
        return null
    }

    private fun fresh() = System.currentTimeMillis() - cachedAt < FULL_TTL_MS

    private fun record(r: Result) {
        cached = r
        cachedAt = System.currentTimeMillis()
    }

    /**
     * The payload's live uid beacon (main.c `uid_beacon`, enabled by
     * GHOSTLOCK_UID_BEACON=1).  Format:
     *   thr_uid=.. thr_seccomp=.. lead_ok=.. lead_uid=.. lead_seccomp=..
     *   lead_filters=.. lead_errno=.. thr_comm=[..] lead_comm=[..]
     * `lead_uid` is the exploited task (the thread-group leader), so 0 there is
     * the same fact the live probe tests, only published by the payload instead
     * of measured by us.
     */
    private fun beacon(ctx: Context, notes: MutableList<String>): Result? {
        var notRooted: Result? = null
        for (home in RootChannel.homes(ctx)) {
            val f = File(home, "uid_beacon")
            val text = runCatching { if (f.isFile) f.readText() else null }.getOrNull()
            if (text.isNullOrBlank()) continue
            val lead = field(text, "lead_uid")
            val thr = field(text, "thr_uid")
            // A beacon that carries NEITHER field is not evidence of anything:
            // it is a leftover from an older run (or a torn write), and letting
            // it speak would mask a good beacon in the other home -- which is
            // exactly how this used to report "not rooted" on a rooted device.
            if (lead == null && thr == null) continue
            val where = home.name
            // ---- BOOT SCOPE ---------------------------------------------------
            // Preferred: the payload stamps its own boot_id (main.c, uid_beacon),
            // which is one field read out of /proc/sys/kernel/random/boot_id.
            // Fallback for a payload too old to stamp one: the file's mtime must
            // be after this boot started.  Both are needed -- measured
            // 2026-10-08, the stale beacon that produced the false "ROOTED" had
            // no boot_id AND a four-day-old mtime.
            val bid = field(text, "boot_id")
            val belong = if (bid != null) BootScope.isCurrent(bid) else BootScope.fileFromThisBoot(f)
            if (!belong) {
                notes.add(
                    "beacon($where) is NOT from this boot -- ignored " +
                        "(${BootScope.whyStale(f, bid)}, lead_uid=$lead)"
                )
                continue
            }
            if (lead == "0" || thr == "0") {
                return Result(
                    State.ROOTED,
                    "beacon($where): lead_uid=$lead thr_uid=$thr (this boot)"
                )
            }
            if (notRooted == null) {
                notRooted = Result(
                    State.NOT_ROOTED,
                    "beacon($where): lead_uid=$lead thr_uid=$thr (this boot)"
                )
            }
        }
        return notRooted
    }

    private fun field(blob: String, key: String): String? =
        Regex("""(?:^|\s)${Regex.escape(key)}=(\S+)""").find(blob)?.groupValues?.get(1)

    private fun token(ctx: Context, notes: MutableList<String>): Result? {
        val file = runCatching { ExploitService.statusFile(ctx) }.getOrNull()
        val fromFile = file != null && file.isFile
        val stage = if (fromFile) {
            runCatching { ExploitService.readStatusMap(file)["stage"] }.getOrNull()
                ?: Jailbreak.stage(ctx)
        } else {
            Jailbreak.stage(ctx)
        }
        // Weakest rung AND per-boot like the rest: it must be tied to THIS boot.
        val scoped = if (fromFile) BootScope.fileFromThisBoot(file) else Jailbreak.stageFromThisBoot(ctx)
        if (!scoped) {
            if (!stage.isNullOrEmpty()) {
                notes.add("last run reported stage=$stage, but nothing ties it to this boot -- ignored")
            }
            return null
        }
        return when (stage) {
            // "ready" is what the Shizuku path writes; "done" is the app-domain
            // path.  Both mean the run reached its own end successfully.
            "done", "ready", "rooted" -> Result(State.ROOTED, "run reported stage=$stage (this boot)")
            "failed" -> Result(State.NOT_ROOTED, "the last run failed ($stage)")
            "dry-run" -> Result(State.NOT_ROOTED, "the last run was a dry run")
            else -> null
        }
    }
}
