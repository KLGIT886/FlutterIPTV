package com.flutteriptv.flutter_iptv

/**
 * TV 原生播放器会话级共享状态。
 *
 * 用于把 Flutter 侧下发的播放期配置带给播放器 Fragment：原生播放器通过
 * [MainActivity] 的 MethodChannel 启动，Fragment 本身只从 arguments 拿静态
 * 参数，因此这类“全局生效”的开关放在这里由 Fragment 初始化时读取。
 */
object TvPlayerSessionStore {
    /** 音量归一化（音频 AGC）开关。 */
    @Volatile
    var volumeNormalization: Boolean = false
}
