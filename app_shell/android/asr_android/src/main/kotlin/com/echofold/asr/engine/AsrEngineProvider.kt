package com.echofold.asr.engine

import com.echofold.asr.internal.requireRuntimeCompatible
import com.echofold.asr.internal.supportsAnyDeviceAbi
import com.echofold.asr.repository.InstallationState
import com.echofold.asr.repository.ModelRepository
import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.AsrEngineException
import com.echofold.core.asr.engine.Resampler
import java.io.File

/**
 * 按 [AsrConfig] 的会话固定 [com.echofold.core.asr.engine.ModelRef] 创建引擎。
 * 创建前重新核对安装存在性、pending-delete、身份、ABI 与运行时版本；任一项不满足都抛
 * [AsrEngineException]，不尝试其他安装或远端 ASR。租约由调用方在创建前申请。
 */
class AsrEngineProvider(
    private val repository: ModelRepository,
    private val runtimeProvider: () -> SherpaRuntime,
    /** 当前 sherpa-onnx 运行时版本，如 `1.10.0`。 */
    private val runtimeVersion: String,
    /** 设备支持的 ABI，按优先级降序（通常来自 `Build.SUPPORTED_ABIS`）。 */
    private val deviceAbis: List<String>,
    private val resampler: Resampler? = null,
    private val onFinalText: (String) -> Unit = {},
    private val onPartialText: (String) -> Unit = {},
) {
    init {
        require(runtimeVersion.isNotBlank()) { "runtimeVersion 不能为空白字符串" }
        require(deviceAbis.isNotEmpty()) { "deviceAbis 不能为空" }
    }

    fun create(config: AsrConfig): AsrEngine {
        val installed = repository.find(config.model.installationId)
            ?: throw AsrEngineException("模型安装不存在：${config.model.installationId}")
        if (installed.state != InstallationState.ACTIVE) {
            // pending-delete 只阻止新租约；已持有租约的会话仍需用固定模型完成重识别。
            if (repository.leaseManager().refCount(config.model.installationId) == 0) {
                throw AsrEngineException(
                    "模型安装处于 pending-delete 且没有活跃租约，不能用于新会话：${config.model.installationId}",
                )
            }
        }
        if (installed.modelId != config.model.modelId ||
            installed.modelVersion != config.model.modelVersion ||
            installed.sha256 != config.model.sha256
        ) {
            throw AsrEngineException(
                "模型身份不一致：索引 ${installed.modelId}@${installed.modelVersion}/${installed.sha256}，" +
                    "会话固定 ${config.model.modelId}@${config.model.modelVersion}/${config.model.sha256}",
            )
        }
        if (!installed.abi.supportsAnyDeviceAbi(deviceAbis)) {
            throw AsrEngineException("模型 ABI 不兼容：模型支持 ${installed.abi}，设备 $deviceAbis")
        }
        requireRuntimeCompatible(
            runtimeVersion,
            installed.runtimeMinVersion,
            onInvalid = { e -> throw AsrEngineException("运行时版本号非法：$runtimeVersion", e) },
            onTooLow = {
                throw AsrEngineException("运行时版本过低：$runtimeVersion < ${installed.runtimeMinVersion}")
            },
        )
        val directory = File(installed.directoryPath)
        val engine = SherpaOnnxEngine(
            runtime = runtimeProvider(),
            modelDirectoryResolver = { ref -> if (ref == config.model) directory else null },
            resampler = resampler,
            onFinalText = onFinalText,
            onPartialText = onPartialText,
        )
        try {
            engine.initialize(config)
        } catch (e: AsrEngineException) {
            engine.close()
            throw e
        } catch (e: Exception) {
            engine.close()
            throw AsrEngineException("引擎初始化失败：${e.message ?: e.javaClass.simpleName}", e)
        }
        return engine
    }

    companion object {
        /** 使用设备 `Build.SUPPORTED_ABIS` 构造 provider（生产入口）。 */
        fun forDevice(
            repository: ModelRepository,
            runtimeProvider: () -> SherpaRuntime,
            runtimeVersion: String,
            resampler: Resampler? = null,
            onFinalText: (String) -> Unit = {},
            onPartialText: (String) -> Unit = {},
        ): AsrEngineProvider = AsrEngineProvider(
            repository = repository,
            runtimeProvider = runtimeProvider,
            runtimeVersion = runtimeVersion,
            deviceAbis = android.os.Build.SUPPORTED_ABIS.toList(),
            resampler = resampler,
            onFinalText = onFinalText,
            onPartialText = onPartialText,
        )
    }
}
