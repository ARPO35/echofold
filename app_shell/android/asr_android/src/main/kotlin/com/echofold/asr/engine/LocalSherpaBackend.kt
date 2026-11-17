package com.echofold.asr.engine

import com.echofold.core.asr.engine.AsrEngineException
import java.io.Closeable
import java.io.File
import java.lang.reflect.InvocationTargetException

/** 应用自己的推理边界；测试替身不冒充第三方 sherpa 类。 */
internal interface LocalSpeechBackend : Closeable {
    fun recognize(samples: FloatArray): String
    fun newVad(): LocalVad
    fun embedding(samples: FloatArray): FloatArray?
}

internal interface LocalVad : Closeable {
    fun probability(window: FloatArray): Float
    fun reset()
}

/** 只绑定官方 1.13.6 API，CPU 权重由 runtime 持有，不在会话之间共享 stream。 */
internal class LocalSherpaBackend(private val directory: File, private val threads: Int) : LocalSpeechBackend {
    private val api = LocalSherpaApi()
    private val recognitionLock = Any()
    private val speakerLock = Any()
    private var speaker: Any? = null
    private val recognizer: Any

    init {
        val sense = api.config("OfflineSenseVoiceModelConfig")
        api.set(sense, "Model", file("model.int8.onnx"))
        api.set(sense, "Language", "")
        api.set(sense, "UseInverseTextNormalization", true)
        val model = api.config("OfflineModelConfig")
        api.set(model, "SenseVoice", sense)
        api.set(model, "Tokens", file("tokens.txt"))
        api.set(model, "NumThreads", threads)
        api.set(model, "Provider", "cpu")
        val features = api.config("FeatureConfig")
        api.set(features, "SampleRate", SAMPLE_RATE)
        api.set(features, "FeatureDim", 80)
        val config = api.config("OfflineRecognizerConfig")
        api.set(config, "FeatConfig", features)
        api.set(config, "ModelConfig", model)
        api.set(config, "DecodingMethod", "greedy_search")
        recognizer = api.native("OfflineRecognizer", config)
    }

    override fun recognize(samples: FloatArray): String = synchronized(recognitionLock) {
        val stream = api.call(recognizer, "createStream")!!
        try {
            api.call(stream, "acceptWaveform", samples, SAMPLE_RATE)
            api.call(recognizer, "decode", stream)
            val result = api.call(recognizer, "getResult", stream)!!
            (api.call(result, "getText") as String).trim()
        } finally {
            api.call(stream, "release")
        }
    }

    override fun newVad(): LocalVad {
        val silero = api.config("SileroVadModelConfig")
        api.set(silero, "Model", file("silero_vad.onnx"))
        api.set(silero, "WindowSize", VAD_WINDOW)
        val config = api.config("VadModelConfig")
        api.set(config, "SileroVadModelConfig", silero)
        api.set(config, "SampleRate", SAMPLE_RATE)
        api.set(config, "NumThreads", 1)
        api.set(config, "Provider", "cpu")
        val vad = api.native("Vad", config)
        return object : LocalVad {
            override fun probability(window: FloatArray): Float = api.call(vad, "compute", window) as Float
            override fun reset() { api.call(vad, "reset") }
            override fun close() { api.call(vad, "release") }
        }
    }

    override fun embedding(samples: FloatArray): FloatArray? = synchronized(speakerLock) {
        // 声纹延迟初始化；加载失败只影响 speaker 车道，不能阻止文字与录音。
        val extractor = speaker ?: run {
            val config = api.speakerConfig(file("speaker.onnx"))
            api.native("SpeakerEmbeddingExtractor", config).also { speaker = it }
        }
        val stream = api.call(extractor, "createStream")!!
        try {
            api.call(stream, "acceptWaveform", samples, SAMPLE_RATE)
            api.call(stream, "inputFinished")
            if (api.call(extractor, "isReady", stream) as Boolean) {
                api.call(extractor, "compute", stream) as FloatArray
            } else null
        } finally {
            api.call(stream, "release")
        }
    }

    override fun close() {
        try {
            synchronized(recognitionLock) { api.call(recognizer, "release") }
        } finally {
            synchronized(speakerLock) {
                speaker?.let { api.call(it, "release") }
                speaker = null
            }
        }
    }

    private fun file(name: String): String {
        val file = File(directory, name)
        if (!file.isFile) throw AsrEngineException("本地语音模型缺少 $name")
        return file.absolutePath
    }
}

/** 反射方法按真实参数类型解析并缓存，不在每个 VAD 窗口扫描全部方法。 */
internal class LocalSherpaApi {
    private val methods = java.util.concurrent.ConcurrentHashMap<String, java.lang.reflect.Method>()
    fun config(name: String): Any = type(name).getConstructor().newInstance()
    fun speakerConfig(model: String): Any = guarded {
        type("SpeakerEmbeddingExtractorConfig")
            .getConstructor(String::class.java, Integer.TYPE, java.lang.Boolean.TYPE, String::class.java)
            .newInstance(model, 1, false, "cpu")
    }!!
    fun native(name: String, config: Any): Any = guarded {
        type(name).getConstructor(Class.forName("android.content.res.AssetManager"), config.javaClass)
            .newInstance(null, config)
    }!!
    fun set(target: Any, property: String, value: Any) { call(target, "set$property", value) }
    fun call(target: Any, name: String, vararg arguments: Any): Any? = guarded {
        val key = target.javaClass.name + ":" + name
        val method = methods.getOrPut(key) {
            target.javaClass.getMethod(name, *arguments.map { value ->
                when (value) {
                    is Int -> Integer.TYPE
                    is Float -> java.lang.Float.TYPE
                    is Boolean -> java.lang.Boolean.TYPE
                    else -> value.javaClass
                }
            }.toTypedArray())
        }
        method.invoke(target, *arguments)
    }
    private fun type(name: String): Class<*> = Class.forName("com.k2fsa.sherpa.onnx.$name")
    private fun guarded(action: () -> Any?): Any? = try {
        action()
    } catch (error: InvocationTargetException) {
        throw AsrEngineException("sherpa 本地推理失败：${error.targetException.message}", error.targetException)
    } catch (error: ReflectiveOperationException) {
        throw AsrEngineException("sherpa 1.13.6 接口不可用：${error.message}", error)
    }
}

internal const val SAMPLE_RATE = 16_000
internal const val VAD_WINDOW = 512
