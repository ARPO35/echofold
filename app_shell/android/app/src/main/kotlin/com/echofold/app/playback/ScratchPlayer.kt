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

    /** 当前手势 token；旧手势的迟到命令一律忽略，防止污染新手势。 */
    @Volatile private var activeToken = 0

    /** 本次 start 是否已真正建立并开始输出；由音频线程写入。 */
    @Volatile private var startedOk = false

    /** 音频线程消费的换手 seek 帧；只由当前 token 写入。 */
    @Volatile private var pendingSeekFrame: Double? = null

    fun activeGestureId(): Int = activeToken

    fun start(
        gestureId: Int,
        window: PcmWindowDecoder.Window,
        positionMs: Int,
        rate: Double,
        smoothing: Boolean = true,
    ): Boolean {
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
        pendingSeekFrame = null
        lastPositionMs = positionMs.coerceAtLeast(0)
        activeToken = gestureId
        running = true
        val startSignal = CountDownLatch(1)
        startedOk = false
        val latch = CountDownLatch(1)
        completedLatch = latch
        val worker = Thread({
            try {
                runAudioLoop(localSampler, window, startSignal)
            } finally {
                latch.countDown()
            }
        }, "echofold-scratch")
        worker.priority = Thread.MAX_PRIORITY
        thread = worker
        worker.start()
        val signaled = try {
            startSignal.await(500, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        if (!signaled || !startedOk) {
            // 音轨没能真正建立就明确报失败，避免 Dart 以为有声音却轮询死游标。
            stop()
            return false
        }
        return true
    }

    fun setRate(gestureId: Int, rate: Double, smoothing: Boolean = true) {
        if (gestureId != activeToken) return
        smoothingEnabled = smoothing
        targetRate = rate
        if (!smoothing) currentRate = rate
    }

    /** 手势内换手：把挂起阶段累计的绝对毫秒交给采样游标，音频线程下一帧生效。 */
    fun seekTo(gestureId: Int, positionMs: Int) {
        if (gestureId != activeToken) return
        val localSampler = sampler ?: return
        val frame = (positionMs - windowStartMs).coerceAtLeast(0).toDouble() *
            localSampler.sampleRate / 1000.0
        pendingSeekFrame = frame.coerceIn(0.0, (localSampler.frameCountValue - 1).coerceAtLeast(0).toDouble())
        lastPositionMs = positionMs
    }

    /**
     * 松手执行 TapeStop；阻塞到音频真正停止（默认 ≤ 数秒），返回停止时块内毫秒。
     */
    fun release(gestureId: Int, tapeStopMs: Int, easing: TapeStopEasing): Int {
        if (gestureId != activeToken) return lastPositionMs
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

    /** [gestureId] 为空强制停止；非空只停止该手势（旧手势迟到 stop 不伤新手势）。 */
    fun stop(gestureId: Int? = null): Int {
        if (gestureId != null && gestureId != activeToken) return lastPositionMs
        return stopInternal()
    }

    private fun stopInternal(): Int {
        val wasRunning = running
        running = false
        tapeStop = null
        pendingSeekFrame = null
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
        activeToken = 0
        return lastPositionMs
    }

    fun positionMs(gestureId: Int? = null): Int {
        if (gestureId != null && gestureId != activeToken) return -1
        sampler?.let { s -> lastPositionMs = (windowStartMs + s.positionMs()).toInt().coerceAtLeast(0) }
        return if (running) lastPositionMs else -1
    }

    fun close() {
        stop()
    }

    private fun runAudioLoop(
        localSampler: ScratchPcmSampler,
        window: PcmWindowDecoder.Window,
        startSignal: CountDownLatch,
    ) {
        try {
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
                // 只有音轨真正开始输出才向 start 报告成功；否则由 finally 报失败。
                startedOk = true
                startSignal.countDown()
                val output = ShortArray(OUTPUT_FRAMES * channels)
                var silenceRounds = 0
                while (running) {
                    val seek = pendingSeekFrame
                    if (seek != null) {
                        pendingSeekFrame = null
                        localSampler.seekToFrame(seek)
                        lastPositionMs = (windowStartMs + localSampler.positionMs())
                            .toInt().coerceAtLeast(0)
                    }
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
        } finally {
            // 初始化失败或已结束都必须放行 start 等待，避免 Dart 侧永久挂起。
            startSignal.countDown()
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