package com.echofold.app.playback

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

class ScratchPcmSamplerTest {
    private fun samples(vararg values: Int): ShortArray =
        ShortArray(values.size) { values[it].toShort() }

    @Test
    fun `正向整数步长按序输出`() {
        val sampler = ScratchPcmSampler(samples(0, 1000, 2000, 3000), channels = 1, sampleRate = 1000, startFrame = 0.0)
        val out = ShortArray(3)
        sampler.read(out, 0, 3, step = 1.0)
        assertEquals(0, out[0].toInt())
        assertEquals(1000, out[1].toInt())
        assertEquals(2000, out[2].toInt())
        assertEquals(3.0, sampler.positionFrames(), 1e-9)
    }

    @Test
    fun `反向整数步长自然倒放`() {
        val sampler = ScratchPcmSampler(samples(0, 1000, 2000, 3000), channels = 1, sampleRate = 1000, startFrame = 3.0)
        val out = ShortArray(3)
        sampler.read(out, 0, 3, step = -1.0)
        assertEquals(3000, out[0].toInt())
        assertEquals(2000, out[1].toInt())
        assertEquals(1000, out[2].toInt())
        assertEquals(0.0, sampler.positionFrames(), 1e-9)
    }

    @Test
    fun `分数步长线性插值`() {
        val sampler = ScratchPcmSampler(samples(0, 1000, 2000, 3000), channels = 1, sampleRate = 1000, startFrame = 0.5)
        val out = ShortArray(4)
        sampler.read(out, 0, 4, step = 0.5)
        assertEquals(500, out[0].toInt())
        assertEquals(1000, out[1].toInt())
        assertEquals(1500, out[2].toInt())
        assertEquals(2000, out[3].toInt())
    }

    @Test
    fun `反向分数步长也插值`() {
        val sampler = ScratchPcmSampler(samples(0, 1000, 2000), channels = 1, sampleRate = 1000, startFrame = 2.0)
        val out = ShortArray(3)
        sampler.read(out, 0, 3, step = -0.5)
        assertEquals(2000, out[0].toInt())
        assertEquals(1500, out[1].toInt())
        assertEquals(1000, out[2].toInt())
    }

    @Test
    fun `右边界钳住并输出静音 反向可立即恢复`() {
        val sampler = ScratchPcmSampler(samples(100, 200, 300), channels = 1, sampleRate = 1000, startFrame = 2.0)
        val out = ShortArray(4)
        sampler.read(out, 0, 4, step = 1.0)
        assertEquals(300, out[0].toInt())
        assertEquals(0, out[1].toInt())
        assertEquals(0, out[2].toInt())
        assertEquals(0, out[3].toInt())
        assertTrue(sampler.atBoundary)
        assertEquals(2.0, sampler.positionFrames(), 1e-9)

        sampler.read(out, 0, 2, step = -1.0)
        assertEquals(300, out[0].toInt())
        assertEquals(200, out[1].toInt())
        assertFalse(sampler.atBoundary && sampler.positionFrames() > 1.5)
    }

    @Test
    fun `左边界钳住并输出静音`() {
        val sampler = ScratchPcmSampler(samples(100, 200, 300), channels = 1, sampleRate = 1000, startFrame = 0.0)
        val out = ShortArray(3)
        sampler.read(out, 0, 3, step = -1.0)
        assertEquals(100, out[0].toInt())
        assertEquals(0, out[1].toInt())
        assertEquals(0, out[2].toInt())
        assertEquals(0.0, sampler.positionFrames(), 1e-9)
    }

    @Test
    fun `双声道交错采样保持相位`() {
        val sampler = ScratchPcmSampler(
            samples(10, -10, 20, -20, 30, -30),
            channels = 2,
            sampleRate = 1000,
            startFrame = 0.0,
        )
        val out = ShortArray(4)
        sampler.read(out, 0, 2, step = 1.0)
        assertEquals(listOf(10, -10, 20, -20), out.map { it.toInt() })
    }

    @Test
    fun `零帧窗口不越界`() {
        val sampler = ScratchPcmSampler(ShortArray(0), channels = 1, sampleRate = 8000, startFrame = 0.0)
        val out = ShortArray(2)
        sampler.read(out, 0, 2, step = 1.0)
        assertEquals(listOf(0, 0), out.map { it.toInt() })
        assertTrue(sampler.atBoundary)
    }

    @Test
    fun `分数跨界后同向持续静音 反向立即从边界恢复`() {
        val sampler = ScratchPcmSampler(samples(0, 1000, 2000, 3000), channels = 1, sampleRate = 1000, startFrame = 2.75)
        val out = ShortArray(3)
        sampler.read(out, 0, 3, step = 1.0)
        assertEquals(2750, out[0].toInt())
        assertEquals(0, out[1].toInt())
        assertEquals(0, out[2].toInt())
        assertEquals(3.0, sampler.positionFrames(), 1e-9)
        assertTrue(sampler.atBoundary)

        sampler.read(out, 0, 2, step = -0.5)
        assertEquals(3000, out[0].toInt())
        assertEquals(2500, out[1].toInt())
        assertFalse(sampler.atBoundary)
    }

    @Test
    fun `步长为零输出静音且游标不移动`() {
        val sampler = ScratchPcmSampler(samples(100, 200, 300), channels = 1, sampleRate = 1000, startFrame = 1.0)
        val out = ShortArray(3)
        sampler.read(out, 0, 3, step = 0.0)
        assertEquals(listOf(0, 0, 0), out.map { it.toInt() })
        assertEquals(1.0, sampler.positionFrames(), 1e-9)
        assertFalse(sampler.atBoundary)

        // 停住后反向仍应从当前游标立即恢复，而不是卡死或播直流。
        sampler.read(out, 0, 2, step = -1.0)
        assertEquals(listOf(200, 100), out.take(2).map { it.toInt() })
        assertEquals(0.0, sampler.positionFrames(), 1e-9)
    }
}