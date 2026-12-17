package com.echofold.asr.trust

import com.echofold.asr.model.KeyTransitionDeclaration

/** 过渡声明的新密钥代数必须严格高于旧密钥；否则交给调用方抛各自异常。 */
internal inline fun requireTransitionGenerationAbove(
    fromKey: TrustedKey,
    transition: KeyTransitionDeclaration,
    fail: (String, Throwable?) -> Nothing,
) {
    if (transition.toGeneration <= fromKey.generation) {
        fail("过渡声明的新密钥代数必须高于旧密钥：${transition.toGeneration} <= ${fromKey.generation}", null)
    }
}

/** 用旧受信密钥验签过渡声明；材料非法或签名不符时交给调用方抛各自异常。 */
internal inline fun verifyTransitionSignature(
    fromKey: TrustedKey,
    transition: KeyTransitionDeclaration,
    fail: (String, Throwable?) -> Nothing,
) {
    val verified = try {
        fromKey.verify(transition.canonicalBytes(), transition.signatureBase64)
    } catch (e: IllegalArgumentException) {
        fail("过渡声明签名材料非法：${e.message}", e)
    }
    if (!verified) fail("过渡声明签名验证失败：${transition.fromKeyId} -> ${transition.toKeyId}", null)
}

internal fun KeyTransitionDeclaration.toTrustedKey(): TrustedKey =
    TrustedKey(toKeyId, toPublicKeyBase64, toGeneration)
