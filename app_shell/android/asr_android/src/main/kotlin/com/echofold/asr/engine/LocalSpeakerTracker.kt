package com.echofold.asr.engine

import kotlin.math.sqrt

/** 会话内匿名身份，保守阈值未经课堂标定；相似度不是正确率。 */
internal class LocalSpeakerTracker {
    data class Match(val id: String?, val similarity: Double?)
    private data class Cluster(val id: String, val center: FloatArray, var observations: Int)
    private val clusters = ArrayList<Cluster>()

    fun assign(embedding: FloatArray): Match {
        val vector = normalized(embedding) ?: return Match(null, null)
        var best: Cluster? = null
        var bestScore = -1.0
        var secondScore = -1.0
        for (cluster in clusters) {
            val score = cosine(vector, cluster.center)
            if (score > bestScore) {
                secondScore = bestScore
                bestScore = score
                best = cluster
            } else if (score > secondScore) secondScore = score
        }
        if (best != null && bestScore >= 0.70 && bestScore - secondScore >= 0.08) {
            val weight = 1f / minOf(best.observations + 1, 20)
            for (index in vector.indices) best.center[index] = best.center[index] * (1 - weight) + vector[index] * weight
            normalizeInPlace(best.center)
            best.observations++
            return Match(best.id, bestScore)
        }
        // 模糊相似度不强行分配或产生新身份，也不污染聚类中心。
        if (bestScore >= 0.45 || clusters.size >= 32) return Match(null, bestScore.takeIf { it >= 0 })
        val id = "speaker-${clusters.size + 1}"
        clusters.add(Cluster(id, vector, 1))
        return Match(id, null)
    }

    companion object {
        fun cosine(left: FloatArray, right: FloatArray): Double {
            if (left.size != right.size || left.isEmpty()) return -1.0
            var dot = 0.0
            var leftNorm = 0.0
            var rightNorm = 0.0
            for (index in left.indices) {
                dot += left[index].toDouble() * right[index]
                leftNorm += left[index].toDouble() * left[index]
                rightNorm += right[index].toDouble() * right[index]
            }
            val divisor = sqrt(leftNorm * rightNorm)
            return if (divisor > 0 && divisor.isFinite() && dot.isFinite()) (dot / divisor).coerceIn(-1.0, 1.0) else -1.0
        }

        private fun normalized(input: FloatArray): FloatArray? {
            if (input.isEmpty() || input.any { !it.isFinite() }) return null
            val copy = input.copyOf()
            return if (normalizeInPlace(copy)) copy else null
        }

        private fun normalizeInPlace(input: FloatArray): Boolean {
            var norm = 0.0
            for (value in input) norm += value.toDouble() * value
            if (norm <= 0 || !norm.isFinite()) return false
            val scale = (1 / sqrt(norm)).toFloat()
            for (index in input.indices) input[index] *= scale
            return true
        }
    }
}
