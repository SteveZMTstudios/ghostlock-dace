package io.github.ghostlock.dace

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

/**
 * The one notification this app owns, and why it is a FULL-SCREEN INTENT.
 *
 * At BFU (before first unlock) there is no unlocked user session, and Android
 * has forbidden background activity starts from a BOOT_COMPLETED receiver since
 * API 29 -- so `startActivity()` from BootReceiver is refused and the user sees
 * nothing at all: the jailbreak runs headless behind the lock screen, with no
 * foreground UI and a dark screen.  That is exactly the "完全无法感知" problem.
 *
 * A full-screen intent is the sanctioned way through: it is the alarm-clock
 * mechanism, it is allowed to take over the screen, and it wakes the display.
 * One ID is shared with ExploitService's foreground-service notification, so
 * the same card carries the run and updates in place with the live stage
 * instead of stacking a second notification next to it.
 */
object Notif {
    private const val TAG = "GhostLock"

    /**
     * A FRESH channel id, and that matters.
     *
     * The first version reused a channel created by the old code with
     * IMPORTANCE_LOW, and Android IGNORES later attempts to change an existing
     * channel's importance.  Measured 2026-10-03 13:55: the channel stayed at
     * importance 2 (DEFAULT), the system therefore DEMOTED the full-screen
     * intent (`fullscreenIntent=null` in dumpsys) and the screen stayed
     * `mWakefulness=Dozing` -- exactly the "屏幕不亮、完全无法感知" the user saw.
     * A new id is the only reliable way to get a HIGH channel.
     */
    private const val CHANNEL = "ghostlock-wake"

    /**
     * The QUIET twin, used while the cue switch is off.
     *
     * It has to be a separate CHANNEL ID, not a mutated one: Android ignores
     * changes to an existing channel's importance, which is the exact trap
     * documented above (a LOW channel was created once and could never be made
     * HIGH again).  Same reasoning in reverse -- `ghostlock-wake` is already
     * HIGH and cannot be silenced, so the silent card needs its own id.
     *
     * The foreground-service notification itself can NEVER be suppressed
     * (Android requires one), so "cues off" means: the required card stays, but
     * it is LOW, silent, does not vibrate, and carries no full-screen intent.
     * The screen wake is not lost with it -- that comes from ScreenWake's wake
     * lock, not from the notification.
     */
    private const val CHANNEL_QUIET = "ghostlock-quiet"

    /** The wake card: carries the full-screen intent. Never overwritten. */
    const val ID_WAKE = 1

    /** The status card: the foreground-service notification, updated in place. */
    const val ID_STATUS = 2

    private fun ensureChannel(ctx: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        // Retire the legacy LOW channel so the settings screen does not keep
        // offering a silent twin that can never wake anything.
        try {
            if (nm.getNotificationChannel("ghostlock") != null) {
                nm.deleteNotificationChannel("ghostlock")
                Log.i(TAG, "deleted legacy LOW channel 'ghostlock'")
            }
        } catch (_: Throwable) {
        }
        if (nm.getNotificationChannel(CHANNEL_QUIET) == null) {
            val q = NotificationChannel(
                CHANNEL_QUIET, "GhostLock（静音：提示已关闭）", NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "提示音/振动已关闭时使用。前台服务必须有通知，这一条保留但不发声、不振动。"
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
            nm.createNotificationChannel(q)
            Log.i(TAG, "created LOW channel $CHANNEL_QUIET")
        }
        val existing = nm.getNotificationChannel(CHANNEL)
        if (existing != null) return          // importance is immutable once set
        val ch = NotificationChannel(
            CHANNEL, "GhostLock 越狱（锁屏唤醒）", NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "越狱进度。锁屏下靠它把屏幕点亮，否则整个过程完全看不见。"
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            setShowBadge(true)
            enableVibration(true)
        }
        nm.createNotificationChannel(ch)
        Log.i(TAG, "created HIGH channel $CHANNEL (importance=${ch.importance})")
    }

    /**
     * @param text     what the user reads on the lock screen
     * @param fullScreen  attach a full-screen intent (wakes the screen)
     * @param ongoing  true for the foreground-service card
     */
    fun build(
        ctx: Context,
        text: String,
        fullScreen: Boolean,
        ongoing: Boolean,
    ): Notification {
        ensureChannel(ctx)
        // Cues off => the required card is QUIET: LOW channel, silent, no
        // vibration, no full-screen intent.  See CHANNEL_QUIET.
        val loud = Jailbreak.cuesEnabled(ctx)
        val ui = Intent(ctx, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .putExtra(MainActivity.EXTRA_SHOW_LOG, true)
        val pi = PendingIntent.getActivity(
            ctx, 0, ui,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val b = Notification.Builder(ctx, if (loud) CHANNEL else CHANNEL_QUIET)
            .setContentTitle("GhostLock")
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setSmallIcon(android.R.drawable.stat_sys_warning)
            .setContentIntent(pi)
            .setOngoing(ongoing)
            .setOnlyAlertOnce(false)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_ALARM)
        // Silence is enforced by the CHANNEL (LOW + setSound(null) +
        // enableVibration(false)); on API 26+ the channel is authoritative, so
        // there is nothing to set on the builder (and Notification.Builder has
        // no setSilent -- that one is NotificationCompat's).
        if (fullScreen && loud) b.setFullScreenIntent(pi, true)
        return b.build()
    }

    /** Post (or re-post) the WAKE card.  Never throws: a missing
     *  POST_NOTIFICATIONS grant must not take the jailbreak down with it.
     *
     *  Suppressed entirely while the cue switch is off -- this card exists to be
     *  NOTICED (it is the full-screen one), and the foreground-service card
     *  below still carries the run for anyone who looks at the watch. */
    fun post(ctx: Context, text: String, fullScreen: Boolean = true, ongoing: Boolean = false) {
        if (!Jailbreak.cuesEnabled(ctx)) {
            Log.i(TAG, "notify(wake) suppressed (cues off): $text")
            return
        }
        try {
            ctx.getSystemService(NotificationManager::class.java)?.notify(
                ID_WAKE, build(ctx, text, fullScreen, ongoing)
            )
            Log.i(TAG, "notify(wake, fullScreen=$fullScreen): $text")
        } catch (t: Throwable) {
            Log.w(TAG, "notify failed: $t")
        }
    }

    /**
     * Update the STATUS card.  Same builder, different id, so the service's
     * foreground notification can never clobber the one that woke the screen
     * (which is exactly what happened before: the FGS card replaced the FSI
     * card a few hundred ms after it was posted, and the FSI never fired).
     */
    fun status(ctx: Context, text: String): Notification {
        ensureChannel(ctx)
        return build(ctx, text, fullScreen = false, ongoing = true)
    }

    fun updateStatus(ctx: Context, text: String) {
        try {
            ctx.getSystemService(NotificationManager::class.java)?.notify(ID_STATUS, status(ctx, text))
            Log.i(TAG, "notify(status): $text")
        } catch (t: Throwable) {
            Log.w(TAG, "notify(status) failed: $t")
        }
    }

    fun cancel(ctx: Context) {
        val nm = try {
            ctx.getSystemService(NotificationManager::class.java)
        } catch (_: Throwable) {
            null
        } ?: return
        for (id in intArrayOf(ID_WAKE, ID_STATUS)) {
            try {
                nm.cancel(id)
            } catch (_: Throwable) {
            }
        }
    }
}
