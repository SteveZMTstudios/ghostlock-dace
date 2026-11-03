package io.github.ghostlock.dace

import android.content.Context
import android.os.Build
import android.util.Log
import io.github.muntashirakon.adb.AdbAuthenticationFailedException
import io.github.muntashirakon.adb.AdbConnection
import io.github.muntashirakon.adb.AdbStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.PublicKey
import java.security.cert.Certificate
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import java.util.concurrent.TimeUnit

/**
 * ADB over the watch's own TCP port -- a uid-2000 shell for the state a hard
 * reboot leaves behind: no root, no Shizuku server, adbd listening.
 *
 * The WIRE LAYER IS NOT OURS.  Two hand-written attempts produced four real
 * bugs in a row -- the AUTH loop never escalated from signature to public key,
 * `n0inv` was derived from one byte instead of `n mod 2^32`, `len` was written
 * as `sizeof(struct) - 4` instead of the modulus word count (64), and the
 * client pinned 127.0.0.1 -- and burned three hours on a feature that was
 * supposed to be small.  `io.github.muntashirakon.adb` (Apache-2.0) is a
 * maintained implementation of this exact protocol; what remains here is only
 * the part that is actually ours: where the key lives, which port to try, and
 * what to do with the shell once it is open.
 */
object AdbTcp {
    private const val TAG = "GhostLockAdb"

    /** Ports tried when nothing better is known.  7272 is OUR default. */
    private val DEFAULT_PORTS = intArrayOf(7272, 5555, 5557, 5585)
    private val PROPS = arrayOf("persist.adb.tcp.port", "service.adb.tcp.port")

    enum class State { CLOSED, UNAUTHORIZED, AUTHORIZED }

    data class Port(val port: Int, val state: State) {
        val authorized: Boolean get() = state == State.AUTHORIZED
    }

    /**
     * Cached probe result: a handshake costs a socket (plus a 256-byte
     * signature once we are known), and status refreshes must not pay that
     * every 1.5 s.
     */
    @Volatile private var cached: List<Port> = emptyList()
    @Volatile private var cachedAt = 0L
    private const val CACHE_MS = 20_000L

    /**
     * The authenticated connection, kept alive between commands.
     *
     * Not an optimisation.  Every reconnect re-runs AUTH, and every AUTH that
     * the device has not stored a key for raises the system prompt again --
     * so a command that opens its own socket costs a tap on the watch.
     */
    @Volatile private var session: AdbConnection? = null
    @Volatile private var sessionAt = 0L
    private const val SESSION_MS = 10 * 60_000L

    private fun closeSession() {
        session?.let { runCatching { it.close() } }
        session = null
        sessionAt = 0L
    }

    // ---- system properties -------------------------------------------------

    /** `SystemProperties.get` via reflection; null when the platform hides it. */
    fun prop(key: String): String? = runCatching {
        val c = Class.forName("android.os.SystemProperties")
        val m = c.getMethod("get", String::class.java)
        (m.invoke(null, key) as? String)?.takeIf { it.isNotBlank() }
    }.getOrNull()

    /** The port adbd is configured to listen on, or null. */
    fun configuredPort(): Int? {
        for (k in PROPS) {
            val v = prop(k)?.trim()?.toIntOrNull() ?: continue
            if (v in 1..65535) return v
        }
        return null
    }

    fun candidatePorts(): List<Int> {
        val out = LinkedHashSet<Int>(6)
        configuredPort()?.let { out.add(it) }
        DEFAULT_PORTS.forEach { out.add(it) }
        return out.toList()
    }

    // ---- connection --------------------------------------------------------

    /**
     * One AUTH round against [port].
     *
     * `allowPrompt = false` refuses to hand over the public key, so an unknown
     * key just fails instead of raising "Allow USB debugging?" on a watch
     * nobody is looking at.  Only [authorize] passes true.
     *
     * Returns the live connection, or null when the peer timed out / rejected
     * the first attempt.  Throws only when the socket itself failed.
     */
    private fun connect(ctx: Context, port: Int, allowPrompt: Boolean, timeoutMs: Long): AdbConnection? {
        val priv = privateKey(ctx) ?: throw IllegalStateException("no adb private key")
        val pub = publicKey(ctx) ?: throw IllegalStateException("no adb public key")
        val conn = AdbConnection.Builder()
            // By NAME.  adbd may bind only one loopback family: measured
            // 2026-11-03, /proc/net/tcp holds no 7272 while /proc/net/tcp6
            // holds it, yet connections to 127.0.0.1 do succeed (v4-mapped),
            // so the literal is not the whole story and the name covers both.
            .setHost("localhost")
            .setPort(port)
            .setPrivateKey(priv)
            // The library wants a Certificate purely as a carrier for the
            // public key; it never validates a chain.
            .setCertificate(PublicKeyCertificate(pub))
            // BASE, not SDK_INT.  Measured 2026-11-03 22:21: announcing API 33
            // made adbd accept the connection and then never answer OPEN, so
            // `open("shell:id")` blocked for ever; with a legacy banner the same
            // call returns `uid=2000(shell) ... context=u:r:shell:s0` in 40 ms.
            .setApi(Build.VERSION_CODES.BASE)
            .setDeviceName("ghostlock@dace")
            .build()
        // NOT Builder.connect(): that helper throws when the underlying call
        // returns true, i.e. its flag is inverted.  Drive it directly.
        val established = conn.connect(timeoutMs, TimeUnit.MILLISECONDS, !allowPrompt)
        if (!established) {
            runCatching { conn.close() }
            Log.i(TAG, ":$port auth not established (allowPrompt=$allowPrompt)")
            return null
        }
        Log.i(TAG, ":$port connected via localhost")
        return conn
    }

    // ---- scanning / authorisation -----------------------------------------

    /**
     * Which candidate ports are listening, and whether our key is already
     * accepted.  Never prompts.
     */
    fun probe(ctx: Context, force: Boolean = false): List<Port> {
        val now = System.currentTimeMillis()
        if (!force && now - cachedAt < CACHE_MS) return cached
        val res = ArrayList<Port>(4)
        for (p in candidatePorts()) {
            val st = stateOf(ctx, p) ?: continue
            res.add(Port(p, st))
            if (st == State.AUTHORIZED) break
        }
        cached = res
        cachedAt = now
        if (res.isNotEmpty()) Log.i(TAG, "probe: " + res.joinToString(",") { "${it.port}=${it.state}" })
        return res
    }

    fun authorizedPort(ctx: Context): Int? = probe(ctx).firstOrNull { it.authorized }?.port

    /** null = nothing listening there; UNAUTHORIZED = port open, key not trusted. */
    private fun stateOf(ctx: Context, port: Int): State? = try {
        val c = connect(ctx, port, allowPrompt = false, timeoutMs = 2000)
        if (c == null) {
            State.UNAUTHORIZED
        } else {
            c.close()
            State.AUTHORIZED
        }
    } catch (e: AdbAuthenticationFailedException) {
        State.UNAUTHORIZED
    } catch (t: Throwable) {
        // ConnectException / timeout: nothing is listening on that port.
        Log.d(TAG, ":$port -> ${t.message}")
        null
    }

    /**
     * Ask adbd to accept this app's key.  THIS IS WHAT MAKES THE WATCH SHOW
     * "Allow USB debugging?" -- call it only from an explicit user action,
     * with the screen on.
     *
     * On success the connection is kept: whether the device stored the key or
     * not, the socket in hand is already authorised.
     */
    fun authorize(ctx: Context, port: Int, timeoutMs: Long = 45_000): Boolean {
        cached = emptyList(); cachedAt = 0L
        val c = try {
            connect(ctx, port, allowPrompt = true, timeoutMs)
        } catch (t: Throwable) {
            Log.w(TAG, "authorize :$port -> ${t.message}")
            null
        } ?: return false
        closeSession()
        session = c
        sessionAt = System.currentTimeMillis()
        cached = listOf(Port(port, State.AUTHORIZED))
        return true
    }

    // ---- shell -------------------------------------------------------------

    /**
     * Run one command through the `shell:` service.
     *
     * Blocking; call from a worker thread.  No exit code: the legacy shell
     * service does not carry one, and every caller judges success from the
     * command's own output.
     */
    fun shell(ctx: Context, cmd: String, timeoutMs: Long = 20_000): String? {
        session?.let { s ->
            if (System.currentTimeMillis() - sessionAt < SESSION_MS) {
                runCatching { execOn(s, cmd, timeoutMs) }.getOrNull()?.let { return it }
            }
            closeSession()
        }
        val ports = probe(ctx).filter { it.authorized }.map { it.port }
        for (port in ports) {
            val c = try {
                connect(ctx, port, allowPrompt = false, timeoutMs = 5000)
            } catch (t: Throwable) {
                null
            } ?: continue
            val r = try {
                execOn(c, cmd, timeoutMs)
            } catch (t: Throwable) {
                Log.w(TAG, "exec on :$port failed: ${t.javaClass.simpleName}: ${t.message}")
                null
            }
            if (r != null) {
                closeSession()
                session = c
                sessionAt = System.currentTimeMillis()
                return r
            }
            runCatching { c.close() }
        }
        return null
    }

    /**
     * Open a service and drain it.
     *
     * `shell:` first.  Some adbd builds close a bare `shell:<cmd>` stream
     * without writing anything (measured 2026-11-03 22:16: adbd logged
     * "adb client authorized" and then the stream was closed with no data), so
     * the two older/newer spellings are tried in turn.  Whichever opens first
     * wins; a command with genuinely empty output is not retried.
     */
    private fun execOn(conn: AdbConnection, cmd: String, timeoutMs: Long): String? {
        var last: Throwable? = null
        for (dest in listOf("shell:$cmd", "exec:$cmd", "shell,v2,raw:$cmd")) {
            // open() waits for the peer's OKAY with NO timeout, so a stream the
            // daemon never answers would hang the caller forever.  Bound it.
            var stream: AdbStream? = null
            var err: Throwable? = null
            val t = Thread {
                try {
                    stream = conn.open(dest)
                } catch (e: Throwable) {
                    err = e
                }
            }
            t.isDaemon = true
            t.start()
            t.join(4000)
            val opened = stream
            if (opened == null) {
                last = err ?: java.io.IOException("open($dest) timed out")
                Log.w(TAG, "open($dest) -> ${last?.javaClass?.simpleName}: ${last?.message}")
                continue
            }
            val text = drain(opened, timeoutMs)
            Log.i(TAG, "exec[$dest] -> ${text.length}B")
            return text.ifEmpty { null }
        }
        last?.let { throw it }
        return null
    }

    private fun drain(stream: AdbStream, timeoutMs: Long): String {
        val buf = ByteArrayOutputStream()
        val tmp = ByteArray(8192)
        val deadline = System.currentTimeMillis() + timeoutMs
        try {
            while (System.currentTimeMillis() < deadline) {
                val n = try {
                    stream.read(tmp, 0, tmp.size)
                } catch (e: java.io.IOException) {
                    // "Stream closed." arrives when the peer sends CLSE before
                    // the reader got to the queue; whatever was buffered is
                    // still the command's output.
                    -1
                }
                if (n < 0) break
                buf.write(tmp, 0, n)
            }
        } finally {
            runCatching { stream.close() }
        }
        return buf.toString("UTF-8")
    }

    // ---- what the door is for ----------------------------------------------

    /**
     * Start the Shizuku server the supported way: execute its packaged starter
     * binary AS uid 2000.  Cheapest transport first:
     *
     *   1. an already-authorized adb TCP port -- no PC, no dialog, exactly the
     *      state a soft reboot leaves us in;
     *   2. `su 2000 ...` -- Magisk's su can drop to an arbitrary uid, which is
     *      enough for the starter (it must NOT run as root).
     *
     * Returns the transport that worked, or null.
     */
    fun startShizukuServer(ctx: Context): String? {
        // Both the main button and the run loop ask for this, seconds apart.
        // Starting the starter twice would kill and respawn the server under
        // the first caller's feet, so cache the verdict for half a minute.
        val now = System.currentTimeMillis()
        if (now - lastStartAt < 30_000L) return lastStartVerdict

        val starter = shizukuStarter(ctx) ?: run {
            Log.w(TAG, "no shizuku starter binary (manager not installed?)")
            lastStartAt = now; lastStartVerdict = null
            return null
        }
        val cmd = starter.absolutePath

        shell(ctx, cmd, 25_000)?.let {
            Log.i(TAG, "shizuku starter via adb tcp: ${it.take(120)}")
            lastStartAt = now; lastStartVerdict = "adb-tcp"
            return "adb-tcp"
        }

        // Magisk's su takes a leading uid and then a command; `-c` is not part
        // of that form, so pass the binary as the command itself.
        val r = JailbreakActions.suExec("su 2000 '$cmd'", 15_000)
        if (r != null && !r.contains("Permission denied", true) && !r.contains("not found", true)) {
            Log.i(TAG, "shizuku starter via su 2000: ${r.take(120)}")
            lastStartAt = now; lastStartVerdict = "su-2000"
            return "su-2000"
        }
        lastStartAt = now; lastStartVerdict = null
        return null
    }

    @Volatile private var lastStartAt = 0L
    @Volatile private var lastStartVerdict: String? = null

    /** `<shizuku apk>/lib/<abi>/libshizuku.so`, the documented starter. */
    fun shizukuStarter(ctx: Context): File? = runCatching {
        val ai = ctx.packageManager.getApplicationInfo(
            io.github.ghostlock.dace.shizuku.ShizukuRunner.SHIZUKU_PKG, 0
        )
        val needle = "libshizuku.so"
        // nativeLibraryDir is ONE abi, and the starter may only be packaged in
        // the other (this watch's userspace is 32-bit; the APK ships both).
        File(ai.nativeLibraryDir, needle).takeIf { it.isFile }?.let { return@runCatching it }
        val base = ai.sourceDir?.let { File(it).parentFile }
        base?.walkTopDown()?.firstOrNull { it.name == needle && it.isFile }
    }.getOrNull()

    // ---- setprop -----------------------------------------------------------

    /**
     * Apply (or clear) `persist.adb.tcp.port`.
     *
     * TWO setprops and NO `ctl.restart adbd`: restarting adbd drops the
     * connection this very command is running on, and `persist.*` is what the
     * switch actually promises -- the port is open again on the next boot, and
     * it is already listening in this one.
     *
     * `port = null` clears both properties.  Returns the shell output, or null
     * when no shell at all was available.
     */
    fun setPort(ctx: Context, port: Int?): String? {
        val set = if (port == null) {
            "setprop persist.adb.tcp.port ''; setprop service.adb.tcp.port ''"
        } else {
            "setprop persist.adb.tcp.port $port; setprop service.adb.tcp.port $port"
        }
        val script = "$set; getprop persist.adb.tcp.port"
        ShellExec.run(ctx, script, 12_000)?.let { return it.text }
        // Last resort: an already-open adb port.
        return shell(ctx, script, 12_000)
    }
}

/**
 * One command, whichever shell we can get.  Order is deliberate:
 *
 *   1. `su`            -- root is strongest and needs no service at all;
 *   2. the payload's file channel -- works while a run is live;
 *   3. adb TCP         -- a uid-2000 shell with no Shizuku server.
 *
 * There is deliberately NO Shizuku rung: its Java API exposes no command
 * executor, and the only public door is our own AIDL UserService -- which
 * needs the very server this helper exists to work without.
 *
 * Every rung is best-effort: null means "no shell at all", never "the command
 * failed".
 */
object ShellExec {
    private const val TAG = "GhostLockShell"

    data class Out(val text: String, val via: String)

    fun run(ctx: Context, cmd: String, timeoutMs: Long = 8000): Out? {
        JailbreakActions.suExec(cmd, timeoutMs)?.let { return Out(it, "su") }
        RootChannel.exec(ctx, cmd, timeoutMs)?.let { return Out(it.out, "channel") }
        AdbTcp.shell(ctx, cmd, timeoutMs)?.let { return Out(it, "adb-tcp") }
        Log.w(TAG, "no shell available for: ${cmd.take(60)}")
        return null
    }
}

// ---- key material ---------------------------------------------------------

/**
 * A Certificate that only carries a public key.
 *
 * `AdbConnection.Builder` asks for one, but the protocol never validates a
 * chain -- it needs `getPublicKey()` to build the ADB public-key blob.  Minting
 * a real self-signed X.509 on Android would mean pulling in BouncyCastle for
 * no gain.
 */
private class PublicKeyCertificate(private val key: PublicKey) : Certificate("X.509") {
    override fun getEncoded(): ByteArray = key.encoded
    override fun verify(key: PublicKey) = throw UnsupportedOperationException("not a real certificate")
    override fun verify(key: PublicKey, sigProvider: String?) =
        throw UnsupportedOperationException("not a real certificate")
    override fun toString(): String = "ghostlock-pubkey"
    override fun getPublicKey(): PublicKey = key
}

// The key MUST live in device-protected storage.  In the credential-encrypted
// dir it is unreadable before the first unlock, so `isFile` answers false and a
// NEW pair gets generated -- after which the identity the watch was asked to
// trust has changed (measured 2026-11-03: head went CAIAANejcD0Z -> CAIAAFV/SbUD).
private fun adbKeyDir(ctx: Context): File =
    File(Jailbreak.deviceFilesDir(ctx), "adbkey").apply { mkdirs() }

private fun privFile(ctx: Context): File = File(adbKeyDir(ctx), "priv.pk8")
private fun pubFile(ctx: Context): File = File(adbKeyDir(ctx), "pub.x509")

private fun ensureKeyPair(ctx: Context) {
    val pf = privFile(ctx)
    if (pf.isFile) return
    val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
    pf.writeBytes(kp.private.encoded)
    pubFile(ctx).writeBytes(kp.public.encoded)
    Log.i("GhostLockAdb", "generated a new adb key pair")
}

private fun privateKey(ctx: Context): PrivateKey? = try {
    ensureKeyPair(ctx)
    KeyFactory.getInstance("RSA")
        .generatePrivate(PKCS8EncodedKeySpec(privFile(ctx).readBytes()))
} catch (t: Throwable) {
    Log.e("GhostLockAdb", "privateKey: ${t::class.java.simpleName}: ${t.message}")
    null
}

private fun publicKey(ctx: Context): PublicKey? = try {
    ensureKeyPair(ctx)
    KeyFactory.getInstance("RSA")
        .generatePublic(X509EncodedKeySpec(pubFile(ctx).readBytes()))
} catch (t: Throwable) {
    Log.e("GhostLockAdb", "publicKey: ${t::class.java.simpleName}: ${t.message}")
    null
}
