package com.stevezmt.glwear

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.material3.AppScaffold
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.Text

/**
 * Minimal Wear OS shell for the ghostlock dace runner.
 *
 * ONE scrollable page, top to bottom:
 *   status      - one line, ellipsised
 *   log         - every line the runner printed, oldest first
 *   buttons     - spray / W1 / FULL, each one its own FULL-WIDTH row
 *
 * The whole page is a single LazyColumn, so the log is not limited by the
 * screen height: the round display shows a few lines and the crown scrolls
 * through the rest, and the buttons can be big rows instead of three cramped
 * chips sharing one width.
 *
 * Auto-follow: on every new line the list scrolls to the BUTTONS item, which
 * pins the newest output just above the buttons.  Scrolling up stays where the
 * user put it until the next line arrives, and the buttons are always one
 * short scroll below the log tail -- so "follow the tail" and "reachable
 * buttons" no longer fight each other.
 *
 * adb entry points:
 *   am start -n com.stevezmt.glwear/.MainActivity --es mode dry|spray|w1|full|seccomp|dump
 *   ... --es mode w1 --es forcew1 1     (re-run W1 on an already-permissive boot)
 *   ... --es mode full --es settlemin 0 --es settlemax 60000
 */
class MainActivity : ComponentActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // The exploit has to be driven at BFU, and at BFU the watch is locked
        // and its screen is off.  Without these three flags the Activity is
        // invisible there: `screencap` returns an all-black frame and the
        // buttons cannot be reached at all.
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        }
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        // After a panic the in-memory log is gone; put the previous run's tail
        // back on screen so the crash is readable without adb.
        GlRunner.restoreLastLog(createDeviceProtectedStorageContext())
        setContent { GlWearTheme { GlScreen() } }
        handle(intent)
    }

    /** launchMode=singleTask + adb re-trigger: the extras arrive here. */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handle(intent)
    }

    private fun handle(i: Intent?) {
        val mode = i?.getStringExtra("mode") ?: return
        val forceW1 = i.getStringExtra("forcew1") == "1"
        // settle defaults to on for full/w1; "settle 0" turns it off, and
        // "settlemax <ms>" shortens the cap for a quick A/B.
        val settleExtra = i.getStringExtra("settle")
        val settle = when (settleExtra) {
            "0" -> false
            "1" -> true
            else -> mode == "full" || mode == "w1"
        }
        val cap = i.getStringExtra("settlemax") ?: "600000"
        // "settlemin <ms>" forces the minimum wait regardless of lock state,
        // so a longer settle can be tried over adb without rebuilding.
        val min = i.getStringExtra("settlemin")
        GlRunner.start(
            createDeviceProtectedStorageContext(), mode, forceW1, settle, cap, min
        )
    }
}

@Composable
fun GlScreen() {
    val listState = rememberLazyListState()
    val lines = GlRunner.lines
    val ctx = LocalContext.current
    // item 0 is the status line, then one item per log line, then the buttons.
    val buttonsIndex = lines.size + 1

    LaunchedEffect(lines.size) {
        // Pin the tail: scroll so the buttons are the last thing in view, which
        // leaves the newest log lines just above them.
        listState.animateScrollToItem(buttonsIndex)
    }

    AppScaffold {
        LazyColumn(
            state = listState,
            modifier = Modifier
                .fillMaxSize()
                // Round display: the usable chord is widest at the vertical
                // centre, so the top and bottom need a bigger inset than the
                // middle.  The content is scrollable, so nothing is lost.
                .padding(horizontal = 26.dp)
                .padding(top = 34.dp, bottom = 26.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            // Centre the block vertically when it is shorter than the screen:
            // the usable chord of a round display is widest at the middle, and
            // a row sitting high up gets its ends cut off by the bezel.
            verticalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterVertically)
        ) {
            item {
                Text(
                    text = GlRunner.status,
                    style = MaterialTheme.typography.titleSmall,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.fillMaxWidth()
                )
            }

            if (lines.isEmpty()) {
                item {
                    BasicText(
                        text = "tap a button\nor over adb:\n am start --es mode spray",
                        style = TextStyle(
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            fontSize = 10.sp,
                            lineHeight = 13.sp,
                            fontFamily = FontFamily.Monospace,
                            textAlign = TextAlign.Center
                        ),
                        modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp)
                    )
                }
            }

            items(count = lines.size) { i ->
                BasicText(
                    text = lines[i],
                    style = TextStyle(
                        color = MaterialTheme.colorScheme.onSurface,
                        fontSize = 10.sp,
                        lineHeight = 13.sp,
                        fontFamily = FontFamily.Monospace
                    ),
                    modifier = Modifier.fillMaxWidth()
                )
            }

            item {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = 6.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    GlRowButton("spray (reclaim)") {
                        GlRunner.start(ctx, "spray")
                    }
                    GlRowButton("W1 (selinux)") {
                        GlRunner.start(ctx, "w1", forceW1 = true, settle = true)
                    }
                    GlRowButton("FULL (get root)") {
                        GlRunner.start(ctx, "full", settle = true)
                    }
                }
            }
        }
    }
}

/**
 * One button, one full-width row.
 *
 * Deliberately not a CompactButton: on a round display a row that spans the
 * chord is far easier to hit with a finger than a third of the width, and it
 * gives the label room to say what the button actually does.  Built from
 * Box + clickable rather than a themed Button so that the height is ours to
 * choose and no library API can move it.
 */
@Composable
private fun GlRowButton(label: String, onClick: () -> Unit) {
    val enabled = !GlRunner.running
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .height(40.dp)
            .clip(RoundedCornerShape(50))
            .background(MaterialTheme.colorScheme.primary)
            .alpha(if (enabled) 1f else 0.4f)
            .clickable(enabled = enabled) { onClick() },
        contentAlignment = Alignment.Center
    ) {
        Text(
            text = label,
            maxLines = 1,
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onPrimary
        )
    }
}
