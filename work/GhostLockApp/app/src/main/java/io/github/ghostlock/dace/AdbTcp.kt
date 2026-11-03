package io.github.ghostlock.dace

import android.content.Context
import android.util.Log
import java.io.DataInputStream
import java.io.File
import java.io.OutputStream
import java.math.BigInteger
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.RSAPrivateKey
import java.security.interfaces.RSAPublicKey
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec

/**
 * ===========================================================================
 * "DO NOT WAKE SHIZUKU IF THERE IS ALREADY A SHELL DOOR OPEN."
 * ===========================================================================
 *
 * Shizuku's server is a uid-2000 process that has to be started by SOMETHING
 * outside this app (adb, or the manager's own ADB page).  After a soft reboot
 * -- `ctl.restart zygote` -- that server is gone while the kernel (and the root
 * session) is not.  Before this file the only recovery was: find a PC,
 * `adb shell <apk>/lib/arm/libshizuku.so`, then come back.
 *
 * But if adbd itself is listening on a TCP port (see [setPort] and the "keep
 * ADB port open" switch), the SAME door is already open and this app can walk
 * through it: adbd is a socket server, its protocol is small, and its `shell:`
 * service is exactly a uid-2000 shell.  Anything we would have done through
 * Shizuku can be done through that.
 *
 * WHAT THIS IS USED FOR, AND WHAT IT IS DELIBERATELY NOT USED FOR
 * ---------------------------------------------------------------
 *   * YES: starting the Shizuku server (`<apk>/lib/arm{,64}/libshizuku.so`) so the
 *     verified shell-domain route keeps working with no PC present;
 *   * YES: one-shot shell commands such as `setprop` (the ADB-port switch);
 *   * NO : running the exploit payload as the main route.  `adb shell`
 *     children carry a seccomp filter, i.e. exactly the situation W3 exists
 *     for -- the thing the Shizuku route removed.  The payload must keep
 *     running inside Shizuku's UserService (Seccomp=0).
 *
 * AUTHORISATION IS THE WHOLE COST
 * -------------------------------
 * adbd will not accept a command from an unknown key.  The first time, the
 * watch shows "Allow USB debugging?" and the user taps allow; afterwards the
 * key is in /data/misc/adb/adb_keys and this file is a silent path.  [probe]
 * therefore NEVER offers a public key on its own -- that is what raises the
 * dialog.  Only [authorize] does, and only from an explicit user action.
 */
object AdbTcp {
    private const val TAG = "GhostLockAdb"

    // ---- adb wire protocol (little endian, 24-byte header) -----------------
    private const val A_CNXN = 0x4e584e43
    private const val A_AUTH = 0x48545541
    private const val A_OPEN = 0x4e45504f
    private const val A_OKAY = 0x59414b4f
    private const val A_WRTE = 0x45545257
    private const val A_CLSE = 0x45534c43

    private const val AUTH_TOKEN = 1
    private const val AUTH_SIGNATURE = 2
    private const val AUTH_RSAPUBLICKEY = 3

    private const val A_VERSION = 0x01000001
    private const val MAX_PAYLOAD = 256 * 1024
    private const val LOCAL_ID = 1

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
     * The ONE authenticated connection, kept alive between commands.
     *
     * This is not an optimisation, it is the only way the door works on this
     * device.  `ro.adb.secure=1` with `ro.debuggable=0` means adbd runs as
     * `shell` and CANNOT write /data/misc/adb/adb_keys, so tapping "always
     * allow" authorises the SOCKET, not the key: a reconnect gets a fresh
     * prompt.  Closing the socket right after auth (as this did) made the very
     * next command fail -- measured 2026-11-03 20:08, `adb port apply ... out=-`.
     */
    private class Session(
        val port: Int,
        val sock: Socket,
        val ins: DataInputStream,
        val out: OutputStream,
    )

    @Volatile private var session: Session? = null
    @Volatile private var sessionAt = 0L
    private val nextId = java.util.concurrent.atomic.AtomicInteger(2)
    private const val SESSION_MS = 10 * 60_000L

    private fun closeSession() {
        session?.let { runCatching { it.sock.close() } }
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

    // ---- scanning / handshake ---------------------------------------------

    /**
     * Which candidate ports are listening, and whether our key is already
     * accepted.  Never prompts: an unknown key simply reports
     * [State.UNAUTHORIZED].
     */
    fun probe(ctx: Context, force: Boolean = false): List<Port> {
        val now = System.currentTimeMillis()
        if (!force && now - cachedAt < CACHE_MS) return cached
        val res = ArrayList<Port>(4)
        for (p in candidatePorts()) {
            val st = handshake(ctx, p, allowPrompt = false, timeoutMs = 1500) ?: continue
            res.add(Port(p, st))
            if (st == State.AUTHORIZED) break
        }
        cached = res
        cachedAt = now
        if (res.isNotEmpty()) Log.i(TAG, "probe: " + res.joinToString(",") { "${it.port}=${it.state}" })
        return res
    }

    fun authorizedPort(ctx: Context): Int? = probe(ctx).firstOrNull { it.authorized }?.port

    /**
     * Ask adbd to accept this app's key.  THIS IS WHAT MAKES THE WATCH SHOW
     * "Allow USB debugging?" -- call it only from an explicit user action,
     * with the screen on.
     */
    fun authorize(ctx: Context, port: Int, timeoutMs: Long = 45_000): Boolean {
        val s = openSession(ctx, port, allowPrompt = true, timeoutMs = timeoutMs)
        if (s == null) {
            cached = emptyList(); cachedAt = 0L
            return false
        }
        // KEEP IT.  See Session's note: the key is not persisted on this build,
        // so the authenticated socket IS the authorisation.
        closeSession()
        session = s
        sessionAt = System.currentTimeMillis()
        cached = listOf(Port(port, State.AUTHORIZED))
        cachedAt = System.currentTimeMillis()
        return true
    }

    /** Connect + CNXN/AUTH, then CLOSE.  Null when the port is not even open. */
    private fun handshake(ctx: Context, port: Int, allowPrompt: Boolean, timeoutMs: Long): State? {
        val s = openSession(ctx, port, allowPrompt, timeoutMs) ?: return null
        runCatching { s.sock.close() }
        return State.AUTHORIZED
    }

    /** Connect + CNXN/AUTH and hand back the live socket. */
    private fun openSession(ctx: Context, port: Int, allowPrompt: Boolean, timeoutMs: Long): Session? {
        val sock = Socket()
        Log.i(TAG, "handshake :$port allowPrompt=$allowPrompt timeout=${timeoutMs}ms")
        try {
            sock.connect(InetSocketAddress("127.0.0.1", port), 700)
            sock.soTimeout = timeoutMs.toInt().coerceAtLeast(700)
            val ins = DataInputStream(sock.getInputStream())
            val out = sock.getOutputStream()

            writeFrame(out, A_CNXN, A_VERSION, MAX_PAYLOAD, "host::features=shell_v2,cmd\u0000".toByteArray())
            var offeredKey = false
            var triedSignature = false
            val deadline = System.currentTimeMillis() + timeoutMs
            while (System.currentTimeMillis() < deadline) {
                val f = readFrame(ins) ?: break
                when (f.cmd) {
                    A_CNXN -> return Session(port, sock, ins, out)
                    A_AUTH -> {
                        if (f.arg0 == AUTH_TOKEN) {
                            // THE FIRST token gets a signature; the SECOND means
                            // adbd did not accept it.  Stepping up to the public
                            // key is the whole point -- without it this loop
                            // signed the same way forever: measured 2026-11-03
                            // 20:04, "AUTH type=1 len=20" every 60 ms for 45 s,
                            // and `publicKeyBlob` was never reached, so the
                            // watch never showed "Allow USB debugging?".
                            if (!triedSignature) {
                                triedSignature = true
                                val sig = signToken(ctx, f.data)
                                if (sig != null) {
                                    writeFrame(out, A_AUTH, AUTH_SIGNATURE, 0, sig)
                                    continue
                                }
                            }
                        }
                        // Unknown key: only an explicit user action may raise
                        // the on-screen prompt.
                        if (!allowPrompt || offeredKey) break
                        val pub = publicKeyBlob(ctx) ?: break
                        writeFrame(out, A_AUTH, AUTH_RSAPUBLICKEY, 0, pub)
                        offeredKey = true
                    }
                    else -> break
                }
            }
        } catch (t: Throwable) {
            Log.d(TAG, "handshake :$port -> ${t.message}")
        }
        runCatching { sock.close() }
        return null
    }

    // ---- the actual door ---------------------------------------------------

    /**
     * Run one command through `shell:` on an AUTHORIZED port.
     *
     * Blocking; call from a worker thread.  No exit code: the legacy shell
     * service does not carry one, and every caller here judges success from the
     * command's own output -- the same way the rest of this app reads the
     * device.
     */
    fun shell(ctx: Context, cmd: String, timeoutMs: Long = 20_000): String? {
        // 1) the socket that was already authorised -- see Session's note
        session?.let { s ->
            if (System.currentTimeMillis() - sessionAt < SESSION_MS) {
                val r = runCatching { execOnSession(s, cmd, timeoutMs) }.getOrNull()
                if (r != null) return r
            }
            closeSession()
        }
        // 2) a port probe says is already trusted (key persisted after all)
        val ports = probe(ctx).filter { it.authorized }.map { it.port }
        for (port in ports) {
            val r = runCatching { shellOn(ctx, port, cmd, timeoutMs) }.getOrNull()
            if (r != null) return r
        }
        return null
    }

    /** One `shell:` service on an ALREADY authenticated connection. */
    private fun execOnSession(s: Session, cmd: String, timeoutMs: Long): String? {
        val id = nextId.getAndIncrement()
        s.sock.soTimeout = timeoutMs.toInt().coerceAtLeast(1000)
        writeFrame(s.out, A_OPEN, id, 0, "shell:$cmd\u0000".toByteArray())
        val sb = StringBuilder()
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            val f = readFrame(s.ins) ?: return null
            when (f.cmd) {
                A_OKAY -> Unit
                A_WRTE -> {
                    sb.append(String(f.data, Charsets.UTF_8))
                    writeFrame(s.out, A_OKAY, f.arg0, id, ByteArray(0))
                }
                A_CLSE -> return sb.toString()
                else -> return null
            }
        }
        return if (sb.isEmpty()) null else sb.toString()
    }

    private fun shellOn(ctx: Context, port: Int, cmd: String, timeoutMs: Long): String? {
        val sock = Socket()
        try {
            sock.connect(InetSocketAddress("127.0.0.1", port), 800)
            sock.soTimeout = timeoutMs.toInt().coerceAtLeast(1000)
            val ins = DataInputStream(sock.getInputStream())
            val out = sock.getOutputStream()

            writeFrame(out, A_CNXN, A_VERSION, MAX_PAYLOAD, "host::features=shell_v2,cmd\u0000".toByteArray())
            var opened = false
            val sb = StringBuilder()
            val deadline = System.currentTimeMillis() + timeoutMs
            while (System.currentTimeMillis() < deadline) {
                val f = readFrame(ins) ?: break
                when (f.cmd) {
                    A_CNXN -> if (!opened) {
                        writeFrame(out, A_OPEN, LOCAL_ID, 0, "shell:$cmd\u0000".toByteArray())
                        opened = true
                    }
                    A_AUTH -> {
                        // Fresh token per connection; answer it again.
                        val sig = signToken(ctx, f.data) ?: return null
                        writeFrame(out, A_AUTH, AUTH_SIGNATURE, 0, sig)
                    }
                    A_OKAY -> Unit
                    A_WRTE -> {
                        sb.append(String(f.data, Charsets.UTF_8))
                        writeFrame(out, A_OKAY, f.arg0, LOCAL_ID, ByteArray(0))
                    }
                    A_CLSE -> return sb.toString()
                }
            }
            return if (sb.isEmpty()) null else sb.toString()
        } finally {
            runCatching { sock.close() }
        }
    }

    // ---- what the door is for ----------------------------------------------

    /**
     * Start the Shizuku server the supported way: execute its packaged starter
     * binary AS uid 2000.  Cheapest transport first:
     *
     *   1. an already-authorized adb TCP port -- no PC, no dialog, exactly the
     *      state a soft reboot leaves us in;
     *   2. `su 2000 -c ...` -- Magisk's su can drop to an arbitrary uid, which
     *      is enough for the starter (it must NOT run as root).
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
     * TWO setprops and NO `ctl.restart adbd`.
     *
     * The restart looks like the obvious way to make the switch take effect
     * now, and it is a trap on this build: the key cannot be persisted (see
     * [Session]), so restarting adbd throws away the authorisation this very
     * command was just granted over -- measured 2026-11-03 20:26, the
     * "Allow USB debugging?" prompt came straight back and the setprop was
     * lost. `persist.*` is what this switch actually promises: the port is
     * open again on the next boot, and 7272 is already listening in this one.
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
 * There is deliberately NO Shizuku rung.  Its Java API exposes no command
 * executor (`Shizuku.newProcess` is private in api 13.1.5), the only public
 * door is our own AIDL UserService -- and that needs the very server this
 * helper exists to work without.  Adding one would be a fourth path to test
 * for no case the first three do not already cover.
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

// ===========================================================================
// wire format helpers (kept private to this file)
// ===========================================================================

private class Frame(val cmd: Int, val arg0: Int, val arg1: Int, val data: ByteArray)

private fun writeFrame(out: OutputStream, cmd: Int, arg0: Int, arg1: Int, data: ByteArray) {
    val check = data.fold(0L) { acc, b -> acc + (b.toInt() and 0xff) }
    val hdr = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN)
    hdr.putInt(cmd)
    hdr.putInt(arg0)
    hdr.putInt(arg1)
    hdr.putInt(data.size)
    hdr.putInt((check and 0xffffffffL).toInt())
    hdr.putInt(cmd.inv())
    out.write(hdr.array())
    if (data.isNotEmpty()) out.write(data)
    out.flush()
}

private fun readFrame(ins: DataInputStream): Frame? {
    val hdr = ByteArray(24)
    ins.readFully(hdr)
    val b = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN)
    val cmd = b.getInt()
    val arg0 = b.getInt()
    val arg1 = b.getInt()
    val len = b.getInt()
    b.getInt()                       // checksum: adbd's is correct, nothing to verify
    val magic = b.getInt()
    if (magic != cmd.inv()) return null
    if (len < 0 || len > 1024 * 1024) return null
    val data = ByteArray(len)
    if (len > 0) ins.readFully(data)
    return Frame(cmd, arg0, arg1, data)
}

// ---- adb RSA key material -------------------------------------------------

// The key MUST live in device-protected storage.  In the credential-encrypted
// dir it is unreadable before the first unlock, so `isFile` answers false and a
// NEW key pair is generated -- silently changing the identity we are asking the
// watch to trust (observed 2026-11-03 20:14: head went from CAIAANejcD0Z to
// CAIAANfcSRIZ between two installs).
private fun adbKeyDir(ctx: Context): File =
    File(Jailbreak.deviceFilesDir(ctx), "adbkey").apply { mkdirs() }
private fun privFile(ctx: Context): File = File(adbKeyDir(ctx), "priv.pk8")
private fun pubFile(ctx: Context): File = File(adbKeyDir(ctx), "pub.x509")

/** Generate-on-first-use.  Returns the private key, or null if crypto failed. */
private fun loadOrCreateKey(ctx: Context): RSAPrivateKey? = try {
    val pf = privFile(ctx)
    if (!pf.isFile) {
        val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        pf.writeBytes(kp.private.encoded)
        pubFile(ctx).writeBytes(kp.public.encoded)
        Log.i("GhostLockAdb", "generated a new adb key pair")
    }
    val kf = KeyFactory.getInstance("RSA")
    kf.generatePrivate(PKCS8EncodedKeySpec(pf.readBytes())) as RSAPrivateKey
} catch (t: Throwable) {
    Log.e("GhostLockAdb", "loadOrCreateKey failed: ${t::class.java.simpleName}: ${t.message}")
    null
}

private fun signToken(ctx: Context, token: ByteArray): ByteArray? = runCatching {
    val priv = loadOrCreateKey(ctx) ?: return@runCatching null
    Signature.getInstance("SHA1withRSA").run {
        initSign(priv)
        update(token)
        sign()
    }
}.getOrNull()

/**
 * The adb-specific public key blob: a 524-byte little-endian struct, base64,
 * plus the ` user@host` suffix adbd parses off.  NOT the X.509 SubjectPublicKeyInfo
 * -- adbd has its own `RSAPublicKey` and will reject anything else.
 */
private fun publicKeyBlob(ctx: Context): ByteArray? {
    // NOT `runCatching { }.getOrNull()`: that swallowed the one thing worth
    // knowing.  adbd answered "Invalid base64 key" while this function logged
    // nothing at all, which means it threw BEFORE the log line -- and a silent
    // null there looks exactly like a bad encoding.
    try {
        val priv = loadOrCreateKey(ctx) ?: run {
            Log.w("GhostLockAdb", "publicKeyBlob: no key pair")
            return null
        }
        val x509 = pubFile(ctx).readBytes()
        val pub = KeyFactory.getInstance("RSA")
            .generatePublic(X509EncodedKeySpec(x509)) as RSAPublicKey

        val n = pub.modulus
        val keyBytes = (n.bitLength() + 7) / 8          // 256 for a 2048-bit key
        val nLe = leBytes(n, keyBytes)
        // n0inv is -1 / (n mod 2^32) mod 2^32 -- the LOW 32 BITS of the modulus,
        // not its lowest byte.  Taking one byte (0x19 instead of 0x408d2919)
        // produced a value adbd rejects with "Failed to parse key": the whole
        // blob was otherwise correct (524 B, len 520, right rr, 2048-bit n), so
        // the watch could never learn this key.  Measured 2026-11-03 20:11.
        val n0 = ((nLe[0].toInt() and 0xff)) or
            ((nLe[1].toInt() and 0xff) shl 8) or
            ((nLe[2].toInt() and 0xff) shl 16) or
            ((nLe[3].toInt() and 0xff) shl 24)
        val two32 = BigInteger.ONE.shiftLeft(32)
        val n0inv = BigInteger.valueOf(n0.toLong() and 0xffffffffL)
            .modInverse(two32).negate().mod(two32)

        val r = BigInteger.ONE.shiftLeft(keyBytes * 8)
        val rr = r.multiply(r).mod(n)

        val buf = ByteBuffer.allocate(4 + 4 + keyBytes + keyBytes + 4).order(ByteOrder.LITTLE_ENDIAN)
        // `len` is the number of 32-BIT WORDS in the modulus (2048/32 = 64), not
        // "sizeof(struct) - 4".  This is what android_pubkey_encode() writes and
        // what ParseRSAPublicKey checks; getting it wrong makes every other
        // field irrelevant.  Measured 2026-11-03 20:39: `dumpsys adb` lists every
        // trusted key as base64 starting "QAAAA" (0x40 00 00 00 = 64) while ours
        // started "CAIAA" (0x08 82 00 00 = 520), and ghd never appeared in
        // user_keys at all -- so "always allow" had nothing to persist.
        buf.putInt(keyBytes / 4)
        buf.putInt(n0inv.toInt())
        buf.put(nLe)
        buf.put(leBytes(rr, keyBytes))
        buf.putInt(pub.publicExponent.toInt())

        val b64 = android.util.Base64.encodeToString(buf.array(), android.util.Base64.NO_WRAP)
        Log.i(
            "GhostLockAdb",
            "pubkey struct=${buf.capacity()}B b64=${b64.length} " +
                "head=${b64.take(12)} tail=${b64.takeLast(6)} " +
                "n0=$n0 exp=${pub.publicExponent} len=${buf.getInt(0)}"
        )
        return "$b64 ghostlock@dace\u0000".toByteArray()
    } catch (t: Throwable) {
        Log.e("GhostLockAdb", "publicKeyBlob failed: ${t::class.java.simpleName}: ${t.message}")
        return null
    }
}

/** BigInteger -> exactly [len] little-endian bytes (low bytes only). */
private fun leBytes(v: BigInteger, len: Int): ByteArray {
    val be = v.toByteArray()                          // big-endian, may carry a sign byte
    val out = ByteArray(len)
    var i = be.size - 1
    var j = 0
    while (i >= 0 && j < len) {
        out[j] = be[i]
        i--; j++
    }
    return out
}
