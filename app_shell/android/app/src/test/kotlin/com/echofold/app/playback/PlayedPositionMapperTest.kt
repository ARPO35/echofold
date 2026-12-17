package com.echofold.app.playback

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Test

/** 已播放位置映射：跨块插值、反向步长与 drain 到队尾边界。 */
class PlayedPositionMapperTest {

    private fun PlayedPositionMapper.frame(played: Long): Double =
        requireNotNull(sourceFrameFor(played)) { "应存在映射：$played" }

    @Test
    fun `按已播输出帧在块内插值`() {
        val mapper = PlayedPositionMapper()
        mapper.onBlock(sourceStartFrame = 100.0, step = 1.0, frames = 10)
        mapper.onBlock(sourceStartFrame = 110.0, step = 2.0, frames = 10)

        assertEquals(100.0, mapper.frame(0), 1e-9)
        assertEquals(105.0, mapper.frame(5), 1e-9)
        assertEquals(110.0, mapper.frame(10), 1e-9)
        assertEquals(120.0, mapper.frame(15), 1e-9)
        // 到达或超过已写入总量：返回块尾源位置（drain 终点）。
        assertEquals(130.0, mapper.frame(20), 1e-9)
        assertEquals(130.0, mapper.frame(999), 1e-9)
    }

    @Test
    fun `反向步长映射为递减源位置`() {
        val mapper = PlayedPositionMapper()
        mapper.onBlock(sourceStartFrame = 200.0, step = -2.0, frames = 5)
        assertEquals(200.0, mapper.frame(0), 1e-9)
        assertEquals(196.0, mapper.frame(2), 1e-9)
        assertEquals(190.0, mapper.frame(5), 1e-9)
    }

    @Test
    fun `未写入任何块返回空`() {
        val mapper = PlayedPositionMapper()
        assertNull(mapper.sourceFrameFor(0))
        assertEquals(0L, mapper.writtenFrames())
    }

    @Test
    fun `停止前 drain 到已写入帧数即返回队尾位置`() {
        val mapper = PlayedPositionMapper()
        mapper.onBlock(0.0, 1.0, 256)
        mapper.onBlock(256.0, 1.0, 256)
        val written = mapper.writtenFrames()
        assertEquals(512L, written)
        assertEquals(512.0, mapper.frame(written), 1e-9)
    }
}
