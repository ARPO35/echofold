package com.echofold.capture.command

import com.echofold.core.model.SessionStatus

enum class RecordingCommandType { START, OPEN, PAUSE, RESUME, STOP }

/** 一条录音控制命令；commandId 是幂等去重的唯一键。 */
data class RecordingCommand(
    val commandId: String,
    val type: RecordingCommandType,
) {
    init {
        require(commandId.isNotBlank()) { "commandId 不能为空白字符串" }
    }
}

enum class RecordingError { MIC_PERMISSION_DENIED, FOREGROUND_UNAVAILABLE, PIPELINE_UNAVAILABLE, ILLEGAL_STATE }

data class RecordingCommandResult(
    val commandId: String,
    val type: RecordingCommandType,
    val accepted: Boolean,
    val status: SessionStatus,
    val error: RecordingError? = null,
) {
    init {
        require(commandId.isNotBlank()) { "commandId 不能为空白字符串" }
        require(accepted || error != null) { "被拒绝的命令必须给出原因" }
    }
}

sealed interface CommandSubmission {
    data class Accepted(val command: RecordingCommand) : CommandSubmission
    data class Duplicate(val result: RecordingCommandResult?) : CommandSubmission
    data object Full : CommandSubmission
}

/** 有界录音命令总线：同一 commandId 只执行一次，结果表按插入顺序淘汰最旧条目。 */
class RecordingCommandBus(
    private val capacity: Int = DEFAULT_CAPACITY,
    private val resultCapacity: Int = DEFAULT_RESULT_CAPACITY,
) {
    init {
        require(capacity > 0) { "命令队列容量必须为正数：$capacity" }
        require(resultCapacity > 0) { "结果表容量必须为正数：$resultCapacity" }
    }

    private val lock = Any()
    private val pending = ArrayDeque<RecordingCommand>()
    private val results = LinkedHashMap<String, RecordingCommandResult>()

    fun enqueue(command: RecordingCommand): CommandSubmission {
        synchronized(lock) {
            results[command.commandId]?.let { return CommandSubmission.Duplicate(it) }
            if (pending.any { it.commandId == command.commandId }) {
                return CommandSubmission.Duplicate(null)
            }
            if (pending.size >= capacity) return CommandSubmission.Full
            pending.addLast(command)
            return CommandSubmission.Accepted(command)
        }
    }

    fun complete(commandId: String, result: RecordingCommandResult): Boolean {
        require(result.commandId == commandId) { "结果与 commandId 不匹配：$commandId / ${result.commandId}" }
        synchronized(lock) {
            if (results.containsKey(commandId)) return false
            results[commandId] = result
            pending.removeAll { it.commandId == commandId }
            while (results.size > resultCapacity) {
                val eldest = results.keys.firstOrNull() ?: break
                results.remove(eldest)
            }
            return true
        }
    }

    fun result(commandId: String): RecordingCommandResult? = synchronized(lock) { results[commandId] }
    val pendingCount: Int get() = synchronized(lock) { pending.size }
    val resultCount: Int get() = synchronized(lock) { results.size }

    companion object {
        const val DEFAULT_CAPACITY: Int = 8
        const val DEFAULT_RESULT_CAPACITY: Int = 64
    }
}
