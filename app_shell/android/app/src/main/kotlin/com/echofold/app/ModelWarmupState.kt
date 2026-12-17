package com.echofold.app

/** 模型预热状态机（无 Android 依赖）；失败原因保留在 Failed，不静默降级。 */
internal class ModelWarmupState {
    sealed interface Phase {
        data class Idle(val message: String?) : Phase
        data class Loading(val installationId: String) : Phase
        data class Ready(val installationId: String) : Phase
        data class Failed(val installationId: String?, val message: String) : Phase
    }

    @Volatile
    var phase: Phase = Phase.Idle(null)
        private set

    fun readyInstallationId(): String? = (phase as? Phase.Ready)?.installationId
    val isLoading: Boolean get() = phase is Phase.Loading
    fun failure(): Phase.Failed? = phase as? Phase.Failed

    fun markIdle(message: String?) { phase = Phase.Idle(message) }
    fun markLoading(installationId: String) { phase = Phase.Loading(installationId) }
    fun markReady(installationId: String) { phase = Phase.Ready(installationId) }
    fun markFailed(installationId: String?, message: String) { phase = Phase.Failed(installationId, message) }

    fun toStatusMap(): Map<String, Any?> = when (val p = phase) {
        is Phase.Idle -> mapOf("state" to "idle", "message" to p.message)
        is Phase.Loading -> mapOf("state" to "loading", "installationId" to p.installationId)
        is Phase.Ready -> mapOf("state" to "ready", "installationId" to p.installationId)
        is Phase.Failed -> mapOf(
            "state" to "failed",
            "installationId" to p.installationId,
            "message" to p.message,
        )
    }
}
