package io.github.ghostlock.dace

import android.content.Context
import android.os.PowerManager
import android.util.Log

/**
 * Turning the display on, which on this device needs a wake lock -- not a
 * full-screen intent.
 *
 * Measured 2026-10-03:
 *   13:58 / 14:04  FSI path.  Channel importance=4, `fullscreenIntent=` a real
 *                  PendingIntent, activity even reported Displayed -- and
 *                  `mWakefulness` stayed `Dozing` through the whole run.
 *                  dumpsys showed why: Wear OS wrapped the notification into a
 *                  `ranker_group` and dropped the full-screen intent.  At BFU
 *                  notifications simply do not wake this screen.
 *   14:07          Wake-lock path.  From `Dozing`, acquiring
 *                  FULL_WAKE_LOCK|ACQUIRE_CAUSES_WAKEUP turned it `Awake`
 *                  within the 2 s sample, and the other mechanism (FSI) was
 *                  proven dead in the same session.
 *
 * ACQUIRE_CAUSES_WAKEUP is the whole trick: a plain wake lock only keeps an
 * already-on screen on, this flag makes the acquisition itself light it up.
 * FULL_WAKE_LOCK/SCREEN_BRIGHT_WAKE_LOCK are deprecated but still honoured,
 * which is why alarm apps kept using them.
 *
 * The hold is deliberately BOUNDED and short by default: an interactive screen
 * costs CPU/GPU and the exploit's first seconds are sensitive to load ("安静 >
 * 窗口长度", round79).  Long enough for the user to see that something is
 * happening, then get out of the way.
 */
object ScreenWake {
    private const val TAG = "GhostLock"

    /** Default: long enough to notice, short enough not to charge the race. */
    const val DEFAULT_HOLD_MS = 60_000L

    private var held: PowerManager.WakeLock? = null

    @Suppress("DEPRECATION")
    fun turnOn(ctx: Context, holdMs: Long = DEFAULT_HOLD_MS) {
        val pm = ctx.getSystemService(PowerManager::class.java)
        if (pm == null) {
            Log.w(TAG, "screen: no PowerManager")
            return
        }
        try {
            release()
            val wl = pm.newWakeLock(
                PowerManager.FULL_WAKE_LOCK or
                    PowerManager.ACQUIRE_CAUSES_WAKEUP or
                    PowerManager.ON_AFTER_RELEASE,
                "ghostlock:screen"
            )
            wl.acquire(holdMs)
            held = wl
            Log.i(TAG, "screen: wake lock acquired for ${holdMs}ms (this is what actually lights it up)")
        } catch (t: Throwable) {
            Log.w(TAG, "screen: wake lock failed: $t")
        }
    }

    fun release() {
        val wl = held ?: return
        held = null
        try {
            if (wl.isHeld) wl.release()
            Log.i(TAG, "screen: wake lock released")
        } catch (t: Throwable) {
            Log.w(TAG, "screen: release failed: $t")
        }
    }
}
