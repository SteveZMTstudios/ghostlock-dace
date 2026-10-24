package io.github.ghostlock.dace

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.SoundPool
import android.media.ToneGenerator
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import java.util.concurrent.ConcurrentHashMap

/**
 * Status cues the WATCH itself emits, so the run can be followed without
 * touching it and without a PC attached.
 *
 * Why this exists: the whole point of the flow is that the operator must not
 * interact with the device while the payload runs (round79: an undisturbed
 * first few seconds is worth more than a longer window), and the run ends in
 * either a root shell or a kernel panic.  Before this, the only ways to learn
 * what happened were (a) watching adb, which the release flow does not have, or
 * (b) picking the watch up and looking at it, which is exactly the interaction
 * we are trying to avoid.  A cue you can HEAR from across the room is the fix.
 *
 * Three outcomes, deliberately distinguishable without looking — and since
 * 2026-10-04 they are the SAME SOUNDS the PC-side bench plays (work/alerts.sh),
 * so a run sounds identical whether it was fired from adb or by hand:
 *   start    "Windows Proximity Connection"    (payload began running)
 *   success  "Windows Proximity Notification"  (root + seccomp cleared)
 *   fail     "chord"                           (panic / gave up / timeout)
 *
 * The wavs live in assets/cues/ (mono 16 kHz, ~200 KB total) and are played
 * through SoundPool with USAGE_ALARM, so they follow the ALARM volume -- audible
 * even with media volume all the way down, exactly like an alarm clock.
 * ToneGenerator remains as the fallback for the window before SoundPool has
 * finished decoding (the loads are asynchronous) or if it fails outright.
 *
 * Both channels are best effort and never throw: a cue failing must not be able
 * to affect the run.  Vibration works at BFU and needs no runtime permission
 * (VIBRATE is normal-level).
 *
 * (work/alerts.sh is the PC-side counterpart for the adb-driven bench loop;
 * this is the one that survives "no adb, no PC".)
 */
object Cues {
    private const val TAG = "GhostLock"

    private val P_START = longArrayOf(0, 120)
    private val P_SUCCESS = longArrayOf(0, 90, 130, 90, 130, 320)
    private val P_FAIL = longArrayOf(0, 450, 220, 450)

    // asset name -> ToneGenerator fallback used until the sample is decoded.
    private val SOUNDS = mapOf(
        "cues/start.wav" to 1,
        "cues/success.wav" to 2,
        "cues/fail.wav" to 3,
    )

    @Volatile private var pool: SoundPool? = null
    private val ids = ConcurrentHashMap<String, Int>()      // asset -> soundId
    private val ready = ConcurrentHashMap<Int, Boolean>()   // soundId -> decoded

    private fun ensurePool(ctx: Context): SoundPool? {
        pool?.let { return it }
        synchronized(this) {
            pool?.let { return it }
            val p = try {
                SoundPool.Builder()
                    .setMaxStreams(1)
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ALARM)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .build())
                    .build()
            } catch (t: Throwable) {
                Log.w(TAG, "cue: no SoundPool: $t")
                return null
            }
            p.setOnLoadCompleteListener { sp, soundId, status ->
                ready[soundId] = status == 0
                if (status != 0) Log.w(TAG, "cue: sample $soundId failed to load ($status)")
            }
            for (name in SOUNDS.keys) {
                try {
                    val fd = ctx.assets.openFd(name)
                    val id = p.load(fd, 1)
                    ids[name] = id
                    fd.close()
                } catch (t: Throwable) {
                    Log.w(TAG, "cue: cannot load $name: $t")
                }
            }
            pool = p
            return p
        }
    }

    /**
     * Master switch ([Jailbreak.KEY_CUES], default ON).
     *
     * Both channels are best effort and never throw, so a suppressed cue costs
     * nothing but the log line -- which is deliberate, because the caller is
     * often inside the exploit's start path.  Checked per call rather than
     * cached: BootReceiver and ExploitService outlive a settings change, and a
     * cue you just switched off must not fire on the next boot.
     */
    private fun suppressed(ctx: Context, what: String): Boolean {
        if (Jailbreak.cuesEnabled(ctx)) return false
        Log.i(TAG, "cue: $what (suppressed -- cues off)")
        return true
    }

    /** Kick off the (asynchronous) sample decoding early, so the first real cue
     *  comes out as the wav and not as the fallback tone.  Cheap and idempotent. */
    fun warmup(ctx: Context) {
        if (!Jailbreak.cuesEnabled(ctx)) return
        ensurePool(ctx.applicationContext)
    }

    /** Relative volume: hand the sample to the ALARM stream at full gain; how
     *  loud that is, is the user's alarm-volume setting -- never media volume. */
    private fun alarmVolume(ctx: Context): Float = try {
        val am = ctx.getSystemService(AudioManager::class.java) ?: return 1f
        val max = am.getStreamMaxVolume(AudioManager.STREAM_ALARM).coerceAtLeast(1)
        (am.getStreamVolume(AudioManager.STREAM_ALARM).toFloat() / max).coerceIn(0.05f, 1f)
    } catch (_: Throwable) {
        1f
    }

    private fun playSample(ctx: Context, asset: String, fallbackKind: Int): Boolean {
        val p = ensurePool(ctx) ?: return false
        val id = ids[asset] ?: return false
        if (ready[id] != true) return false
        return try {
            val v = alarmVolume(ctx)
            p.play(id, v, v, 1, 0, 1f) > 0
        } catch (t: Throwable) {
            Log.w(TAG, "cue: play failed: $t")
            false
        }
    }

    private fun vibrator(ctx: Context): Vibrator? = try {
        if (Build.VERSION.SDK_INT >= 31) {
            ctx.getSystemService(VibratorManager::class.java)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            ctx.getSystemService(Vibrator::class.java)
        }
    } catch (t: Throwable) {
        Log.w(TAG, "cue: no vibrator: $t")
        null
    }

    private fun buzz(ctx: Context, pattern: LongArray) {
        try {
            val v = vibrator(ctx) ?: return
            if (!v.hasVibrator()) return
            // -1 repeat index: play once.  createWaveform with amplitudes would
            // need a per-device amplitude check; on a watch the timings alone
            // already separate the three cues.
            v.vibrate(VibrationEffect.createWaveform(pattern, -1))
        } catch (t: Throwable) {
            Log.w(TAG, "cue: vibrate failed: $t")
        }
    }

    private fun beep(kind: Int) {
        Thread {
            var tg: ToneGenerator? = null
            try {
                tg = ToneGenerator(AudioManager.STREAM_ALARM, 90)
                when (kind) {
                    1 -> tg.startTone(ToneGenerator.TONE_PROP_BEEP, 200)
                    2 -> {
                        tg.startTone(ToneGenerator.TONE_PROP_BEEP2, 140)
                        Thread.sleep(200)
                        tg.startTone(ToneGenerator.TONE_PROP_ACK, 320)
                    }
                    else -> tg.startTone(ToneGenerator.TONE_SUP_ERROR, 700)
                }
                Thread.sleep(900)
            } catch (t: Throwable) {
                Log.w(TAG, "cue: tone failed: $t")
            } finally {
                try {
                    tg?.release()
                } catch (_: Throwable) {
                }
            }
        }.start()
    }

    /** The payload is about to start. */
    fun start(ctx: Context) {
        if (suppressed(ctx, "START")) return
        Log.i(TAG, "cue: START")
        buzz(ctx, P_START)
        if (!playSample(ctx, "cues/start.wav", 1)) beep(1)
    }

    /** Terminal success: root shell published (and, in the app-domain flow, the
     *  child's seccomp filter gone). */
    fun success(ctx: Context) {
        if (suppressed(ctx, "SUCCESS")) return
        Log.i(TAG, "cue: SUCCESS")
        buzz(ctx, P_SUCCESS)
        if (!playSample(ctx, "cues/success.wav", 2)) beep(2)
    }

    /** Terminal failure: panic, give-up, or timeout. */
    fun fail(ctx: Context) {
        if (suppressed(ctx, "FAIL")) return
        Log.i(TAG, "cue: FAIL")
        buzz(ctx, P_FAIL)
        if (!playSample(ctx, "cues/fail.wav", 3)) beep(3)
    }
}
