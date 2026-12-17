package com.echofold.asr.trust

import com.echofold.asr.model.KeyTransitionDeclaration

/**
 * 内置受信密钥。[generation] 只描述密钥在轮换链上的代数；清单的 `signatureGeneration`
 * 是渠道维度的单调计数，两者都不允许回退。
 */
data class TrustedKey(
    val keyId: String,
    /** Base64 编码的 Ed25519 公钥（32 字节原始或 X.509 DER）。 */
    val publicKeyBase64: String,
    val generation: Long,
) {
    init {
        require(KEY_ID_PATTERN.matches(keyId)) { "受信密钥 ID 不合法：$keyId" }
        require(generation >= 1L) { "受信密钥代数必须为正数：$generation" }
        Ed25519.requireValidPublicKey(publicKeyBase64)
    }

    fun verify(message: ByteArray, signatureBase64: String): Boolean =
        Ed25519.verify(publicKeyBase64, message, signatureBase64)

    private companion object {
        val KEY_ID_PATTERN = Regex("^[A-Za-z0-9._-]{1,64}$")
    }
}

/** 受信密钥注册表或过渡声明不合法。 */
class TrustedKeyException(message: String, cause: Throwable? = null) : IllegalArgumentException(message, cause)

/**
 * 内置受信密钥注册表（应用打包时固化），可选携带旧钥签名的过渡声明。
 * 构造即完成过渡声明验签；任何一条无法验证都会使整个注册表构造失败（fail closed）。
 */
class TrustedKeyRegistry private constructor(
    private val keysById: Map<String, TrustedKey>,
) {
    fun find(keyId: String): TrustedKey? = keysById[keyId]

    companion object {
        fun empty(): TrustedKeyRegistry = TrustedKeyRegistry(emptyMap())

        fun of(keys: List<TrustedKey>, transitions: List<KeyTransitionDeclaration> = emptyList()): TrustedKeyRegistry {
            if (keys.isEmpty()) throw TrustedKeyException("受信密钥列表不能为空")
            val registered = LinkedHashMap<String, TrustedKey>()
            for (key in keys) {
                if (registered.put(key.keyId, key) != null) {
                    throw TrustedKeyException("重复的受信密钥 ID：${key.keyId}")
                }
            }
            for (transition in transitions) {
                val from = registered[transition.fromKeyId]
                    ?: throw TrustedKeyException("过渡声明引用了未知的旧密钥：${transition.fromKeyId}")
                requireTransitionGenerationAbove(from, transition, ::fail)
                val existing = registered[transition.toKeyId]
                if (existing != null) {
                    if (existing.publicKeyBase64 != transition.toPublicKeyBase64 || existing.generation != transition.toGeneration) {
                        throw TrustedKeyException("过渡声明的目标密钥与已注册密钥冲突：${transition.toKeyId}")
                    }
                    continue
                }
                verifyTransitionSignature(from, transition, ::fail)
                registered[transition.toKeyId] = transition.toTrustedKey()
            }
            return TrustedKeyRegistry(registered)
        }

        private fun fail(message: String, cause: Throwable?): Nothing =
            throw TrustedKeyException(message, cause)
    }
}
