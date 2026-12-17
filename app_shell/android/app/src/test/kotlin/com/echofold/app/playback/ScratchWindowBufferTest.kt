package com.echofold.app.playback

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import kotlin.math.roundToLong

/** 可滚动窗口：向前/向后衔接不跳、真实端点不误扩、偶发空解码不永久判端点。 */
class ScratchWindowBufferTest {
    private val rate = 1_000 // 1 帧 = 1ms，便于把绝对帧号当作样本值。

    private fun segment(startMs: Long, endMs: Long) =
        ScratchSegment(path = "synthetic", sessionStartMs = startMs, sessionEndMs = endMs, startMs = 0L)

    /** 合成解码器：样本值 = 绝对帧号，便于验证衔接无跳变。 */
    private fun synthDecode(segments: List<ScratchSegment>, from: Long, to: Long): PcmWindowDecoder.Window {
        val seg = segments.first()
        val start = from.coerceAtLeast(seg.sessionStartMs)
        val end = to.coerceAtMost(seg.sessionEndMs)
        if (end <= start) return PcmWindowDecoder.Window(ShortArray(0), rate, 1, from)
        val baseFrame = (start.toDouble() * rate / 1000.0).roundToLong()
        val frames = ((end - start) * rate / 1000).toInt()
        val samples = ShortArray(frames) { i -> (baseFrame + i).toShort() }
        return PcmWindowDecoder.Window(samples, rate, 1, start)
    }

    private fun valueAt(view: ScratchWindowBuffer.View, frame: Long): Int {
        val index = (frame - view.startFrame).toInt()
        return view.samples[index].toInt() and 0xFFFF
    }

    @Test
    fun `向前衔接保持绝对帧与样本一致无跳变`() {
        val buffer = ScratchWindowBuffer(listOf(segment(0, 20_000))) { s, f, t -> synthDecode(s, f, t) }
        assertTrue(buffer.prime(centerMs = 2_000, backMs = 1_000, aheadMs = 1_000))
        val before = buffer.view()
        assertEquals(1_000L, before.startFrame)
        assertEquals(3_000L, before.endFrame)

        buffer.ensure(centerMs = 3_000)

        val after = buffer.view()
        assertEquals(before.startFrame, after.startFrame, "向前扩展不应移动起点")
        assertTrue(after.endFrame > before.endFrame)
        // 旧覆盖区每个绝对帧在新快照里仍是同一值：衔接无跳。
        var frame = before.startFrame
        while (frame < before.endFrame) {
            assertEquals(frame.toInt(), valueAt(after, frame), "帧 $frame 在衔接处发生跳变")
            frame += 97
        }
        assertTrue(valueAt(after, before.endFrame) == before.endFrame.toInt())
    }

    @Test
    fun `向后衔接同样不跳并移动起点`() {
        val buffer = ScratchWindowBuffer(listOf(segment(0, 20_000))) { s, f, t -> synthDecode(s, f, t) }
        assertTrue(buffer.prime(centerMs = 2_000, backMs = 1_000, aheadMs = 1_000))
        val before = buffer.view()

        buffer.ensure(centerMs = 1_100)

        val after = buffer.view()
        assertTrue(after.startFrame < before.startFrame, "向后扩展应前移起点")
        var frame = before.startFrame
        while (frame < before.endFrame) {
            assertEquals(frame.toInt(), valueAt(after, frame), "反向衔接帧 $frame 跳变")
            frame += 83
        }
    }

    @Test
    fun `真实结尾不继续扩展`() {
        val buffer = ScratchWindowBuffer(listOf(segment(0, 3_000))) { s, f, t -> synthDecode(s, f, t) }
        assertTrue(buffer.prime(centerMs = 2_000, backMs = 1_000, aheadMs = 2_000))
        val view = buffer.view()
        assertEquals(3_000L, view.endFrame)
        assertFalse(view.canForward, "已到真实文件结尾不应报告可向前预取")
        buffer.ensure(centerMs = 3_000)
        assertEquals(3_000L, buffer.view().endFrame)
    }

    @Test
    fun `偶发空解码不永久判为真实端点`() {
        var calls = 0
        val buffer = ScratchWindowBuffer(listOf(segment(0, 20_000))) { s, f, t ->
            calls += 1
            if (calls == 2) {
                PcmWindowDecoder.Window(ShortArray(0), rate, 1, f) // 模拟一次偶发空解码
            } else {
                synthDecode(s, f, t)
            }
        }
        assertTrue(buffer.prime(centerMs = 2_000, backMs = 1_000, aheadMs = 1_000))
        val before = buffer.view()

        buffer.ensure(centerMs = 3_000)

        val after = buffer.view()
        assertTrue(after.canForward, "单次空解码不应永久判定为真实端点")
        assertTrue(after.endFrame > before.endFrame, "重试后应继续向前扩展")
    }
}
