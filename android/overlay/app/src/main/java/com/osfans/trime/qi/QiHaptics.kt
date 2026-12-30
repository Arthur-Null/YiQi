package com.osfans.trime.qi

import android.content.Context
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.annotation.RequiresApi

/**
 * F26：按键触感 3 档（关闭 / 轻柔 / 标准，新装默认轻柔），与 iOS 主 App「按键触感」1:1。
 *
 * 档位存在本应用 SharedPreferences（qi_haptics），设置页与输入法服务同进程，每次震动实时读取，切换立即生效。
 * 只在按下、长按、退格「清空」预览与长按气泡切换格时震动；抬手震动、连发震动与按键音不开。
 *
 * 波形对标微信的短脆线性马达手感：
 * - 轻柔：API 29+ 预定义 EFFECT_TICK；设备不支持预定义效果时走控幅 8ms / 55，否则回退 KEYBOARD_TAP；
 * - 标准：API 29+ 预定义 EFFECT_CLICK；回退控幅 12ms / 110，否则 KEYBOARD_TAP；
 * - 长按：轻柔 EFFECT_CLICK（12ms / 90）、标准 EFFECT_HEAVY_CLICK（15ms / 150）；
 * - 气泡切换格：两档都用 EFFECT_TICK（6ms / 45、70），与 iOS UISelectionFeedbackGenerator 对应。
 * 无振子、无权限或模拟器上一律静默降级，绝不抛异常。
 */
object QiHaptics {
    enum class Level(val key: String, val title: String) {
        OFF("off", "关闭"),
        LIGHT("light", "轻柔"),
        STANDARD("standard", "标准"),
    }

    private const val PREFS = "qi_haptics"
    private const val KEY_LEVEL = "level"
    val DEFAULT = Level.LIGHT

    private enum class Effect { TICK, CLICK, HEAVY_CLICK }

    private fun prefs(context: Context) = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun level(context: Context): Level {
        val raw = prefs(context).getString(KEY_LEVEL, null) ?: return DEFAULT
        return Level.entries.firstOrNull { it.key == raw } ?: DEFAULT
    }

    fun setLevel(context: Context, level: Level) {
        prefs(context).edit().putString(KEY_LEVEL, level.key).apply()
    }

    fun enabled(context: Context): Boolean = level(context) != Level.OFF

    /** 按下 / 长按 / 退格「清空」预览 */
    fun keyPress(view: View, longPress: Boolean = false) {
        val standard = when (level(view.context)) {
            Level.OFF -> return
            Level.LIGHT -> false
            Level.STANDARD -> true
        }
        when {
            longPress && standard -> play(view, Effect.HEAVY_CLICK, 15L, 150)
            longPress -> play(view, Effect.CLICK, 12L, 90)
            standard -> play(view, Effect.CLICK, 12L, 110)
            else -> play(view, Effect.TICK, 8L, 55)
        }
    }

    /** 长按气泡拖选切换格 */
    fun selection(view: View) {
        val standard = when (level(view.context)) {
            Level.OFF -> return
            Level.LIGHT -> false
            Level.STANDARD -> true
        }
        play(view, Effect.TICK, 6L, if (standard) 70 else 45)
    }

    private fun play(view: View, effect: Effect, fallbackMs: Long, fallbackAmplitude: Int) {
        try {
            val vibrator = view.context.getSystemService(Vibrator::class.java)
            if (vibrator != null && vibrator.hasVibrator()) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && playPredefined(vibrator, effect)) return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && vibrator.hasAmplitudeControl()) {
                    vibrator.vibrate(VibrationEffect.createOneShot(fallbackMs, fallbackAmplitude))
                    return
                }
            }
            view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        } catch (_: Exception) {
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun playPredefined(vibrator: Vibrator, effect: Effect): Boolean {
        val id = when (effect) {
            Effect.TICK -> VibrationEffect.EFFECT_TICK
            Effect.CLICK -> VibrationEffect.EFFECT_CLICK
            Effect.HEAVY_CLICK -> VibrationEffect.EFFECT_HEAVY_CLICK
        }
        // API 30+ 能确认设备不支持时改走控幅；API 29 无从查询，createPredefined 自带波形回退
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            vibrator.areAllEffectsSupported(id) == Vibrator.VIBRATION_EFFECT_SUPPORT_NO
        ) {
            return false
        }
        vibrator.vibrate(VibrationEffect.createPredefined(id))
        return true
    }
}
