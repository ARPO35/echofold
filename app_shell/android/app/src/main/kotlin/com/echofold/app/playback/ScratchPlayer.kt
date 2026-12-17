package com.echofold.app.playback

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.abs

/**
 * AudioTrack 流式搓碟：同一 [RateController] 逐块积分速率，[ScratchWindowBuffer]
 * 双向预取，[PlayedPositionMapper] 从已播放帧映射位置。只做原始采样率带符号步长播放。
 */
internal class ScratchPlayer {
    companion object {
        private const val OUTPUT_FRAMES = 256
        private const val PREFETCH_IDLE_MS = 12L
        private const val DRAIN_TIMEOUT_MS = 300L
    }

    data class StartResult(val positionMs: Int, val windowStartMs: Int, val windowEndMs: Int)

    private val lock = Any()
    private var thread: Thread? = null
    private var prefetchThread: Thread? = null
    private var track: AudioTrack? = null
    @Volatile private var running = false
    @Volatile private var stopRequested = false
    @Volatile private var activeToken = 0
    @Volatile private var startedOk = false
    @Volatile private var controller: RateController? = null
    @Volatile private var mapper: PlayedPositionMapper? = null
    @Volatile private var cursorAbsFrame: Double = 0.0
    @Volatile private var sampleRate: Int = 0
    @Volatile private var playedOutputFrames: Long = 0
    @Volatile private var lastPositionMs: Int = 0
    @Volatile var onTerminated: ((Int) -> Unit)? = null

    fun activeGestureId(): Int = activeToken

    fun start(gestureId: Int, segments: List<ScratchSegment>, positionMs: Int, rate: Double): StartResult? {
        stop()
        val localBuffer = ScratchWindowBuffer(segments)
        if (!localBuffer.prime(positionMs.toLong())) return null
        val windowStartMs = localBuffer.coverageStartMs().toInt()
        val windowEndMs = localBuffer.coverageEndMs().toInt()
        val clamped = positionMs.coerceIn(windowStartMs, windowEndMs)
        val view = localBuffer.view()
        val sr = view.sampleRate
        val ch = view.channels
        if (sr <= 0 || ch <= 0) return null
        val localController = RateController(rate)
        val localMapper = PlayedPositionMapper()
        synchronized(lock) {
            controller = localController
            mapper = localMapper
            sampleRate = sr
            cursorAbsFrame = clamped.toDouble() * sr / 1000.0
            playedOutputFrames = 0L
            lastPositionMs = clamped
            activeToken = gestureId
            running = true
            stopRequested = false
            startedOk = false
        }
        val startLatch = CountDownLatch(1)
        val worker = Thread({ runAudioLoop(localBuffer, localController, localMapper, startLatch) }, "echofold-scratch")
        worker.priority = Thread.MAX_PRIORITY
        thread = worker
        worker.start()
        val prefetch = Thread({ runPrefetchLoop(localBuffer) }, "echofold-scratch-prefetch").apply { isDaemon = true }
        prefetchThread = prefetch
        prefetch.start()
        val signaled = try {
            startLatch.await(800, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        if (!signaled || !startedOk) {
            stop()
            return null
        }
        return StartResult(clamped, windowStartMs, windowEndMs)
    }

    fun drag(gestureId: Int, positionMs: Int, inertiaMs: Int) {
        if (gestureId != activeToken) return
        controller?.drag(positionMs, inertiaMs)
    }

    fun transition(gestureId: Int, targetRate: Double, durationMs: Int): Boolean {
        if (gestureId != activeToken) return false
        val current = controller ?: return false
        current.transition(targetRate, durationMs)
        return true
    }

    fun transitionRunning(gestureId: Int): Boolean {
        if (gestureId != activeToken) return false
        val current = controller ?: return false
        return current.mode == RateController.Mode.ACCEL && !current.isTransitionDone
    }

    fun stop(gestureId: Int? = null): Int {
        if (gestureId != null && gestureId != activeToken) return lastPositionMs
        return stopInternal()
    }

    fun positionMs(gestureId: Int? = null): Int {
        if (gestureId != null && gestureId != activeToken) return -1
        if (!running) return -1
        val sr = sampleRate
        if (sr <= 0) return lastPositionMs
        val mapped = mapper?.sourceFrameFor(playedOutputFrames) ?: cursorAbsFrame
        return frameToMs(mapped, sr)
    }

    fun close() { stop() }

    private fun stopInternal(): Int {
        stopRequested = true
        running = false
        val prefetch = prefetchThread
        prefetchThread = null
        prefetch?.interrupt()
        val worker = thread
        if (worker != null && worker !== Thread.currentThread()) {
            try { worker.join(1_500) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
            if (worker.isAlive) {
                worker.interrupt()
                try { worker.join(300) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
            }
        }
        prefetch?.let {
            try { it.join(1_000) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
        }
        thread = null
        val localTrack = synchronized(lock) { track }
        var finalPlayedHead = -1L
        if (localTrack != null) {
            val written = mapper?.writtenFrames() ?: 0L
            val deadline = System.nanoTime() + DRAIN_TIMEOUT_MS * 1_000_000L
            while (System.nanoTime() < deadline) {
                val head = runCatching { localTrack.playbackHeadPosition.toLong() and 0xFFFFFFFFL }.getOrDefault(0L)
                finalPlayedHead = head
                if (head >= written) break
                try { Thread.sleep(2) } catch (_: InterruptedException) { Thread.currentThread().interrupt(); break }
            }
            // stop() 会先播完已排队数据；绝不 flush 仍在发声的帧。
            runCatching { localTrack.stop() }
            runCatching { localTrack.release() }
            synchronized(lock) { if (track === localTrack) track = null }
        }
        val sr = sampleRate
        val mapped = if (finalPlayedHead >= 0L) mapper?.sourceFrameFor(finalPlayedHead)
        else mapper?.sourceFrameFor(playedOutputFrames)
        val finalFrame = mapped ?: cursorAbsFrame
        val finalMs = if (sr > 0) frameToMs(finalFrame, sr) else lastPositionMs
        lastPositionMs = finalMs
        activeToken = 0
        controller = null
        return finalMs
    }

    private fun runPrefetchLoop(buffer: ScratchWindowBuffer) {
        while (running) {
            try {
                val sr = sampleRate
                if (sr > 0) buffer.ensure((cursorAbsFrame * 1000.0 / sr).toLong())
            } catch (_: InterruptedException) {
                break
            } catch (_: Throwable) {
            }
            try { Thread.sleep(PREFETCH_IDLE_MS) } catch (_: InterruptedException) { break }
        }
    }

    private fun runAudioLoop(
        buffer: ScratchWindowBuffer,
        controller: RateController,
        mapper: PlayedPositionMapper,
        startLatch: CountDownLatch,
    ) {
        try {
            val first = buffer.view()
            val sr = first.sampleRate
            val ch = first.channels
            if (sr <= 0 || ch !in 1..2) { running = false; return }
            val channelMask = if (ch == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val minBuffer = AudioTrack.getMinBufferSize(sr, channelMask, AudioFormat.ENCODING_PCM_16BIT)
            if (minBuffer <= 0) { running = false; return }
            val bufferBytes = maxOf(minBuffer, OUTPUT_FRAMES * ch * 2 * 3)
            val local = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sr)
                    .setChannelMask(channelMask).build())
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setBufferSizeInBytes(bufferBytes)
                .build()
            synchronized(lock) {
                if (!running) { local.release(); return }
                track = local
            }
            try {
                local.play()
                // 只有音轨真正开始输出才向 start 报告成功。
                startedOk = true
                startLatch.countDown()
                val out = ShortArray(OUTPUT_FRAMES * ch)
                val sampler = ScratchPcmSampler(ShortArray(0), ch, sr, 0.0)
                var boundSamples: ShortArray? = null
                var headBase = 0L
                var lastRawHead = 0L
                while (running) {
                    val view = buffer.view()
                    if (view.sampleRate <= 0 || view.samples.isEmpty()) { Thread.sleep(2); continue }
                    if (view.sampleRate != sr || view.channels != ch) { running = false; break }
                    if (view.samples !== boundSamples) {
                        sampler.rebind(view.samples, cursorAbsFrame - view.startFrame)
                        cursorAbsFrame = view.startFrame + sampler.positionFrames()
                        boundSamples = view.samples
                    }
                    val blockStart = cursorAbsFrame
                    val positionMs = blockStart * 1000.0 / sr
                    val step = controller.advance(OUTPUT_FRAMES.toDouble() / sr, positionMs)
                    val effectiveStep = clampStepForCoverage(step, blockStart, view)
                    sampler.read(out, 0, OUTPUT_FRAMES, effectiveStep)
                    val nextCursor = view.startFrame + sampler.positionFrames()
                    val terminateAfterBlock = ScratchBoundaryPolicy.shouldTerminate(
                        step = effectiveStep, canForward = view.canForward, canBackward = view.canBackward,
                        atBoundary = sampler.atBoundary, dragging = controller.mode == RateController.Mode.VELOCITY,
                    )
                    // 先写完，再按真正写出的帧登记/推进；绝不把未写出的帧当成已播。
                    var writtenSamples = 0
                    while (writtenSamples < out.size && running) {
                        val written = local.write(out, writtenSamples, out.size - writtenSamples, AudioTrack.WRITE_BLOCKING)
                        if (written < 0) { running = false; break }
                        if (written == 0) break
                        writtenSamples += written
                    }
                    val framesWritten = writtenSamples / ch
                    if (framesWritten >= OUTPUT_FRAMES) {
                        cursorAbsFrame = nextCursor
                        val averageStep = (nextCursor - blockStart) / OUTPUT_FRAMES
                        mapper.onBlock(blockStart, averageStep, OUTPUT_FRAMES)
                    } else {
                        val fraction = framesWritten.toDouble() / OUTPUT_FRAMES
                        val commitFrame = blockStart + (nextCursor - blockStart) * fraction
                        sampler.rebind(view.samples, commitFrame - view.startFrame)
                        cursorAbsFrame = commitFrame
                        if (framesWritten > 0) {
                            val stepWritten = (commitFrame - blockStart) / framesWritten
                            mapper.onBlock(blockStart, stepWritten, framesWritten)
                        }
                    }
                    if (!running) break
                    if (terminateAfterBlock) { running = false; break }
                    val rawHead = local.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                    if (rawHead < lastRawHead) headBase += lastRawHead + 1
                    lastRawHead = rawHead
                    playedOutputFrames = headBase + rawHead
                    val sourceFrame = mapper.sourceFrameFor(playedOutputFrames) ?: cursorAbsFrame
                    lastPositionMs = frameToMs(sourceFrame, sr)
                    if (abs(effectiveStep) < 1e-4) Thread.sleep(2)
                }
            } finally {
                // 主动 stop 由 stopInternal 在 drain 后释放；循环自行终止时自行释放并上报。
                running = false
                if (!stopRequested) {
                    runCatching { local.stop() }
                    runCatching { local.release() }
                    val token = activeToken
                    synchronized(lock) {
                        if (track === local) track = null
                        if (activeToken == token) activeToken = 0
                    }
                    controller?.hold()
                    onTerminated?.invoke(token)
                }
            }
        } catch (_: IllegalStateException) {
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            startLatch.countDown()
        }
    }

    private fun frameToMs(frame: Double, sampleRate: Int): Int =
        (frame * 1000.0 / sampleRate).toInt().coerceAtLeast(0)

    /** 靠近“仍可继续预取”的边缘时压低步长；只有真实边界才允许采样器钳边静音。 */
    private fun clampStepForCoverage(step: Double, cursor: Double, view: ScratchWindowBuffer.View): Double {
        if (step > 0.0 && view.canForward) {
            val maxAdvance = (view.endFrame - 2) - cursor
            val maxStep = (maxAdvance / OUTPUT_FRAMES).coerceAtLeast(0.0)
            if (step > maxStep) return maxStep
        } else if (step < 0.0 && view.canBackward) {
            val maxAdvance = cursor - (view.startFrame + 2)
            val maxStep = (maxAdvance / OUTPUT_FRAMES).coerceAtLeast(0.0)
            if (-step > maxStep) return -maxStep
        }
        return step
    }
}
