package io.github.ghostlock.dace

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.rotary.onRotaryScrollEvent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.material.ButtonDefaults
import androidx.wear.compose.material.CompactButton
import androidx.wear.compose.material.Icon
import androidx.wear.compose.material.MaterialTheme
import androidx.wear.compose.material.Scaffold
import androidx.wear.compose.material.Text
import androidx.wear.compose.material.TimeText
import io.github.ghostlock.dace.shizuku.ShizukuStatus
import kotlinx.coroutines.delay

/**
 * A screen that (a) can actually come up at BFU and (b) shows the run's log while
 * it happens, rewritten using Wear OS Jetpack Compose.
 *
 * Requirements & Constraints:
 * 1. Must support BFU display (manifest attributes + setShowWhenLocked/setTurnScreenOn).
 * 2. Driven purely by JailbreakUiState and JailbreakActions.
 * 3. Extras contract retained:
 *      --ez autorun true
 *      --ez dryrun  true
 */
class RunActivity : ComponentActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Show on top of keyguard / lock screen even when locked
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        }
        // Window flags for the RUN SCREEN.
        //
        // NOTE: FLAG_KEEP_SCREEN_ON is deliberately NOT set here.  It used to be,
        // "for the whole run" -- but RunActivity is singleTask and never finishes,
        // so the window held the display on for the rest of the boot: after a run
        // ended the watch stopped auto-sleeping entirely (reported 2026-10-13
        // 15:00).  The flag is now added/cleared from the composable, driven by
        // uiState.running, so it is only held while a run is actually in flight.
        @Suppress("DEPRECATION")
        window.addFlags(
            android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
            android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
            android.view.WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD
        )

        Cues.warmup(this)   // decode the bundled cue wavs early (async)

        setContent {
            WearRunScreen()
        }

        Log.i("GhostLock", "RunActivity.onCreate")
        maybeAutorun(intent)
    }

    /**
     * RunActivity is `singleTask`, so a second `am start` is delivered to
     * onNewIntent -- not onCreate.  Without this override the intent-driven run
     * silently does nothing (measured 2026-10-05 23:15: adb reported "Activity
     * not started, intent has been delivered to currently running top-most
     * instance" and the payload never ran).
     */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        maybeAutorun(intent)
    }

    private companion object {
        /** Routes that have already started a run in this process.  See maybeAutorun. */
        val firedRoutes = java.util.Collections.synchronizedSet(HashSet<String>())
    }

    private fun maybeAutorun(intent: Intent?) {
        Log.i("GhostLock", "autorun? intent=$intent autorun=${intent?.getBooleanExtra("autorun", false)} route=${intent?.getStringExtra("route")}")
        if (intent?.getBooleanExtra("autorun", false) != true) return

        // ONE AUTORUN PER ROUTE PER PROCESS.
        //
        // This function is called from BOTH onCreate and onNewIntent, because the
        // activity is launchMode=singleTask-ish for Wear: starting it while it
        // already exists delivers the intent again instead of creating it, and a
        // configuration change re-runs onCreate with the same extras.  Neither is
        // a user action, and both used to start a second chain.
        //
        // Measured 2026-11-06 02:47, one tap: two complete runChain sequences.
        // The second one re-patched libc++.so after the first had already restored
        // it, then correctly refused to restore (its own end mark could never
        // arrive -- /dev/df already existed, so the payload could not run again)
        // and left a live hook in a system library.
        val key = intent.getStringExtra("route") ?: "shizuku"
        if (!firedRoutes.add(key)) {
            Log.i("GhostLock", "autorun: route=$key already fired in this process, ignoring")
            return
        }
        // Runtime recipe override, same contract as MainActivity: lets a run be
        // reconfigured (e.g. GHOSTLOCK_ROUTE=tcp) without rebuilding.  The
        // Shizuku route needs this too -- multicast is the offsets-driven default
        // and it is the one route upstream forbids retrying a missed W1 on.
        // An ABSENT extra means "keep what is stored".  Clearing on every fire
        // (the old `else -> setRunnerEnvOverrides(this, null)`) silently dropped
        // the persisted GHOSTLOCK_CORE=3 on every launch that did not repeat it,
        // so a clean-boot round ran the payload's default main=0 without saying
        // so.  Pass an empty string to clear deliberately.
        if (intent.hasExtra("runner_env")) {
            val env = intent.getStringExtra("runner_env")
            Jailbreak.setRunnerEnvOverrides(this, env)
        }
        val dry = intent.getBooleanExtra("dryrun", false)
        // route = shizuku (DEFAULT, shell domain) | app (legacy AppZygote+Magica) | auto
        // Default flipped to the shell branch on 2026-10-06 (same reason as
        // MainActivity: this device runs that branch, and it needs no W3).
        val route = intent.getStringExtra("route") ?: "shizuku"
        // route=df     the DirtyFrag chain (app domain, no Shizuku, no root)
        // route=dfprobe  read-only: is the module still in the carrier's page cache?
        // route=dfscript pre-flight only: write the hand-off script + `sh -n` it
        // route=dfrestore put libc++.so + crash_dump32 back, run nothing
        //
        // It belongs HERE and not in MainActivity: the run screen's log is the
        // payload log file, so a chain driven from the launch screen produces
        // logcat and nothing the operator can see.  Measured 2026-11-05 -- the
        // whole first sequence had to be read back with adb logcat.
        if (route == "df" || route == "dfprobe" || route == "dfscript" || route == "dfrestore") {
            Thread {
                val sink: (String) -> Unit = { line ->
                    Log.i("GhostLock", line)
                    runCatching {
                        ExploitService.payloadLogFile(this).appendText(line + "\n")
                    }
                }
                when (route) {
                    "dfprobe" -> sink(DirtyFrag.bridgeRead(this))
                    "dfscript" -> sink(DirtyFrag.prepareScript(this))
                    // Recovery: put libc++.so and crash_dump32 back without running
                    // anything.  Needed because a chain that could not finish leaves
                    // the hook live on purpose (see runChain's restore condition),
                    // and the only other way to clear it is a reboot.
                    "dfrestore" -> sink(DirtyFrag.restorePatches(this))
                    else -> DirtyFrag.runChain(this, sink)
                }
            }.start()
            return
        }
        val useShizuku = route != "app" &&
            (route == "shizuku" || ShizukuJailbreak.status() == ShizukuStatus.READY)
        if (useShizuku) ShizukuJailbreak.launch(this, dry)
        else JailbreakActions.runNow(this, dry)
    }

    override fun onStart() {
        super.onStart()
        JailbreakState.start("run", this)
    }

    override fun onStop() {
        JailbreakState.stop("run")
        super.onStop()
    }
}

/**
 * Three dots that blink in sequence while [active].
 *
 * A plain coroutine + state flip, not an animation API: when the UI thread
 * freezes (panic, deadlock) the coroutine stops and the dots stop, which is the
 * only in-screen proof that the process is still alive.  It lives inside the
 * title row, so it never steals a line from the log below.
 */
@Composable
private fun RunningDots(active: Boolean) {
    if (!active) return
    var phase by remember { mutableStateOf(0) }
    LaunchedEffect(Unit) {
        while (true) {
            delay(220)
            phase = (phase + 1) % 3
        }
    }
    Row(verticalAlignment = Alignment.CenterVertically) {
        repeat(3) { i ->
            Box(
                modifier = Modifier
                    .padding(start = if (i == 0) 5.dp else 2.dp)
                    .size(3.dp)
                    .background(
                        Color(0xFF64B5F6).copy(alpha = if (i == phase) 1f else 0.2f),
                        CircleShape
                    )
            )
        }
    }
}

@Composable
fun WearRunScreen() {
    val uiState by JailbreakState.state.collectAsStateWithLifecycle()
    val context = LocalContext.current

    // Hold the display on ONLY while a run is in flight; release it the moment the
    // run goes terminal so the watch auto-sleeps again.  Setting the flag for the
    // window's whole lifetime (as onCreate used to) kept the screen awake forever
    // after the run ended -- a jailbreak the operator cannot see is bad, but a
    // watch that never sleeps is worse (it also burns the battery the exploit
    // needs).  See the note in RunActivity.onCreate.
    LaunchedEffect(uiState.running) {
        val w = (context as? android.app.Activity)?.window ?: return@LaunchedEffect
        if (uiState.running) {
            w.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            w.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    WearRunContent(
        uiState = uiState,
        onStop = { JailbreakActions.stopEverything(context) },
        onOpenMagisk = { JailbreakActions.openMagisk(context) }
    )
}

@Composable
fun WearRunContent(
    uiState: JailbreakUiState,
    onStop: () -> Unit,
    onOpenMagisk: () -> Unit
) {
    var isConfirmingStop by remember { mutableStateOf(false) }

    LaunchedEffect(isConfirmingStop) {
        if (isConfirmingStop) {
            delay(3000L)
            isConfirmingStop = false
        }
    }

    MaterialTheme {
        Scaffold(
            timeText = { TimeText() }
        ) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black)
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            ) {
                Column(
                    modifier = Modifier.fillMaxSize(),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    Spacer(modifier = Modifier.height(12.dp))

                    // Title Block: Click once to prompt, click again to stop
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(8.dp))
                            .background(
                                if (isConfirmingStop) Color(0x33E53935) else Color.Transparent
                            )
                            .clickable {
                                if (isConfirmingStop) {
                                    isConfirmingStop = false
                                    onStop()
                                } else {
                                    isConfirmingStop = true
                                }
                            }
                            .padding(vertical = 3.dp, horizontal = 4.dp)
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.Center
                        ) {
                            Text(
                                text = if (isConfirmingStop) "再次点击以停止" else "GhostLock Run",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Bold,
                                color = if (isConfirmingStop) Color(0xFFEF5350) else Color.White
                            )
                            // Blink only while the run is live.  Inside the title
                            // ROW on purpose: costs zero height, so no log line
                            // is pushed off screen.  If the UI thread dies the
                            // blink stops -- that freeze IS the crash signal,
                            // and the log below stays readable.
                            RunningDots(uiState.running)
                        }

                        // Status Header Summary
                        // Same three-state label as the home screen; see Selinux.kt.
                        val enforceStr = Selinux.label(uiState.selinux)
                        val statusSummary = buildString {
                            append(if (uiState.running) "运行中" else "空闲")
                            append(" | ").append(uiState.stage.ifEmpty { "-" })
                            // A LINE COUNT, not decoration: it is the cheapest
                            // in-screen proof that the pane is being fed.  A
                            // number that stops climbing means the poller died
                            // (the 2026-11-03 singleton bug) or the payload went
                            // quiet -- and either way it is visible without adb.
                            if (uiState.logLines > 0) append(" · ").append(uiState.logLines).append("行")
                            append(" | ").append(enforceStr)
                            if (uiState.dryRun) append(" [试跑]")
                        }

                        Text(
                            text = statusSummary,
                            fontSize = 9.5.sp,
                            color = if (uiState.running) Color(0xFFFFB74D) else Color.LightGray,
                            maxLines = 1,
                            modifier = Modifier.padding(top = 1.dp)
                        )

                        uiState.result?.let { res ->
                            Text(
                                text = res,
                                fontSize = 8.5.sp,
                                color = Color(0xFF81C784),
                                maxLines = 1
                            )
                        }
                    }

                    // Logs List with Crown / Rotary Dial scrolling
                    val listState = rememberLazyListState()
                    val focusRequester = remember { FocusRequester() }

                    // Scroll to bottom whenever a new log line arrives
                    LaunchedEffect(uiState.logTail.lastOrNull(), uiState.logTail.size) {
                        if (uiState.logTail.isNotEmpty()) {
                            listState.scrollToItem(uiState.logTail.size - 1)
                        }
                    }

                    // Request focus for Crown / Rotary scroll input
                    LaunchedEffect(Unit) {
                        focusRequester.requestFocus()
                    }

                    LazyColumn(
                        state = listState,
                        modifier = Modifier
                            .fillMaxWidth()
                            .weight(1f)
                            .padding(vertical = 2.dp)
                            .focusRequester(focusRequester)
                            .focusable()
                            .onRotaryScrollEvent { event ->
                                listState.dispatchRawDelta(event.verticalScrollPixels)
                                true
                            }
                    ) {
                        // An empty pane must SAY it is empty.  A blank black
                        // rectangle is indistinguishable from a dead poller --
                        // which is precisely how the 2026-11-03 bug presented.
                        if (uiState.logTail.isEmpty()) {
                            item {
                                Text(
                                    text = if (uiState.running)
                                        "等待日志…（轮询已启动，stage=${uiState.stage.ifEmpty { "-" }}）"
                                    else
                                        "暂无日志。从主界面点“开始越狱”后，这里会逐行刷新。",
                                    fontSize = 9.sp,
                                    color = Color(0xFF78909C),
                                    lineHeight = 12.sp,
                                    modifier = Modifier.padding(vertical = 2.dp)
                                )
                            }
                        }
                        items(uiState.logTail) { line ->
                            Text(
                                text = parseLogLineToAnnotatedString(line),
                                fontSize = 8.5.sp,
                                fontFamily = FontFamily.Monospace,
                                lineHeight = 11.sp,
                                modifier = Modifier.padding(vertical = 1.dp)
                            )
                        }
                    }

                    // Optional Bottom Action Bar if jailbroken
                    if (uiState.jailbroken) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(bottom = 2.dp),
                            horizontalArrangement = Arrangement.Center
                        ) {
                            CompactButton(
                                onClick = onOpenMagisk,
                                colors = ButtonDefaults.buttonColors(backgroundColor = Color(0xFF43A047))
                            ) {
                                Icon(
                                    painter = painterResource(R.drawable.ic_check),
                                    contentDescription = "Magisk",
                                    modifier = Modifier.size(16.dp),
                                    tint = Color.White
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * Parses log lines to render ANSI colors or fallback keyword-based multi-color text.
 */
fun parseLogLineToAnnotatedString(line: String): AnnotatedString {
    // 1. ANSI Escape Codes Parsing
    if (line.contains("\u001b[") || line.contains("\u001B[")) {
        val builder = AnnotatedString.Builder()
        val regex = Regex("\u001b\\[[0-9;]*m", RegexOption.IGNORE_CASE)
        var lastIndex = 0
        var currentColor = Color(0xFFE0E0E0)

        for (match in regex.findAll(line)) {
            val textSegment = line.substring(lastIndex, match.range.first)
            if (textSegment.isNotEmpty()) {
                builder.pushStyle(SpanStyle(color = currentColor))
                builder.append(textSegment)
                builder.pop()
            }
            val code = match.value
            currentColor = when {
                code.contains("31") || code.contains("91") -> Color(0xFFEF5350) // Red
                code.contains("32") || code.contains("92") -> Color(0xFF81C784) // Green
                code.contains("33") || code.contains("93") -> Color(0xFFFFB74D) // Yellow
                code.contains("34") || code.contains("94") -> Color(0xFF64B5F6) // Blue
                code.contains("35") || code.contains("95") -> Color(0xFFBA68C8) // Purple
                code.contains("36") || code.contains("96") -> Color(0xFF4DD0E1) // Cyan
                code.contains("30") || code.contains("90") -> Color(0xFF90A4AE) // Gray
                code.contains("0m") -> Color(0xFFE0E0E0) // Reset
                else -> currentColor
            }
            lastIndex = match.range.last + code.length
        }
        if (lastIndex < line.length) {
            val textSegment = line.substring(lastIndex)
            builder.pushStyle(SpanStyle(color = currentColor))
            builder.append(textSegment)
            builder.pop()
        }
        return builder.toAnnotatedString()
    }

    // 2. Keyword/Prefix Fallback Coloring
    val lower = line.lowercase()
    val color = when {
        line.contains("[!]") || line.contains("!!") || lower.contains("error") || lower.contains("failed") || lower.contains("fail") || lower.contains("die") || lower.contains("panic") || line.contains("×") -> Color(0xFFEF5350) // Red
        line.contains("[*]") || lower.contains("warn") || lower.contains("warning") || lower.contains("stage") || lower.contains("note:") || line.contains("…") -> Color(0xFFFFB74D) // Yellow
        line.contains("[+]") || line.contains("✓") || lower.contains("ok") || lower.contains("success") || lower.contains("done") || lower.contains("reloaded") || lower.contains("acquired") -> Color(0xFF81C784) // Green
        line.contains("[i]") || line.contains("[gl]") || line.contains("[bridge]") || lower.contains("shizuku") || lower.contains("exec ") -> Color(0xFF64B5F6) // Cyan
        lower.contains("debug") || lower.contains("verbose") -> Color(0xFF90A4AE) // Gray
        else -> Color(0xFFE0E0E0) // Default Light Gray
    }
    return AnnotatedString(line, spanStyle = SpanStyle(color = color))
}

@Preview(device = "id:wearos_large_round", showSystemUi = true)
@Composable
fun WearRunScreenPreview() {
    WearRunContent(
        uiState = JailbreakUiState(
            running = true,
            stage = "exploiting",
            selinux = SelinuxMode.ENFORCING,
            logLines = 5,
            logTail = listOf(
                "12:00:01 [GL] Starting exploit...",
                "12:00:02 [GL] Spraying pipes...",
                "12:00:03 [!] Corrupting task credentials...",
                "12:00:04 [W] Bypassing SELinux...",
                "12:00:05 [+] Root acquired!"
            )
        ),
        onStop = {},
        onOpenMagisk = {}
    )
}
