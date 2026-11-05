package io.github.ghostlock.dace

import android.content.Intent
import android.os.Bundle
import android.text.InputType
import android.graphics.drawable.ColorDrawable
import android.view.Gravity
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.rotary.onRotaryScrollEvent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.foundation.lazy.ScalingLazyColumn
import androidx.wear.compose.foundation.lazy.rememberScalingLazyListState
import androidx.wear.compose.material.Chip
import androidx.wear.compose.material.ChipDefaults
import androidx.wear.compose.material.Icon
import androidx.wear.compose.material.ListHeader
import androidx.wear.compose.material.MaterialTheme
import androidx.wear.compose.material.PositionIndicator
import androidx.wear.compose.material.Scaffold
import androidx.wear.compose.material.Switch
import androidx.wear.compose.material.Text
import androidx.wear.compose.material.TimeText
import androidx.wear.compose.material.TitleCard
import androidx.wear.compose.material.ToggleChip
import io.github.ghostlock.dace.shizuku.ShizukuStatus

/**
 * GhostLock PoC MainActivity, rewritten for Wear OS with Wear Jetpack Compose.
 *
 * All state is derived from JailbreakUiState / JailbreakState Flow.
 *
 * Extras contract for adb testing:
 *   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez selfcheck true
 *   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez dumplog true
 *   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez arm true
 *   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez disarm true
 *   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez dryrun true
 *   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez autorun true
 */
class MainActivity : ComponentActivity() {

    private var armed by mutableStateOf(false)
    private var jailbroken by mutableStateOf(false)
    private var stage by mutableStateOf("")
    private var result by mutableStateOf<String?>(null)
    private var bundlestr by mutableStateOf<String?>(null)
    private var selinuxRestore by mutableStateOf(true)
    private var protectBoot by mutableStateOf(true)
    private var dryRun by mutableStateOf(false)
    private var wakeScreen by mutableStateOf(true)
    /** See Jailbreak.KEY_SOFT_REBOOT: soft-reboot after a successful run. */
    private var softRebootAfter by mutableStateOf(false)
    /** Port we last asked adbd to keep open (0 = switch off). */
    private var adbPort by mutableStateOf(0)
    /** What `persist.adb.tcp.port` actually says right now, or null. */
    private var adbPortLive by mutableStateOf<String?>(null)
    /**
     * Rendered label, computed in [refresh] rather than in the composable:
     * reading a system property on every recomposition would be a JNI call per
     * frame, and this string changes at most once per visit.
     */
    private var adbPortText by mutableStateOf("保持 ADB 端口: 关（点按开 7272）")
    /** Cached so the StatusChip does not call into Shizuku on every recomposition. */
    private var shizukuLabel by mutableStateOf("Shizuku: ?")

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Note: FLAG_KEEP_SCREEN_ON is omitted here so MainActivity obeys normal screen sleep limits.
        Cues.warmup(this)   // decode the bundled cue wavs early (async)
        refresh()

        setContent {
            // Non-null while the run is BLOCKED on Shizuku being unusable.  Which
            // status it holds decides both the wording and the button: install
            // (hand off to the phone browser), start the server, or grant.
            var shizukuGate by remember { mutableStateOf<ShizukuStatus?>(null) }
            WearMainScreen(
                onRunNow = {
                    // The PRIMARY entry is the shell branch (Shizuku).
                    // Rationale: the shell domain has Seccomp=0, so W3 does not
                    // exist, and the whole app-domain obstacle course (phantom
                    // process limiter, the multicast route's INTERNET
                    // requirement, BFU background-activity limits,
                    // WRITE_SECURE_SETTINGS) is bypassed.  Measured on this unit
                    // the two branches run the same elf with an identical
                    // `build config` / `startup context` line.
                    //
                    // NEVER fail silently.  status() is false in three different
                    // situations -- manager not installed, server not running,
                    // permission not granted -- and each needs a different next
                    // step, so gate the run and put the right dialog up.
                    val st = ShizukuJailbreak.status(this)
                    if (st == ShizukuStatus.READY) {
                        runViaShizuku(dryRun)
                        openRunActivity()
                    } else {
                        log("route=shizuku blocked: status=$st")
                        // DO NOT go straight to the "go start Shizuku" dialog.
                        // After a soft reboot the server is gone, but a shell
                        // door may already be open: an authorized adb TCP port
                        // (the "keep ADB port" switch) or `su 2000`.  Try those
                        // first -- that is the whole point of AdbTcp -- and only
                        // fall back to the dialog when neither exists.
                        attemptServerRecovery(st) { s -> shizukuGate = s }
                    }
                },
                onArmAndReboot = { armAndReboot() },
                onDisarm = {
                    JailbreakActions.disarm(this)
                    armed = false
                    Notif.cancel(this)
                    log("disarmed")
                },
                onOpenMagisk = { openMagisk() },
                onOpenRunLog = { openRunActivity() },
                onToggleDryRun = {
                    dryRun = !dryRun
                    Jailbreak.setDryRun(this, dryRun)
                    log("dry-run -> $dryRun")
                },
                onToggleProtectBoot = {
                    protectBoot = !protectBoot
                    Jailbreak.setProtectBoot(this, protectBoot)
                    log("protect boot -> $protectBoot")
                },
                onToggleSelinuxRestore = {
                    selinuxRestore = !selinuxRestore
                    Jailbreak.setSelinuxRestore(this, selinuxRestore)
                    log("selinux restore -> $selinuxRestore")
                },
                onToggleWakeScreen = {
                    wakeScreen = !wakeScreen
                    Jailbreak.setWakeScreen(this, wakeScreen)
                    if (wakeScreen) ScreenWake.turnOn(this, 15_000L)
                    log("wake screen -> $wakeScreen")
                },
                onCycleBundle = { cycleBundle() },
                onSelfCheck = { selfCheck() },
                onDumpLog = { dumpPayloadLog() },
                onRunApp = {
                    // THE APP-DOMAIN BUTTON IS NOW DIRTYFRAG.
                    //
                    // It used to start the in-process rt_mutex chain
                    // (AppZygote + Magica), i.e. the entry that prepares the W3
                    // (seccomp) primitive.  That branch has never landed on this
                    // unit and it panics inside rt_mutex_adjust_prio_chain, so
                    // it is no longer wired to anything the user can tap.  The
                    // call is kept, not deleted, because it is the only caller
                    // that exercises W3 and it is the thing to restore if the
                    // app-domain route is ever revisited:
                    //
                    //     JailbreakActions.runNow(this, dryRun)
                    //     openRunActivity()
                    //
                    // What runs now: DirtyFrag (CVE-2026-43284), 6/6 steps, 3/3
                    // on clean boots -- ESP write into a vendor_file page, ko
                    // through the crash_dump bridge, libc++.so hook in init, and
                    // a root child of init that execs the magisk hand-off.  It
                    // belongs in RunActivity, not here: the run screen's log IS
                    // the payload log, and a chain driven from the launch screen
                    // produces logcat and nothing the operator can see.
                    runDirtyFrag()
                },
                onShizukuProbe = { shizukuProbe() },
                onRefreshRoot = { refreshRoot() },
                onSoftReboot = { softRebootNow() },
                onToggleSoftReboot = {
                    softRebootAfter = !softRebootAfter
                    Jailbreak.setSoftRebootAfterRun(this, softRebootAfter)
                    log("soft reboot after run -> $softRebootAfter")
                },
                // One row, one tap: open the port editor.  It used to be
                // "tap applies, long-press edits", which needed a hand-drawn
                // chip (Wear's Chip has no onLongClick) and was undiscoverable
                // anyway -- a hidden long-press is not an interaction, it is a
                // rumour.
                onEditAdbPort = { showAdbPortDialog() },
                adbPortLabel = adbPortText,
                onToggleAutoRetry = {
                    val on = Jailbreak.retryBudget(this) > 0
                    Jailbreak.setRetryBudget(this, if (on) 0 else RETRY_BUDGET_DEFAULT)
                    log("auto retry -> ${!on} (budget ${if (on) 0 else RETRY_BUDGET_DEFAULT})")
                },
                shizukuLabel = shizukuLabel,
                getBundleLabel = { bundlestr?.let { MagiskBundles.label(it) } ?: "默认" }
            )
            shizukuGate?.let { st ->
                ShizukuGateDialog(
                    status = st,
                    onDismiss = { shizukuGate = null },
                    onPrimary = {
                        when (st) {
                            // No manager on the watch -> hand off to the phone's
                            // browser, which is the only place the APK is useful.
                            ShizukuStatus.NOT_INSTALLED ->
                                ShizukuJailbreak.openDownloadPage(this)
                            else -> ShizukuJailbreak.openManager(this)
                        }
                        shizukuGate = null
                    },
                    onRecheck = {
                        val now = ShizukuJailbreak.status(this)
                        if (now == ShizukuStatus.READY) {
                            shizukuGate = null
                            runViaShizuku(dryRun)
                            openRunActivity()
                        } else {
                            shizukuGate = now
                        }
                    }
                )
            }
        }

        handleIntentExtras(intent?.extras)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntentExtras(intent.extras)
    }

    override fun onStart() {
        super.onStart()
        JailbreakState.start("main", this)
        refresh()
    }

    override fun onStop() {
        JailbreakState.stop("main")
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        refresh()
    }

    /**
     * Start the DirtyFrag chain in [RunActivity] (`route=df`).
     *
     * One shot per boot: the payload's /dev/df mutex is O_EXCL, so a second tap
     * after a run does nothing until the watch is rebooted.  That is a property
     * of the chain, not of this button -- and it is why the button carries no
     * "retry" affordance.
     */
    private fun runDirtyFrag() {
        val i = Intent(this, RunActivity::class.java)
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        i.putExtra("autorun", true)
        i.putExtra("route", "df")
        startActivity(i)
    }

    private fun openRunActivity() {
        val i = Intent(this, RunActivity::class.java)
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(i)
    }

    private fun handleIntentExtras(b: Bundle?) {
        if (b == null) return
        // Absent extra = keep the stored override.  See RunActivity: clearing on
        // every fire silently dropped GHOSTLOCK_CORE=3.
        if (b.containsKey("runner_env")) {
            val env = b.getString("runner_env")
            Jailbreak.setRunnerEnvOverrides(this, env)
        }
        if (b.getBoolean("selfcheck", false)) selfCheck()
        // DirtyFrag primitive probe (CVE-2026-43284), no UI:
        //   am start ... --ez dftest true
        if (b.getBoolean("dftest", false)) {
            Thread {
                DirtyFrag.readable()
                val r = DirtyFrag.probe(this)
                runOnUiThread { log(r) }
            }.start()
        }
        // One command through the adb channel, so the door can be proven
        // without tapping anything:
        //   am start ... --es adbshell "getprop ro.build.version.release"
        b.getString("adbshell")?.let { cmd ->
            Thread {
                val out = AdbTcp.shell(this, cmd, 8000)
                runOnUiThread { log("adb shell[$cmd] -> ${out ?: "(no channel)"}") }
            }.start()
        }
        // Scriptable authorisation, so this does not depend on hitting a button
        // on a round screen:  am start ... --ez adbauth true
        if (b.getBoolean("adbauth", false)) {
            authorizeAdb(Jailbreak.adbTcpPort(this).takeIf { it in 1..65535 } ?: Jailbreak.ADB_TCP_PORT_DEFAULT)
        }
        if (b.getBoolean("dumplog", false)) {
            dumpPayloadLog()
            return
        }
        if (b.getBoolean("arm", false)) {
            Jailbreak.setArmed(this, true)
            armed = true
            log("armed by intent: next boot will jailbreak (BFU)")
            Notif.post(this, "已武装：下次开机自动越狱", fullScreen = false)
        }
        if (b.getBoolean("disarm", false)) {
            JailbreakActions.disarm(this)
            armed = false
            Notif.cancel(this)
            log("disarmed by intent")
        }
        // Master switch for the sound/vibration cues.  Exposed as an extra so an
        // unattended/bench run can silence the watch without touching it:
        //   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez cues false
        if (b.containsKey("cues")) {
            val v = b.getBoolean("cues", true)
            Jailbreak.setCuesEnabled(this, v)
            log("cues -> $v (by intent)")
        }
        // Master switch for the "屏幕常亮" (keep-screen-on) behaviour.  Same
        // shape as `cues`, so an unattended/bench run can stop the watch from
        // keeping its display lit without touching the screen:
        //   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez wake_screen false
        if (b.containsKey("wake_screen")) {
            val v = b.getBoolean("wake_screen", true)
            Jailbreak.setWakeScreen(this, v)
            wakeScreen = v
            log("wake_screen -> $v (by intent)")
        }
        // Cross-boot retry budget.  The exploit is a per-boot lottery whose
        // misses end in a kernel panic (a reboot, not a reportable failure), so
        // "reliable" can only mean "succeeds within N boots".  This extra sets
        // that N without touching the watch:
        //   adb shell am start -n io.github.ghostlock.dace/.MainActivity --ei retry_budget 30
        if (b.containsKey("retry_budget")) {
            val v = b.getInt("retry_budget", 0)
            Jailbreak.setRetryBudget(this, v)
            log("retry_budget -> $v (by intent)")
        }
        if (b.containsKey("min_battery")) {
            val v = b.getInt("min_battery", 30)
            Jailbreak.setMinBattery(this, v)
            log("min_battery -> $v (by intent)")
        }
        if (b.containsKey("dryrun")) {
            val v = b.getBoolean("dryrun", false)
            Jailbreak.setDryRun(this, v)
            dryRun = v
            log("dry-run -> $v (by intent)")
            if (v) {
                runDryNow()
                return
            }
        }
        if (b.getBoolean("waketest", false)) {
            wakeTest()
            return
        }
        if (!b.getBoolean("autorun", false)) return
        val mode = b.getString("mode") ?: "w1"
        // route = shizuku (DEFAULT, shell domain) | app (legacy AppZygote+Magica) | auto
        // The default flipped to the shell branch on 2026-10-06: it is the branch
        // this device actually runs, and it needs no W3.
        val route = b.getString("route") ?: "shizuku"
        val useShizuku = route != "app" &&
            (route == "shizuku" || ShizukuJailbreak.status() == ShizukuStatus.READY)
        log("autorun: mode=$mode route=$route -> ${if (useShizuku) "shizuku" else "app"}")
        if (useShizuku) runViaShizuku(dryRun) else JailbreakActions.runNow(this, dryRun)
        openRunActivity()
    }

    /**
     * The shell-domain run.  Same payload, same recipe, only the executor differs:
     * Shizuku's UserService is uid 2000 in the shell domain, where there is no
     * seccomp filter, so W3 does not exist and the whole app-domain obstacle
     * course (phantom processes, INTERNET, BFU activity) is bypassed.
     */
    private fun runViaShizuku(dry: Boolean) {
        val st = ShizukuJailbreak.status()
        log("route=shizuku status=$st")
        log("shizuku: ${ShizukuJailbreak.payloadHint(this)}")
        if (st == ShizukuStatus.PERMISSION_REQUIRED) ShizukuJailbreak.requestPermission()
        if (!ShizukuJailbreak.launch(this, dry)) log("a Shizuku run is already in flight")
    }

    private fun shizukuProbe() {
        log("shizuku: ${ShizukuJailbreak.describe(this)}")
        shizukuLabel = ShizukuJailbreak.label()
        if (ShizukuJailbreak.status() == ShizukuStatus.PERMISSION_REQUIRED) {
            ShizukuJailbreak.requestPermission()
        }
    }

    private fun log(s: String) {
        android.util.Log.i(TAG, s)
    }

    private fun refresh() {
        // SELinux is read through [Selinux], the single authority -- the local
        // copy that used to live here came from NativeBridge while the UI read a
        // different one, and only one of the two knew how to infer ENFORCING from
        // a refused read (see Selinux.kt).  Nothing renders this field any more;
        // the screen shows uiState.selinux, which JailbreakState fills from the
        // same authority.
        armed = Jailbreak.armed(this)
        selinuxRestore = Jailbreak.selinuxRestore(this)
        protectBoot = Jailbreak.protectBoot(this)
        dryRun = Jailbreak.dryRun(this)
        wakeScreen = Jailbreak.wakeScreen(this)
        bundlestr = Jailbreak.bundle(this) ?: MagiskBundles.resolve(this)
        shizukuLabel = ShizukuJailbreak.label()
        val st = readStatus()
        stage = st["stage"] ?: Jailbreak.stage(this)
        result = st["result"] ?: Jailbreak.result(this)
        softRebootAfter = Jailbreak.softRebootAfterRun(this)
        adbPort = Jailbreak.adbTcpPort(this)
        // The PREF is what we asked for; the PROPERTY is what is true.  A
        // reboot, a manual `setprop`, or a failed apply all show up here and
        // nowhere else -- so never render the pref alone.
        adbPortLive = AdbTcp.prop("persist.adb.tcp.port")
        adbPortText = formatAdbPort(adbPort, adbPortLive)
        // Cheap (file-only) probe, safe on the main thread.  The screen renders
        // the richer state from JailbreakState, which polls the same ladder --
        // including the LIVE rung -- in the background.
        jailbroken = RootProbe.probe(this).rooted
    }

    private fun readStatus(): Map<String, String> = try {
        val f = ExploitService.statusFile(this)
        if (f.isFile) ExploitService.readStatusMap(f) else emptyMap()
    } catch (_: Throwable) {
        emptyMap()
    }

    private fun armAndReboot() {
        val ok = JailbreakActions.armAndReboot(this)
        armed = true
        val what = if (dryRun) "试跑" else "越狱"
        log("armed ($what): reboot requested -> $ok")
        ScreenWake.turnOn(this, 15_000L)
        Notif.post(this, "已武装：下次开机自动$what", fullScreen = false)
        if (!ok) {
            log("cannot reboot via OS -- please restart the watch manually")
        }
    }

    private fun wakeTest() {
        ScreenWake.turnOn(this, 20_000L)
        log("waketest: ScreenWake.turnOn(20s)")
    }

    /**
     * Measured ("live") root probe, on a background thread because it runs a
     * command.  This is what makes the status chip honest: it asks the kernel
     * what uid the command ran as instead of re-reading a file we wrote.
     */
    private fun refreshRoot() {
        log("root probe: asking the channel …")
        Thread {
            val r = RootProbe.probe(this, live = true)
            runOnUiThread {
                jailbroken = r.rooted
                log("root probe: ${r.state} -- ${r.evidence}")
                Notif.post(
                    this,
                    "root 探测: ${if (r.rooted) "已越狱" else r.state.name.lowercase()} (${r.evidence})",
                    fullScreen = false,
                )
            }
        }.start()
    }

    /**
     * SOFT REBOOT: restart the framework, keep the kernel root.
     *
     * Refuses when no channel answers, because "restarting to keep a root that
     * is not there" would just lose the current state for nothing.
     */
    private fun softRebootNow() {
        // `su` FIRST.  After a handoff the payload's file channel is already gone
        // (the payload exits rc=0 at the end of the run) while `su` stays, and
        // RootProbe can also report not-rooted for a session that is fine.  The
        // old guard was `!probe.rooted -> refuse`, so the button did nothing at
        // exactly the moment it was useful.
        val suLive = JailbreakActions.suExec("id -u", 3_000)?.trim()?.toIntOrNull() == 0
        if (!suLive && !RootProbe.probe(this).rooted) {
            log("soft reboot refused: neither su nor the root channel answers")
            Notif.post(this, "软重启已取消：没有可用的 root（su 与通道都无应答）", fullScreen = false)
            return
        }
        log("soft reboot requested (restarts zygote, keeps the kernel root)")
        Notif.post(this, "软重启中… 框架重起，root 保留", fullScreen = false)
        Thread {
            val ok = JailbreakActions.softReboot(this)
            runOnUiThread { log("soft reboot: command accepted=$ok") }
        }.start()
    }

    /**
     * Bring the Shizuku server back WITHOUT a PC, then continue the run.
     *
     * This is the "扫一遍是否有已知 adb 端口，如有则直接使用" path, and it is the
     * only thing that makes a one-tap run survive a soft reboot: `ctl.restart
     * zygote` kills the uid-2000 server, and until now the button could only
     * hand the user a dialog telling them to go find adb.
     *
     * The transports, in the order [AdbTcp.startShizukuServer] tries them: an
     * ALREADY-AUTHORIZED adb TCP port, then `su 2000` (Magisk's su can drop to
     * an arbitrary uid; the starter must not run as root).  Neither opens a
     * dialog: the "Allow USB debugging?" prompt is only ever raised from the
     * explicit 授权本机 action in the port editor, because it needs the user
     * looking at the watch.
     *
     * Gives up into [onGiveUp] with the status as it stands, so the caller can
     * show the right dialog (not installed / needs permission / still down).
     */
    private fun attemptServerRecovery(initial: ShizukuStatus, onGiveUp: (ShizukuStatus) -> Unit) {
        // These two cannot be fixed by starting a server: nothing is installed,
        // or a server IS running and only the permission is missing.
        if (initial == ShizukuStatus.NOT_INSTALLED || initial == ShizukuStatus.PERMISSION_REQUIRED) {
            onGiveUp(initial)
            return
        }
        log("shizuku 未运行：先找已有的 shell 门（adb 端口 / su 2000）")
        Notif.post(this, "正在尝试用已有 ADB 端口或 root 启动 Shizuku…", fullScreen = false)
        Thread {
            val via = runCatching { AdbTcp.startShizukuServer(this) }.getOrNull()
            // The binder is pushed after the server comes up, so poll briefly.
            var now = ShizukuJailbreak.status()
            var waited = 0L
            while (now != ShizukuStatus.READY && waited < 8_000L) {
                Thread.sleep(500); waited += 500
                now = ShizukuJailbreak.status()
            }
            runOnUiThread {
                log("server recovery: via=${via ?: "-"} status=$now waited=${waited}ms")
                if (now == ShizukuStatus.READY) {
                    Notif.post(this, "Shizuku 已就绪（via ${via ?: "?"}），继续越狱", fullScreen = false)
                    runViaShizuku(dryRun)
                    openRunActivity()
                } else {
                    Notif.post(
                        this,
                        "无法自动启动 Shizuku（${via ?: "无可用的 adb 端口 / su"}）",
                        fullScreen = false,
                    )
                    onGiveUp(now)
                }
            }
        }.start()
    }

    /**
     * The port editor, as a plain platform dialog.
     *
     * No Compose here on purpose.  The three Compose versions before this one
     * were all worse for a circular watch: an AndroidView inside a Compose
     * Dialog, a hand-drawn chip, a row of buttons that the round mask ate.  A
     * framework Dialog with a vertical LinearLayout is the boring thing that
     * works: everything centred, every button match_parent, and -- this is the
     * part I kept getting wrong -- NO fixed height anywhere.  The content sits
     * in a ScrollView that fills the screen, so it scrolls instead of being
     * cropped when it is taller than the display, on any device.
     */
    private fun showAdbPortDialog() {
        val d = android.app.Dialog(this)
        d.requestWindowFeature(android.view.Window.FEATURE_NO_TITLE)

        val density = resources.displayMetrics.density
        fun dp(v: Int) = (v * density).toInt()
        val MP = ViewGroup.LayoutParams.MATCH_PARENT
        val WC = ViewGroup.LayoutParams.WRAP_CONTENT

        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(16), dp(8), dp(16), dp(8))
        }

        content.addView(TextView(this).apply {
            text = "ADB TCP 端口"
            textSize = 15f
            setTextColor(android.graphics.Color.WHITE)
            gravity = Gravity.CENTER
        }, LinearLayout.LayoutParams(MP, WC))

        content.addView(TextView(this).apply {
            text = "当前属性: ${adbPortLive ?: "未设置"}"
            textSize = 10f
            setTextColor(0xFFAAAAAA.toInt())
            gravity = Gravity.CENTER
        }, LinearLayout.LayoutParams(MP, WC))

        val input = EditText(this).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            setSingleLine(true)
            setText((if (adbPort > 0) adbPort else Jailbreak.ADB_TCP_PORT_DEFAULT).toString())
            setSelection(text.length)
            textSize = 18f
            setTextColor(android.graphics.Color.WHITE)
            gravity = Gravity.CENTER
        }
        content.addView(input, LinearLayout.LayoutParams(MP, WC))

        fun port(): Int? = input.text.toString().toIntOrNull()?.takeIf { it in 1..65535 }

        fun addButton(label: String, onClick: () -> Unit) {
            content.addView(Button(this).apply {
                text = label
                textSize = 13f
                isAllCaps = false
                setOnClickListener { onClick() }
            }, LinearLayout.LayoutParams(MP, WC).apply { topMargin = dp(4) })
        }

        addButton("应用") {
            port()?.let { p ->
                d.dismiss()
                applyAdbPort(p)
            }
        }
        addButton("授权本机") {
            port()?.let { p ->
                d.dismiss()
                authorizeAdb(p)
            }
        }
        addButton("清除设置") {
            d.dismiss()
            applyAdbPort(0)
        }
        addButton("取消") { d.dismiss() }

        // fillViewport + a centred wrapper keeps the block vertically centred
        // when it is short, and lets the ScrollView scroll it when it is tall.
        // Nothing here measures the screen.
        val wrapper = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            addView(content, LinearLayout.LayoutParams(MP, WC))
        }
        val scroll = ScrollView(this).apply {
            isFillViewport = true
            addView(wrapper, ViewGroup.LayoutParams(MP, WC))
        }
        d.setContentView(scroll)
        d.window?.apply {
            setBackgroundDrawable(ColorDrawable(android.graphics.Color.BLACK))
            setLayout(MP, MP)
        }
        d.show()
    }

    /**
     * Apply the "keep the ADB port open" switch.
     *
     * WHAT IT DOES (and why all three setprops): `persist.adb.tcp.port` is the
     * one that survives a reboot, `service.adb.tcp.port` is the one the running
     * adbd reads, and `ctl.restart adbd` is what makes it take effect NOW
     * instead of at the next boot.  The restart drops the current adb
     * connection for a second or two -- inherent, and the price of the switch
     * being useful at all.
     *
     * WHY IT BELONGS UNDER THE SOFT REBOOT: `ctl.restart zygote` kills the
     * Shizuku server (uid 2000) but not adbd.  With this port open, the next run
     * can start that server itself over TCP (see [AdbTcp]) without a PC.
     */
    private fun applyAdbPort(port: Int) {
        val p = if (port in 1..65535) port else 0
        Jailbreak.setAdbTcpPort(this, p)
        adbPort = p
        log("adb tcp port -> ${if (p > 0) p else "unset"}")
        Notif.post(
            this,
            if (p > 0) "正在写入 ADB 端口 $p（下次开机生效，不重启 adbd）" else "正在关闭 ADB 端口",
            fullScreen = false,
        )
        Thread {
            val out = AdbTcp.setPort(this, if (p > 0) p else null)
            val live = AdbTcp.prop("persist.adb.tcp.port")
            // Re-probe: a fresh port only becomes usable after adbd is back up.
            val scanned = runCatching { AdbTcp.probe(this, force = true) }.getOrDefault(emptyList())
            runOnUiThread {
                adbPortLive = live
                adbPortText = formatAdbPort(adbPort, live)
                val tail = out?.trim()?.lines()?.lastOrNull { it.isNotBlank() }?.take(60)
                val scan = if (scanned.isEmpty()) "无监听端口"
                else scanned.joinToString(", ") { "${it.port}=${it.state}" }
                log("adb port apply: live=${live ?: "(unset)"} out=${tail ?: "-"} scan=$scan")
                toast(if (out == null) "端口写入失败" else "端口已写入 ${live ?: p}")
                Notif.post(
                    this,
                    if (p > 0) "ADB 端口 $p：${live ?: "未生效"}  ($scan)"
                    else "ADB 端口已关闭",
                    fullScreen = false,
                )
            }
        }.start()
    }

    /** One line for the switch, honest about what is actually configured. */
    private fun formatAdbPort(port: Int, live: String?): String = when {
        live != null -> "ADB 端口: $live（保持打开）"
        port > 0 -> "ADB 端口: $port（未生效）"
        else -> "保持 ADB 端口: 关（点按开 7272）"
    }

    /** One short line on screen.  Every action gets one; silence is not feedback. */
    private fun toast(s: String) {
        runOnUiThread { android.widget.Toast.makeText(this, s, android.widget.Toast.LENGTH_SHORT).show() }
    }

    /**
     * Ask adbd to accept THIS app's key, which raises the watch's own
     * "Allow USB debugging?" dialog.  Only reachable from an explicit tap --
     * [AdbTcp.probe] never offers a key on its own.
     */
    private fun authorizeAdb(port: Int) {
        log("adb authorize :$port -- asking the system for the prompt")
        Thread {
            // The ONLY legitimate path: ask adbd, let the system draw its own
            // "allow" dialog, and let AdbDebuggingManager persist whatever the
            // user approves.  Writing adb_keys ourselves is off limits -- a bad
            // line there makes adbd reject every key on the next start.
            val ok = AdbTcp.authorize(this, port)
            runOnUiThread {
                log("adb authorize :$port -> $ok")
                // Result only: a toast per intermediate step is noise.
                toast(if (ok) "ADB 授权成功" else "ADB 授权失败")
            }
        }.start()
    }

    private fun runDryNow() {
        Jailbreak.setDryRun(this, true)
        dryRun = true
        if (Jailbreak.wakeScreen(this)) ScreenWake.turnOn(this)
        Notif.post(this, "GhostLock 试跑开始（不写内核）", fullScreen = true)
        log("dry-run: starting now via the shell branch")
        // Same entry as the primary button: the dry run belongs to the branch the
        // device actually uses.  (This used to call JailbreakActions.runNow, i.e.
        // the app domain, which is why `--ez dryrun true` silently tested W3's
        // branch instead of the shell one.)
        runViaShizuku(true)
        openRunActivity()
    }

    private fun openMagisk() {
        JailbreakActions.openMagisk(this)
    }

    private fun cycleBundle() {
        val src = MagiskBundles.sources(this)
        if (src.isEmpty()) {
            log("no magisk source available")
            return
        }
        val cur = bundlestr
        val next = if (cur == null || !src.contains(cur)) src.first()
        else src[(src.indexOf(cur) + 1) % src.size]
        Jailbreak.setBundle(this, next)
        bundlestr = next
        log("magisk source -> ${MagiskBundles.label(next)}")
    }

    private fun dumpPayloadLog() {
        val f = ExploitService.payloadLogFile(this)
        if (!f.isFile) {
            val listing = f.parentFile?.listFiles()
                ?.joinToString(", ") { "${it.name}(${it.length()}B)" } ?: "<no dir>"
            android.util.Log.i(TAG, "payload-log: no file at ${f.path}; dir: $listing")
            return
        }
        val lines = runCatching { f.readLines() }.getOrDefault(emptyList())
        android.util.Log.i(TAG, "payload-log: ${lines.size} lines")
        for (l in lines) {
            android.util.Log.i(TAG, "PL| " + l.take(900))
        }
    }

    private fun selfCheck() {
        val installed = MagiskBundles.installedMagisk(this)
        val src = MagiskBundles.resolve(this)
        log("self-check: armed=${Jailbreak.armed(this)} dryRun=${Jailbreak.dryRun(this)}")
        log("self-check: installedMagisk=${installed ?: "-"} source=${src ?: "none"}")
        val recipe = Jailbreak.recipe(this)
        log("self-check: recipe keys=${recipe.size}")
        val su = ExploitService.suFile(this)
        log("self-check: su=${su.absolutePath} exists=${su.isFile}")
        // The one number that separates "the screen is idle" from "the poller
        // died": read it twice, seconds apart, over adb.
        log("self-check: poll ticks=${JailbreakState.ticks}")
        log(
            "self-check: adb port pref=${Jailbreak.adbTcpPort(this)} " +
                "prop=${AdbTcp.prop("persist.adb.tcp.port") ?: "(unset)"}"
        )
        // The scan costs a socket per candidate port, so it must not run here.
        Thread {
            val ports = runCatching { AdbTcp.probe(this, force = true) }.getOrDefault(emptyList())
            val text = if (ports.isEmpty()) "no listening port"
            else ports.joinToString(", ") { "${it.port}=${it.state}" }
            runOnUiThread { log("self-check: adb scan=$text") }
        }.start()
        log("self-check: ${PhantomProcs.describe(this)}")
    }

    companion object {
        const val EXTRA_SHOW_LOG = "show_log"
        private const val TAG = "GhostLock"

        /**
         * Extra boots the app may spend retrying after a boot whose run never
         * finished (a kernel panic mid-exploit reboots before anything can be
         * reported).  Bounded: see Jailbreak.KEY_RETRY_BUDGET.
         */
        const val RETRY_BUDGET_DEFAULT = 3
    }
}

@Composable
fun WearMainScreen(
    onRunNow: () -> Unit,
    onArmAndReboot: () -> Unit,
    onDisarm: () -> Unit,
    onOpenMagisk: () -> Unit,
    onOpenRunLog: () -> Unit,
    onToggleDryRun: () -> Unit,
    onToggleProtectBoot: () -> Unit,
    onToggleSelinuxRestore: () -> Unit,
    onToggleWakeScreen: () -> Unit,
    onCycleBundle: () -> Unit,
    onSelfCheck: () -> Unit,
    onDumpLog: () -> Unit,
    onRunApp: () -> Unit,
    onShizukuProbe: () -> Unit,
    onRefreshRoot: () -> Unit,
    onSoftReboot: () -> Unit,
    onToggleSoftReboot: () -> Unit,
    onToggleAutoRetry: () -> Unit,
    onEditAdbPort: () -> Unit,
    adbPortLabel: String,
    shizukuLabel: String,
    getBundleLabel: () -> String
) {
    val uiState by JailbreakState.state.collectAsStateWithLifecycle()

    WearMainContent(
        uiState = uiState,
        onRunNow = onRunNow,
        onArmAndReboot = onArmAndReboot,
        onDisarm = onDisarm,
        onOpenMagisk = onOpenMagisk,
        onOpenRunLog = onOpenRunLog,
        onToggleDryRun = onToggleDryRun,
        onToggleProtectBoot = onToggleProtectBoot,
        onToggleSelinuxRestore = onToggleSelinuxRestore,
        onToggleWakeScreen = onToggleWakeScreen,
        onCycleBundle = onCycleBundle,
        onSelfCheck = onSelfCheck,
        onDumpLog = onDumpLog,
        onRunApp = onRunApp,
        onShizukuProbe = onShizukuProbe,
        onRefreshRoot = onRefreshRoot,
        onSoftReboot = onSoftReboot,
        onToggleSoftReboot = onToggleSoftReboot,
        onToggleAutoRetry = onToggleAutoRetry,
        onEditAdbPort = onEditAdbPort,
        adbPortLabel = adbPortLabel,
        shizukuLabel = shizukuLabel,
        getBundleLabel = getBundleLabel
    )
}

@Composable
fun WearMainContent(
    uiState: JailbreakUiState,
    onRunNow: () -> Unit,
    onArmAndReboot: () -> Unit,
    onDisarm: () -> Unit,
    onOpenMagisk: () -> Unit,
    onOpenRunLog: () -> Unit,
    onToggleDryRun: () -> Unit,
    onToggleProtectBoot: () -> Unit,
    onToggleSelinuxRestore: () -> Unit,
    onToggleWakeScreen: () -> Unit,
    onCycleBundle: () -> Unit,
    onSelfCheck: () -> Unit,
    onDumpLog: () -> Unit,
    onRunApp: () -> Unit,
    onShizukuProbe: () -> Unit,
    onRefreshRoot: () -> Unit,
    onSoftReboot: () -> Unit,
    onToggleSoftReboot: () -> Unit,
    onToggleAutoRetry: () -> Unit,
    onEditAdbPort: () -> Unit,
    adbPortLabel: String,
    shizukuLabel: String,
    getBundleLabel: () -> String
) {
    val listState = rememberScalingLazyListState()
    val focusRequester = remember { FocusRequester() }

    // NOTE (Steve, 2026-10-13): a collapsible "诊断/设置" section was tried and
    // REJECTED -- the buttons stay visible on the list, below the primary one.
    // What was actually wrong was the ordering and the wording (and a 20-item
    // wall of internal jargon), not the presence of the controls.

    LaunchedEffect(Unit) {
        focusRequester.requestFocus()
    }

    MaterialTheme {
        Scaffold(
            timeText = { TimeText() },
            positionIndicator = { PositionIndicator(scalingLazyListState = listState) }
        ) {
            ScalingLazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black)
                    .focusRequester(focusRequester)
                    .focusable()
                    .onRotaryScrollEvent { event ->
                        listState.dispatchRawDelta(event.verticalScrollPixels)
                        true
                    },
                state = listState,
                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 24.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                // Header with App Icon and Title
                item(key = "header") {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.Center,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(bottom = 4.dp)
                    ) {
                        Icon(
                            painter = painterResource(R.drawable.ic_security),
                            contentDescription = null,
                            tint = Color(0xFF64B5F6),
                            modifier = Modifier.size(20.dp)
                        )
                        Spacer(modifier = Modifier.width(6.dp))
                        Text(
                            text = "GhostLock",
                            fontSize = 16.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White
                        )
                    }
                }

                // Status Card with Icon inside Title
                item(key = "status_card") {
                    TitleCard(
                        onClick = onOpenRunLog,
                        title = {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                // Exactly three SELinux states, and the chip now shows WHICH
                                // one -- it used to print "?" because the read fails while
                                // enforcing, which is the enforcing signal itself.
                                // Neutral on purpose (Steve, 2026-10-13): colour has
                                // to mean ONE thing on this card, and that thing is
                                // "jailbroken".  The SELinux mode is informational --
                                // permissive is a supported state, and the wire is
                                // only interesting AFTER root, so it must not compete
                                // for attention with the status line.
                                val selColor = Color(0xFF90A4AE)
                                Icon(
                                    painter = painterResource(R.drawable.ic_shield),
                                    contentDescription = null,
                                    tint = selColor,
                                    modifier = Modifier.size(16.dp)
                                )
                                Spacer(modifier = Modifier.width(4.dp))
                                Text(
                                    text = "SELinux: ${Selinux.label(uiState.selinux)}",
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = selColor
                                )
                            }
                        }
                    ) {
                        Column {
                            // THREE states, three words, and no sentence.
                            // The row used to spell out "✓ 已越狱（root 通道可用）"
                            // and "? 未确认（无 root 证据）" -- on a 466 px round
                            // screen that wraps, and "未确认" is not one of the
                            // three answers anyway: it is the absence of an
                            // answer, which is what 异常（原因） is for.
                            // The reason goes INSIDE the parentheses, short.
                            val rootStr = when {
                                uiState.running -> "运行中"
                                uiState.jailbroken -> "已越狱"
                                uiState.rootState == RootProbe.State.NOT_ROOTED -> "未越狱"
                                else -> "异常（${shortRootReason(uiState.rootEvidence)}）"
                            }
                            val rootColor = when {
                                uiState.running -> Color(0xFFFFB74D)
                                uiState.jailbroken -> Color(0xFF66BB6A)
                                uiState.rootState == RootProbe.State.UNKNOWN -> Color(0xFFFFB300)
                                else -> Color.LightGray
                            }
                            Text(
                                text = rootStr,
                                fontSize = 17.sp,
                                fontWeight = FontWeight.Bold,
                                color = rootColor,
                                maxLines = 1
                            )
                        }
                    }
                }

                // Primary Action Button
                item(key = "primary_action") {
                    when {
                        uiState.running -> {
                            Chip(
                                onClick = onOpenRunLog,
                                label = { Text("运行中… 点此看日志", fontSize = 13.sp, fontWeight = FontWeight.Bold) },
                                icon = { Icon(painter = painterResource(R.drawable.ic_refresh), contentDescription = null, modifier = Modifier.size(18.dp)) },
                                colors = ChipDefaults.chipColors(backgroundColor = Color(0xFFF57C00)),
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
                        uiState.jailbroken -> {
                            Chip(
                                onClick = onOpenMagisk,
                                label = { Text("打开 Magisk", fontSize = 13.sp, fontWeight = FontWeight.Bold) },
                                icon = { Icon(painter = painterResource(R.drawable.ic_check), contentDescription = null, modifier = Modifier.size(18.dp)) },
                                colors = ChipDefaults.chipColors(backgroundColor = Color(0xFF388E3C)),
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
                        uiState.armed -> {
                            Chip(
                                onClick = onDisarm,
                                label = { Text("取消（等待重启）", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                                icon = { Icon(painter = painterResource(R.drawable.ic_lock_open), contentDescription = null, modifier = Modifier.size(18.dp)) },
                                colors = ChipDefaults.chipColors(backgroundColor = Color(0xFFD32F2F)),
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
                        else -> {
                            // THE delivery entry is the Shizuku / shell route.
                            //
                            // This used to be onRunApp (the in-process app-domain
                            // branch) with the Shizuku path demoted to an "assist"
                            // chip one row down -- which is backwards: tapping
                            // 一键越狱 started the app-domain payload with no
                            // confirmation, and on this unit that branch has never
                            // landed once (it panics in rt_mutex_adjust_prio_chain).
                            // The shell domain has Seccomp=0, so W3 does not exist
                            // there, and it is the only route that has produced
                            // root here (3-0).
                            //
                            // onRunNow also gates on ShizukuJailbreak.status() and
                            // raises the install/start/grant dialog, so this button
                            // can no longer start anything the user did not intend.
                            val btnText = if (uiState.dryRun) "试跑（不写内核）" else "一键越狱"
                            Chip(
                                onClick = onRunNow,
                                label = { Text(btnText, fontSize = 15.sp, fontWeight = FontWeight.Bold) },
                                icon = { Icon(painter = painterResource(R.drawable.ic_play), contentDescription = null, modifier = Modifier.size(18.dp)) },
                                colors = ChipDefaults.chipColors(backgroundColor = Color(0xFF1976D2)),
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
                    }
                }

                // App-domain action = DirtyFrag (CVE-2026-43284).
                //
                // The label used to read "备用：app 域（需 W3，实验）" and the tap
                // started the in-process rt_mutex chain.  That chain is no longer
                // reachable from the UI (see onRunApp); this row now runs the
                // DirtyFrag route, which needs no W3 because it never enters the
                // app process -- the write happens in the kernel's ESP path and
                // the exec chain goes through crash_dump and init.
                //
                // The label names the domain and the primitive, nothing else.
                // Operational caveats (one run per boot, ~2 minutes end to end,
                // what a failure looks like) belong in README.md, not on a 192 px
                // round screen.
                //
                // And it is HIDDEN when it cannot do anything, which is most of
                // the time:
                //   * already rooted -- the run exists to obtain root, so once
                //     the badge says 已越狱 this chip is a no-op;
                //   * /dev/df exists -- the payload's mutex is O_CREAT|O_EXCL, so
                //     this boot has spent its one shot and a tap would fail
                //     silently.  A dead control is worse than an absent one.
                // It reappears on its own after a reboot, which is the only state
                // in which it can act.
                if (!uiState.jailbroken && !DirtyFrag.usedThisBoot()) {
                    item(key = "app_domain_action") {
                        Chip(
                            onClick = onRunApp,
                            label = { Text("App 域（DirtyFrag）", fontSize = 12.sp) },
                            icon = { Icon(painter = painterResource(R.drawable.ic_play), contentDescription = null, modifier = Modifier.size(18.dp)) },
                            colors = ChipDefaults.secondaryChipColors(),
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                }

                // Secondary Action: Arm & Reboot
                item(key = "arm_reboot_action") {
                    Chip(
                        onClick = onArmAndReboot,
                        label = { Text("开机自动越狱（需重启）", fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_power), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                // ---- Root session ------------------------------------------------
                item(key = "root_section_header") {
                    ListHeader {
                        Text("Root 会话", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.Gray)
                    }
                }

                item(key = "check_root_btn") {
                    Chip(
                        onClick = onRefreshRoot,
                        label = { Text("检查 root 状态", fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_refresh), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                item(key = "soft_reboot_btn") {
                    // Soft reboot: restart zygote + system_server, leave the
                    // KERNEL alone -- so the root session and the payload's
                    // detached listener both survive, which a normal reboot
                    // cannot do.
                    Chip(
                        onClick = onSoftReboot,
                        label = {
                            Text(
                                if (uiState.jailbroken) "软重启（保留 root）" else "软重启（需要 root）",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Bold
                            )
                        },
                        icon = { Icon(painter = painterResource(R.drawable.ic_refresh), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.chipColors(
                            backgroundColor = if (uiState.jailbroken) Color(0xFF00796B) else Color(0xFF546E7A)
                        ),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                item(key = "toggle_soft_reboot") {
                    PrefToggleChip(
                        checked = uiState.softRebootAfterRun,
                        onCheckedChange = { onToggleSoftReboot() },
                        label = { Text("越狱后自动软重启（保留 root）", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_refresh), contentDescription = null, modifier = Modifier.size(18.dp)) },
                    )
                }

                // KEEP THE ADB PORT OPEN.  Sits directly under the soft reboot
                // because that is the pair that matters: `ctl.restart zygote`
                // kills the Shizuku server but leaves adbd running, so a TCP
                // port that is already open is the only way back in without a
                // PC (see AdbTcp).  Plain Wear Chip -- one tap opens the editor.
                item(key = "adb_port_btn") {
                    Chip(
                        onClick = onEditAdbPort,
                        label = { Text(adbPortLabel, fontSize = 12.sp) },
                        icon = {
                            Icon(
                                painter = painterResource(R.drawable.ic_terminal),
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                        },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                item(key = "toggle_auto_retry") {
                    // The residual failure classes end in a kernel panic, which
                    // reboots before the run can report.  With a budget, the next
                    // boot simply tries again -- bounded, and reset on success.
                    PrefToggleChip(
                        checked = uiState.retryBudget > 0,
                        onCheckedChange = { onToggleAutoRetry() },
                        label = { Text("失败自动重试（最多 ${MainActivity.RETRY_BUDGET_DEFAULT} 次开机）", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_refresh), contentDescription = null, modifier = Modifier.size(18.dp)) },
                    )
                }

                // View Log Chip
                item(key = "view_log_btn") {
                    Chip(
                        onClick = onOpenRunLog,
                        label = { Text("查看实时运行日志", fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_terminal), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                // Settings Section
                item(key = "settings_header") {
                    ListHeader {
                        Text("设置项", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.Gray)
                    }
                }

                item(key = "toggle_dry_run") {
                    ToggleChip(
                        checked = uiState.dryRun,
                        onCheckedChange = { onToggleDryRun() },
                        label = { Text("试跑 (不写内核)", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_bug), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        toggleControl = { Switch(checked = uiState.dryRun) },
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                item(key = "toggle_protect_boot") {
                    PrefToggleChip(
                        checked = uiState.protectBoot,
                        onCheckedChange = { onToggleProtectBoot() },
                        label = { Text("保护 Boot 分区", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_shield), contentDescription = null, modifier = Modifier.size(18.dp)) },
                    )
                }

                item(key = "toggle_selinux_restore") {
                    PrefToggleChip(
                        checked = uiState.selinuxRestore,
                        onCheckedChange = { onToggleSelinuxRestore() },
                        label = { Text("越狱后恢复 SELinux 强制模式", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_lock), contentDescription = null, modifier = Modifier.size(18.dp)) },
                    )
                }

                item(key = "toggle_wake_screen") {
                    PrefToggleChip(
                        checked = uiState.wakeScreen,
                        onCheckedChange = { onToggleWakeScreen() },
                        label = { Text("唤醒屏幕", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_sunny), contentDescription = null, modifier = Modifier.size(18.dp)) },
                    )
                }

                // Sound + vibration + notification cues (Jailbreak.KEY_CUES).
                // On by default -- with no adb and no PC they are the only way
                // to follow a run -- but a bench session wants them silent.
                // Off means: no cue sound, no cue vibration, no notification
                // vibration, and the informational/full-screen cards are not
                // posted.  The foreground-service card is Android-mandated and
                // survives, but it switches to the LOW silent channel.
                item(key = "toggle_cues") {
                    val context = LocalContext.current
                    PrefToggleChip(
                        checked = uiState.cuesEnabled,
                        onCheckedChange = {
                            val v = !Jailbreak.cuesEnabled(context)
                            Jailbreak.setCuesEnabled(context, v)
                        },
                        label = { Text("声音 / 振动 / 通知", fontSize = 12.sp) },
                        appIcon = { Icon(painter = painterResource(R.drawable.ic_notifications), contentDescription = null, modifier = Modifier.size(18.dp)) },
                    )
                }

                item(key = "magisk_bundle_btn") {
                    Chip(
                        onClick = onCycleBundle,
                        label = { Text("Magisk 源: ${getBundleLabel()}", fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_folder), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                // ---- Shizuku route (shell domain) -------------------------------
                item(key = "shizuku_header") {
                    ListHeader {
                        Text("Shizuku (shell 域)", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.Gray)
                    }
                }

                item(key = "shizuku_probe_btn") {
                    Chip(
                        onClick = onShizukuProbe,
                        label = { Text(shizukuLabel, fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_android), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                // Diagnostics Section
                item(key = "diag_header") {
                    ListHeader {
                        Text("高级诊断", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.Gray)
                    }
                }

                item(key = "self_check_btn") {
                    Chip(
                        onClick = onSelfCheck,
                        label = { Text("自检 (SelfCheck)", fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_build), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                item(key = "dump_log_btn") {
                    Chip(
                        onClick = onDumpLog,
                        label = { Text("导出日志到 adb", fontSize = 12.sp) },
                        icon = { Icon(painter = painterResource(R.drawable.ic_share), contentDescription = null, modifier = Modifier.size(18.dp)) },
                        colors = ChipDefaults.secondaryChipColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }
            }
        }
    }
}

/**
 * The parenthesised part of the root label -- SHORT on purpose.
 *
 * [RootProbe]'s evidence line is meant for logcat (it is 60-100 characters of
 * which home answered, which rung refused).  Putting that on a 466 px card is
 * what made the row unreadable; the card only has to say WHY it could not give
 * a yes/no, in a word or two.
 */
private fun shortRootReason(evidence: String): String {
    val e = evidence.lowercase()
    return when {
        evidence.isBlank() -> "无证据"
        e.contains("no evidence") -> "无证据"
        e.contains("stale") || e.contains("not from this boot") -> "证据过期"
        e.contains("no answer") || e.contains("timeout") || e.contains("timed out") -> "无应答"
        e.contains("permission") || e.contains("denied") || e.contains("eacces") -> "被拒绝"
        e.contains("not root") -> "通道非 root"
        else -> evidence.substringBefore(';').substringBefore(',').trim().take(8)
    }
}

@Preview(device = "id:wearos_large_round", showSystemUi = true)
@Composable
fun WearMainScreenPreview() {
    WearMainContent(
        uiState = JailbreakUiState(
            armed = false,
            running = false,
            stage = "ready",
            selinux = SelinuxMode.PERMISSIVE,
            jailbroken = true,
            rootState = RootProbe.State.ROOTED,
            rootEvidence = "live: uid=0(root) gid=0(root)",
            result = "Root OK"
        ),
        onRunNow = {},
        onArmAndReboot = {},
        onDisarm = {},
        onOpenMagisk = {},
        onOpenRunLog = {},
        onToggleDryRun = {},
        onToggleProtectBoot = {},
        onToggleSelinuxRestore = {},
        onToggleWakeScreen = {},
        onCycleBundle = {},
        onSelfCheck = {},
        onDumpLog = {},
        onRunApp = {},
        onShizukuProbe = {},
        onRefreshRoot = {},
        onSoftReboot = {},
        onToggleSoftReboot = {},
        onToggleAutoRetry = {},
        onEditAdbPort = {},
        adbPortLabel = "ADB 端口: 7272（保持打开）",
        shizukuLabel = "Shizuku: 就绪 (shell)",
        getBundleLabel = { "Magisk 30.7" }
    )
}

/**
 * A ToggleChip driven purely by Compose state.
 */
@Composable
private fun PrefToggleChip(
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    label: @Composable RowScope.() -> Unit,
    appIcon: @Composable BoxScope.() -> Unit,
) {
    ToggleChip(
        checked = checked,
        onCheckedChange = onCheckedChange,
        label = label,
        appIcon = appIcon,
        toggleControl = { Switch(checked = checked) },
        modifier = Modifier.fillMaxWidth(),
    )
}

/**
 * The gate in front of the jailbreak button.
 *
 * The button used to call ShizukuJailbreak.launch() unconditionally, and launch()
 * returns false (silently, one log line) whenever Shizuku is not usable.  From
 * the user's side that is a dead button: nothing happens, no reason is given, and
 * there is no way forward.  This dialog replaces that with the one action that
 * actually resolves each state.
 *
 * On Wear OS an ACTION_VIEW with no browser present is handed off to the paired
 * phone, so "download Shizuku" opens the page in the PHONE's browser -- which is
 * where an APK can actually be installed and where the wireless-debugging
 * instructions are usable.
 */
@Composable
private fun ShizukuGateDialog(
    status: ShizukuStatus,
    onDismiss: () -> Unit,
    onPrimary: () -> Unit,
    onRecheck: () -> Unit,
) {
    val title = when (status) {
        ShizukuStatus.NOT_INSTALLED -> "Shizuku 未安装"
        ShizukuStatus.NOT_RUNNING -> "Shizuku 未运行"
        ShizukuStatus.PERMISSION_REQUIRED -> "Shizuku 需要授权"
        ShizukuStatus.READY -> "Shizuku 就绪"
    }
    val body = when (status) {
        ShizukuStatus.NOT_INSTALLED ->
            "越狱走 Shizuku（shell 域），手表上装不了它。点「去下载」会在手机上打开下载页；" +
                "装好后在手机 Shizuku 里用「无线调试」启动服务，再回来点重试。"
        ShizukuStatus.NOT_RUNNING ->
            "Shizuku 已安装但服务没在跑。点「打开 Shizuku」，在应用里启动服务" +
                "（无线调试或 root），然后回来点重试。"
        ShizukuStatus.PERMISSION_REQUIRED ->
            "Shizuku 在跑，但本应用还没被授权。点「打开 Shizuku」，在弹出的授权框里允许，再回来点重试。"
        ShizukuStatus.READY -> ""
    }
    Dialog(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .background(Color.Black)
                .padding(10.dp)
                .fillMaxWidth(),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(title, fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
            Text(
                text = body,
                modifier = Modifier.fillMaxWidth(),
                fontSize = 12.sp,
                color = Color(0xFFCCCCCC),
            )
            Chip(
                onClick = onPrimary,
                label = {
                    Text(
                        if (status == ShizukuStatus.NOT_INSTALLED) "去下载"
                        else "打开 Shizuku",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Bold,
                    )
                },
                colors = ChipDefaults.chipColors(backgroundColor = Color(0xFF1976D2)),
                modifier = Modifier.fillMaxWidth(),
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Chip(
                    onClick = onRecheck,
                    label = { Text("重试", fontSize = 12.sp) },
                    modifier = Modifier.weight(1f),
                )
                Chip(
                    onClick = onDismiss,
                    label = { Text("取消", fontSize = 12.sp) },
                    modifier = Modifier.weight(1f),
                )
            }
        }
    }
}

