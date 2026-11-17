package com.echofold.core.asr

/** 按事件身份去重及世代隔离；可丢弃的标签/临时结果使 seq 不保证连续。 */
class AsrEventGate(private val sessionId: String) {
    init { require(sessionId.isNotBlank()) }

    enum class Verdict { ACCEPTED, DUPLICATE, STALE }
    data class Admission(val verdict: Verdict, val deliverable: List<AsrEvent>, val dropped: Boolean)

    // 会话生命周期内保存身份，不能淘汰后将迟到重放当成新证据。
    private val seenEventIds = HashSet<String>()
    private var currentGeneration = 0L
    private var deliveredCount = 0L
    private var duplicateCount = 0L
    private var staleCount = 0L

    @Synchronized
    fun admit(event: AsrEvent): Admission {
        require(event.sessionId == sessionId)
        if (event.generation < currentGeneration) {
            staleCount++
            return Admission(Verdict.STALE, emptyList(), false)
        }
        if (event.generation > currentGeneration) advanceGeneration(event.generation)
        if (!seenEventIds.add(event.eventId)) {
            duplicateCount++
            return Admission(Verdict.DUPLICATE, emptyList(), false)
        }
        deliveredCount++
        return Admission(Verdict.ACCEPTED, listOf(event), false)
    }

    @Synchronized
    fun advanceGeneration(generation: Long): Long {
        require(generation >= 0)
        if (generation > currentGeneration) {
            currentGeneration = generation
            seenEventIds.clear()
        }
        return currentGeneration
    }

    val generation: Long @Synchronized get() = currentGeneration
    val deliveredEventCount: Long @Synchronized get() = deliveredCount
    val duplicateEventCount: Long @Synchronized get() = duplicateCount
    val staleEventCount: Long @Synchronized get() = staleCount
    val trackedEventIdCount: Int @Synchronized get() = seenEventIds.size
}
