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
}