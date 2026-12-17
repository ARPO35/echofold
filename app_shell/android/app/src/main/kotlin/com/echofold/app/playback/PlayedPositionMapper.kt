package com.echofold.app.playback

/** 把 AudioTrack 已播放输出帧映射回源采样帧位置，避免把写入游标冒充已听到的位置。 */
internal class PlayedPositionMapper {
    private data class Block(
        val outputStart: Long,
        val sourceStart: Double,
        val step: Double,
        val frames: Int,
    )

    private val blocks = ArrayDeque<Block>()
    private var writtenFrames = 0L

    @Synchronized
    fun onBlock(sourceStartFrame: Double, step: Double, frames: Int) {
        if (frames <= 0) return
        blocks.addLast(Block(writtenFrames, sourceStartFrame, step, frames))
        writtenFrames += frames
        while (blocks.size > 256) blocks.removeFirst()
    }

    @Synchronized
    fun sourceFrameFor(playedOutputFrames: Long): Double? {
        if (blocks.isEmpty() || playedOutputFrames < 0) return null
        val last = blocks.last()
        if (playedOutputFrames >= writtenFrames) return last.sourceStart + last.step * last.frames
        while (blocks.size > 1) {
            val first = blocks.first()
            if (first.outputStart + first.frames <= playedOutputFrames) blocks.removeFirst() else break
        }
        val block = blocks.first()
        val offset = (playedOutputFrames - block.outputStart).coerceAtLeast(0L)
        return block.sourceStart + block.step * offset
    }

    @Synchronized
    fun writtenFrames(): Long = writtenFrames
}
