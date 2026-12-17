package com.echofold.capture.service

class SessionAccessException(val code: String, message: String) : Exception(message)

/**
 * 录音、播放/导出与删除共用的进程内访问闸门。
 * 读租约只与同一会话的删除互斥；暂停中的录音只放开已封存块的播放读取。
 */
object SessionAccess {
    private val lock = Any()
    private var recordingSessionId: String? = null
    private var recordingPaused = false
    private val readLeases = LinkedHashMap<String, Int>()
    private val deleting = LinkedHashSet<String>()

    fun beginRecording(sessionId: String) {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        synchronized(lock) {
            if (sessionId in deleting) {
                throw SessionAccessException("SESSION_ACTIVE", "该会话正在删除，不能开始录音：$sessionId")
            }
            recordingSessionId = sessionId
            recordingPaused = false
        }
    }

    fun endRecording(sessionId: String) {
        synchronized(lock) {
            if (recordingSessionId == sessionId) {
                recordingSessionId = null
                recordingPaused = false
            }
        }
    }

    /** 只对当前登记会话生效；续录前必须清除，否则播放会读到正在追加的块。 */
    fun setRecordingPaused(sessionId: String, paused: Boolean) {
        synchronized(lock) {
            if (recordingSessionId == sessionId) recordingPaused = paused
        }
    }

    fun activeRecordingSessionId(): String? = synchronized(lock) { recordingSessionId }

    fun beginRead(sessionId: String): ReadLease =
        beginLease(sessionId, allowPausedRecording = false, action = "播放或导出")

    fun beginPlaybackRead(sessionId: String): ReadLease =
        beginLease(sessionId, allowPausedRecording = true, action = "播放")

    private fun beginLease(sessionId: String, allowPausedRecording: Boolean, action: String): ReadLease {
        synchronized(lock) {
            if (recordingSessionId == sessionId && !(allowPausedRecording && recordingPaused)) {
                throw SessionAccessException("SESSION_ACTIVE", "录音进行中，不能$action：$sessionId")
            }
            if (sessionId in deleting) {
                throw SessionAccessException("SESSION_ACTIVE", "会话正在删除，不能$action：$sessionId")
            }
            readLeases[sessionId] = (readLeases[sessionId] ?: 0) + 1
        }
        return ReadLease(sessionId)
    }

    fun beginDelete(sessionId: String) {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        synchronized(lock) {
            if (recordingSessionId == sessionId) {
                throw SessionAccessException("SESSION_ACTIVE", "录音进行中，不能删除：$sessionId")
            }
            if ((readLeases[sessionId] ?: 0) > 0) {
                throw SessionAccessException("SESSION_ACTIVE", "会话正在播放或导出，不能删除：$sessionId")
            }
            if (!deleting.add(sessionId)) {
                throw SessionAccessException("SESSION_ACTIVE", "会话删除正在进行：$sessionId")
            }
        }
    }

    fun endDelete(sessionId: String) {
        synchronized(lock) { deleting.remove(sessionId) }
    }

    fun isDeleting(sessionId: String): Boolean = synchronized(lock) { sessionId in deleting }

    fun readLeaseCount(sessionId: String): Int = synchronized(lock) { readLeases[sessionId] ?: 0 }

    class ReadLease internal constructor(private val sessionId: String) : AutoCloseable {
        private var closed = false

        override fun close() {
            synchronized(lock) {
                if (closed) return
                closed = true
                val count = readLeases[sessionId] ?: return
                if (count <= 1) readLeases.remove(sessionId) else readLeases[sessionId] = count - 1
            }
        }
    }
}
