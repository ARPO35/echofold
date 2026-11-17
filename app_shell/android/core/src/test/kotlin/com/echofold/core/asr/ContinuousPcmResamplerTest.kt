package com.echofold.core.asr

import com.echofold.core.asr.engine.PcmFrame
import org.junit.jupiter.api.Assertions.*
import org.junit.jupiter.api.Test

class ContinuousPcmResamplerTest {
    @Test fun `任意帧边界与整段重采样得到相同音频和总长度`() {
        for (rate in listOf(44_100, 48_000)) {
            val pcm = ShortArray(rate) { ((it % 200) * 100 - 10000).toShort() }
            val whole = ContinuousPcmResampler().accept(PcmFrame("s", 0, 0, 0, rate, pcm))!!
            val split = ContinuousPcmResampler()
            val samples = ArrayList<Short>()
            var offset = 0
            var index = 0L
            while (offset < pcm.size) {
                val count = minOf(137, pcm.size - offset)
                val output = split.accept(PcmFrame("s", index++, offset * 1_000_000_000L / rate,
                    offset * 1000L / rate, rate, pcm, offset, count))
                if (output != null) {
                    assertEquals(samples.size * 1_000_000_000L / 16_000, output.monoNs)
                    samples.addAll(output.samples.toList())
                }
                offset += count
            }
            assertEquals(16_000, samples.size)
            assertArrayEquals(whole.samples, samples.toShortArray())
        }
    }

    @Test fun `暂停和跳读复位不把旧相位跨过有效时间间隙`() {
        val resampler = ContinuousPcmResampler()
        assertNull(resampler.accept(PcmFrame("s", 0, 0, 0, 48_000, shortArrayOf(300))))
        resampler.reset()
        val output = resampler.accept(PcmFrame("s", 1, 10_000_000_000, 15000, 48_000, shortArrayOf(0, 0, 0)))!!
        assertArrayEquals(shortArrayOf(0), output.samples)
        assertEquals(15000L, output.capturedStartMs)
        assertEquals(10_000_000_000L, output.monoNs)
    }
}
