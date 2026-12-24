package com.flutteriptv.flutter_iptv

import androidx.media3.common.MediaItem
import androidx.media3.exoplayer.rtsp.RtspMediaSource
import androidx.media3.exoplayer.source.MediaSource
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import javax.net.SocketFactory

/**
 * RTSP 播放支持（带连接超时的 RtspMediaSource）。
 *
 * 背景：Media3 默认的 RtspClient SocketFactory 断言式阻塞 connect 且没有超时，
 * 遇到不可达的 RTSP 主机时会把 ExoPlayer 的播放线程卡住 1~2 分钟，
 * 期间后续切台、返回等操作全部无响应。这里提供一个强制超时的 SocketFactory，
 * 并统一创建 RtspMediaSource，把最坏等待收敛到 [RTSP_CONNECT_TIMEOUT_MS]。
 *
 * 代码取自上游 FlutterIPTV 的 TvPlayerCore 中 RTSP 相关片段；本地没有引入其完整
 * 抽象（TvPlayerCore），故单独收敛在本对象内，避免改动现有播放器结构。
 */
object RtspMediaSourceSupport {
    private const val RTSP_CONNECT_TIMEOUT_MS = 3_000
    private const val RTSP_TIMEOUT_MS = 5_000L

    /**
     * 有界 TCP connect 的 SocketFactory。
     *
     * Media3 默认实现直接 `Socket(host, port)`，没有 connect 超时；这里改为
     * `Socket.connect(remote, timeout)`，超时抛 IOException 交给上层按播放失败处理。
     */
    private class TimeoutSocketFactory(
        private val connectTimeoutMs: Int = RTSP_CONNECT_TIMEOUT_MS
    ) : SocketFactory() {
        override fun createSocket(): Socket = Socket()

        override fun createSocket(host: String, port: Int): Socket =
            connectWithTimeout(InetSocketAddress(host, port))

        override fun createSocket(
            host: String,
            port: Int,
            localHost: InetAddress,
            localPort: Int
        ): Socket = connectWithTimeout(
            InetSocketAddress(host, port),
            InetSocketAddress(localHost, localPort)
        )

        override fun createSocket(host: InetAddress, port: Int): Socket =
            connectWithTimeout(InetSocketAddress(host, port))

        override fun createSocket(
            address: InetAddress,
            port: Int,
            localAddress: InetAddress,
            localPort: Int
        ): Socket = connectWithTimeout(
            InetSocketAddress(address, port),
            InetSocketAddress(localAddress, localPort)
        )

        private fun connectWithTimeout(
            remote: InetSocketAddress,
            local: InetSocketAddress? = null
        ): Socket {
            val socket = Socket()
            try {
                if (local != null) {
                    socket.bind(local)
                }
                socket.connect(remote, connectTimeoutMs)
                return socket
            } catch (e: IOException) {
                try {
                    socket.close()
                } catch (_: Exception) {
                }
                throw e
            }
        }
    }

    private val rtspSocketFactory: SocketFactory = TimeoutSocketFactory(RTSP_CONNECT_TIMEOUT_MS)

    /** 去掉 IPTV 源标签（`$` 之后的内容）与 `|Header=...` 尾缀后的协议判断。 */
    fun isRtspUrl(url: String): Boolean {
        val clean = url.split('$').firstOrNull()?.trim().orEmpty()
        val lower = clean.lowercase()
        return lower.startsWith("rtsp://") || lower.startsWith("rtsps://")
    }

    /**
     * 创建带超时保护的 RtspMediaSource。
     *
     * @param resolvedUrl 已解析 302 后的真实地址
     * @param userAgent   与其它播放路径保持一致的自定义 UA
     */
    fun createMediaSource(
        resolvedUrl: String,
        userAgent: String
    ): MediaSource {
        val clean = resolvedUrl.split('$').firstOrNull()?.trim().orEmpty()
        return RtspMediaSource.Factory()
            .setSocketFactory(rtspSocketFactory)
            .setTimeoutMs(RTSP_TIMEOUT_MS)
            .setUserAgent(userAgent)
            .createMediaSource(MediaItem.fromUri(clean))
    }
}
