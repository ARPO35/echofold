package com.echofold.asr.engine

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.net.URLClassLoader
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.zip.ZipFile

/** 读取真正 AAR 的类，隔离旧测试里的同包假类；不初始化 JNI 或虚构第三方签名。 */
class LocalSherpaApiContractTest {
    @Test
    fun `bundled AAR supplies every local speech reflection contract`() {
        val root = generateSequence(Path.of(System.getProperty("user.dir")).toAbsolutePath()) { it.parent }
            .first { Files.isRegularFile(it.resolve("app_shell/android/app/libs/sherpa-onnx-1.13.6.aar")) }
        val jar = Files.createTempFile("local-sherpa-contract-", ".jar")
        try {
            ZipFile(root.resolve("app_shell/android/app/libs/sherpa-onnx-1.13.6.aar").toFile()).use { zip ->
                zip.getInputStream(zip.getEntry("classes.jar")).use { input ->
                    Files.copy(input, jar, StandardCopyOption.REPLACE_EXISTING)
                }
            }
            val loader = object : URLClassLoader(arrayOf(jar.toUri().toURL()), javaClass.classLoader) {
                override fun loadClass(name: String, resolve: Boolean): Class<*> {
                    if (!name.startsWith("com.k2fsa.sherpa.onnx.")) return super.loadClass(name, resolve)
                    synchronized(this) {
                        val type = findLoadedClass(name) ?: findClass(name)
                        if (resolve) resolveClass(type)
                        return type
                    }
                }
            }
            loader.use {
                fun type(name: String) = Class.forName("com.k2fsa.sherpa.onnx.$name", false, loader)
                fun setter(owner: String, name: String, value: Class<*>) {
                    assertEquals(Void.TYPE, type(owner).getMethod("set$name", value).returnType)
                }
                val int = Integer.TYPE
                val bool = java.lang.Boolean.TYPE
                val string = String::class.java
                val samples = FloatArray::class.java
                val offline = type("OfflineRecognizer")
                val stream = type("OfflineStream")
                val onlineStream = type("OnlineStream")
                val speaker = type("SpeakerEmbeddingExtractor")
                val vad = type("Vad")
                for (name in listOf("OfflineRecognizer", "SpeakerEmbeddingExtractor", "Vad")) {
                    val config = type(if (name == "Vad") "VadModelConfig" else "${name}Config")
                    assertTrue(type(name).constructors.any {
                        it.parameterCount == 2 && it.parameterTypes[0].name == "android.content.res.AssetManager" &&
                            it.parameterTypes[1] == config
                    })
                    type(name).getMethod("release")
                }
                for (name in listOf("OfflineSenseVoiceModelConfig", "OfflineModelConfig", "FeatureConfig", "OfflineRecognizerConfig",
                    "SpeakerEmbeddingExtractorConfig", "SileroVadModelConfig", "VadModelConfig")) type(name).getConstructor()
                setter("OfflineSenseVoiceModelConfig", "Model", string)
                setter("OfflineSenseVoiceModelConfig", "Language", string)
                setter("OfflineSenseVoiceModelConfig", "UseInverseTextNormalization", bool)
                setter("OfflineModelConfig", "SenseVoice", type("OfflineSenseVoiceModelConfig"))
                setter("OfflineModelConfig", "Tokens", string)
                setter("OfflineModelConfig", "NumThreads", int)
                setter("OfflineModelConfig", "Provider", string)
                setter("FeatureConfig", "SampleRate", int)
                setter("FeatureConfig", "FeatureDim", int)
                setter("OfflineRecognizerConfig", "FeatConfig", type("FeatureConfig"))
                setter("OfflineRecognizerConfig", "ModelConfig", type("OfflineModelConfig"))
                setter("OfflineRecognizerConfig", "DecodingMethod", string)
                type("SpeakerEmbeddingExtractorConfig").getConstructor(string, int, bool, string)
                setter("SpeakerEmbeddingExtractorConfig", "NumThreads", int)
                setter("SpeakerEmbeddingExtractorConfig", "Provider", string)
                setter("SileroVadModelConfig", "Model", string)
                setter("SileroVadModelConfig", "WindowSize", int)
                setter("VadModelConfig", "SileroVadModelConfig", type("SileroVadModelConfig"))
                setter("VadModelConfig", "SampleRate", int)
                setter("VadModelConfig", "NumThreads", int)
                setter("VadModelConfig", "Provider", string)
                assertEquals(stream, offline.getMethod("createStream").returnType)
                offline.getMethod("decode", stream)
                val result = offline.getMethod("getResult", stream).returnType
                assertEquals(string, result.getMethod("getText").returnType)
                assertEquals(onlineStream, speaker.getMethod("createStream").returnType)
                assertEquals(bool, speaker.getMethod("isReady", onlineStream).returnType)
                assertEquals(samples, speaker.getMethod("compute", onlineStream).returnType)
                for (kind in listOf(stream, onlineStream)) {
                    kind.getMethod("acceptWaveform", samples, int)
                    kind.getMethod("release")
                }
                onlineStream.getMethod("inputFinished")
                assertEquals(java.lang.Float.TYPE, vad.getMethod("compute", samples).returnType)
                vad.getMethod("reset")
            }
        } finally {
            Files.deleteIfExists(jar)
        }
    }
}
