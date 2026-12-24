package com.flutteriptv.flutter_iptv

import android.util.Log
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorCompletionService
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.ThreadFactory
import java.util.concurrent.atomic.AtomicInteger

/**
 * 记住每个频道上次可用的源、失败源的短期冷却，并提供并发源探活。
 *
 * 额外记忆每个源实测到的分辨率（1080i / 4K 都按像素数落档），起播时优先选
 * 已确认的高画质源，省掉一轮“从第 1 个源开始逐个探活”的等待。
 */
object SourceHealthStore {
    private const val TAG = "SourceHealthStore"
    private const val FAILED_COOLDOWN_MS = 90_000L
    private const val MAX_PARALLEL_PROBES = 3

    private val preferredSourceByChannel = ConcurrentHashMap<String, Int>()
    private val failedSourceTimestamps = ConcurrentHashMap<String, Long>()
    private val sourceQualityByUrl = ConcurrentHashMap<String, Int>()

    private val threadCounter = AtomicInteger(1)
    val backgroundExecutor: ExecutorService = Executors.newCachedThreadPool(
        ThreadFactory { runnable ->
            Thread(runnable, "tv-player-io-${threadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        }
    )

    private val probeExecutor: ExecutorService = Executors.newFixedThreadPool(
        MAX_PARALLEL_PROBES,
        ThreadFactory { runnable ->
            Thread(runnable, "tv-source-probe-${threadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        }
    )

    /** 与播放器解析地址保持一致的 URL 归一化（去掉源标签后缀）。 */
    private fun normalizeUrlKey(url: String): String {
        return url.split('$').firstOrNull()?.trim().orEmpty()
    }

    fun markSuccess(
        channelKey: String,
        sourceIndex: Int,
        url: String,
        width: Int = 0,
        height: Int = 0
    ) {
        if (channelKey.isNotEmpty() && sourceIndex >= 0) {
            preferredSourceByChannel[channelKey] = sourceIndex
        }
        val key = normalizeUrlKey(url)
        if (key.isEmpty()) return
        failedSourceTimestamps.remove(key)
        // 记像素数：1080i 与 1080p 同档，4K（2160p）自然排到前面
        if (width > 0 && height > 0) {
            sourceQualityByUrl[key] = width * height
        }
    }

    fun markFailed(url: String) {
        val key = normalizeUrlKey(url)
        if (key.isEmpty()) return
        failedSourceTimestamps[key] = System.currentTimeMillis()
        RedirectResolver.clearCache(key)
    }

    fun isInCooldown(url: String): Boolean {
        val key = normalizeUrlKey(url)
        val failedAt = failedSourceTimestamps[key] ?: return false
        if (System.currentTimeMillis() - failedAt < FAILED_COOLDOWN_MS) {
            return true
        }
        failedSourceTimestamps.remove(key)
        return false
    }

    /** 该频道是否已记住过可用源。 */
    fun hasPreferredSource(channelKey: String): Boolean =
        preferredSourceByChannel.containsKey(channelKey)

    /** 上次实测到的画质打分（像素数），未知返回 0。 */
    fun qualityScore(url: String): Int = sourceQualityByUrl[normalizeUrlKey(url)] ?: 0

    /**
     * 选择起播源：
     * 1. 显式请求的源（>0）优先；
     * 2. 上次确认可用的源，且不在失败冷却中；
     * 3. 没有历史时，优先上次实测画质最高的健康源；
     * 4. 都不满足则回到第 0 个源。
     */
    fun getInitialSourceIndex(
        channelKey: String,
        sources: List<String>,
        requestedIndex: Int = 0
    ): Int {
        if (sources.isEmpty()) return 0
        if (requestedIndex in 1 until sources.size) {
            return requestedIndex
        }

        val preferred = preferredSourceByChannel[channelKey]
        if (preferred != null && preferred in sources.indices && !isInCooldown(sources[preferred])) {
            return preferred
        }

        val healthy = sources.indices.filter { !isInCooldown(sources[it]) }
        if (healthy.isEmpty()) return 0
        return healthy.maxByOrNull { qualityScore(sources[it]) } ?: 0
    }

    /**
     * 构建环形候选顺序（跳过 [excludeIndexes]），未冷却的源排在冷却中的源之前。
     */
    fun buildCandidateOrder(
        sources: List<String>,
        currentIndex: Int,
        direction: Int = 1,
        excludeIndexes: Set<Int> = emptySet()
    ): List<Int> {
        val n = sources.size
        if (n <= 1) return emptyList()

        val step = if (direction >= 0) 1 else -1
        val healthy = mutableListOf<Int>()
        val cooledDown = mutableListOf<Int>()

        var idx = (currentIndex + step + n) % n
        var visited = 0
        while (visited < n) {
            if (idx !in excludeIndexes) {
                if (isInCooldown(sources[idx])) {
                    cooledDown.add(idx)
                } else {
                    healthy.add(idx)
                }
            }
            idx = (idx + step + n) % n
            visited++
        }

        return healthy + cooledDown
    }

    /**
     * 并发探活候选源（最多 3 路同时在飞），命中第一个可用源后立即返回。
     */
    fun findFirstAvailableSource(
        sources: List<String>,
        candidates: List<Int>,
        userAgent: String,
        isCancelled: () -> Boolean,
        onChecking: ((Int) -> Unit)? = null
    ): Pair<Int, RedirectResolver.ProbeResult>? {
        if (candidates.isEmpty() || isCancelled()) return null

        val completionService =
            ExecutorCompletionService<Pair<Int, RedirectResolver.ProbeResult>>(probeExecutor)
        val pendingFutures = mutableListOf<Future<Pair<Int, RedirectResolver.ProbeResult>>>()
        var nextSubmitPos = 0
        var inFlight = 0

        fun submitNext() {
            if (nextSubmitPos >= candidates.size || isCancelled()) return
            val candidateIndex = candidates[nextSubmitPos++]
            onChecking?.invoke(candidateIndex)
            val future = completionService.submit(Callable {
                val result = RedirectResolver.probeSource(
                    rawUrl = sources[candidateIndex],
                    userAgent = userAgent,
                    isCancelled = isCancelled
                )
                candidateIndex to result
            })
            pendingFutures.add(future)
            inFlight++
        }

        try {
            val initialBatch = minOf(MAX_PARALLEL_PROBES, candidates.size)
            for (i in 0 until initialBatch) {
                submitNext()
            }

            while (inFlight > 0) {
                if (isCancelled()) return null
                val completed = completionService.take()
                inFlight--
                val (idx, result) = try {
                    completed.get()
                } catch (e: Exception) {
                    Log.d(TAG, "Probe task failed: ${e.message}")
                    submitNext()
                    continue
                }

                if (isCancelled()) return null

                if (result.available) {
                    NativeLogger.i(
                        TAG,
                        "✓ 并发探活命中源 ${idx + 1}/${sources.size} (${result.latencyMs}ms): ${result.resolvedUrl}"
                    )
                    return idx to result
                } else {
                    markFailed(sources[idx])
                    NativeLogger.d(
                        TAG,
                        "✗ 源 ${idx + 1}/${sources.size} 探活失败 (${result.reason}, ${result.latencyMs}ms)"
                    )
                    submitNext()
                }
            }
            return null
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            return null
        } finally {
            for (f in pendingFutures) {
                if (!f.isDone) {
                    f.cancel(true)
                }
            }
        }
    }
}
