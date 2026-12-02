package com.echofold.app.playback

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.abs

/**
 * AudioTrack 流式搓碟：按带符号速度从有界 PCM 窗口采样。
 *
 * 普通播放的保音高倍速与这里互斥；本类只做原始采样率播放，速度=采样步长，所以拖动
 * 越快音高越高、反向自然倒放。松手 TapeStop 在音频线程内按缓动衰减到 0，避免把
 * 高频速率更新或 seek 塞进 Flutter 事件队列。
 */
internal class ScratchPlayer {
    companion object {
        private const val OUTPUT_FRAMES = 1024
        private const val RATE_SMOOTHING = 0.28
    }

    private val lock = Any()
    private var thread: Thread? = null
    private var track: AudioTrack? = null

    @Volatile private var running = false
    @Volatile private var targetRate = 0.0
    @Volatile private var currentRate = 0.0
    @Volatile private var smoothingEnabled = true
    @Volatile private var windowStartMs = 0L
    @Volatile private var lastPositionMs = 0
    @Volatile private var tapeStop: TapeStop? = null
    private var completedLatch: CountDownLatch? = null

    @Volatile private var sampler: ScratchPcmSampler? = null

    fun start(
        window: PcmWindowDecoder.Window,
        positionMs: Int,
        rate: Double,
        smoothing: Boolean = true,
    ) {
        stop()
        val localSampler = ScratchPcmSampler(
            samples = window.samples,
            channels = window.channels,
            sampleRate = window.sampleRate,
            startFrame = ((positionMs - window.startMs).coerceAtLeast(0).toDouble() * window.sampleRate / 1000.0)
                .coerceIn(0.0, ((window.samples.size / window.channels) - 1).coerceAtLeast(0).toDouble()),
        )
        sampler = localSampler
        windowStartMs = window.startMs
        targetRate = rate
        currentRate = rate
        smoothingEnabled = smoothing
        tapeStop = null
        lastPositionMs = positionMs.coerceAtLeast(0)
        running = true
        val latch = CountDownLatch(1)
        completedLatch = latch
        val worker = Thread({
            try {
                runAudioLoop(localSampler, window)
            } finally {
                latch.countDown()
            }
        }, "echofold-scratch")
        worker.priority = Thread.MAX_PRIORITY
        thread = worker
        worker.start()
    }

    fun setRate(rate: Double, smoothing: Boolean = true) {
        smoothingEnabled = smoothing
        targetRate = rate
        if (!smoothing) currentRate = rate
    }

    /**
     * 松手执行 TapeStop；阻塞到音频真正停止（默认 ≤ 数秒），返回停止时块内毫秒。
     */
    fun release(tapeStopMs: Int, easing: TapeStopEasing): Int {
        val current = tapeStop
        if (current != null) {
            // 重复松手：等待上一次结束即可。
            completedLatch?.await(2, TimeUnit.SECONDS)
            return lastPositionMs
        }
        synchronized(lock) {
            if (!running) return lastPositionMs
            val stop = TapeStop(
                releaseRate = currentRate,
                durationMs = tapeStopMs.coerceIn(0, 2_000),
                easing = easing,
                startedNanos = System.nanoTime(),
            )
            tapeStop = stop
        }
        completedLatch?.await((tapeStopMs.coerceIn(0, 2_000) + 2_000).toLong(), TimeUnit.MILLISECONDS)
        return lastPositionMs
    }

    fun stop(): Int {
        val wasRunning = running
        running = false
        tapeStop = null
        synchronized(lock) {
            try {
                track?.pause()
                track?.flush()
            } catch (_: IllegalStateException) {
                // track 可能已进入停止态。
            }
        }
        val worker = thread
        if (wasRunning && worker != null && worker !== Thread.currentThread()) {
            worker.join(1_000)
            if (worker.isAlive) worker.interrupt()
        }
        thread = null
        synchronized(lock) {
            try {
                track?.stop()
            } catch (_: IllegalStateException) {
            }
            track?.release()
            track = null
        }
        sampler?.let { s -> lastPositionMs = (windowStartMs + s.positionMs()).toInt().coerceAtLeast(0) }
        sampler = null
        return lastPositionMs
    }

    fun positionMs(): Int {
        sampler?.let { s -> lastPositionMs = (windowStartMs + s.positionMs()).toInt().coerceAtLeast(0) }
        return lastPositionMs
    }

    fun close() {
        stop()
    }

    private fun runAudioLoop(localSampler: ScratchPcmSampler, window: PcmWindowDecoder.Window) {
        if (window.channels > 2) {
            // 录音链路只产生单/双声道；多声道不静默降混，直接不播放避免错位。
            running = false
            return
        }
        val channelMask = when (window.channels) {
            1 -> AudioFormat.CHANNEL_OUT_MONO
            else -> AudioFormat.CHANNEL_OUT_STEREO
        }
        val channels = window.channels
        val minBuffer = AudioTrack.getMinBufferSize(
            window.sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuffer <= 0) {
            running = false
            return
        }
        val bufferBytes = maxOf(minBuffer, OUTPUT_FRAMES * channels * 2 * 4)
        val localTrack = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(window.sampleRate)
                    .setChannelMask(channelMask)
                    .build(),
            )
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(bufferBytes)
            .build()
        synchronized(lock) {
            if (!running) {
                localTrack.release()
                return
            }
            track = localTrack
        }
        try {
            localTrack.play()
            val output = ShortArray(OUTPUT_FRAMES * channels)
            var silenceRounds = 0
            while (running) {
                val stop = tapeStop
                val step: Double = if (stop != null) {
                    val elapsedMs = (System.nanoTime() - stop.startedNanos) / 1_000_000.0
                    val progress = if (stop.durationMs <= 0) 1.0 else (elapsedMs / stop.durationMs).coerceIn(0.0, 1.0)
                    if (progress >= 1.0) {
                        running = false
                        break
                    }
                    stop.releaseRate * stop.easing.factor(progress)
                } else {
                    val target = targetRate
                    if (!smoothingEnabled) {
                        currentRate = target
                    } else {
                        val delta = target - currentRate
                        currentRate = if (abs(delta) < 0.01) target else currentRate + delta * RATE_SMOOTHING
                    }
                    currentRate
                }
                localSampler.read(output, 0, OUTPUT_FRAMES, step)
                val boundary = localSampler.atBoundary
                val written = localTrack.write(output, 0, output.size, AudioTrack.WRITE_BLOCKING)
                if (written < 0) break
                lastPositionMs = (windowStartMs + localSampler.positionMs()).toInt().coerceAtLeast(0)
                if (boundary && abs(step) < 0.001) {
                    silenceRounds += 1
                    if (silenceRounds > 200) {
                        // 长时间停在同一位置且无新速率：保持静音但降低唤醒频率。
                        Thread.sleep(5)
                        silenceRounds = 0
                    }
                } else {
                    silenceRounds = 0
                }
            }
        } catch (_: IllegalStateException) {
            // AudioTrack 被 stop() 关闭。
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            running = false
            synchronized(lock) {
                if (track === localTrack) track = null
            }
            runCatching { localTrack.pause() }
            runCatching { localTrack.flush() }
            runCatching { localTrack.release() }
            lastPositionMs = (windowStartMs + localSampler.positionMs()).toInt().coerceAtLeast(0)
        }
    }

    private data class TapeStop(
        val releaseRate: Double,
        val durationMs: Int,
        val easing: TapeStopEasing,
        val startedNanos: Long,
    )
}

/** TapeStop 缓动；设置页只切开关/时长，缓动默认三次方。 */
internal enum class TapeStopEasing {
    LINEAR,
    EASE_OUT_QUAD,
    EASE_OUT_CUBIC;

    fun factor(progress: Double): Double {
        val p = progress.coerceIn(0.0, 1.0)
        return when (this) {
            LINEAR -> 1.0 - p
            EASE_OUT_QUAD -> (1.0 - p) * (1.0 - p)
            EASE_OUT_CUBIC -> (1.0 - p) * (1.0 - p) * (1.0 - p)
        }
    }

    companion object {
        fun fromWire(value: String?): TapeStopEasing = when (value) {
            "linear" -> LINEAR
            "easeOutQuad" -> EASE_OUT_QUAD
            else -> EASE_OUT_CUBIC
        }
    }
}