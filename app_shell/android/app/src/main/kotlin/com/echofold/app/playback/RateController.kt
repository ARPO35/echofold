package com.echofold.app.playback

import kotlin.math.abs

/**
 * 采样读头速率控制器：位置目标 + 惯性 与 目标速率 + 常加速度过渡。
 * 两种模式共用 [currentRate]，切换不清零，拖动 ↔ 过渡之间速度连续。
 */
internal class RateController(initialRate: Double) {
    internal enum class Mode { IDLE, VELOCITY, ACCEL }

    companion object {
        private const val DRAG_LAG_MS = 60.0
        private const val MAX_RATE = 4.0
    }

    @Volatile private var modeValue = Mode.IDLE
    @Volatile private var currentRateValue = initialRate.coerceIn(-MAX_RATE, MAX_RATE)
    @Volatile private var targetPositionMs = 0
    @Volatile private var inertiaMsValue = 0
    @Volatile private var transitionTargetRate = initialRate
    @Volatile private var transitionAccelPerSec = 0.0
    @Volatile private var transitionDoneValue = true

    val mode: Mode get() = modeValue
    val currentRate: Double get() = currentRateValue
    val isTransitionDone: Boolean get() = transitionDoneValue

    @Synchronized
    fun drag(positionMs: Int, inertiaMs: Int) {
        targetPositionMs = positionMs
        inertiaMsValue = inertiaMs.coerceAtLeast(0)
        modeValue = Mode.VELOCITY
        transitionDoneValue = true
    }

    @Synchronized
    fun transition(targetRate: Double, durationMs: Int) {
        val target = targetRate.coerceIn(-MAX_RATE, MAX_RATE)
        val duration = durationMs.coerceAtLeast(0)
        transitionTargetRate = target
        modeValue = Mode.ACCEL
        if (duration <= 0) {
            currentRateValue = target
            transitionAccelPerSec = 0.0
            transitionDoneValue = true
        } else {
            transitionAccelPerSec = (target - currentRateValue) / (duration / 1000.0)
            transitionDoneValue = abs(target - currentRateValue) < 1e-6
            if (transitionDoneValue) {
                currentRateValue = target
                transitionAccelPerSec = 0.0
            }
        }
    }

    @Synchronized
    fun hold() {
        modeValue = Mode.IDLE
        transitionDoneValue = true
    }

    @Synchronized
    fun advance(dtSeconds: Double, positionMs: Double): Double {
        when (modeValue) {
            Mode.IDLE -> Unit
            Mode.VELOCITY -> {
                val desired = ((targetPositionMs - positionMs) / DRAG_LAG_MS).coerceIn(-MAX_RATE, MAX_RATE)
                if (inertiaMsValue <= 0) {
                    currentRateValue = desired
                } else {
                    val alpha = (dtSeconds * 1000.0 / inertiaMsValue).coerceIn(0.0, 1.0)
                    currentRateValue += (desired - currentRateValue) * alpha
                }
            }
            Mode.ACCEL -> if (!transitionDoneValue) {
                val delta = transitionAccelPerSec * dtSeconds
                val remaining = transitionTargetRate - currentRateValue
                if (abs(remaining) <= abs(delta) || delta == 0.0) {
                    currentRateValue = transitionTargetRate
                    transitionDoneValue = true
                } else {
                    currentRateValue += delta
                }
            }
        }
        return currentRateValue
    }
}
