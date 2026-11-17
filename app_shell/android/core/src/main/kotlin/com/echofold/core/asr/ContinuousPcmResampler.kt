package com.echofold.core.asr

import com.echofold.core.asr.engine.PcmFrame

/** 有状态面积重采样；跨帧保留相位，暂停/跳读处显式结束，不累积 floor 漂移。 */
class ContinuousPcmResampler(private val targetRate: Int = 16_000) {
    private var inputRate = 0
    private var phase = 0
    private var weightedSum = 0L
    private var outputSamples = 0L
    private var startMs = 0L
    private var startMonoNs = 0L

    init { require(targetRate > 0) }

    fun reset() { inputRate = 0; phase = 0; weightedSum = 0; outputSamples = 0 }

    fun accept(frame: PcmFrame): PcmFrame? {
        if (inputRate == 0) {
            inputRate = frame.sampleRate
            startMs = frame.capturedStartMs
            startMonoNs = frame.monoNs
        }
        require(frame.sampleRate == inputRate)
        if (inputRate == targetRate) return frame
        require(inputRate >= targetRate)
        val count = ((phase.toLong() + frame.length.toLong() * targetRate) / inputRate).toInt()
        val output = ShortArray(count)
        var index = 0
        for (i in frame.offset until frame.offset + frame.length) {
            var remaining = targetRate
            while (remaining > 0) {
                val weight = minOf(remaining, inputRate - phase)
                weightedSum += frame.samples[i].toLong() * weight
                phase += weight
                remaining -= weight
                if (phase == inputRate) {
                    output[index++] = (weightedSum / inputRate).toShort()
                    phase = 0
                    weightedSum = 0
                }
            }
        }
        if (count == 0) return null
        val result = PcmFrame(frame.sessionId, frame.frameIndex,
            startMonoNs + outputSamples * 1_000_000_000L / targetRate,
            startMs + outputSamples * 1000L / targetRate, targetRate, output)
        outputSamples += count
        return result
    }
}
