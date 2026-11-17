package com.echofold.app

import com.echofold.asr.engine.LocalSpeechSegment
import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.ModelRef
import com.echofold.core.asr.engine.PcmFrame
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.model.ChunkState
import com.echofold.core.model.ClockAnchor
import com.echofold.core.model.ClockQuality
import com.echofold.core.model.DispatchState
import com.echofold.core.model.RecordingSession
import com.echofold.core.model.SessionStatus
import com.echofold.core.session.FileSessionStore
import com.echofold.core.session.SessionConfigHash
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.util.concurrent.CancellationException

/** 用真实文件仓储与采样流验证行为；仅替换硬件解码和模型推理边界。 */
class RerecognitionBridgeTest {
    @TempDir lateinit var root: File
    private val model = ModelRef("sensevoice", "fixed-v1", "installed-old", "a".repeat(64))

    @Test
    fun `跨块裁切按有效采集时间拼接且固定旧安装不受当前选择影响`() {
        val fixture = fixture()
        val first = fixture.chunk("session", 0, 0, 10)
        val second = fixture.chunk("session", 1, 10, 20)
        var selected = model.copy(modelVersion = "new-v2", installationId = "installed-new")
        var lookedUp = ""
        val frames = mutableListOf<Short>()
        var acquired: ModelRef? = null
        var closed = false
        val processor = RerecognitionProcessor(
            fixture.sessions, fixture.chunks,
            { id -> lookedUp = id; if (id == model.installationId) model else selected },
            { session, pinned, callback ->
                acquired = pinned
                object : AsrEngine {
                    override fun initialize(config: AsrConfig) { assertEquals(model, config.model) }
                    override fun acceptPcm(frame: PcmFrame) {
                        assertEquals(session, frame.sessionId)
                        assertEquals(16_000, frame.sampleRate)
                        assertEquals(5L, frame.capturedStartMs)
                        for (i in frame.offset until frame.offset + frame.length) frames.add(frame.samples[i])
                        // 模拟推理期间切换当前活动模型；固定租约不能跟着切换。
                        selected = selected.copy(modelVersion = "new-v3")
                    }
                    override fun flushSegment() { callback(LocalSpeechSegment("真实引擎回调", 5, 15, 0, 10_000_000)) }
                    override fun close() { closed = true }
                }
            },
            RerecognitionAudioDecoder { file, check, emit ->
                check()
                val base = if (file.name == "session-0.m4a") 0 else 480
                // 故意按非整毫秒缓冲切分，验证相位不能每缓冲重置。
                val pcm = ShortArray(480) { (base + it).toShort() }
                emit(pcm.copyOfRange(0, 137), 137, 0, 48_000)
                emit(pcm.copyOfRange(137, 480), 343, 137, 48_000)
            },
            { 999L },
        )
        val result = processor.transcribe(RerecognitionInput("session", "segment", 5, 15, listOf(first, second), listOf("final"))) {}
        assertEquals((240 until 720 step 3).map { it.toShort() }, frames)
        assertEquals(model.installationId, lookedUp)
        assertEquals(model, acquired)
        assertEquals("fixed-v1", result["modelVersion"])
        assertEquals("真实引擎回调", result["text"])
        assertEquals(999L, result["createdAtUtcMs"])
        assertEquals(listOf("final"), result["sourceFinalIds"])
        assertEquals(listOf(first, second), result["chunkIds"])
        assertEquals("session", result["sessionId"])
        assertTrue(closed)
    }

    @Test
    fun `未知会话和其他会话音频块在取得引擎前拒绝`() {
        val fixture = fixture()
        val foreign = fixture.chunk("foreign", 0, 0, 10)
        var acquisitions = 0
        val processor = RerecognitionProcessor(fixture.sessions, fixture.chunks, { model }, { _, _, _ ->
            acquisitions++
            error("不应获取引擎")
        })
        assertThrows(IllegalArgumentException::class.java) {
            processor.transcribe(RerecognitionInput("missing", "segment", 0, 10, listOf(foreign), emptyList())) {}
        }
        assertThrows(IllegalArgumentException::class.java) {
            processor.transcribe(RerecognitionInput("session", "segment", 0, 10, listOf(foreign), emptyList())) {}
        }
        assertEquals(0, acquisitions)
    }

    @Test
    fun `拒绝范围空隙逆序和未覆盖尾部`() {
        val fixture = fixture()
        val first = fixture.chunk("session", 0, 0, 10)
        val second = fixture.chunk("session", 1, 12, 20)
        val processor = RerecognitionProcessor(fixture.sessions, fixture.chunks, { model }, { _, _, _ -> error("不应获取引擎") })
        for (ids in listOf(listOf(first, second), listOf(second, first), listOf(first))) {
            assertThrows(IllegalArgumentException::class.java) {
                processor.transcribe(RerecognitionInput("session", "segment", 5, 15, ids, emptyList())) {}
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            RerecognitionInput("session", "segment", 5, 5, listOf(first), emptyList())
        }
    }

    @Test
    fun `固定安装返回错误版本或者配置哈希不一致时拒绝`() {
        val fixture = fixture()
        val chunk = fixture.chunk("session", 0, 0, 10)
        val request = RerecognitionInput("session", "segment", 0, 10, listOf(chunk), emptyList())
        val wrongVersion = RerecognitionProcessor(fixture.sessions, fixture.chunks, { model.copy(modelVersion = "other") }, { _, _, _ -> error("不应获取引擎") })
        assertThrows(IllegalArgumentException::class.java) { wrongVersion.transcribe(request) {} }
        fixture.sessions.update(requireNotNull(fixture.sessions.find("session")).copy(asrConfigHash = "other-config"))
        val wrongConfig = RerecognitionProcessor(fixture.sessions, fixture.chunks, { model }, { _, _, _ -> error("不应获取引擎") })
        assertThrows(IllegalArgumentException::class.java) { wrongConfig.transcribe(request) {} }
    }

    @Test
    fun `取消及解码失败均关闭租约引擎且不修改证据仓储`() {
        for (cancel in listOf(false, true)) {
            val fixture = fixture(if (cancel) "cancel" else "failure")
            val id = fixture.chunk("session", 0, 0, 10)
            val before = fixture.chunks.listBySession("session")
            var closed = false
            var decoderReleased = false
            var cancelled = false
            val processor = RerecognitionProcessor(
                fixture.sessions, fixture.chunks, { model },
                { _, _, _ -> object : AsrEngine {
                    override fun initialize(config: AsrConfig) = Unit
                    override fun acceptPcm(frame: PcmFrame) = Unit
                    override fun flushSegment() = Unit
                    override fun close() { closed = true }
                } },
                RerecognitionAudioDecoder { _, check, _ ->
                    try {
                        if (cancel) { cancelled = true; check() }
                        error("解码失败")
                    } finally { decoderReleased = true }
                },
            )
            assertThrows(Exception::class.java) {
                processor.transcribe(RerecognitionInput("session", "segment", 0, 10, listOf(id), emptyList())) {
                    if (cancelled) throw CancellationException()
                }
            }
            assertTrue(closed)
            assertTrue(decoderReleased)
            assertEquals(before, fixture.chunks.listBySession("session"))
        }
    }

    @Test
    fun `空识别结果不能作为成功版本返回`() {
        val fixture = fixture()
        val id = fixture.chunk("session", 0, 0, 10)
        var closed = false
        val processor = RerecognitionProcessor(
            fixture.sessions, fixture.chunks, { model },
            { _, _, _ -> object : AsrEngine {
                override fun initialize(config: AsrConfig) = Unit
                override fun acceptPcm(frame: PcmFrame) = Unit
                override fun flushSegment() = Unit
                override fun close() { closed = true }
            } },
            RerecognitionAudioDecoder { _, _, emit -> emit(ShortArray(480), 480, 0, 48_000) },
        )
        assertThrows(IllegalStateException::class.java) {
            processor.transcribe(RerecognitionInput("session", "segment", 0, 10, listOf(id), emptyList())) {}
        }
        assertTrue(closed)
    }

    @Test
    fun `四十四点一k重采样跨缓冲相位稳定并拒绝截断`() {
        val output = mutableListOf<Short>()
        val clip = RerecognitionClipResampler(1, 8, 44_100, output::add)
        val pcm = ShortArray(441) { (it * 10).toShort() }
        for (start in pcm.indices step 37) {
            val end = minOf(start + 37, pcm.size)
            clip.accept(pcm.copyOfRange(start, end), end - start, start.toLong(), 44_100)
        }
        clip.finish()
        assertEquals((16L until 144L).map { ((it * 44_100 * 10) / 16_000).toShort() }, output)
        val truncated = RerecognitionClipResampler(0, 10, 48_000) {}
        truncated.accept(ShortArray(400), 400, 0, 48_000)
        assertThrows(IllegalStateException::class.java) { truncated.finish() }
    }

    private fun fixture(name: String = "default"): Fixture {
        val directory = File(root, name).apply { mkdirs() }
        val sessions = FileSessionStore(File(directory, "sessions.json"))
        sessions.create(RecordingSession(
            "session", SessionStatus.IDLE, DispatchState.BLOCKED, 1,
            model.modelId, model.modelVersion, model.installationId, SessionConfigHash.of(model, AsrConfig(model)), 0,
            ClockAnchor("session", 1_700_000_000_000, 4_000_000, ClockQuality.DEVICE_BOOT_BASED),
        ))
        return Fixture(directory, sessions, FileChunkRepository(File(directory, "chunks.json")))
    }

    private class Fixture(val directory: File, val sessions: FileSessionStore, val chunks: FileChunkRepository) {
        fun chunk(session: String, sequence: Int, start: Long, end: Long): String {
            val placeholder = chunks.allocatePlaceholder(session, sequence, File(directory, "$session-$sequence.tmp").path, 1)
            val audio = File(directory, "$session-$sequence.m4a").apply { writeBytes(byteArrayOf(1)) }
            chunks.update(placeholder.copy(
                state = ChunkState.SEALED, finalPath = audio.path, sealedAtUtcMs = 2,
                capturedStartMs = start, capturedEndMs = end, sampleRate = 48_000,
                codec = "aac", durationMs = end - start, checksum = "a".repeat(64),
            ))
            return placeholder.id
        }
    }
}
