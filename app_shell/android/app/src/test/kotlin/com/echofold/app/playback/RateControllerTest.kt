package com.echofold.app.playback

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import kotlin.math.abs

/** 速率控制器：速度转换、惯性、速率反转与新手势取消过渡。 */
class RateControllerTest {

    @Test
    fun `常加速度从正向收敛到反向且积分位置无跳变`() {
        val controller = RateController(1.0)
        controller.transition(-1.0, 1_000)

        var previous = controller.currentRate
        var integratedMs = 0.0
        repeat(100) {
            val rate = controller.advance(0.01, 0.0)
            assertTrue(rate <= previous + 1e-9, "速率应单调下降：$previous → $rate")
            previous = rate
            integratedMs += rate * 0.01 * 1_000.0 // 速率(倍) × 时长(s) × 1000 = 毫秒
        }
        assertEquals(-1.0, controller.currentRate, 1e-6)
        assertTrue(controller.isTransitionDone)
        // 1→-1 的均值约为 0，位置不应显著漂移（无跳段）。
        assertEquals(0.0, integratedMs, 25.0)
    }

    @Test
    fun `零惯性按位置误差即时给出有限速度`() {
        val controller = RateController(0.0)
        controller.drag(positionMs = 60, inertiaMs = 0)
        assertEquals(1.0, controller.advance(0.01, positionMs = 0.0), 1e-9)
        // 误差过大时被上限截断，读头不会一次跨越。
        controller.drag(positionMs = 10_000, inertiaMs = 0)
        assertEquals(4.0, controller.advance(0.01, positionMs = 0.0), 1e-9)
    }

    @Test
    fun `惯性让速度晚些到达且目标反向时速率符号反转`() {
        val controller = RateController(0.0)
        controller.drag(positionMs = 1_000, inertiaMs = 100)
        val first = controller.advance(0.01, positionMs = 0.0)
        assertTrue(first in 0.0..4.0 && first < 4.0, "惯性下不应一步到上限：$first")
        repeat(60) { controller.advance(0.01, positionMs = 0.0) }
        assertTrue(controller.currentRate > 3.5, "充分时间后接近上限：${controller.currentRate}")

        controller.drag(positionMs = -1_000, inertiaMs = 100)
        repeat(40) { controller.advance(0.01, positionMs = 0.0) }
        assertTrue(controller.currentRate < 0.0, "反向目标后速率应转负：${controller.currentRate}")
    }

    @Test
    fun `新手势拖动取消正在进行的过渡并保持速度连续`() {
        val controller = RateController(1.0)
        controller.transition(-1.0, 2_000)
        repeat(10) { controller.advance(0.01, 0.0) }
        val rateBefore = controller.currentRate
        controller.drag(positionMs = 0, inertiaMs = 100)
        assertFalse(controller.mode == RateController.Mode.ACCEL)
        assertTrue(controller.isTransitionDone)
        // 拖动接管不清零速率，下一块从同一实际速度继续。
        val after = controller.advance(0.0, positionMs = 0.0)
        assertEquals(rateBefore, after, 1e-9)
    }

    @Test
    fun `持续时间零的过渡立即生效`() {
        val controller = RateController(0.5)
        controller.transition(2.0, 0)
        assertTrue(controller.isTransitionDone)
        assertEquals(2.0, controller.currentRate, 1e-9)
        assertEquals(2.0, controller.advance(0.01, 0.0), 1e-9)
    }

    @Test
    fun `位置误差为零时停住`() {
        val controller = RateController(1.0)
        controller.drag(positionMs = 100, inertiaMs = 0)
        assertEquals(0.0, controller.advance(0.01, positionMs = 100.0), 1e-9)
        assertTrue(abs(controller.currentRate) < 1e-9)
    }
}
