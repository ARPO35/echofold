package com.echofold.capture.service

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Test

/** 录音启停、删除与播放/导出共用同一闸门：冲突必须发生在登记时，不能只在 UI 层提示。 */
class SessionAccessTest {
    private fun clearRecording() {
        SessionAccess.activeRecordingSessionId()?.let { SessionAccess.endRecording(it) }
    }

    @Test
    fun `录音进行中同一会话拒绝删除和导出但其他会话不受影响`() {
        try {
            SessionAccess.beginRecording("session-a")
            val delete = assertThrows(SessionAccessException::class.java) { SessionAccess.beginDelete("session-a") }
            assertEquals("SESSION_ACTIVE", delete.code)
            val read = assertThrows(SessionAccessException::class.java) { SessionAccess.beginRead("session-a") }
            assertEquals("SESSION_ACTIVE", read.code)

            SessionAccess.beginDelete("session-b")
            SessionAccess.endDelete("session-b")
            SessionAccess.beginRead("session-b").close()
        } finally {
            clearRecording()
        }
    }

    @Test
    fun `读租约阻止删除并在释放后恢复`() {
        val lease = SessionAccess.beginRead("session-c")
        assertEquals(1, SessionAccess.readLeaseCount("session-c"))
        val error = assertThrows(SessionAccessException::class.java) { SessionAccess.beginDelete("session-c") }
        assertEquals("SESSION_ACTIVE", error.code)
        lease.close()
        lease.close()
        assertEquals(0, SessionAccess.readLeaseCount("session-c"))
        SessionAccess.beginDelete("session-c")
        SessionAccess.endDelete("session-c")
        assertFalse(SessionAccess.isDeleting("session-c"))
    }

    @Test
    fun `多个读租约全部释放后才允许删除`() {
        val first = SessionAccess.beginRead("session-d")
        val second = SessionAccess.beginRead("session-d")
        assertEquals(2, SessionAccess.readLeaseCount("session-d"))
        first.close()
        assertThrows(SessionAccessException::class.java) { SessionAccess.beginDelete("session-d") }
        second.close()
        SessionAccess.beginDelete("session-d")
        SessionAccess.endDelete("session-d")
    }

    @Test
    fun `删除登记期间拒绝同一会话的录音启动与读租约`() {
        SessionAccess.beginDelete("session-e")
        try {
            assertThrows(SessionAccessException::class.java) { SessionAccess.beginRecording("session-e") }
            assertThrows(SessionAccessException::class.java) { SessionAccess.beginRead("session-e") }
            // 重复删除同会话同样拒绝，避免两个删除同时改写索引。
            assertThrows(SessionAccessException::class.java) { SessionAccess.beginDelete("session-e") }
        } finally {
            SessionAccess.endDelete("session-e")
        }
        SessionAccess.beginRecording("session-e")
        SessionAccess.endRecording("session-e")
        assertNull(SessionAccess.activeRecordingSessionId())
    }

    @Test
    fun `结束非当前会话的录音不会误清活动登记`() {
        try {
            SessionAccess.beginRecording("session-f")
            SessionAccess.endRecording("session-g")
            assertEquals("session-f", SessionAccess.activeRecordingSessionId())
        } finally {
            clearRecording()
        }
    }

    @Test
    fun `暂停录音允许同一会话的播放读取但仍拒绝普通读取和删除`() {
        try {
            SessionAccess.beginRecording("session-h")
            SessionAccess.setRecordingPaused("session-h", true)
            val lease = SessionAccess.beginPlaybackRead("session-h")
            assertEquals(1, SessionAccess.readLeaseCount("session-h"))
            // 导出仍沿用普通读取：暂停中的活动录音不能导出。
            val read = assertThrows(SessionAccessException::class.java) { SessionAccess.beginRead("session-h") }
            assertEquals("SESSION_ACTIVE", read.code)
            // 播放租约与录音登记都保留时，删除继续被拒绝。
            val delete = assertThrows(SessionAccessException::class.java) { SessionAccess.beginDelete("session-h") }
            assertEquals("SESSION_ACTIVE", delete.code)
            lease.close()
            assertEquals(0, SessionAccess.readLeaseCount("session-h"))
        } finally {
            clearRecording()
        }
    }

    @Test
    fun `正在录音的会话拒绝播放读取`() {
        try {
            SessionAccess.beginRecording("session-i")
            val error = assertThrows(SessionAccessException::class.java) { SessionAccess.beginPlaybackRead("session-i") }
            assertEquals("SESSION_ACTIVE", error.code)
        } finally {
            clearRecording()
        }
    }

    @Test
    fun `播放读租约不会阻塞续录登记`() {
        val lease = SessionAccess.beginPlaybackRead("session-l")
        try {
            // 续录只关闭自己的打开读租约并登记录音，不为短期播放读取排队等待。
            SessionAccess.beginRecording("session-l")
            assertEquals("session-l", SessionAccess.activeRecordingSessionId())
        } finally {
            lease.close()
            clearRecording()
        }
    }

    @Test
    fun `暂停标记只作用于当前会话并在继续录音或结束录音时清除`() {
        try {
            SessionAccess.beginRecording("session-j")
            SessionAccess.setRecordingPaused("session-j", true)
            // 非当前会话的标记不影响当前暂停判定。
            SessionAccess.setRecordingPaused("session-k", false)
            SessionAccess.beginPlaybackRead("session-j").close()

            // 恢复录音前清除暂停：同一会话重新拒绝播放读取。
            SessionAccess.setRecordingPaused("session-j", false)
            assertThrows(SessionAccessException::class.java) { SessionAccess.beginPlaybackRead("session-j") }

            // 重新登记同一会话必须回到非暂停状态，不继承上一次标记。
            SessionAccess.setRecordingPaused("session-j", true)
            SessionAccess.beginRecording("session-j")
            assertThrows(SessionAccessException::class.java) { SessionAccess.beginPlaybackRead("session-j") }

            // 结束登记后播放读取回归普通读租约语义，不再受录音态限制。
            SessionAccess.endRecording("session-j")
            assertNull(SessionAccess.activeRecordingSessionId())
            SessionAccess.beginPlaybackRead("session-j").close()
        } finally {
            clearRecording()
        }
    }
}