package io.github.ghostlock.dace.shizuku

import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.util.Log
import kotlinx.coroutines.suspendCancellableCoroutine
import rikka.shizuku.Shizuku
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume

/** What the UI needs to know before it can press Run. */
enum class ShizukuStatus { NOT_INSTALLED, NOT_RUNNING, PERMISSION_REQUIRED, READY }

/**
 * App side of the Shizuku path: bind a UserService, hand it the command line,
 * receive its log and exit code.
 *
 * This replaces the app-domain executor (AppZygote + isolated RootService +
 * Magica's capset hook).  The payload is identical -- only the domain it runs in
 * changes, and that change is what removes W3, the phantom-process limiter, the
 * mcast INTERNET requirement and the BFU/activity adaptations in one move.
 *
 * Reference: upstream's `ShizukuExploitRunner` (same mechanism, JSON/AIDL shapes
 * differ).  We keep our own payload CLI and recipe file, so the runner is thin.
 */
class ShizukuRunner(private val context: Context) {

    private var listener: (() -> Unit)? = null

    private val binderReceived = Shizuku.OnBinderReceivedListener { listener?.invoke() }
    private val binderDead = Shizuku.OnBinderDeadListener { listener?.invoke() }
    private val permissionResult =
        Shizuku.OnRequestPermissionResultListener { code, _ ->
            if (code == PERMISSION_REQUEST) listener?.invoke()
        }

    init {
        runCatching {
            Shizuku.addBinderReceivedListenerSticky(binderReceived)
            Shizuku.addBinderDeadListener(binderDead)
            Shizuku.addRequestPermissionResultListener(permissionResult)
        }
    }

    fun setListener(l: (() -> Unit)?) {
        listener = l
    }

    fun status(): ShizukuStatus = try {
        when {
            !Shizuku.pingBinder() -> ShizukuStatus.NOT_RUNNING
            Shizuku.getUid() != Process.SHELL_UID -> ShizukuStatus.NOT_RUNNING
            Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED ->
                ShizukuStatus.PERMISSION_REQUIRED
            else -> ShizukuStatus.READY
        }
    } catch (_: Throwable) {
        ShizukuStatus.NOT_RUNNING
    }

    fun requestPermission() {
        try {
            if (Shizuku.pingBinder() && Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED) {
                Shizuku.requestPermission(PERMISSION_REQUEST)
                return
            }
        } catch (_: Throwable) {
        }
        listener?.invoke()
    }

    /** One line per Shizuku field, for the diagnostics panel. */
    fun info(): List<String> = listOf(
        "ping=${runCatching { Shizuku.pingBinder() }.getOrDefault(false)}",
        "uid=${runCatching { Shizuku.getUid() }.getOrDefault(-1)}",
        "version=${runCatching { Shizuku.getVersion() }.getOrDefault(-1)}",
        "preV11=${runCatching { Shizuku.isPreV11() }.getOrDefault(false)}",
        "perm=${runCatching { Shizuku.checkSelfPermission() }.getOrDefault(-1)}",
        "selinux=${runCatching { Shizuku.getSELinuxContext() }.getOrDefault("?")}",
        "pkg=${managerVersion()}",
    )

    private fun managerVersion(): String = runCatching {
        @Suppress("DEPRECATION")
        context.packageManager.getPackageInfo(SHIZUKU_PKG, 0).versionName ?: "?"
    }.getOrDefault("?")

    /**
     * The payload as installed: nativeLibraryDir of the app.  On a 32-bit device
     * this is /data/app/<pkg>/lib/arm/, which uid 2000 can exec directly (the
     * binary is a STATIC aarch64 executable, so no interpreter is needed).
     */
    fun payloadPath(): File = File(context.applicationInfo.nativeLibraryDir, PAYLOAD)

    fun payloadHint(): String =
        "payload=${payloadPath().absolutePath} exists=${payloadPath().isFile}"

    /**
     * Bind the UserService and run one payload invocation.  Returns the payload's
     * exit code, or a negative class of failure:
     *   -1 not ready / cannot bind, -2 handshake timeout, -3 service dropped
     */
    suspend fun run(
        argv: List<String>,
        envBlob: String,
        workDir: String = DEFAULT_WORKDIR,
        onLog: (String) -> Unit,
        onStatus: ((String, String) -> Unit)? = null,
    ): Int {
        val st = status()
        onLog("<s> shizuku status=$st")
        if (BuildConfigLike.debug(context)) info().forEach { onLog("<s> $it") }
        if (st != ShizukuStatus.READY) {
            onLog("<s> error: Shizuku is not ready ($st)")
            return -1
        }
        var last = -1
        for (attempt in 1..MAX_ATTEMPTS) {
            val rc = connectAndRun(argv, envBlob, workDir, onLog, onStatus)
            if (rc != null) return rc
            last = -2
            if (attempt < MAX_ATTEMPTS) onLog("<s> retrying UserService connection ($attempt/$MAX_ATTEMPTS)")
        }
        onLog("<s> error: UserService did not connect after $MAX_ATTEMPTS attempts")
        return last
    }

    /** Null means "retryable" (never connected / dropped before the payload ran). */
    private suspend fun connectAndRun(
        argv: List<String>,
        envBlob: String,
        workDir: String,
        onLog: (String) -> Unit,
        onStatus: ((String, String) -> Unit)?,
    ): Int? = suspendCancellableCoroutine { cont ->
        val args = Shizuku.UserServiceArgs(
            ComponentName(context.packageName, ShizukuUserService::class.java.name),
        )
            .daemon(false)
            .processNameSuffix("ghostlock")
            .debuggable(false)
            .version(appVersionCode())

        val handler = Handler(Looper.getMainLooper())
        val connected = AtomicBoolean(false)
        val completed = AtomicBoolean(false)
        lateinit var conn: ServiceConnection

        val onTimeout = Runnable {
            if (!connected.get() && cont.isActive) {
                completed.set(true)
                onLog("<s> error: UserService did not connect within ${CONNECT_TIMEOUT_MS / 1000}s")
                runCatching { Shizuku.unbindUserService(args, conn, true) }
                cont.resume(null)
            }
        }

        conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, binder: IBinder) {
                connected.set(true)
                handler.removeCallbacks(onTimeout)
                onLog("<b> Shizuku UserService connected")
                val svc = IShizukuUserService.Stub.asInterface(binder)
                val cb = object : IShizukuCallback.Stub() {
                    override fun onLog(line: String?) = onLog(line ?: "")
                    override fun onComplete(exitCode: Int) {
                        completed.set(true)
                        handler.removeCallbacks(onTimeout)
                        if (cont.isActive) cont.resume(exitCode)
                        runCatching { Shizuku.unbindUserService(args, conn, true) }
                    }
                }
                val scb = if (onStatus == null) null else object : IShizukuStatusCallback.Stub() {
                    override fun onStatus(step: String?, status: String?) {
                        runCatching { onStatus.invoke(step ?: "", status ?: "") }
                    }
                }
                runCatching { svc.runJailbreak(argv.toTypedArray(), envBlob, workDir, cb, scb) }
                    .onFailure { e ->
                        completed.set(true)
                        handler.removeCallbacks(onTimeout)
                        onLog("<s> error: ${e.message}")
                        runCatching { Shizuku.unbindUserService(args, conn, true) }
                        if (cont.isActive) cont.resume(null)
                    }
            }

            override fun onServiceDisconnected(name: ComponentName) {
                handler.removeCallbacks(onTimeout)
                if (completed.get()) return
                onLog("<b> Shizuku UserService disconnected")
                if (cont.isActive) cont.resume(null)
            }
        }

        cont.invokeOnCancellation {
            handler.removeCallbacks(onTimeout)
            runCatching { Shizuku.unbindUserService(args, conn, false) }
        }
        onLog("<b> binding UserService")
        runCatching { Shizuku.bindUserService(args, conn) }
            .onFailure { e ->
                completed.set(true)
                handler.removeCallbacks(onTimeout)
                onLog("<s> error: cannot bind UserService: ${e.message}")
                if (cont.isActive) cont.resume(null)
            }
        handler.postDelayed(onTimeout, CONNECT_TIMEOUT_MS)
    }

    private fun appVersionCode(): Int = runCatching {
        @Suppress("DEPRECATION")
        context.packageManager.getPackageInfo(context.packageName, 0).versionCode
    }.getOrDefault(1)

    fun close() {
        runCatching {
            Shizuku.removeBinderReceivedListener(binderReceived)
            Shizuku.removeBinderDeadListener(binderDead)
            Shizuku.removeRequestPermissionResultListener(permissionResult)
        }
        listener = null
    }

    companion object {
        const val PERMISSION_REQUEST = 4242
        const val SHIZUKU_PKG = "moe.shizuku.privileged.api"
        /**
         * MUST be /data/local/tmp: the payload hardcodes `/data/local/tmp/glstage.sh`
         * for its post-root script and looks for the Magisk runtime in
         * /data/adb/magisk or /data/local/tmp.  The UserService extracts the
         * ghostlock asset tree straight into this directory, which is exactly the
         * layout that was verified by hand on 2026-10-05.
         */
        const val DEFAULT_WORKDIR = "/data/local/tmp"
        const val PAYLOAD = "libghostlock64.so"
        private const val CONNECT_TIMEOUT_MS = 20_000L
        private const val MAX_ATTEMPTS = 3
        private const val TAG = "GhostLockShizuku"
    }
}

/** Kept out of the public surface: only used to gate the verbose dump. */
private object BuildConfigLike {
    fun debug(context: Context): Boolean = runCatching {
        (context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
    }.getOrDefault(false)
}
