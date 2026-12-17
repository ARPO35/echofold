package com.echofold.capture.pcm

import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.AsrEngineException
import com.echofold.core.asr.engine.PcmFrame

/** 会话语句边界；暂停与封存前必须先排空 PCM 再调用。 */
interface LifecycleAsrSink : AsrSink {
    fun finishSegment()
    fun close()
}

/** 已初始化、绑定单一会话的 PCM 消费者；失败粘性，关闭幂等。 */
class SessionAsrSink(
    private val sessionId: String,
    private val engine: AsrEngine,
    private val onFailure: (AsrEngineException) -> Unit = {},
) : LifecycleAsrSink {
    @Volatile private var closed = false
    private var terminalFailure: AsrEngineException? = null

    init {
        require(sessionId.isNotBlank())
    }

    @Synchronized
    override fun accept(frame: PcmFrame) {
        if (closed) throw AsrEngineException("ASR 会话已关闭：$sessionId")
        terminalFailure?.let { throw it }
        if (frame.sessionId != sessionId) {
            throw AsrEngineException("PCM 会话不匹配：${frame.sessionId} != $sessionId")
        }
        try {
            engine.acceptPcm(frame)
        } catch (error: Exception) {
            fail("ASR PCM 处理失败", error)
        }
    }

    @Synchronized
    override fun finishSegment() {
        if (closed) return
        // 失败已保留，不得重放 PCM 或再次冲刷制造重复证据。
        terminalFailure?.let { throw it }
        try {
            engine.flushSegment()
        } catch (error: Exception) {
            fail("ASR 分段冲刷失败", error)
        }
    }

    private fun fail(prefix: String, error: Exception): Nothing {
        val failure = error as? AsrEngineException
            ?: AsrEngineException("$prefix：${error.message ?: error.javaClass.simpleName}", error)
        terminalFailure = failure
        onFailure(failure)
        throw failure
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        engine.close()
    }
}
