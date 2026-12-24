package com.flutteriptv.flutter_iptv

/**
 * TV 原生播放器会话级共享状态。
 *
 * 频道目录不再塞进 Fragment 的 arguments Bundle：播放列表动辄上千个频道，
 * 走 Bundle 容易触发 TransactionTooLargeException；同时音量归一化这类
 * “全局生效”的开关也放在这里，由 Fragment 初始化时读取。
 */
object TvPlayerSessionStore {
    @Volatile var urls: List<String> = emptyList()
    @Volatile var names: List<String> = emptyList()
    @Volatile var groups: List<String> = emptyList()
    @Volatile var sources: List<List<String>> = emptyList()
    @Volatile var logos: List<String> = emptyList()
    @Volatile var epgIds: List<String> = emptyList()
    @Volatile var isSeekable: List<Boolean> = emptyList()

    /** 音量归一化（音频 AGC）开关。 */
    @Volatile
    var volumeNormalization: Boolean = false

    fun updateCatalog(
        urls: List<String>?,
        names: List<String>?,
        groups: List<String>?,
        sources: List<List<String>>?,
        logos: List<String>?,
        epgIds: List<String>? = null,
        isSeekable: List<Boolean>? = null
    ) {
        if (urls != null) this.urls = ArrayList(urls)
        if (names != null) this.names = ArrayList(names)
        if (groups != null) this.groups = ArrayList(groups)
        if (sources != null) this.sources = sources.map { ArrayList(it) }
        if (logos != null) this.logos = ArrayList(logos)
        if (epgIds != null) this.epgIds = ArrayList(epgIds)
        if (isSeekable != null) this.isSeekable = ArrayList(isSeekable)
    }
}
