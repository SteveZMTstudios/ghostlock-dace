package io.github.ghostlock.dace

import android.content.Context
import android.content.res.AssetManager
import android.os.Build
import android.util.Log
import java.io.File
import java.io.FileOutputStream

/**
 * Where the Magisk runtime comes from, and how the payload is told about it.
 *
 * Three sources, in the order they are preferred:
 *
 *   app:<pkg>      the Magisk manager the USER installed.  This is the intended
 *                  one: the manager cannot do anything on this device until it
 *                  is boot-integrated, but its signed APK already carries the
 *                  32-bit binaries (lib/armeabi-v7a/) and the scripts (assets/).
 *                  We never modify that APK -- the payload reads it.
 *   <version>-<abi> a runtime unpacked on the device (adb push) or baked into
 *                  assets/magisk/.  Kept as the offline / pinned fallback.
 *
 * Device layout, all inside the DEVICE-PROTECTED files dir so it is readable at
 * BFU (before first unlock, credential-encrypted storage does not exist yet):
 *
 *   files/magisk-bundles/<id>/files/...   the files that go to /data/adb/magisk
 *   files/magisk-bundles/<id>/install.sh  device-side deployer
 *   files/magisk_from_app.sh              assembler, read out of assets
 *   files/magisk                          <-- THE SHIM, see below
 *
 * The `magisk` shim is the hinge of the whole flow.  The payload's post-root
 * script resolves its Magisk binary as "$HOME_DIR/magisk" FIRST (see
 * gl_root_script in the runner), so a script planted there is executed as root,
 * permissively, at exactly the moment the handoff needs it.  It assembles from
 * the installed app and then execs the real binary -- which is why none of this
 * needs a rebuilt runner.
 */
object MagiskBundles {
    private const val TAG = "GhostLock"

    /** assets/magisk/<id>/ -- runtimes baked into the APK. */
    const val ASSET_ROOT = "magisk"

    /** assets/ghostlock/ -- the assembler and the shim, read out at arm time. */
    const val TOOLS_ROOT = "ghostlock"
    const val TOOL_ASSEMBLER = "from_app.sh"
    const val TOOL_SHIM = "magisk.sh"

    /**
     * The VERIFIED session-Magisk bring-up (2026-10-05): /debug_ramdisk tmpfs,
     * WORKERDIR mount, applet symlinks, magiskpolicy --live, the
     * --post-fs-data/--service/--boot-complete stages and the Allow=2 su policy.
     * The shim runs it on the payload's `--daemon` call, so it must sit next to the
     * shim; a plain `exec magisk --daemon` does NOT reproduce it (the 2026-10-05
     * milestone: preserve_stub_apk never runs, the manager gets uninstalled).
     */
    const val TOOL_ENABLE = "magisk-enable.sh"

    /** Device-side bundle dir. NOT "magisk": that name is the shim file. */
    private const val DEVICE_DIR = "magisk-bundles"

    /** "<kind>:<pkg>" marker for "assemble from the installed manager". */
    const val APP_PREFIX = "app:"

    /**
     * Magisk managers we know how to assemble from, most likely first.
     * Declared in the manifest's <queries> so PackageManager will answer.
     *
     * The vendor builds do NOT agree on layout -- measured 2026-10-03:
     *   com.topjohnwu.magisk 30.7      libmagisk.so    -> magisk
     *   io.github.vvb2060.magisk alpha libmagisk.so    -> magisk
     *   io.github.vvb2060.magisk.lite  libmagisk32.so  -> magisk32 (no `magisk`)
     * The assembler derives the lib list from the APK and resolves the runtime
     * name itself, so all three work; only the package name has to be known
     * here in order to find the app at all.
     */
    val MAGISK_PKGS = listOf(
        "com.topjohnwu.magisk",
        "com.topjohnwu.magisk.debug",
        "io.github.vvb2060.magisk",
        "io.github.vvb2060.magisk.lite",
        "io.github.huskydg.magisk",
    )

    /**
     * Anything at or below this versionCode is Magisk's stub placeholder, not a
     * manager.  Real releases use <major><minor><patch> (30.7 -> 30700); the stub
     * reports 1.  The gap is three orders of magnitude, so a threshold of 100 is
     * safe for every fork in [MAGISK_PKGS] and cannot reject a real manager.
     */
    private const val STUB_MAX_VERSION_CODE = 100

    /** Short names for a 466px round screen; the full package goes to the log. */
    private val FRIENDLY = mapOf(
        "com.topjohnwu.magisk" to "Magisk",
        "com.topjohnwu.magisk.debug" to "Magisk debug",
        "io.github.vvb2060.magisk" to "Alpha",
        "io.github.vvb2060.magisk.lite" to "Lite",
        "io.github.huskydg.magisk" to "Delta",
    )

    fun root(ctx: Context) = File(Jailbreak.deviceFilesDir(ctx), DEVICE_DIR)

    // ---------------------------------------------------------------- sources

    fun isAppSource(id: String) = id.startsWith(APP_PREFIX)
    fun appPkg(id: String) = id.removePrefix(APP_PREFIX)

    /**
     * The installed Magisk manager, or null. Needs <queries> on API 30+.
     *
     * MUST reject the STUB.  Magisk ships a 70 KB placeholder APK -- the one
     * magiskd installs when the real manager is missing, and the same file
     * boot_patch.sh embeds into the ramdisk as stub.xz -- and it uses the SAME
     * package name as the real manager.  Package presence alone therefore cannot
     * tell them apart, and accepting the stub is worse than finding nothing: the
     * handoff would then believe it has "the Magisk already on the device" while
     * that APK contains no magisk binary, no magiskpolicy and no magiskinit,
     * only a download prompt.
     *
     * Measured on this unit 2026-10-25: the only magisk package installed is
     * /data/app/.../com.topjohnwu.magisk-.../base.apk at 70013 bytes -- exactly
     * the size of assets/magisk/30.7-armeabi-v7a/files/stub.apk -- reporting
     * versionCode=1 / versionName=1.0.  A real Magisk 30.7 reports 30700.
     */
    fun installedMagisk(ctx: Context): String? {
        for (p in MAGISK_PKGS) {
            try {
                val pi = ctx.packageManager.getPackageInfo(p, 0)
                @Suppress("DEPRECATION")
                val vc = pi.versionCode
                if (vc <= STUB_MAX_VERSION_CODE) {
                    Log.w(
                        TAG,
                        "ignoring Magisk stub: $p versionCode=$vc " +
                            "(a real manager reports ~30700; the stub reports 1, " +
                            "and it carries no magisk binary)"
                    )
                    continue
                }
                Log.i(TAG, "installed Magisk manager: $p versionCode=$vc")
                return p
            } catch (_: Throwable) {
                // not installed / not visible -- try the next name
            }
        }
        return null
    }

    /**
     * Diagnostic view of every magisk package this app can see, with the verdict.
     * Used by the self-check button so "why is it not using my Magisk" never has
     * to be guessed again.
     */
    fun magiskReport(ctx: Context): String {
        val sb = StringBuilder()
        for (p in MAGISK_PKGS) {
            sb.append(p).append(": ")
            try {
                val pi = ctx.packageManager.getPackageInfo(p, 0)
                @Suppress("DEPRECATION")
                val vc = pi.versionCode
                sb.append("versionCode=").append(vc)
                    .append(if (vc <= STUB_MAX_VERSION_CODE) " STUB(rejected)" else " OK")
            } catch (_: Throwable) {
                sb.append("not installed")
            }
            sb.append('\n')
        }
        return sb.toString().trimEnd()
    }

    /** Bundles already unpacked on the device. */
    fun available(ctx: Context): List<String> {
        val r = root(ctx)
        if (!r.isDirectory) return emptyList()
        return (r.listFiles { f -> f.isDirectory && File(f, "install.sh").isFile } ?: emptyArray())
            .map { it.name }
            .sortedDescending()
    }

    /** Bundle ids the APK carries under assets/magisk/. */
    fun assetIds(ctx: Context): List<String> {
        val am = ctx.assets
        return try {
            (am.list(ASSET_ROOT) ?: emptyArray())
                .filter { it.isNotBlank() }
                .sortedDescending()
        } catch (_: Throwable) {
            emptyList()
        }
    }

    /** Everything the user can pick from, best first. */
    fun sources(ctx: Context): List<String> {
        val out = ArrayList<String>()
        installedMagisk(ctx)?.let { out.add(APP_PREFIX + it) }
        out.addAll(available(ctx))
        for (id in assetIds(ctx)) if (!out.contains(id)) out.add(id)
        return out
    }

    fun dir(ctx: Context, id: String) = File(root(ctx), id)

    /**
     * The source to use: the configured one if still valid, else the best
     * available, else whatever the APK ships (unpacking it first).
     */
    fun resolve(ctx: Context): String? {
        val src = sources(ctx)
        val want = Jailbreak.bundle(ctx)
        if (want != null && src.contains(want)) return materialize(ctx, want)
        val pick = src.firstOrNull() ?: return unpackFromAssets(ctx)
        Jailbreak.setBundle(ctx, pick)
        return materialize(ctx, pick)
    }

    /**
     * An asset-sourced id is only a *description* until it exists on the device;
     * the payload reads a directory, not the APK.  Returning the id without
     * unpacking it would leave the shim with nothing to assemble from.
     */
    private fun materialize(ctx: Context, id: String): String? {
        if (isAppSource(id)) return id
        if (File(dir(ctx, id), "install.sh").isFile) return id
        return unpackFromAssets(ctx, id)
    }

    // ------------------------------------------------------------- extraction

    /**
     * Unpacks assets/magisk/<id>/ into the device-protected files dir so the
     * payload can read it at BFU.  With [only] set, just that one id.
     */
    fun unpackFromAssets(ctx: Context, only: String? = null): String? {
        val am: AssetManager = ctx.assets
        val ids = assetIds(ctx).filter { only == null || it == only }
        if (ids.isEmpty()) {
            Log.i(TAG, "no baked-in magisk bundle (assets/$ASSET_ROOT is empty)")
            return null
        }
        var first: String? = null
        for (id in ids) {
            val dst = dir(ctx, id)
            if (File(dst, "install.sh").isFile) {
                if (first == null) first = id
                continue
            }
            try {
                copyAssetTree(am, "$ASSET_ROOT/$id", dst)
                Log.i(TAG, "unpacked magisk bundle $id -> $dst")
                if (first == null) first = id
            } catch (t: Throwable) {
                Log.e(TAG, "unpack $id failed", t)
            }
        }
        if (first != null && only == null) Jailbreak.setBundle(ctx, first)
        return first
    }

    /**
     * Reads the assembler and the shim out of assets into the device-protected
     * files dir, executable, and returns the path of the SHIM (which must end
     * up named `magisk` inside GHOSTLOCK_HOME).
     */
    fun ensureTools(ctx: Context): File? {
        val base = Jailbreak.deviceFilesDir(ctx)
        val asm = extract(ctx, TOOL_ASSEMBLER, File(base, "magisk_from_app.sh"))
            ?: return null
        val shim = extract(ctx, TOOL_SHIM, File(base, "magisk")) ?: return null
        // Must sit beside the shim: the shim execs it on the payload's --daemon call.
        val en = extract(ctx, TOOL_ENABLE, File(base, TOOL_ENABLE))
        if (en == null) Log.w(TAG, "no $TOOL_ENABLE in assets/$TOOLS_ROOT -- shim will fall back to a bare `magisk --daemon`")
        Log.i(TAG, "magisk tools ready: assembler=$asm shim=$shim enable=$en")
        return shim
    }

    private fun extract(ctx: Context, name: String, dst: File): File? = try {
        ctx.assets.open("$TOOLS_ROOT/$name").use { input ->
            FileOutputStream(dst).use { out -> input.copyTo(out) }
        }
        // Both files are executed by the payload (the shim as $HOME_DIR/magisk).
        dst.setExecutable(true, false)
        dst
    } catch (t: Throwable) {
        Log.e(TAG, "cannot extract asset $TOOLS_ROOT/$name", t)
        null
    }

    private fun copyAssetTree(am: AssetManager, assetPath: String, dst: File) {
        val children = am.list(assetPath) ?: emptyArray()
        if (children.isEmpty()) {
            copyAssetFile(am, assetPath, dst)
            return
        }
        dst.mkdirs()
        for (c in children) copyAssetTree(am, "$assetPath/$c", File(dst, c))
    }

    private fun copyAssetFile(am: AssetManager, assetPath: String, dst: File) {
        dst.parentFile?.mkdirs()
        am.open(assetPath).use { input ->
            FileOutputStream(dst).use { out -> input.copyTo(out) }
        }
        if (dst.name.endsWith(".sh")) dst.setExecutable(true, false)
    }

    /** Label for the UI. */
    fun label(id: String): String = when {
        isAppSource(id) -> "已装 ${FRIENDLY[appPkg(id)] ?: appPkg(id)}"
        else -> id.replace('-', ' ')
    }

    fun describe(): String =
        "abi=${if (Build.SUPPORTED_ABIS.isNotEmpty()) Build.SUPPORTED_ABIS[0] else "?"}"
}
