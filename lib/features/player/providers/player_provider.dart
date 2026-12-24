import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../../core/player/mpv_tuner.dart';
import 'dart:io';
import 'dart:async';
import 'dart:math' as math;

import '../../../core/models/channel.dart';
import '../../../core/platform/platform_detector.dart';
import '../../../core/utils/mpv_error_classifier.dart';
import '../../../core/utils/stream_reachability.dart';
import '../../../core/utils/audio_normalizer.dart';
import '../../../core/utils/audio_track_selector.dart';
import '../../../core/utils/stream_seekability_detector.dart';
import '../../../core/services/service_locator.dart';
import '../../../core/services/channel_test_service.dart';
import '../../../core/services/log_service.dart';
import '../../settings/providers/settings_provider.dart';

enum PlayerState {
  idle,
  loading,
  playing,
  paused,
  error,
  buffering,
}

/// Unified player provider that uses:
/// - Native Android Activity (via MethodChannel) on Android TV for best 4K performance
/// - media_kit on all other platforms (Windows, Android phone/tablet, etc.)
class PlayerProvider extends ChangeNotifier {
  // media_kit player (for all platforms except Android TV)
  Player? _mediaKitPlayer;
  /// 当前正在打开的流地址，用于识别上一路流迟到的传输层错误。
  String? _activeStreamUrl;
  VideoController? _videoController;

  // Common state
  Channel? _currentChannel;
  PlayerState _state = PlayerState.idle;
  String? _error;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _volume = 1.0;
  bool _isMuted = false;
  double _playbackSpeed = 1.0;
  bool _isFullscreen = false;
  bool _controlsVisible = true;
  int _volumeBoostDb = 0;

  int _retryCount = 0;
  static const int _maxRetries = 2; // 改为重试2次
  Timer? _retryTimer;
  bool _isAutoSwitching = false; // 标记是否正在自动切换源
  bool _isAutoDetecting = false; // 标记是否正在自动检测源
  bool _isSoftwareDecoding = false;

  // 软解回退是「针对当次播放的临时降级」，不是可持久的状态。
  // 一旦触发，_initMediaKitPlayer(useSoftwareDecoding: true) 会把整个 Player
  // 重建为 hwdec=no；若不记录并在换频道时恢复，偶发的一次硬解失败就会把
  // 整个会话永久钉死在软解（4K 卡顿 + HLG 色彩异常），只能重启应用恢复。
  bool _softwareFallbackActive = false;
  int? _fallbackChannelId;
  /// 本次会话内确认过「硬解起播失败、必须软解」的频道集合。
  ///
  /// 软解回退本身靠错误回调触发，而 `_attemptSoftwareFallback` 有 8 秒全局节流：
  /// 8K 频道 → 普通频道 → 8K 的快速来回切换中，第二次回到 8K 时回退会被节流
  /// 直接抑制，表现为「切过去还是硬解、一直黑屏」。记住频道身份后，这类频道
  /// 再次播放时直接以软解重建，不再依赖错误回调。
  final Set<int> _softwareRequiredChannels = {};

  bool _noVideoFallbackAttempted = false;
  bool _allowSoftwareFallback = true;
  /// 上次软回退时刻，用于节流，截断「无画面误判 / error 连发 / 快速切台」
  /// 反复触发软回退+重建播放器 的死循环。
  DateTime? _lastSoftwareFallbackAt;
  /// 本会话是否出现过视频画面（宽度>0）。
  ///
  /// 一旦见过画面，说明视频链路正常，此后 no-video 兜底不再触发——因为切台/
  /// 重建瞬间宽度会被重置为 0，此时兜底会误判"无画面"并触发**软回退重建 + 重播**，
  /// 形成死循环（表现为起播慢 / 黑屏），严重时拖垮原生层。
  ///
  /// 注意：这是**会话级**（不随换台重置）的有意设计——若改成每次起播重置，
  /// 上述"切台瞬间 width=0"的误判就会被放回来，起播反而变慢（实测结论）。
  /// 代价：真正"有声音无画面"的源在本会话内不再享受该兜底。
  bool _hasSeenVideo = false;
  /// 切台期间画面是否仍可能是上一频道的内容。
  ///
  /// mpv 在 `open()` 内部先 `stop` 再 `loadfile`，嵌入式渲染在上一个文件被卸载后
  /// 不会主动画黑帧，纹理里留着上一频道的最后一帧；这段时间（302 解析、滤镜设置、
  /// 新流解复用/解码）里旧画面会一直挂在屏幕上。
  ///
  /// 该标记从发起切台起置 true（此时旧流甚至还在正常渲染），到当前流视频链就绪
  /// （width > 0）才置 false；期间 UI 用不透明黑底遮住视频层，避免看到旧画面。
  bool _videoSurfaceStale = false;
  /// 同一 Player 的 open 串行链：快速连续切台时若并发 open，
  /// 会在原生层（先 stop 再 load）争用，导致起播失败与崩溃。
  Future<void>? _openSerial;
  String _windowsHwdecMode = 'auto-safe';
  String _d3d11vppMode = 'bob';
  bool _isDisposed = false;
  StreamSubscription<VideoParams>? _videoParamsSubscription;

  // media_kit 事件订阅句柄。重建播放器（软解回退 / 缓冲强度变更）前必须全部取消，
  // 否则旧 Player 的回调会继续触发 notifyListeners 并访问已释放的原生实例。
  final List<StreamSubscription<dynamic>> _playerSubscriptions = [];

  // 播放代际计数器：playChannel 内含 302 解析、滤镜设置、open 等多个挂起点，
  // 快速连续切台时旧流程完成后必须能自我作废，避免把旧流写进播放器。
  int _playbackGeneration = 0;

  // 播放器重建中标记：error 回调可能连发，需防止软解回退重入。
  bool _isReinitializingPlayer = false;

  bool _deinterlaceConfiguredForCurrentStream = false;
  bool _initialHwdecSet = false;
  /// 上一次实际写入 mpv 的 hwdec 值（空串表示未知/尚未写入）。
  ///
  /// 异步阶段会为 1080i 临时改写 hwdec（如 d3d11va-copy）。这个值会留在 mpv
  /// 上被下一路流继承，而纠正逻辑在 videoParams 回调里——解码失败的新流
  /// 根本不会触发该回调，于是旧值一直留着，表现为切台后仍是硬解、黑屏。
  /// 因此换台时在 open() 之前按本字段判断是否需要把 hwdec 归位。
  String _appliedHwdec = '';
  int _deinterlaceGeneration = 0; // 代际计数器，用于检测过时的 videoParams 回调
  String _videoOutput = 'auto';
  String _vo = 'unknown';

  // O5: 记录一次"起播"的起点时间戳与首帧是否已上报，用于度量真实起播耗时（首帧）。
  DateTime? _playStartTimestamp;
  bool _firstFrameReported = false;
  int _bufferSize = 0; // 当前缓冲强度对应的缓冲区大小（用于恢复非FCC流的demuxer设置）

  // Override duration for catchup playback
  Duration? _overrideDuration;

  // 音量归一化：Windows 走 WASAPI 闭环 AGC（media_kit），Android 手机走系统音效
  bool _volumeNormalization = false;
  // 当前施加到 mpv 的线性音量（含增强与归一化），用于反推原始电平
  double _appliedLinearScale = 1.0;
  late final WindowsLoudnessController _windowsLoudness =
      WindowsLoudnessController(
    isActive: () => _mediaKitPlayer?.state.playing ?? false,
    getAppliedLinearScale: () => _appliedLinearScale,
    onGainChanged: (_) => _applyVolume(),
  );

  // 真实音轨（已过滤 auto/no 哨兵）与当前选中的音轨 id
  List<AudioTrack> _audioTracks = const [];
  String? _activeAudioTrackId;
  // 用户在音轨面板里显式选择的轨道（默认 auto，交给播放器自己挑）
  AudioTrack _selectedAudioTrack = AudioTrack.auto();
  // 自动优选命中健康轨道时为 true，音轨面板据此显示「已自动优选」
  bool _autoSelectedHealthyAudioTrack = false;

  // 运行时可拖动性探测（区分点播/回放与滚动窗口直播）
  final StreamSeekabilityTracker _seekability = StreamSeekabilityTracker();

  // On Android TV, we use native player via Activity, so don't init any Flutter player
  // On Android phone/tablet and other platforms, use media_kit
  bool get _useNativePlayer => Platform.isAndroid && PlatformDetector.isTV;

  // Getters
  Player? get player => _mediaKitPlayer;
  VideoController? get videoController => _videoController;

  Channel? get currentChannel => _currentChannel;
  PlayerState get state => _state;
  String? get error => _error;
  Duration get position => _position;
  Duration get duration {
    // Return override duration if set and player reports zero/small duration
    if (_overrideDuration != null && _duration.inSeconds < 10) {
      return _overrideDuration!;
    }
    return _duration;
  }

  double get volume => _volume;
  bool get isMuted => _isMuted;

  // 音轨：候选列表、用户选择项、实际生效轨道与自动优选状态
  List<AudioTrack> get audioTracks => List.unmodifiable(_audioTracks);
  AudioTrack get selectedAudioTrack => _selectedAudioTrack;
  String? get activeAudioTrackId => _activeAudioTrackId;
  bool get isAutoSelectedHealthyAudioTrack => _autoSelectedHealthyAudioTrack;

  /// 实际生效的音轨：用户显式选择时用选择项，否则取播放器报告的默认轨道。
  AudioTrack? get activeAudioTrack {
    if (_audioTracks.isEmpty) return null;
    final targetId = AudioTrackSelector.isRealTrack(_selectedAudioTrack)
        ? _selectedAudioTrack.id
        : _activeAudioTrackId;
    if (targetId != null) {
      for (final track in _audioTracks) {
        if (track.id == targetId) return track;
      }
    }
    return AudioTrackSelector.defaultActiveTrack(_audioTracks);
  }

  /// 切换音轨。[userInitiated] 为 true 表示来自音轨选择面板。
  Future<void> setAudioTrack(AudioTrack track,
      {bool userInitiated = false}) async {
    _selectedAudioTrack = track;
    if (AudioTrackSelector.isRealTrack(track)) {
      _activeAudioTrackId = track.id;
    }
    if (userInitiated) {
      _autoSelectedHealthyAudioTrack = false;
    }
    try {
      await _mediaKitPlayer?.setAudioTrack(track);
    } catch (error) {
      ServiceLocator.log.w('切换音轨失败: $error', tag: 'PlayerProvider');
    }
    notifyListeners();
  }

  double get playbackSpeed => _playbackSpeed;
  bool get isFullscreen => _isFullscreen;
  bool get controlsVisible => _controlsVisible;

  bool get isPlaying => _state == PlayerState.playing;
  bool get isLoading =>
      _state == PlayerState.loading || _state == PlayerState.buffering;
  bool get hasError => _state == PlayerState.error && _error != null;

  /// 切台过渡期内为 true：视频层可能还是上一频道残留的最后一帧，
  /// UI 应在此置位期间用不透明黑底盖住 [videoController] 的画面。
  bool get isVideoSurfaceStale => _videoSurfaceStale;

  /// Create Media object.
  /// User-Agent 已通过全局 mpv 属性 http-header-fields 统一设置（见 _initMediaKitPlayer），
  /// 此处不再传 httpHeaders，避免 media_kit 为每个 Media 生成临时播放列表文件来传递
  /// header，从而减少起播时的额外磁盘 I/O 与解析（O1）。
  Media _createMedia(String url) {
    return Media(url);
  }

  /// O5: 标记一次起播起点，供缓冲监听在首帧就绪时计算"真实起播耗时"。
  void _markPlayStart(DateTime start) {
    _playStartTimestamp = start;
    _firstFrameReported = false;
    // 换台/重新起播：重置归一化增益并启用快速适配
    _windowsLoudness.onStreamChanged();
  }

  /// Check if current content is seekable (VOD or replay)
  bool get isSeekable {
    // 回放/时移的覆盖时长总是可拖动
    if (_overrideDuration != null) return true;
    // 明确直播频道不可拖动
    if (_currentChannel?.isLive == true) return false;
    // 回放频道即使时长尚未就绪也信任频道类型
    if (_currentChannel?.type == ChannelType.replay) return true;
    // 其余场景交给运行时探测：静态 URL 类型 + 时长漂移（滚动直播窗口）
    return _seekability.isSeekable;
  }

  /// Check if should show progress bar based on settings and content
  bool shouldShowProgressBar(String progressBarMode) {
    if (progressBarMode == 'never') return false;
    // Always show if we have an override duration (catchup)
    if (_overrideDuration != null) return true;
    if (progressBarMode == 'always') return _duration.inSeconds > 0;
    // auto mode: only show for seekable content
    return isSeekable && _duration.inSeconds > 0;
  }

  /// Set override duration for catchup playback
  void setOverrideDuration(Duration? duration) {
    _overrideDuration = duration;
    notifyListeners();
  }

  /// Check if current content is live stream
  bool get isLiveStream => !isSeekable;

  // 清除错误状态（用于显示错误后防止重复显示）
  void clearError() {
    _error = null;
    _errorDisplayed = true; // 标记错误已被显示，防止重复触发
    // 重置状态为 idle，避免 hasError 一直为 true
    if (_state == PlayerState.error) {
      _state = PlayerState.idle;
    }
    notifyListeners();
  }

  // 错误防抖：记录上次错误时间，避免短时间内重复触发
  DateTime? _lastErrorTime;
  String? _lastErrorMessage;
  bool _errorDisplayed = false; // 标记错误是否已被显示

  void _setError(String error) {
    ServiceLocator.log.d(
        'PlayerProvider: _setError 被调用 - 当前重试次数: $_retryCount/$_maxRetries, 错误: $error');

    // 忽略 seek 相关的错误（直播流不支持 seek）
    if (error.contains('seekable') ||
        error.contains('Cannot seek') ||
        error.contains('seek in this stream')) {
      ServiceLocator.log.d('PlayerProvider: 忽略 seek 错误（直播流不支持拖动）');
      return;
    }

    // 忽略音频解码警告（如果还能播放声音，这只是警告）
    if (error.contains('Error decoding audio') ||
        error.contains('audio decoder') ||
        error.contains('Audio decoding')) {
      ServiceLocator.log.d(
          'PlayerProvider: Ignore audio decode warning (likely partial frame decode failure)');
      return;
    }

    // 尝试自动重试（重试阶段不受防护限制）
    if (_retryCount < _maxRetries && _currentChannel != null) {
      _retryCount++;
      ServiceLocator.log
          .d('PlayerProvider: 播放错误，尝试重试($_retryCount/$_maxRetries): $error');
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(milliseconds: 500), () {
        if (_currentChannel != null) {
          _retryPlayback();
        }
      });
      return;
    }

    // 超过重试次数，检查是否有下一个源
    if (_currentChannel != null && _currentChannel!.hasMultipleSources) {
      final currentSourceIndex = _currentChannel!.currentSourceIndex;
      final totalSources = _currentChannel!.sourceCount;

      ServiceLocator.log
          .d('PlayerProvider: 当前源索引: $currentSourceIndex, 总源数: $totalSources');

      // 计算下一个源索引（不使用取模运算，避免循环）
      int nextIndex = currentSourceIndex + 1;

      // 检查下一个源是否存在
      if (nextIndex < totalSources) {
        // 下一个源存在，先检测再尝试
        ServiceLocator.log.d(
            'PlayerProvider: 当前源(${currentSourceIndex + 1}/$totalSources) 重试失败，检测源 ${nextIndex + 1}');

        // 标记开始自动检测
        _isAutoDetecting = true;
        // 异步检测下一个源
        _checkAndSwitchToNextSource(nextIndex, error);
        return;
      } else {
        ServiceLocator.log.d(
            'PlayerProvider: 已到最后一个源 (${currentSourceIndex + 1}/$totalSources), 停止尝试');
      }
    }

    // 没有更多源或所有源都失败，显示错误（此时才应用防抖）
    final now = DateTime.now();
    // 如果错误已经被显示过，不再设置
    if (_errorDisplayed) {
      return;
    }
    // 相同错误在30秒内不重复设置
    if (_lastErrorMessage == error &&
        _lastErrorTime != null &&
        now.difference(_lastErrorTime!).inSeconds < 30) {
      return;
    }
    _lastErrorMessage = error;
    _lastErrorTime = now;

    ServiceLocator.log.d('PlayerProvider: Playback failed, show error');
    _state = PlayerState.error;
    _error = error;
    notifyListeners();
  }

  /// 检测并切换到下一个源（用于自动切换）
  Future<void> _checkAndSwitchToNextSource(
      int nextIndex, String originalError) async {
    if (_currentChannel == null || !_isAutoDetecting) return; // 如果检测被取消，停止

    // 更新UI显示正在检测的源
    _currentChannel!.currentSourceIndex = nextIndex;
    _state = PlayerState.loading;
    notifyListeners();

    ServiceLocator.log.d(
        'PlayerProvider: 检测源 ${nextIndex + 1}/${_currentChannel!.sourceCount}');

    final testService = ChannelTestService();
    final tempChannel = Channel(
      id: _currentChannel!.id,
      name: _currentChannel!.name,
      url: _currentChannel!.sources[nextIndex],
      groupName: _currentChannel!.groupName,
      logoUrl: _currentChannel!.logoUrl,
      sources: [_currentChannel!.sources[nextIndex]],
      playlistId: _currentChannel!.playlistId,
    );

    final result = await testService.testChannel(tempChannel);

    if (!_isAutoDetecting) return; // 检测完成后再次检查是否被取消

    if (!result.isAvailable) {
      ServiceLocator.log.d(
          'PlayerProvider: 源 ${nextIndex + 1} 不可用: ${result.error}，继续尝试下一个源');

      // 检查是否还有更多源
      final totalSources = _currentChannel!.sourceCount;
      final nextNextIndex = nextIndex + 1;

      if (nextNextIndex < totalSources) {
        // 继续检测下一个源
        _checkAndSwitchToNextSource(nextNextIndex, originalError);
      } else {
        // 已到最后一个源，显示错误
        ServiceLocator.log.d('PlayerProvider: 已到最后一个源，所有源都不可用');
        _isAutoDetecting = false;
        _state = PlayerState.error;
        _error = '所有 $totalSources 个源都不可用';
        notifyListeners();
      }
      return;
    }

    ServiceLocator.log.d(
        'PlayerProvider: Source ${nextIndex + 1} is available (${result.responseTime}ms), switching');
    _isAutoDetecting = false;
    _retryCount = 0; // 重置重试计数
    _isAutoSwitching = true; // 标记为自动切换
    _lastErrorMessage = null; // 重置错误消息，允许新源的错误被处理
    _playCurrentSource();
    _isAutoSwitching = false; // 重置标记
  }

  /// 重试播放当前频道
  Future<void> _retryPlayback() async {
    if (_currentChannel == null) return;

    ServiceLocator.log.d(
        'PlayerProvider: 正在重试播放 ${_currentChannel!.name}, 当前源索引: ${_currentChannel!.currentSourceIndex}, 重试计数: $_retryCount');
    final startTime = DateTime.now();

    _state = PlayerState.loading;
    _error = null;
    notifyListeners();

    // 使用 currentUrl 而不是 url，以使用当前选择的源
    final url = _currentChannel!.currentUrl;
    ServiceLocator.log.d('PlayerProvider: 重试URL: $url');

    try {
      if (!_useNativePlayer) {
        ServiceLocator.log
            .i('>>> Retry: start resolving redirect', tag: 'PlayerProvider');
        // 解析真实播放地址（处理 302 重定向）
        final redirectStartTime = DateTime.now();

        final realUrl =
            await ServiceLocator.redirectCache.resolveRealPlayUrl(url);

        final redirectTime =
            DateTime.now().difference(redirectStartTime).inMilliseconds;
        ServiceLocator.log.i('>>> 重试: 302重定向解析完成，耗时: ${redirectTime}ms',
            tag: 'PlayerProvider');
        ServiceLocator.log.d('>>> 重试: 使用播放地址: $realUrl', tag: 'PlayerProvider');

        final playStartTime = DateTime.now();
        _markPlayStart(playStartTime); // O5: 记录起播起点
        // 代际计数器已在 _resetDeinterlaceDetection() 中递增，确保旧回调不影响新流
        await _applyDeinterlaceFilter();
        // FCC 流禁用缓存以加速切台；普通流恢复默认缓冲（须在 open 前设置）
        await _applyBufferConfig(realUrl);
        // RTSP/RTMP 源先做有界 TCP 探测，避免不可达主机卡住后续播放
        await _guardSocketStream(realUrl);
        await _openSerialized(() async {
          await _mediaKitPlayer?.open(_createMedia(realUrl));
        });

        final playTime =
            DateTime.now().difference(playStartTime).inMilliseconds;
        final totalTime = DateTime.now().difference(startTime).inMilliseconds;
        ServiceLocator.log
            .i('>>> 重试: 播放器初始化完成，耗时: ${playTime}ms', tag: 'PlayerProvider');
        ServiceLocator.log
            .i('>>> 重试: 总耗时: ${totalTime}ms', tag: 'PlayerProvider');

        _state = PlayerState.playing;
      }
      // 注意：不在这里重置 _retryCount，因为播放器可能还会异步报错
      // 重试计数会在播放真正稳定后（playing 状态持续一段时间）或切换频道时重置
      ServiceLocator.log.d('PlayerProvider: Retry command sent');
    } catch (e) {
      final totalTime = DateTime.now().difference(startTime).inMilliseconds;
      ServiceLocator.log.d('PlayerProvider: 重试失败 (${totalTime}ms): $e');
      // 重试失败，继续尝试或显示错误
      _setError('Failed to play channel: $e');
    }
    notifyListeners();
  }

  String _hwdecMode = 'unknown';
  String _videoCodec = '';
  double _fps = 0;

  // 保存初始化时的 hwdec 配置
  String _configuredHwdec = 'unknown';

  // FPS 显示
  double _currentFps = 0;

  // 视频信息
  int _videoWidth = 0;
  int _videoHeight = 0;
  double _downloadSpeed = 0; // bytes per second

  // 音频信息
  String _audioCodec = '';
  int _audioChannels = 0;

  double get currentFps => _currentFps;
  int get videoWidth => _videoWidth;
  int get videoHeight => _videoHeight;
  double get downloadSpeed => _downloadSpeed;

  String get videoInfo {
    if (_mediaKitPlayer == null) return '';
    final w = _mediaKitPlayer!.state.width;
    final h = _mediaKitPlayer!.state.height;
    if (w == 0 || h == 0) return '';
    final parts = <String>['${w}x$h'];
    if (_videoCodec.isNotEmpty) parts.add(_videoCodec);
    if (_fps > 0) parts.add('${_fps.toStringAsFixed(1)} fps');
    // 音频格式
    if (_audioCodec.isNotEmpty) {
      final audioPart = StringBuffer(_audioCodec);
      if (_audioChannels > 0) {
        audioPart.write(' | $_audioChannels声道');
      }
      parts.add(audioPart.toString());
    }
    final hwdecInfo = _formatHwdecInfo();
    if (hwdecInfo.isNotEmpty) {
      parts.add('hwdec: $hwdecInfo');
    }
    // 码率显示（基于预估下载速度）
    if (_downloadSpeed > 0) {
      final bitrateMbps = _downloadSpeed * 8 / 1000000;
      if (bitrateMbps >= 100) {
        parts.add('${bitrateMbps.toStringAsFixed(0)} Mbps');
      } else {
        parts.add('${bitrateMbps.toStringAsFixed(1)} Mbps');
      }
    }
    return parts.join(' | ');
  }

  double get progress {
    if (_duration.inMilliseconds == 0) return 0;
    return _position.inMilliseconds / _duration.inMilliseconds;
  }

  PlayerProvider() {
    _initPlayer();
  }

  void _initPlayer({bool useSoftwareDecoding = false}) {
    // On Android TV, we use native player - don't initialize any Flutter player
    if (_useNativePlayer) {
      return;
    }

    // 其他平台（包括 Android 手机）都使用 media_kit
    _initMediaKitPlayer(useSoftwareDecoding: useSoftwareDecoding);
  }

  /// 预热播放器 - 在应用启动时调用,提前初始化播放器资源
  /// 这样首次进入播放页面时就不会卡顿
  Future<void> warmup() async {
    if (_useNativePlayer) {
      return; // 原生播放器不需要预热
    }

    if (_mediaKitPlayer == null) {
      ServiceLocator.log
          .d('PlayerProvider: 预热播放器 - 初始化 media_kit', tag: 'PlayerProvider');
      _initMediaKitPlayer();
    }

    // 使用空 Media 预热会触发错误回调，可能导致首次播放黑屏/蓝屏
    // 目前只做实例初始化，不做无效流程预加载
  }

  Future<void> _initMediaKitPlayer(
      {bool useSoftwareDecoding = false, String bufferStrength = 'fast'}) async {
    // 先取消旧订阅与旧参数流，再释放旧实例：
    // 否则旧 Player 的回调会在重建期间继续触发 notifyListeners / setProperty。
    _cancelPlayerSubscriptions();
    _videoParamsSubscription?.cancel();
    _videoParamsSubscription = null;
    _mediaKitPlayer?.dispose();
    _debugInfoTimer?.cancel();
    // Load decoding settings (overridden by explicit useSoftwareDecoding)
    final prefs = ServiceLocator.prefs;
    final decodingMode = prefs.getString('decoding_mode') ?? 'auto';
    _windowsHwdecMode = prefs.getString('windows_hwdec_mode') ?? 'auto-safe';
    // d3d11vpp 去交错模式：校验合法性，避免残留非法值
    final savedD3d11vpp = prefs.getString('d3d11vpp_mode');
    _d3d11vppMode =
        (savedD3d11vpp != null && SettingsProvider.d3d11vppModes.contains(savedD3d11vpp))
            ? savedD3d11vpp
            : 'bob';
    _allowSoftwareFallback = prefs.getBool('allow_software_fallback') ?? true;
    _videoOutput = prefs.getString('video_output') ?? 'auto';
    final effectiveSoftware = useSoftwareDecoding || decodingMode == 'software';
    _isSoftwareDecoding = effectiveSoftware;

    ServiceLocator.log.i('========== 初始化播放器 ==========', tag: 'PlayerProvider');
    ServiceLocator.log
        .i('平台: ${Platform.operatingSystem}', tag: 'PlayerProvider');
    ServiceLocator.log.i('软解码模式: $useSoftwareDecoding', tag: 'PlayerProvider');
    ServiceLocator.log.i('缓冲强度: $bufferStrength', tag: 'PlayerProvider');

    // 根据缓冲强度设置缓冲区大小
    final bufferSize = switch (bufferStrength) {
      'fast' => 32 * 1024 * 1024, // 32MB - 快速启动
      'balanced' => 64 * 1024 * 1024, // 64MB - 平衡模式
      'stable' => 128 * 1024 * 1024, // 128MB - 稳定优先
      _ => 32 * 1024 * 1024,
    };
    _bufferSize = bufferSize; // 记录，供非FCC流恢复demuxer缓冲设置使用

    String? vo;
    switch (_videoOutput) {
      case 'gpu':
        vo = 'gpu';
        break;
      case 'libmpv':
        vo = 'libmpv';
        break;
      case 'auto':
      default:
        vo = null;
        break;
    }

    _mediaKitPlayer = Player(
      configuration: PlayerConfiguration(
        bufferSize: bufferSize,
        vo: vo,
        // 协议白名单：media_kit 默认不含 rtsp，需在此加入以支持 RTSP 播放
        // （media_kit 通过 demuxer-lavf-o=protocol_whitelist 传给 mpv，
        //  运行时的 setProperty('protocol-whitelist') 无法覆盖该层）
        protocolWhitelist: const [
          'udp', 'rtp', 'rtsp', 'tcp', 'tls', 'data', 'file', 'http', 'https', 'crypto',
        ],
        // 设置网络超时（可选）
        // timeout: 3 秒连接最长超时
        // 根据日志级别启用 mpv 日志
        logLevel: ServiceLocator.log.currentLevel == LogLevel.debug
            ? MPVLogLevel.debug
            : (ServiceLocator.log.currentLevel == LogLevel.off
                ? MPVLogLevel.error
                : MPVLogLevel.info),
      ),
    );

    // 抬高 mpv 的 volume-max，为归一化增益留出干净余量（Windows 生效）
    unawaited(AudioNormalizer.configurePlayerHeadroom(_mediaKitPlayer));

    // 确定硬件解码模式
    String? hwdecMode;
    if (Platform.isAndroid) {
      hwdecMode = effectiveSoftware ? 'no' : 'mediacodec';
    } else if (Platform.isWindows) {
      if (effectiveSoftware) {
        hwdecMode = 'no';
      } else {
        switch (_windowsHwdecMode) {
          case 'auto-copy':
            hwdecMode = 'auto-copy';
            break;
          case 'd3d11va':
            hwdecMode = 'd3d11va';
            break;
          case 'dxva2':
            hwdecMode = 'dxva2';
            break;
          case 'auto-safe':
          default:
            hwdecMode = 'auto-safe';
            break;
        }
      }
    }

    _configuredHwdec = hwdecMode ?? 'default';
    ServiceLocator.log.i('硬件解码模式: ${hwdecMode ?? "默认"}', tag: 'PlayerProvider');
    ServiceLocator.log
        .i('硬件加速: ${!effectiveSoftware}', tag: 'PlayerProvider');

    // 渲染与解码解耦：渲染恒定走 GPU(ANGLE)，解码方式由 hwdec 决定（'no'=软解）。
    //
    // 原实现用 `!effectiveSoftware` 把两者绑定 —— 用户选「软解」时会连带切到**软渲染**，
    // 而软渲染把画面限制到 1920×1080，且色彩链不同（实测偏色/过曝）。解绑后软解同样
    // 是 4K 原生渲染、色彩与硬解一致。
    // （若后续验证发现解绑引入伪影，改回 `!effectiveSoftware` 即可，改动仅此一处。
    VideoControllerConfiguration config = VideoControllerConfiguration(
      hwdec: hwdecMode,
      enableHardwareAcceleration: true,
    );

    // 默认显示为配置值，后续可被实际运行时覆盖
    _hwdecMode = effectiveSoftware ? 'no' : _configuredHwdec;
    _vo = vo ?? 'auto';

    // VideoController 持有的纹理由 Player 管理，旧的随 Player 释放，
    // 这里直接替换为新实例（重建期间不会残留已释放的纹理）。
    _videoController = VideoController(_mediaKitPlayer!, configuration: config);
    _setupMediaKitListeners();
    // O1: 将 User-Agent 改为全局 mpv 属性一次性设置，替代原先在 _createMedia 内给每个
    // Media 传 httpHeaders（后者会令 media_kit 生成临时播放列表文件 loadlist 以传递
    // header，增加一次磁盘写与解析，拖慢起播）。全局设置后 open() 直接 loadfile。
    final userAgent =
        ServiceLocator.settings?.userAgent ?? SettingsProvider.defaultUserAgent;
    await _safeSetProperty(
        'http-header-fields', 'User-Agent: $userAgent', 'http-header-fields');
    _updateDebugInfo();

    // VideoController 创建后会强制设 hwdec=auto，在此覆盖去交错参数
    // 必须在 open() 之前调用，否则 hwdec=auto 会绕过 vf 滤镜链
    // 重置 _initialHwdecSet 确保新播放器的 hwdec 被正确设置
    _initialHwdecSet = false;
    _appliedHwdec = '';
    _resetDeinterlaceDetection();
    await _applyDeinterlaceFilter();

    ServiceLocator.log.i('播放器初始化完成', tag: 'PlayerProvider');
  }

  /// 安全调用 setProperty，单个失败不影响其他调用（实现见 MpvTuner）
  Future<bool> _safeSetProperty(String property, String value, String label) =>
      MpvTuner(player, logTag: 'PlayerProvider')
          .safeSetProperty(property, value, label);

  /// 安全读取 getProperty，失败返回 null（实现见 MpvTuner）
  Future<String?> _safeGetProperty(String property, String label) => MpvTuner(
          player, logTag: 'PlayerProvider')
      .safeGetProperty(property, label);

  /// 根据源是否 FCC 配置 mpv 缓冲参数（须在 open() 之前调用）
  /// 实现合并到 MpvTuner；单屏路径额外重写 demuxer-lavf-o。
  /// 套接字流（RTSP/RTMP）前置保护。
  ///
  /// 1. 记录当前流地址，供 [StreamReachability.isStaleForeignHostError] 过滤旧流延迟错误；
  /// 2. RTSP/RTMP 先做有界 TCP 探测，主机不可达直接抛异常交给既有 catch 分支，
  ///    不再等 OS 级 TCP 超时把后续切台一起拖死；
  /// 3. RTSP 额外给 libmpv 设置带超时的 demuxer-lavf-o（mpv 对 RTSP 不认 network-timeout）。
  Future<void> _guardSocketStream(String realUrl) async {
    _activeStreamUrl = realUrl;
    // 新流：重置可拖动性探测状态（按频道类型 + 运行时判断）
    _seekability.reset(channel: _currentChannel, url: realUrl);
    if (!StreamReachability.isSocketStreamUrl(realUrl)) return;
    final reach = await StreamReachability.probeSocketUrl(realUrl);
    if (!reach.reachable) {
      ServiceLocator.log.w(
        '流主机不可达 (${reach.elapsedMs}ms): $realUrl -> ${reach.error}',
        tag: 'PlayerProvider',
      );
      throw StateError('无法连接服务器: ${reach.error ?? "网络不可达"}');
    }
    if (StreamReachability.isRtspUrl(realUrl)) {
      await StreamReachability.configureMpvDemuxerOptions(
          _mediaKitPlayer, realUrl);
    }
  }

  Future<void> _applyBufferConfig(String realUrl) => MpvTuner(player,
          logTag: 'PlayerProvider')
      .applyBufferConfig(realUrl, _bufferSize, includeLavfOpts: true);

  /// 验证滤镜链/去交错是否真正生效（实现合并到 MpvTuner）。
  Future<bool> _verifyFilterChainActive(String label) =>
      MpvTuner(player, logTag: 'PlayerProvider').verifyFilterChainActive(label);

  /// 读取 `video-frame-info/interlaced`，1080 源做有限次延迟重读。
  ///
  /// 该属性要等首帧真正解码后才生成，而 videoParams 首次回调只保证宽高已知，
  /// 实测组播 1080i 源首次读回的是空串 —— 旧实现直接以空值判定，只能走帧率
  /// 兜底，1080p25 的逐行频道也会被误判成 1080i 并强制去交错（运动画面被
  /// bwdif 抹糊）。这里在 1080 高度下最多重读 2 次（每次间隔 70ms），拿到确定
  /// 值即返回；非 1080 源不重读，避免拖慢 4K/HLG 的色彩配置。
  Future<String?> _readInterlaced(int height) async {
    var value = await _safeGetProperty('video-frame-info/interlaced', 'interlaced');
    if (value != null && value.isNotEmpty) return value;
    if (height != 1080) return value;
    for (int i = 0; i < 2; i++) {
      await Future.delayed(const Duration(milliseconds: 70));
      value = await _safeGetProperty('video-frame-info/interlaced', 'interlaced');
      if (value != null && value.isNotEmpty) {
        ServiceLocator.log.d(
            'interlaced 延迟 ${(i + 1) * 70}ms 后读到 $value',
            tag: 'PlayerProvider');
        return value;
      }
    }
    return value;
  }

  /// 取首个真实视频轨的编码名。
  ///
  /// media_kit 的 Tracks 默认包含 'auto'/'no' 两条伪轨，必须跳过。
  /// 部分流在 videoParams 首次回调时 `video-codec` 属性仍为空串（实测组播
  /// H.264 源如此），此时用轨道信息回退，否则「H.264 + 1920×1080」预设规则
  /// 失效，判定只能依赖帧率兜底。
  String? _trackVideoCodec() {
    final tracks = _mediaKitPlayer?.state.tracks.video;
    if (tracks == null) return null;
    for (final track in tracks) {
      if (track.id == 'auto' || track.id == 'no') continue;
      final codec = track.codec;
      if (codec != null && codec.isNotEmpty) return codec.toLowerCase();
    }
    return null;
  }

  /// 在后台尝试一组滤镜并验证是否真正生效（不阻塞 videoParams 回调）。
  ///
  /// 旧实现在回调里 `await _verifyFilterChainActive()`，每次尝试固定阻塞
  /// 350ms；copy 流最多 5 轮 × 2 个候选滤镜，最坏会占住回调数秒，期间后续
  /// 配置全部延后。改为「设置后立即返回 + 后台验证」：失败才回退，回退前
  /// 校验代际，确保不会把回退作用到已经切走的新频道上。
  ///
  /// [attempts] 为整体重试轮数；auto-safe 的 d3d11vpp 只需 1 轮，软件滤镜
  /// 需要多轮以覆盖 mpv 滤镜链初始化时机不稳定的情况。
  void _tryFiltersAsync({
    required List<String> filters,
    required int attempts,
    required String Function(String vf) successMessage,
    required String failMessage,
    required Future<void> Function() onAllFailed,
  }) {
    final generation = _deinterlaceGeneration;
    unawaited(() async {
      for (int attempt = 0; attempt < attempts; attempt++) {
        if (generation != _deinterlaceGeneration) return;
        if (attempt > 0) await Future.delayed(const Duration(milliseconds: 50));
        for (final vf in filters) {
          if (generation != _deinterlaceGeneration) return;
          await _safeSetProperty('vf', '', 'clear_vf');
          // 只有 setProperty 真正成功才做日志/error 联动验证；
          // 若 setProperty 直接抛异常（如非法滤镜 "Error parsing option"），
          // 直接跳过该滤镜尝试，不进入验证窗口。
          if (!await _safeSetProperty('vf', vf, 'try_vf')) continue;
          if (await _verifyFilterChainActive('vf=$vf')) {
            if (generation != _deinterlaceGeneration) return;
            ServiceLocator.log.i(successMessage(vf), tag: 'PlayerProvider');
            return;
          }
        }
      }
      if (generation != _deinterlaceGeneration) return;
      ServiceLocator.log.i(failMessage, tag: 'PlayerProvider');
      await onAllFailed();
    }());
  }

  /// 返回用户配置的 hwdec 模式，考虑软解码设置（实现合并到 MpvTuner）。
  String _getConfiguredHwdecMode() => MpvTuner.configuredHwdecMode(
        software: _isSoftwareDecoding,
        windowsHwdecMode: _windowsHwdecMode,
      );

  /// 重置去交错检测状态，取消 videoParams 监听订阅
  /// 在每次播放新流之前调用，确保旧流监听不会影响新流。
  /// 递增代际计数器使正在执行的旧异步回调在设置 guard 前检测到代际变化并忽略。
  ///
  /// 注意：不重置 _initialHwdecSet，避免每次换台同步阶段重新设置 hwdec
  /// 触发 mpv 视频链初始化导致的 1-2s 延迟。hwdec 仅在首次创建播放器时设置，
  /// 异步阶段根据源类型（1080i/逐行）做增量调整。
  void _resetDeinterlaceDetection() {
    _deinterlaceGeneration++; // 递增代际，使正在执行的旧回调失效
    _videoParamsSubscription?.cancel();
    _videoParamsSubscription = null;
    _deinterlaceConfiguredForCurrentStream = false;
  }

  /// 应用去交错（反隔行）配置
  ///
  /// 时序分两阶段：
  ///   1. 同步阶段（open() 之前调用）：
  ///      - 设置公共参数 video-sync / framedrop
  ///      - 设置 deinterlace=no, vf=``（清除旧滤镜残留）
  ///      - 仅在首次创建播放器时设置 hwdec（通过 _initialHwdecSet 控制）
  ///   2. 异步阶段（videoParams 流回调，open() 之后）：
  ///      - 补读 interlaced / gamma / primaries 等属性
  ///      - 根据源类型做增量调整：
  ///        - 1080i: 切换 hwdec=d3d11va-copy + 尝试软件 vf 滤镜
  ///        - 逐行源: 重置 hwdec 为用户配置模式，清除上一流可能残留的 d3d11va-copy
  ///      - 部分场景（软件滤镜失败）回退硬件去交错
  ///
  /// 注意：每次切换频道前必须调用 _resetDeinterlaceDetection() 递增代际计数器，
  /// 确保旧的 videoParams 异步回调不会干扰新流的配置。
  /// _initialHwdecSet 仅在创建新播放器时重置，不随换台重置，避免不必要的 hwdec
  /// 设置触发 mpv 视频链初始化延迟。
  Future<void> _applyDeinterlaceFilter() async {
    if (!Platform.isWindows) return;
    final prefs = ServiceLocator.prefs;
    final enabled = prefs.getBool('deinterlace_enabled') ?? true;

    // 公共参数：所有源均使用 display-resample 同步
    await _safeSetProperty('video-sync', 'display-resample', 'video-sync');
    await _safeSetProperty('framedrop', 'vo', 'framedrop');

    // 画质开关：media_kit 为省性能把 dither 显式设为 no（real.dart 初始属性表），
    // 而 gpu-next 内部固定走 16F fbo，最终转 BGRA8 纹理时不再抖动，暗场/天空
    // 渐变会出现 banding。dither 是 choice 类型（fruit|ordered|error-diffusion|
    // no），写 yes 会被判非法值，故显式用上游默认的 fruit。
    await _safeSetProperty('dither', 'fruit', 'dither');
    // deband 上游默认即为开启，显式写入以防 media_kit 后续版本改默认值；
    // IPTV 低码率源的色带靠它平滑，gpu-next 下开销可忽略。
    await _safeSetProperty('deband', 'yes', 'deband');

    // 允许 RTSP 协议：media_kit 默认 protocol-whitelist 不含 rtsp，
    // 会导致 avformat_open_input() 失败并报 "Protocol 'rtsp' not on whitelist"
    // 覆盖为包含 rtsp（及底层 udp/rtp/tcp）的安全白名单
    await _safeSetProperty(
        'protocol-whitelist',
        'udp,rtp,rtsp,tcp,tls,data,file,http,https,crypto',
        'protocol-whitelist');

    // ═══════════════════════════════════════════════
    // 同步阶段（open() 之前）：设置解码器启动参数
    // ═══════════════════════════════════════════════
    // hwdec 归位：异步阶段会为 1080i 临时改写 hwdec（d3d11va-copy 等），
    // 该值会被下一路流继承。若上一流改写过后没有在这里归位，新流就会用
    // 旧模式起播：解码失败时 videoParams 回调永不触发，纠正逻辑等不到，
    // 表现即「切台后仍是硬解 + 黑屏」。仅在值确实不一致时才写入，避免
    // 常规换台触发多余的解码器重建（1-2s）。
    final configuredHwdec = _getConfiguredHwdecMode();
    if (!_initialHwdecSet || _appliedHwdec != configuredHwdec) {
      await _safeSetProperty('hwdec', configuredHwdec, 'hwdec');
      _appliedHwdec = configuredHwdec;
      _initialHwdecSet = true;
    }

    if (enabled) {
      // 启用去交错：使用用户配置的 hwdec 模式（如 auto-safe、auto-copy 等）
      // - 不使用硬编码 d3d11va-copy：某些 HEVC 4K 流在 d3d11va-copy 下解码失败（PPS id out of range）
      // - 异步 videoParams 回调确认是 1080i 后，才会切换为 d3d11va-copy 以支持软件 vf 滤镜
      // - 对逐行 4K 源：保持用户配置的 hwdec，避免解码器不兼容
      await _safeSetProperty('deinterlace', 'no', 'deinterlace');
      await _safeSetProperty('vf', '', 'clear_vf');
    } else {
      // 禁用去交错：使用用户配置的 hwdec
      await _safeSetProperty('deinterlace', 'no', 'deinterlace');
      await _safeSetProperty('vf', '', 'clear_vf');
      _videoParamsSubscription?.cancel();
      _videoParamsSubscription = null;
      ServiceLocator.log.i('去交错已禁用', tag: 'PlayerProvider');
      return;
    }

    // ═══════════════════════════════════════════════
    // 异步阶段（open() 之后）：videoParams 流回调，增量调整
    // ═══════════════════════════════════════════════
    // 仅当尚未设置监听器时设置（避免重复订阅）
    // 每次播放新流前通过 _resetDeinterlaceDetection() 取消旧订阅
    if (_videoParamsSubscription == null) {
      _deinterlaceConfiguredForCurrentStream = false;
      _videoParamsSubscription = _mediaKitPlayer?.stream.videoParams.listen((params) async {
        // 捕获当前代际，用于检测过时的回调
        final capturedGeneration = _deinterlaceGeneration;
        // 等待有效数据（w > 0 && h > 0），且防重入
        if (_deinterlaceConfiguredForCurrentStream || params.w == null || params.w! <= 0) return;

        // 先取尺寸：interlaced 的重读策略与高度相关
        final h = params.h ?? 0;
        final w = params.w ?? 0;

        // 补读 video-frame-info/interlaced — VideoParams 不含此字段。
        // 该属性要等首帧解码后才存在，1080 源会做有限次延迟重读（见 _readInterlaced）。
        final interlaced = await _readInterlaced(h);
        // 补读 estimated-vf-fps 辅助判定
        final vfFpsStr = await _safeGetProperty('estimated-vf-fps', 'vf-fps');
        final vfFps = double.tryParse(vfFpsStr ?? '') ?? 0;

        // 读取源端实际色彩空间，用于动态 HDR/SDR 判定
        // 注意：色彩空间信息（gamma/primaries）可能延迟就绪，需先检查再设置 guard
        final srcGamma = await _safeGetProperty('video-params/gamma', 'gamma');
        final srcPrimaries = await _safeGetProperty('video-params/primaries', 'primaries');

        // 如果 HDR 元数据尚未就绪，不设置 guard 标志，等待下次 videoParams 事件重试
        if (srcGamma == null || srcGamma.isEmpty || srcPrimaries == null || srcPrimaries.isEmpty) {
          ServiceLocator.log.d(
              '色彩空间信息尚未就绪 (gamma=$srcGamma, primaries=$srcPrimaries)，延迟到下次 videoParams 事件配置',
              tag: 'PlayerProvider');
          return;
        }

        // 检查代际：如果在此期间 _resetDeinterlaceDetection() 被调用（快速切换频道），
        // 当前回调属于旧流，不应再设置 guard 或配置参数，让新流的回调来处理
        if (capturedGeneration != _deinterlaceGeneration) {
          ServiceLocator.log.d('videoParams 回调已过时（代际变化），忽略', tag: 'PlayerProvider');
          return;
        }

        _deinterlaceConfiguredForCurrentStream = true;

        final sigPeak = await _safeGetProperty('video-params/sig-peak', 'sig-peak');

        // 读取 codec 用于预设规则。
        // 注意：属性名是 video-codec，不是 video-params/codec —— 后者不存在。
        // 实测组播源在 videoParams 首次回调时该属性仍为空串，此时回退到轨道
        // 列表里的 codec，否则「H.264 + 1920×1080」预设规则永远不生效。
        var codec = await _safeGetProperty('video-codec', 'codec');
        if (codec == null || codec.isEmpty) {
          final trackCodec = _trackVideoCodec();
          if (trackCodec != null && trackCodec.isNotEmpty) {
            codec = trackCodec;
            ServiceLocator.log.d(
                'video-codec 为空，回退轨道 codec=$codec',
                tag: 'PlayerProvider');
          }
        }

        // 交错状态三态化。
        // 原实现用字符串比较 `interlaced == '1'` / `interlaced != '0'`：当该属性
        // 读不到时值为 null，而 Dart 里 `null != '0'` 为真 —— 未知状态被当成
        // 「非逐行」放行，于是 1080p25 的逐行频道也会被判成 1080i 并强制去交错
        // （实测日志中 interlaced 恒为空，判定完全靠帧率兜底）。
        // 这里显式区分「已知交错 / 已知逐行 / 未知」，并记录是哪条规则决定的。
        // 未知时仍按交错假设处理（宁多勿漏，避免真交错源漏去交错），但不会再
        // 把「未知」伪装成已知。
        //
        // 值格式：video-frame-info/interlaced 是 flag 属性，mpv 返回的字符串是
        // "yes"/"no"（实测日志：interlaced=yes / interlaced=no），不是 "1"/"0"。
        // 早先只比较 "1"/"0"，导致三态判定永远落入「未知」：真交错源靠帧率兜底
        // 碰对，而 1080p25 逐行 H.264 源会被误判成 1080i 并强制 bwdif 抹糊。
        // 两种写法同时兼容，避免固件/上游格式差异。
        final bool interlacedFlag = interlaced == '1' || interlaced == 'yes';
        final bool interlacedProgressive = interlaced == '0' || interlaced == 'no';
        final bool interlacedKnown = interlacedFlag || interlacedProgressive;

        final ruleConfirmed = h == 1080 && interlacedFlag;
        // 帧率兜底只在交错状态未知时使用：已明确读到 interlaced=0 的逐行源
        // 不能因为帧率 <31 就被当成 1080i（`vfFps > 0` 排除帧率未就绪的情况）。
        final ruleFpsGuess =
            h == 1080 && vfFps > 0 && vfFps < 31 && !interlacedKnown;
        // h264 预设规则同样尊重已知逐行状态，避免覆盖 1080p25 H.264 源
        final ruleCodecPreset =
            codec == 'h264' && h == 1080 && w == 1920 && !interlacedProgressive;
        final is1080i = ruleConfirmed || ruleFpsGuess || ruleCodecPreset;
        final judgeBasis = ruleConfirmed
            ? 'interlaced标记'
            : ruleFpsGuess
                ? '帧率兜底(交错状态${interlacedKnown ? '已知' : '未知→按交错假设'})'
                : ruleCodecPreset
                    ? 'h264预设'
                    : '未命中';
        // HDR 判定：BT.2020 色域 + (PQ 或 HLG 伽马曲线)
        final isHDR = srcPrimaries == 'bt.2020' &&
                      (srcGamma == 'pq' || srcGamma == 'hlg');

        // 判定输入留痕：台标抖动排查依赖「源是否真交错 / 场序 / 帧率」，
        // 此前只记录了最终结论，无法回溯判定依据，导致根因只能靠猜。
        // 注意 top-field-first 在**场编码(PAFF)**源上无意义：实测 CCTV-13(1080i50
        // PAFF) 逐帧恒为 0，而 SPS field_order 为 tt、SEI pic_struct 交替 1→2
        // （顶场在前）——即真实场序是 TFF。故该字段只作留痕，**不可用于判断场序**。
        final topFieldFirst = await _safeGetProperty(
            'video-frame-info/top-field-first', 'top-field-first');
        ServiceLocator.log.i(
            '1080i 判定输入: ${w}x$h codec=${codec ?? 'null'} interlaced=${interlaced ?? 'null'} '
            'vfFps=${vfFps.toStringAsFixed(2)} '
            'topFieldFirst=${topFieldFirst ?? 'null'}(场编码下不可靠) '
            'gamma=$srcGamma primaries=$srcPrimaries '
            '=> is1080i=$is1080i(依据=$judgeBasis) isHDR=$isHDR',
            tag: 'PlayerProvider');

        // ════════════════════════════════════════════
        // 第一步：动态色彩映射 — 先判断 HDR/SDR，再决定色彩参数
        // ════════════════════════════════════════════
        if (isHDR) {
          if (srcGamma == 'hlg') {
            // HLG 广播源：必须显式指定目标色彩空间。
            // 在 vo=libmpv 下帧交给 Flutter 纹理渲染，mpv 探测不到显示器能力，
            // target-prim/trc 为 auto 时会退化成"不转换"（日志表现为
            // [convert] (disabled)），bt.2020 + HLG 被原样送到 SDR 显示器，
            // 画面发灰、欠饱和。故仅显式指定色域(bt.709)与目标伽马(bt.1886)。
            //
            // 注意：不再强套 tone-mapping=bt.2390 + target-peak=100。
            // HLG 是 scene-referred（场景参考）曲线，自带向下兼容的 OOTF，
            // 天然适配 SDR 屏（广电 4K/8K 用 HLG 的原因）。对它重复施加 BT.2390
            // EETF + 固定 100nits 目标，相当于两次不匹配的动态压缩，会把中间调/
            // 高光整体抬亮（实测"HLG 偏亮"）。tone-mapping/target-peak 走默认，
            // 让 HLG 自家 OOTF 自然作用；HLG 无峰值亮度元数据，不开 hdr-compute-peak。
            await _safeSetProperty('target-prim', 'bt.709', 'target-prim');
            await _safeSetProperty('target-trc', 'bt.1886', 'target-trc');
            await _safeSetProperty('tone-mapping', 'auto', 'tone-mapping');
            await _safeSetProperty('tone-mapping-param', 'default', 'tone-mapping-param');
            await _safeSetProperty('target-peak', 'auto', 'target-peak');
            await _safeSetProperty('hdr-compute-peak', 'no', 'hdr-compute-peak');
            ServiceLocator.log.i(
                'HDR 源(HLG): 显式下变换到 SDR（HLG 自家 OOTF 自然映射）(gamma=$srcGamma, primaries=$srcPrimaries)',
                tag: 'PlayerProvider');
          } else {
            // PQ/HDR10 源：主动色调映射到 SDR
            await _safeSetProperty('target-prim', 'bt.709', 'target-prim');
            await _safeSetProperty('target-trc', 'bt.1886', 'target-trc');
            // tone-mapping=auto 在 gpu-next 下落为 spline（libplacebo 原生曲线），
            // 显式 bt.2390 是 vo_gpu 时代的默认值；这里跟随渲染器自动选择，
            // 与 HLG/SDR 分支保持一致（gpu-next 专属曲线，vo_gpu 回退时为 bt.2390）。
            await _safeSetProperty('tone-mapping', 'auto', 'tone-mapping');
            await _safeSetProperty('tone-mapping-param', 'default', 'tone-mapping-param');
            await _safeSetProperty('hdr-compute-peak', 'yes', 'hdr-compute-peak');
            await _safeSetProperty('target-peak', '100', 'target-peak');
            ServiceLocator.log.i(
                'HDR 源(PQ/HDR10): 色调映射到 SDR (gamma=$srcGamma, primaries=$srcPrimaries, sig-peak=$sigPeak)',
                tag: 'PlayerProvider');
          }
        } else {
          // SDR 源（包括 4K SDR、1080p 等）：清零所有 HDR 残留参数
          await _safeSetProperty('target-prim', 'auto', 'target-prim');
          await _safeSetProperty('target-trc', 'auto', 'target-trc');
          await _safeSetProperty('tone-mapping', 'auto', 'tone-mapping');
          await _safeSetProperty('tone-mapping-param', 'default', 'tone-mapping-param');
          await _safeSetProperty('target-peak', 'auto', 'target-peak');
          await _safeSetProperty('hdr-compute-peak', 'no', 'hdr-compute-peak');
          ServiceLocator.log.i(
              'SDR 源: 标准输出 (gamma=$srcGamma, primaries=$srcPrimaries)',
              tag: 'PlayerProvider');
        }

        // ════════════════════════════════════════════
        // 第二步：去交错增量配置 — 根据源类型选择性调整 hwdec
        // ════════════════════════════════════════════
        if (is1080i && !_isSoftwareDecoding) {
          // 分支 A: 1080i 隔行源 — 按所选硬解方案分流
          //
          // auto-safe（safe 系）：mpv 自动选 direct 解码（d3d11va）。direct 帧是
          //   d3d11 硬件表面，软件 bwdif 无法消费，因此用 vf=d3d11vpp（参数可配置）
          //   或 deinterlace=yes 硬件去交错，不碰 copy，避免解码器重建。
          // d3d11va/dxva2（非 safe direct 系）：deinterlace=yes 硬件去交错。
          // auto-copy（copy 系）：帧是软件可消费的 copy-back 帧，走软件 bwdif，
          //   失败再回退硬件去交错。
          final isSafeFlow = _windowsHwdecMode == 'auto-safe';
          final isDirectFlow = _windowsHwdecMode == 'd3d11va' ||
              _windowsHwdecMode == 'dxva2';
          final isCopyFlow = _windowsHwdecMode == 'auto-copy';

          if (isSafeFlow) {
            // —— auto-safe 流：vf=d3d11vpp 硬件去交错（参数可配置，非 safe 不生效） ——
            await _safeSetProperty('deinterlace', 'no', 'deinterlace');
            await _safeSetProperty('vf', '', 'clear_vf');
            if (_d3d11vppMode == 'off') {
              // 用户关闭 d3d11vpp → 回退硬件 VPP
              await _safeSetProperty('deinterlace', 'yes', 'deinterlace');
              ServiceLocator.log.i(
                  '1080i: auto-safe 流 d3d11vpp 关闭，使用 deinterlace=yes',
                  tag: 'PlayerProvider');
            } else {
              final vfStr = 'd3d11vpp=mode=$_d3d11vppMode:deint=yes:interlaced-only=yes';
              _tryFiltersAsync(
                filters: [vfStr],
                attempts: 1,
                successMessage: (_) =>
                    '1080i: auto-safe 流使用 d3d11vpp ($_d3d11vppMode) 硬件去交错',
                failMessage: '1080i: auto-safe 流 d3d11vpp 不可用，退回 deinterlace=yes',
                onAllFailed: () async {
                  await _safeSetProperty('vf', '', 'clear_vf');
                  await _safeSetProperty('deinterlace', 'yes', 'deinterlace');
                },
              );
            }
          } else if (isDirectFlow) {
            // —— 非 safe direct 流：deinterlace=yes 硬件去交错，零重建 ——
            await _safeSetProperty('vf', '', 'clear_vf');
            await _safeSetProperty('deinterlace', 'yes', 'deinterlace');
            ServiceLocator.log.i(
                '1080i: direct 流($_windowsHwdecMode) 使用硬件去交错 (deinterlace=yes)',
                tag: 'PlayerProvider');
          } else if (isCopyFlow) {
            // —— copy 流：软件 bwdif 优先，硬件兜底 ——
            await _safeSetProperty('deinterlace', 'no', 'deinterlace');
            await _safeSetProperty('vf', '', 'clear_vf');

            // 读取当前实际 hwdec 配置，判断是否需强制切到 copy-back 模式。
            // 反转判断：仅当明确读到 direct 模式（d3d11va/dxva2）才强制切 d3d11va-copy；
            // 读到 null/未知/auto/copy 一律不切换，避免在 videoParams 回调属性未就绪时
            // 误判为"非 copy"而反复触发解码器重建（造成约 1s 缓冲波动）。
            final currentHwdec = await _safeGetProperty('hwdec', 'hwdec');
            final needCopyForSoftwareFilter = currentHwdec == 'd3d11va' || currentHwdec == 'dxva2';
            if (needCopyForSoftwareFilter) {
              // 仅在 direct 模式时切换到 d3d11va-copy，使软件滤镜能消费帧
              await _safeSetProperty('hwdec', 'd3d11va-copy', 'hwdec_1080i');
              _appliedHwdec = 'd3d11va-copy';
            }

            const filters = [
              'bwdif=mode=1:parity=tff',
              // lavfi 的参数名是 graph，且 graph 值内含 ':' 与 '='，必须用 [] 括起来。
              // 原写法 'lavfi:yadif=...' 中的 ':' 会让 mpv 把 yadif 当成 lavfi 的
              // 参数名，报 "Error parsing option yadif (option not found)" —— 该兜底
              // 自加入起从未生效过（实测日志确认），故改为文档规定的 [] 形式。
              'lavfi=[yadif=mode=1:parity=tff]',
            ];

            // 设置后立即返回，验证/重试/回退全部放到后台（见 _tryFiltersAsync），
            // 不再让 350ms×5 轮的同步等待阻塞 videoParams 回调。
            _tryFiltersAsync(
              filters: filters,
              attempts: 5,
              successMessage: (vf) =>
                  '1080i: 软件滤镜 $vf 生效 (hwdec=$currentHwdec)',
              failMessage: '1080i: 软件滤镜不可用，退回硬件去交错 (deinterlace=yes)',
              onAllFailed: () async {
                // 软件滤镜全部不可用 → 回退到硬件去交错
                await _safeSetProperty('vf', '', 'clear_vf');
                await _safeSetProperty('hwdec', _getConfiguredHwdecMode(), 'hwdec');
                _appliedHwdec = _getConfiguredHwdecMode();
                await _safeSetProperty('deinterlace', 'yes', 'deinterlace');
              },
            );
          }
          // 其它未知配置：不干预，保持现状（用户配置指定）
        } else {
          // 分支 B: 逐行源（1080p / 2160p SDR / 2160p HDR 等）
          // 仅当 hwdec 类别与用户配置不一致时才重置，清除上一流可能残留的
          // d3d11va-copy；若类别一致（如同为 copy 系）则不重置，
          // 避免 1080i→4K 切换时 hwdec 值变动触发解码器重建导致播放器重置
          final targetHwdec = _getConfiguredHwdecMode();
          // 读取当前实际 hwdec（hwdec-current），未知时按空处理
          final readHwdec = await _safeGetProperty('hwdec-current', 'hwdec-current');
          final currentHwdec = readHwdec ?? '';
          // 目标与当前的 copy/direct 类别是否一致（copy-back 语义相同时无需重建）
          final isCopyTarget = targetHwdec == 'auto-copy' || targetHwdec.endsWith('-copy');
          final isCopyActual = currentHwdec.endsWith('-copy') || currentHwdec == 'auto-copy';
          // 实际已是软解（'no'）时不再重写 hwdec：AVS3/AVS2 这类流根本没有硬件
          // 解码器，重写只会把选项值改回去并触发解码器重建——mpv 要等下一个
          // IDR 才能继续，实测表现为画面已经出来后缓冲被清空、转圈 1.2s，
          // 看起来像播放器被重建（日志：Set property: hwdec -> playback restart
          // -> Enter buffering 100%->9%）。
          if (readHwdec != 'no' &&
              (readHwdec == null || readHwdec.isEmpty || isCopyTarget != isCopyActual)) {
            // 类别不一致或未知：显式重置为用户配置的 hwdec
            await _safeSetProperty('hwdec', targetHwdec, 'hwdec_progressive');
            _appliedHwdec = targetHwdec;
          }
          await _safeSetProperty('deinterlace', 'no', 'deinterlace');
          await _safeSetProperty('vf', '', 'clear_vf');
          final label = h > 0 ? '${h}p 逐行源' : '源（默认按逐行处理）';
          // 明确区分「配置值」与「实际值」：AVS3 等无硬件解码器的流实际是
          // 'no'（软解），旧日志写成 "$targetHwdec 硬解" 会误导排查。
          final actualLabel = currentHwdec.isEmpty
              ? '未知'
              : (currentHwdec == 'no' ? '$currentHwdec(软解)' : currentHwdec);
          ServiceLocator.log.i(
              '$label: 无去交错, hwdec 配置=$targetHwdec 实际=$actualLabel',
              tag: 'PlayerProvider');
        }
      });
    }
  }

  /// 订阅播放器事件并记录句柄，便于重建播放器时统一取消
  void _sub<T>(Stream<T> stream, void Function(T) onData) {
    _playerSubscriptions.add(stream.listen(onData));
  }

  /// 取消全部播放器事件订阅。
  /// 必须在释放/重建 Player 之前调用，否则旧回调仍会 notifyListeners。
  void _cancelPlayerSubscriptions() {
    for (final subscription in _playerSubscriptions) {
      subscription.cancel();
    }
    _playerSubscriptions.clear();
  }

  void _setupMediaKitListeners() {
    ServiceLocator.log.d('设置播放器监听器', tag: 'PlayerProvider');

    // 始终激活 mpv 日志监听器，确保所有冗余日志被过滤
    // 不依赖 LogLevel 开关，因为 mpv 日志过滤对于保持输出干净至关重要
    _sub(_mediaKitPlayer!.stream.log, (log) {
      final message = log.text.toLowerCase();

      // 硬解 GUID 能力枚举（如 "h264: {86695f12-340e-...} 103 106"）：纯解码器
      // 能力清单，每开播刷屏且无诊断价值；按 GUID 形态识别以兼容 h264/hevc。
      final isDecoderGuidEnum = RegExp(r'^\S+: \{[0-9a-f]{8}-[0-9a-f]{4}-')
          .hasMatch(log.text);

      // 过滤 FFmpeg 噪音日志（SEI truncated、mmco、reference frames 等）
      if (isDecoderGuidEnum ||
          message.contains('sei type') ||
          message.contains('truncated at') ||
          message.contains('mmco') ||
          message.contains('reference frames') ||
          message.contains('exceeds max') ||
          message.contains('discarding one') ||
          // FCC 组播突发从 GOP 中间开始，首个 IDR 之前的切片必然报 PPS/SPS
          // 越界并持续到探测结束（3~4K 流每次切台 200+ 条）。这些是探测期
          // 正常现象（isTransientStreamError 已按瞬时错误处理，不触发软解
          // 回退），只在日志里刷屏并拖慢 IO，故在日志侧过滤掉。
          message.contains('pps id out of range') ||
          message.contains('sps id out of range') ||
          message.contains('skipping invalid undecodable nalu') ||
          message.contains('deprecated pixel format') ||
          message.contains("skip ('#ext") ||
          (message.contains('hls @') && message.contains('skip')) ||
          message.contains('no such filter') ||
          message.contains('error creating filters') ||
          // 非关键机制噪音：切台时 pin 重连的瀑布流、demuxer 探测尝试清单、
          // 播放列表读取提示（info 级，却被 mpv 误标为 warn）
          message.contains('dropping request due to pin disconnect') ||
          message.contains('trying demuxer') ||
          message.contains('reading plaintext playlist')) {
        return;
      }

      // 根据当前日志级别决定是否转发
      if (ServiceLocator.log.currentLevel != LogLevel.off) {
        ServiceLocator.log.d('MPV log: ${log.text}', tag: 'PlayerProvider');
      }

        // 检测并记录解码信息：统一使用 [Decoder] 前缀，精确解析实际解码器。
      // 之前用多个互斥 if 分支按关键字模糊匹配（hwdec→"硬件解码"、d3d11→
      // "软件解码"等），同一条 MPV 日志常命中多个分支，被重复打上互相矛盾的
      // 标签（如 "使用硬件解码" 与 "使用软件解码" 同时出现），严重误导排查。
      // 现在只在实际解码器/输出驱动变化时记录一条统一标签的日志。
      if (message.contains('using hardware decoding') ||
          message.contains('software decoding') ||
          message.contains('hwdec') ||
          message.contains('video output driver') ||
          message.contains('vo:')) {
        final hwdecBefore = _hwdecMode;
        final voBefore = _vo;
        _updateHwdecFromLog(message);
        _updateVoFromLog(message);
        if (_hwdecMode != hwdecBefore || _vo != voBefore) {
          ServiceLocator.log.i(
              '[Decoder] hwdec: $_hwdecMode, vo: $_vo (${log.text})',
              tag: 'PlayerProvider');
        }
      }

      // 记录错误和警告
      if (log.level == 'error') {
        ServiceLocator.log.e('MPV错误: ${log.text}', tag: 'PlayerProvider');
      } else if (log.level == 'warn') {
        ServiceLocator.log.w('MPV警告: ${log.text}', tag: 'PlayerProvider');
      }
      });

    _sub(_mediaKitPlayer!.stream.playing, (playing) {
      ServiceLocator.log.d('播放状态变化: playing=$playing', tag: 'PlayerProvider');
      if (playing) {
        _state = PlayerState.playing;
        // 只有在播放稳定后才重置重试计数
        // 使用延迟确保播放真正开始，而不是短暂的状态变化
        Future.delayed(const Duration(seconds: 3), () {
          if (_state == PlayerState.playing && _currentChannel != null) {
            ServiceLocator.log
                .d('PlayerProvider: Playback stable, reset retry count');
            _retryCount = 0;
          }
        });
      } else if (_state == PlayerState.playing) {
        _state = PlayerState.paused;
      }
      // 归一化只在真正播放时轮询 WASAPI 峰值，暂停/空闲零开销
      _windowsLoudness.syncPlaybackActive();
      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.buffering, (buffering) {
      ServiceLocator.log.d('缓冲状态: buffering=$buffering', tag: 'PlayerProvider');
      if (buffering &&
          _state != PlayerState.idle &&
          _state != PlayerState.error) {
        _state = PlayerState.buffering;
      } else if (!buffering && _state == PlayerState.buffering) {
        _state = _mediaKitPlayer!.state.playing
            ? PlayerState.playing
            : PlayerState.paused;
        // O5: 首帧就绪（缓冲结束）即用户感知的"起播完成"。记录真实起播耗时，
        // 比 loadfile 派发时刻更能反映实际体验（含网络探测与解码）。
        if (!_firstFrameReported && _playStartTimestamp != null) {
          final ttf =
              DateTime.now().difference(_playStartTimestamp!).inMilliseconds;
          ServiceLocator.log
              .i('>>> 真实起播耗时(首帧): ${ttf}ms', tag: 'PlayerProvider');
          _firstFrameReported = true;
        }
      }
      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.position, (pos) {
      _position = pos;
      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.duration, (dur) {
      _duration = dur;
      _seekability.onDurationChanged(dur);
      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.tracks, (tracks) {
      ServiceLocator.log.d(
          '轨道信息更新: 视频轨:${tracks.video.length}, 音频轨:${tracks.audio.length}',
          tag: 'PlayerProvider');

      for (final track in tracks.video) {
        if (track.codec != null) {
          _videoCodec = track.codec!;
          ServiceLocator.log.i('视频编码: ${track.codec}', tag: 'PlayerProvider');
        }
        if (track.fps != null) {
          _fps = track.fps!;
          ServiceLocator.log
              .i('视频帧率: ${track.fps} fps', tag: 'PlayerProvider');
        }
        if (track.w != null && track.h != null) {
          ServiceLocator.log
              .i('视频分辨率: ${track.w}x${track.h}', tag: 'PlayerProvider');
        }
      }

      // 过滤 auto/no 哨兵音轨；若默认音轨疑似异常（如 av3a 被误探为低码率 mp3），
      // 自动切到更健康的音轨，避免起播无声或音频解码报错。
      final realAudioTracks = AudioTrackSelector.realTracks(tracks.audio);
      // 用户显式选过的音轨在新流里不存在时，退回自动，避免面板停留在幽灵项
      if (AudioTrackSelector.isRealTrack(_selectedAudioTrack) &&
          !realAudioTracks.any((t) => t.id == _selectedAudioTrack.id)) {
        _selectedAudioTrack = AudioTrack.auto();
        _autoSelectedHealthyAudioTrack = false;
      }
      if (AudioTrackSelector.trackListsDiffer(_audioTracks, realAudioTracks)) {
        _audioTracks = realAudioTracks;
        final preferred = AudioTrackSelector.selectPreferredTrack(
          realAudioTracks,
          activeTrackId: _activeAudioTrackId,
        );
        if (preferred != null) {
          _activeAudioTrackId = preferred.id;
          unawaited(_mediaKitPlayer!.setAudioTrack(preferred));
          _autoSelectedHealthyAudioTrack =
              !AudioTrackSelector.isRealTrack(_selectedAudioTrack);
          ServiceLocator.log.w(
              '检测到异常默认音轨，自动切换到音轨 ${preferred.id} (${AudioTrackSelector.formatTrackDetails(preferred)})',
              tag: 'PlayerProvider');
        } else {
          _activeAudioTrackId =
              AudioTrackSelector.defaultActiveTrack(realAudioTracks)?.id;
        }
      }

      for (final track in tracks.audio) {
        if (track.codec != null) {
          _audioCodec = track.codec!;
          ServiceLocator.log.i('音频编码: ${track.codec}', tag: 'PlayerProvider');
        }
      }

      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.volume, (vol) {
      _volume = vol / 100;
      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.error, (err) {
      if (err.isNotEmpty) {
        // 旧流（上一个地址）迟到的传输层错误，不应算到当前频道头上
        if (StreamReachability.isStaleForeignHostError(err, _activeStreamUrl)) {
          ServiceLocator.log.d(
              '忽略旧流延迟错误 (active=$_activeStreamUrl): $err',
              tag: 'PlayerProvider');
          return;
        }
        ServiceLocator.log.e('播放器错误: $err', tag: 'PlayerProvider');

        // 滤镜/属性配置类错误不是播放故障：由 MpvTuner 的候选重试与硬件回退处理。
        // 若不拦下，动态改写 vf 时的取值错误会被当成播放失败并触发整路重试
        // （实测会打断正常播放并让滤镜轮换/探针出现多实例并发）。
        if (isConfigError(err)) {
          ServiceLocator.log.w('忽略配置类错误（非播放故障）: $err', tag: 'PlayerProvider');
          return;
        }

        // 分析错误类型
        if (err.toLowerCase().contains('decode') ||
            err.toLowerCase().contains('decoder')) {
          ServiceLocator.log.e('>>> 解码错误: $err', tag: 'PlayerProvider');
        } else if (err.toLowerCase().contains('render') ||
            err.toLowerCase().contains('display')) {
          ServiceLocator.log.e('>>> 网络错误: $err', tag: 'PlayerProvider');
        } else if (err.toLowerCase().contains('hwdec') ||
            err.toLowerCase().contains('hardware')) {
          ServiceLocator.log.e('>>> 硬件加速错误: $err', tag: 'PlayerProvider');
        } else if (err.toLowerCase().contains('codec')) {
          ServiceLocator.log.e('>>> 解码器错误: $err', tag: 'PlayerProvider');
        }

        // 音频解码失败时优先换音轨，而不是直接判定整路播放失败
        if (AudioTrackSelector.isAudioDecodeError(err)) {
          final fallback = AudioTrackSelector.selectFallbackAfterDecodeError(
            _audioTracks,
            failedTrackId: _activeAudioTrackId,
          );
          if (fallback != null) {
            _activeAudioTrackId = fallback.id;
            unawaited(_mediaKitPlayer!.setAudioTrack(fallback));
            ServiceLocator.log.w(
                '音频解码异常，自动回退切换到音轨 ${fallback.id} (${AudioTrackSelector.formatTrackDetails(fallback)})',
                tag: 'PlayerProvider');
            return;
          }
        }

        if (_shouldTrySoftwareFallback(err)) {
          ServiceLocator.log.w('尝试软件回退', tag: 'PlayerProvider');
          unawaited(_attemptSoftwareFallback());
        } else {
          _setError(err);
        }
      }
    });

    _sub(_mediaKitPlayer!.stream.width, (width) {
      if (width != null && width > 0) {
        _hasSeenVideo = true;
        // 当前流的视频链已就绪（不再是上一频道的画面），解除切台遮罩
        _videoSurfaceStale = false;
        ServiceLocator.log.d('视频宽度: $width', tag: 'PlayerProvider');
      }
      notifyListeners();
    });

    _sub(_mediaKitPlayer!.stream.height, (height) {
      if (height != null && height > 0) {
        ServiceLocator.log.d('视频高度: $height', tag: 'PlayerProvider');
      }
      notifyListeners();
    });
  }

  Timer? _debugInfoTimer;

  void _updateDebugInfo() {
    _debugInfoTimer?.cancel();

    _debugInfoTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_mediaKitPlayer == null) return;

      // 如果线程未开启或尚未解析到实际值，使用配置值兜底
      if (ServiceLocator.log.currentLevel == LogLevel.off &&
          (_hwdecMode == 'unknown' || _hwdecMode.isEmpty)) {
        _hwdecMode = _configuredHwdec;
      }

      // 实时读取 hwdec-current 属性，显示实际使用的硬件解码模式
      // 避免仅显示配置值（如 auto-safe），而实际可能已切换为 d3d11va-copy
      _safeGetProperty('hwdec-current', 'hwdec-current').then((current) {
        if (current != null && current.isNotEmpty && current != _hwdecMode) {
          _hwdecMode = current;
          notifyListeners();
        }
      });

      // 实时读取 vo 属性，显示实际视频输出驱动（如 libmpv/gpu-next）
      // 避免仅显示配置值（auto），日志解析存在覆盖/缺失的不可靠情况
      _safeGetProperty('vo', 'vo').then((current) {
        if (current != null && current.isNotEmpty && current != _vo) {
          _vo = current.split(',').first.trim();
          notifyListeners();
        }
      });

      // 实时读取音频信息
      _safeGetProperty('audio-params/codec', 'audio-codec').then((codec) {
        if (codec != null && codec.isNotEmpty && codec != _audioCodec) {
          _audioCodec = codec;
          notifyListeners();
        }
      });
      _safeGetProperty('audio-params/channels', 'audio-channels').then((ch) {
        final chCount = _parseChannelCount(ch ?? '');
        if (chCount > 0 && chCount != _audioChannels) {
          _audioChannels = chCount;
          notifyListeners();
        }
      });

      // 更新视频宽高
      final newWidth = _mediaKitPlayer!.state.width ?? 0;
      final newHeight = _mediaKitPlayer!.state.height ?? 0;

      // 检测视频尺寸变化（可能表示解码成功）
      if (newWidth != _videoWidth || newHeight != _videoHeight) {
        if (newWidth > 0 && newHeight > 0) {
          ServiceLocator.log.i('视频解码成功: ${newWidth}x$newHeight',
              tag: 'PlayerProvider');
        } else if (_state == PlayerState.playing &&
            (_mediaKitPlayer?.state.playing ?? false) &&
            _videoWidth > 0 &&
            newWidth == 0) {
          // 仅在「仍在正常播放、但宽度被清零」时才算解码失败。
          // 停止/切台时 mpv 会先卸载视频链，宽度归零属于正常回落，旧实现
          // 缺少播放状态前置，导致每次停播都刷一条误导性的「视频解码失败」。
          ServiceLocator.log.w('视频解码失败', tag: 'PlayerProvider');
        }
      }

      _videoWidth = newWidth;
      _videoHeight = newHeight;

      // Windows 端直接使用 track 中的 fps 信息
      // media_kit (mpv) 的显示帧率等于视频源帧率
      if (_state == PlayerState.playing && _fps > 0) {
        _currentFps = _fps;
      } else {
        _currentFps = 0;
      }

      // 实时码率 - 读取 mpv 的 video-bitrate 和 audio-bitrate 属性
      // 单位为 bps（bits per second），转成 bytes per second 存入 _downloadSpeed
      if (_state == PlayerState.playing) {
        _safeGetProperty('video-bitrate', 'video-bitrate').then((v) {
          _safeGetProperty('audio-bitrate', 'audio-bitrate').then((a) {
            final vBps = double.tryParse(v ?? '');
            final aBps = double.tryParse(a ?? '');
            if (vBps != null && vBps > 0) {
              _downloadSpeed = (vBps + (aBps ?? 0)) / 8; // bps -> bytes/s
            } else {
              _fallbackBitrateEstimate();
            }
          });
        });
      } else {
        _downloadSpeed = 0;
      }

      notifyListeners();
    });
  }

  /// 备用码率估算：当 mpv 的 video-bitrate 属性不可用时，
  /// 基于视频分辨率和帧率估算码率
  void _fallbackBitrateEstimate() {
    if (_videoWidth <= 0 || _videoHeight <= 0) {
      _downloadSpeed = 0;
      return;
    }
    final pixels = _videoWidth * _videoHeight;
    final fps = _fps > 0 ? _fps : 25.0;
    double compressionFactor;
    if (pixels >= 3840 * 2160) {
      compressionFactor = 0.04; // 4K
    } else if (pixels >= 1920 * 1080) {
      compressionFactor = 0.06; // 1080p
    } else if (pixels >= 1280 * 720) {
      compressionFactor = 0.08; // 720p
    } else {
      compressionFactor = 0.10; // SD
    }
    final estimatedBitrate = pixels * fps * compressionFactor; // bps
    _downloadSpeed = estimatedBitrate / 8.0; // bytes/s
  }

  /// 从 mpv 的 audio-params/channels 布局字符串解析声道数
  /// 例如: "stereo"→2, "5.1"→6, "7.1"→8, "mono"→1
  int _parseChannelCount(String layout) {
    if (layout.isEmpty) return 0;
    // 尝试匹配 "N.M" 或 "N" 格式的数字
    final match = RegExp(r'(\d+)').firstMatch(layout);
    if (match != null) {
      final count = int.tryParse(match.group(1)!);
      if (count != null && count > 0) return count;
    }
    // 处理命名格式
    switch (layout.toLowerCase()) {
      case 'mono':
        return 1;
      case 'stereo':
        return 2;
      case 'quad':
        return 4;
      case 'surround':
        return 5;
    }
    return 0;
  }

  void _updateHwdecFromLog(String lowerMessage) {
    // auto-copy 会先枚举候选 hwdec，打印 "Looking at hwdec hevc-d3d11va"、
    // "Skipping previously attempted hwdec: hevc-nvdec" 等过程日志；旧正则
    // 会把它们当成实际 hwdec，HUD 上出现 hevc-nvdec -> d3d11va-copy 的假切换，
    // 看起来像"切台时换了硬解模式"，实则只是 15ms 级的候选探测。
    // 只接受最终选择结果（Using hardware decoding (...) / software decoding），
    // 其余实际值由 hwdec-current 轮询兜底。
    if (lowerMessage.contains('looking at hwdec') ||
        lowerMessage.contains('skipping previously attempted hwdec') ||
        lowerMessage.contains('not using this for auto-copy') ||
        lowerMessage.contains('set property: hwdec')) {
      return;
    }

    String? detected;

    // e.g. "Using hardware decoding (d3d11va-copy)"
    final hwdecMatch = RegExp(r'using hardware decoding\s*\(([^)]+)\)')
        .firstMatch(lowerMessage);
    if (hwdecMatch != null) {
      detected = hwdecMatch.group(1);
    }

    if (detected == null && lowerMessage.contains('software decoding')) {
      detected = 'no';
    }

    if (detected != null && detected.isNotEmpty && detected != _hwdecMode) {
      _hwdecMode = detected;
      notifyListeners();
    }
  }

  void _updateVoFromLog(String lowerMessage) {
    String? detected;

    // e.g. "VO: [gpu] 1920x1080"
    final voMatch =
        RegExp(r'vo:\s*\[([a-z0-9_\-]+)\]').firstMatch(lowerMessage);
    if (voMatch != null) {
      detected = voMatch.group(1);
    }

    // e.g. "Using video output driver: gpu"
    final driverMatch = RegExp(r'video output driver:\s*([a-z0-9_\-]+)')
        .firstMatch(lowerMessage);
    if (detected == null && driverMatch != null) {
      detected = driverMatch.group(1);
    }

    if (detected != null && detected.isNotEmpty && detected != _vo) {
      _vo = detected;
      notifyListeners();
    }
  }

  String _formatHwdecInfo() {
    final configured = _configuredHwdec.trim();
    final actual = _hwdecMode.trim();
    if (configured.isEmpty || configured == 'unknown') {
      return actual == 'unknown' ? '' : actual;
    }
    if (actual.isEmpty || actual == 'unknown' || actual == configured) {
      return configured;
    }
    return '$configured -> $actual';
  }

  bool _shouldTrySoftwareFallback(String error) {
    final lowerError = error.toLowerCase();
    if (!_allowSoftwareFallback) return false;

    // 码流不完整 / 丢包类错误换软解毫无帮助，但它常会让硬解初始化失败并报出
    // 含 decoder/hwdec 字样的错误。若不过滤，一次起播丢包就会把整个会话降级。
    if (isTransientStreamError(lowerError)) return false;

    return (lowerError.contains('codec') ||
            lowerError.contains('decoder') ||
            lowerError.contains('hwdec') ||
            lowerError.contains('mediacodec')) &&
        _retryCount < _maxRetries;
  }

  /// 判断某次播放流程是否已被后续操作（再次切台 / stop / dispose）作废
  bool _isStalePlayback(int generation) =>
      _isDisposed || generation != _playbackGeneration;

  /// 串行化对同一 Player 的 [Player.open]。
  ///
  /// [Player.open] 内部会先 stop 再 load，快速连续切台时并发 open 会在原生层
  /// 争用（解码器/渲染器重配交错），表现为起播失败或崩溃。通过把动作串入
  /// [_openSerial] 链保证同一时刻只有一个 open 执行；链上吞掉异常，避免
  /// 某次 open 失败卡死整条链。
  Future<T> _openSerialized<T>(Future<T> Function() action) {
    final prev = _openSerial ?? Future<void>.value();
    final next = prev.then((_) => action());
    _openSerial = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<void> _attemptSoftwareFallback() async {
    if (!_allowSoftwareFallback || _isDisposed) return;
    // 节流：距上次软回退不足 8 秒则放弃本次，截断软回退+重建死循环。
    // 无画面兜底定时器(3s)/error 回调/快速切台 会反复触发本方法，
    // 每次重建都重播又再触发，导致频繁重建、最终原生层崩溃。
    //
    // 注意：这是**跨频道全局**的 8 秒窗口，不随换台重置。因为它的防护目标
    // （error 连发、快速切台反复重建）本身就是跨频道场景；若按频道/换台重置，
    // 快速换台时会重新放开重建抖动。代价是"8 秒内切到另一个也需软回退的频道"
    // 会被抑制——窗口短、场景少见，属有意取舍。
    final now = DateTime.now();
    if (_lastSoftwareFallbackAt != null &&
        now.difference(_lastSoftwareFallbackAt!).inMilliseconds < 8000) {
      return;
    }
    _lastSoftwareFallbackAt = now;
    // error 回调可能连发，未加保护会并发创建多个播放器实例
    if (_isReinitializingPlayer) return;
    _isReinitializingPlayer = true;
    try {
      _retryCount++;
      final channelToPlay = _currentChannel;
      // 必须 await：_initMediaKitPlayer 内部存在多处 await，不等待会让
      // playChannel 在「旧实例已释放、新实例未就绪」时调用 open()，
      // 由于写成了 _mediaKitPlayer?.open(...) 而静默失败，表现为黑屏且不报错。
      await _initMediaKitPlayer(useSoftwareDecoding: true);
      // 记录这次降级，换频道时由 playChannel 恢复到用户配置的解码模式
      _softwareFallbackActive = true;
      _fallbackChannelId = channelToPlay?.id;
      final channelId = channelToPlay?.id;
      if (channelId != null) {
        _softwareRequiredChannels.add(channelId);
      }
      if (channelToPlay != null && !_isDisposed) {
        await playChannel(channelToPlay);
      }
    } catch (e) {
      ServiceLocator.log.e('软件解码回退失败', tag: 'PlayerProvider', error: e);
      if (!_isDisposed) {
        _setError('Software fallback failed: $e');
      }
    } finally {
      _isReinitializingPlayer = false;
    }
  }

  // ============ Public API ============

  Future<void> playChannel(Channel channel) async {
    // 领取代际号：之后每处 await 都校验，若期间又发起新的播放则自我作废。
    // 否则快速连续切台时，先发请求的 302 解析/open 完成后会把旧流写进播放器，
    // 并覆盖 _state 与错误提示。
    final generation = ++_playbackGeneration;

    ServiceLocator.log
        .i('========== 开始播放频道==========', tag: 'PlayerProvider');
    ServiceLocator.log
        .i('频道: ${channel.name} (ID: ${channel.id})', tag: 'PlayerProvider');
    ServiceLocator.log.d('URL: ${channel.url}', tag: 'PlayerProvider');
    ServiceLocator.log.d('源数量 ${channel.sourceCount}', tag: 'PlayerProvider');
    final playStartTime = DateTime.now();

    _currentChannel = channel;
    _state = PlayerState.loading;
    // 从这一刻起画面已不属于当前频道，先遮住上一频道的残留帧
    _videoSurfaceStale = true;
    _error = null;
    _lastErrorMessage = null; // 重置错误防抖
    _errorDisplayed = false; // 重置错误显示标记
    _retryCount = 0; // 重置重试计数
    _retryTimer?.cancel(); // 取消任何正在进行的重试
    _isAutoDetecting = false; // 取消任何正在进行的自动检测
    _noVideoFallbackAttempted = false;
    _resetDeinterlaceDetection();
    loadVolumeSettings(); // Apply volume boost settings
    // 使用 postFrameCallback 避免在构建阶段同步 notifyListeners 导致 setState during build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });

    // 直接播放当前（默认首源）源，不再先做 HTTP 预检测，以压缩切台时间。
    // 若首源失效，由播放失败回调（_setError -> _checkAndSwitchToNextSource）
    // 自动依次回退检测并切换到下一源。
    channel.currentSourceIndex =
        channel.currentSourceIndex.clamp(0, channel.sourceCount - 1);
    ServiceLocator.log.d(
        '直接播放源 ${channel.currentSourceIndex + 1}/${channel.sourceCount}（跳过预检）',
        tag: 'PlayerProvider');

    final playUrl = channel.currentUrl;
    ServiceLocator.log.d('准备播放URL: $playUrl', tag: 'PlayerProvider');

    try {
      final playerInitStartTime = DateTime.now();

      // Android TV 使用原生播放器，通过 MethodChannel 处理
      // 其他平台（包括 Android 手机）都使用 media_kit
      if (!_useNativePlayer) {
        // 解码模式按频道决定：
        // - 该频道此前确认过必须软解（硬解起播失败）：直接以软解重建播放器，
        //   不再先失败一次再去等错误回调，也绕开 8s 回退节流（快速来回切时
        //   回退会被直接抑制，表现为「切过去还是硬解 + 黑屏」）。
        // - 从软解频道切到普通频道：恢复用户配置的解码模式，否则整个会话
        //   都被钉死在 hwdec=no。
        final channelNeedsSoftware =
            channel.id != null && _softwareRequiredChannels.contains(channel.id);
        if (channelNeedsSoftware && !_isSoftwareDecoding) {
          ServiceLocator.log.i(
            '频道 ${channel.name} 此前确认需要软解，直接以软解模式重建播放器',
            tag: 'PlayerProvider',
          );
          await _initMediaKitPlayer(useSoftwareDecoding: true);
          _softwareFallbackActive = true;
          _fallbackChannelId = channel.id;
          if (_isStalePlayback(generation)) return;
        } else if (!channelNeedsSoftware &&
            _softwareFallbackActive &&
            _fallbackChannelId != channel.id) {
          ServiceLocator.log.i(
            '检测到此前触发过软解回退，切换频道时恢复配置的解码模式',
            tag: 'PlayerProvider',
          );
          _softwareFallbackActive = false;
          _fallbackChannelId = null;
          await _initMediaKitPlayer();
          if (_isStalePlayback(generation)) return;
        }

        // 解析真实播放地址（处理 302 重定向）
        ServiceLocator.log
            .i('>>> Start resolving redirect', tag: 'PlayerProvider');
        final redirectStartTime = DateTime.now();

        final realUrl =
            await ServiceLocator.redirectCache.resolveRealPlayUrl(playUrl);

        final redirectTime =
            DateTime.now().difference(redirectStartTime).inMilliseconds;
        ServiceLocator.log
            .i('>>> 302重定向解析完成，耗时: ${redirectTime}ms', tag: 'PlayerProvider');
        ServiceLocator.log.d('>>> 使用播放地址: $realUrl', tag: 'PlayerProvider');

        // 302 解析是耗时网络操作，期间用户可能已切到别的频道
        if (_isStalePlayback(generation)) {
          ServiceLocator.log
              .d('播放请求已过期（302 解析后），放弃本次播放', tag: 'PlayerProvider');
          return;
        }

        // 开始播放
        ServiceLocator.log
            .i('>>> Start initializing player', tag: 'PlayerProvider');
        final playStartTime = DateTime.now();
        _markPlayStart(playStartTime); // O5: 记录起播起点
        // 代际计数器已在 _resetDeinterlaceDetection() 中递增，确保旧回调不影响新流
        await _applyDeinterlaceFilter();
        // FCC 流禁用缓存以加速切台；普通流恢复默认缓冲（须在 open 前设置）
        await _applyBufferConfig(realUrl);
        // RTSP/RTMP 源先做有界 TCP 探测，避免不可达主机卡住后续播放
        await _guardSocketStream(realUrl);
        if (_isStalePlayback(generation)) {
          ServiceLocator.log
              .d('播放请求已过期（open 前），放弃本次播放', tag: 'PlayerProvider');
          return;
        }
        await _openSerialized(() async {
          await _mediaKitPlayer?.open(_createMedia(realUrl));
        });

        final playTime =
            DateTime.now().difference(playStartTime).inMilliseconds;
        ServiceLocator.log
            .i('>>> 播放器初始化完成，耗时: ${playTime}ms', tag: 'PlayerProvider');
        if (_isStalePlayback(generation)) return;
        _state = PlayerState.playing;
        notifyListeners();
        _scheduleNoVideoFallbackIfNeeded();
      }

      if (_isStalePlayback(generation)) return;

      // 记录观看历史
      final channelId = channel.id;
      final playlistId = channel.playlistId;
      if (channelId != null) {
        await ServiceLocator.watchHistory
            .addWatchHistory(channelId, playlistId);
      }

      final playerInitTime =
          DateTime.now().difference(playerInitStartTime).inMilliseconds;
      final totalTime = DateTime.now().difference(playStartTime).inMilliseconds;
      ServiceLocator.log.i(
          '>>> 播放流程总耗时: ${totalTime}ms (播放器初始化: ${playerInitTime}ms)',
          tag: 'PlayerProvider');
      ServiceLocator.log.i('========== 频道播放总耗时: ${totalTime}ms ==========',
          tag: 'PlayerProvider');
    } catch (e) {
      ServiceLocator.log.e('播放频道失败', tag: 'PlayerProvider', error: e);
      // 旧请求的错误不应覆盖当前频道的播放状态
      if (_isStalePlayback(generation)) return;
      _setError('Failed to play channel: $e');
      return;
    }
  }

  Future<void> reinitializePlayer({required String bufferStrength}) async {
    if (_useNativePlayer) return;
    // 用户显式改设置触发的重建：丢弃此前的软解降级记录
    _softwareFallbackActive = false;
    _fallbackChannelId = null;
    final channelToPlay = _currentChannel;
    _state = PlayerState.loading;
    notifyListeners();
    // 必须 await：否则 playChannel 会在新实例就绪前调用 open() 而静默失败
    await _initMediaKitPlayer(bufferStrength: bufferStrength);
    if (channelToPlay != null) {
      await playChannel(channelToPlay);
    }
  }

  Future<void> playUrl(String url, {String? name}) async {
    // Android TV 使用原生播放器，不支持此方法
    if (_useNativePlayer) {
      ServiceLocator.log
          .w('playUrl: Android TV 使用原生播放器，不支持此方法', tag: 'PlayerProvider');
      return;
    }

    final startTime = DateTime.now();
    _markPlayStart(startTime); // O5: 记录起播起点
    _state = PlayerState.loading;
    // 从这一刻起画面已不属于当前流，先遮住上一频道的残留帧
    _videoSurfaceStale = true;
    _error = null;
    _lastErrorMessage = null; // 重置错误防抖
    _errorDisplayed = false; // 重置错误显示标记
    _noVideoFallbackAttempted = false;
    _resetDeinterlaceDetection();
    loadVolumeSettings(); // Apply volume boost settings
    notifyListeners();

    try {
      // 解析真实播放地址（处理 302 重定向）
      ServiceLocator.log
          .i('>>> Start resolving redirect', tag: 'PlayerProvider');
      final redirectStartTime = DateTime.now();

      final realUrl =
          await ServiceLocator.redirectCache.resolveRealPlayUrl(url);

      final redirectTime =
          DateTime.now().difference(redirectStartTime).inMilliseconds;
      ServiceLocator.log
          .i('>>> 302重定向解析完成，耗时: ${redirectTime}ms', tag: 'PlayerProvider');
      ServiceLocator.log.d('>>> 使用播放地址: $realUrl', tag: 'PlayerProvider');

      // 开始播放
      ServiceLocator.log
          .i('>>> Start initializing player', tag: 'PlayerProvider');
      final playStartTime = DateTime.now();
      // 代际计数器已在 _resetDeinterlaceDetection() 中递增，确保旧回调不影响新流
      await _applyDeinterlaceFilter();
      // FCC 流禁用缓存以加速切台；普通流恢复默认缓冲（须在 open 前设置）
      await _applyBufferConfig(realUrl);
      // RTSP/RTMP 源先做有界 TCP 探测，避免不可达主机卡住后续播放
      await _guardSocketStream(realUrl);
      await _openSerialized(() async {
          await _mediaKitPlayer?.open(_createMedia(realUrl));
        });

      final playTime = DateTime.now().difference(playStartTime).inMilliseconds;
      final totalTime = DateTime.now().difference(startTime).inMilliseconds;
      ServiceLocator.log
          .i('>>> 播放器初始化完成，耗时: ${playTime}ms', tag: 'PlayerProvider');
      ServiceLocator.log
          .i('>>> 播放流程总耗时: ${totalTime}ms', tag: 'PlayerProvider');

      _state = PlayerState.playing;
      _scheduleNoVideoFallbackIfNeeded();
    } catch (e) {
      final totalTime = DateTime.now().difference(startTime).inMilliseconds;
      ServiceLocator.log
          .e('>>> 播放失败 (${totalTime}ms): $e', tag: 'PlayerProvider');
      _setError('Failed to play: $e');
      return;
    }
    notifyListeners();
  }

  void togglePlayPause() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.playOrPause();
  }

  void pause() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.pause();
  }

  void play() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.play();
  }

  Future<void> stop({bool silent = false}) async {
    // 作废进行中的播放流程，避免 stop 之后旧请求继续 open
    _playbackGeneration++;
    _activeStreamUrl = null;
    _audioTracks = const [];
    _activeAudioTrackId = null;
    _selectedAudioTrack = AudioTrack.auto();
    _autoSelectedHealthyAudioTrack = false;
    _state = PlayerState.idle;
    _error = null;
    _overrideDuration = null; // Clear override duration
    _retryCount = 0;
    _retryTimer?.cancel();

    // 取消可能正在进行的检测
    _isAutoDetecting = false;

    if (_mediaKitPlayer != null) {
      _mediaKitPlayer?.stop();
    }
    _state = PlayerState.idle;
    _currentChannel = null;

    if (!silent) {
      notifyListeners();
    }
  }

  void seek(Duration position) {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.seek(position);
  }

  void seekForward(int seconds) {
    seek(_position + Duration(seconds: seconds));
  }

  void seekBackward(int seconds) {
    final newPos = _position - Duration(seconds: seconds);
    seek(newPos.isNegative ? Duration.zero : newPos);
  }

  void setVolume(double volume) {
    _volume = volume.clamp(0.0, 1.0);
    _applyVolume();
    if (_volume > 0) _isMuted = false;
    notifyListeners();
  }

  double _volumeBeforeMute = 1.0; // 保存静音前的音量

  void toggleMute() {
    if (!_isMuted) {
      // 静音前保存当前音量
      _volumeBeforeMute = _volume > 0 ? _volume : 1.0;
    }
    _isMuted = !_isMuted;
    if (!_isMuted && _volume == 0) {
      // 取消静音时如果音量为0，恢复到之前的音量
      _volume = _volumeBeforeMute;
    }
    _applyVolume();
    notifyListeners();
  }

  /// Apply volume boost from settings (in dB)
  void setVolumeBoost(int db) {
    _volumeBoostDb = db.clamp(-20, 20);
    _applyVolume();
    notifyListeners();
  }

  /// Load volume settings from preferences
  void loadVolumeSettings() {
    final prefs = ServiceLocator.prefs;
    // 音量增强独立于音量标准化，最终加载
    _volumeBoostDb = prefs.getInt('volume_boost') ?? 0;
    _volumeNormalization = prefs.getBool('volume_normalization') ?? false;
    _windowsLoudness.setEnabled(_volumeNormalization && Platform.isWindows);
    unawaited(AudioNormalizer.setAndroidMobileNormalization(_volumeNormalization));
    _applyVolume();
  }

  /// Calculate and apply the effective volume with boost
  void _applyVolume() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理

    if (_isMuted) {
      _appliedLinearScale = 0;
      _mediaKitPlayer?.setVolume(0);
      return;
    }

    // Convert dB to linear multiplier: multiplier = 10^(dB/20)
    final multiplier = math.pow(10, _volumeBoostDb / 20.0);
    // Windows 下叠加归一化增益（其余平台由系统/原生管线处理）
    final gain = _volumeNormalization && Platform.isWindows
        ? _windowsLoudness.currentGain
        : 1.0;
    final effectiveVolume = (_volume * multiplier * gain)
        .clamp(0.0, AudioNormalizer.mpvVolumeMax / 100.0);
    _appliedLinearScale = effectiveVolume;

    // media_kit uses 0-100 scale, but can go higher for boost
    _mediaKitPlayer?.setVolume(effectiveVolume * 100);
  }

  void setPlaybackSpeed(double speed) {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _playbackSpeed = speed;
    _mediaKitPlayer?.setRate(speed);
    notifyListeners();
  }

  void toggleFullscreen() {
    _isFullscreen = !_isFullscreen;
    notifyListeners();
  }

  void setFullscreen(bool fullscreen) {
    _isFullscreen = fullscreen;
    notifyListeners();
  }

  void setControlsVisible(bool visible) {
    _controlsVisible = visible;
    notifyListeners();
  }

  void toggleControls() {
    _controlsVisible = !_controlsVisible;
    notifyListeners();
  }

  void playNext(List<Channel> channels) {
    // 单频道列表无可切换目标：直接返回，避免回绕后重载自身造成无意义重连。
    if (_currentChannel == null || channels.length <= 1) return;
    final idx = channels.indexWhere((c) => c.id == _currentChannel!.id);
    if (idx == -1) return;
    // 边界回绕：最后一个频道向下循环到第一个
    playChannel(channels[(idx + 1) % channels.length]);
  }

  void playPrevious(List<Channel> channels) {
    // 单频道列表无可切换目标：直接返回，避免回绕后重载自身造成无意义重连。
    if (_currentChannel == null || channels.length <= 1) return;
    final idx = channels.indexWhere((c) => c.id == _currentChannel!.id);
    if (idx == -1) return;
    // 边界回绕：第一个频道向上循环到最后一个
    playChannel(channels[(idx - 1 + channels.length) % channels.length]);
  }

  /// Switch to next source for current channel (if has multiple sources)
  void switchToNextSource() {
    if (_currentChannel == null || !_currentChannel!.hasMultipleSources) return;

    // 取消任何正在进行的自动检测
    _isAutoDetecting = false;
    _retryTimer?.cancel();

    final newIndex = (_currentChannel!.currentSourceIndex + 1) %
        _currentChannel!.sourceCount;
    _currentChannel!.currentSourceIndex = newIndex;

    ServiceLocator.log.d(
        'PlayerProvider: 手动切换到源 ${newIndex + 1}/${_currentChannel!.sourceCount}');

    // 只有在非自动切换时才重置（手动切换时重置）
    if (!_isAutoSwitching) {
      _retryCount = 0;
      ServiceLocator.log
          .d('PlayerProvider: Manual source switch, reset retry state');
    }

    // Play the new source
    _playCurrentSource();
  }

  /// Switch to previous source for current channel (if has multiple sources)
  void switchToPreviousSource() {
    if (_currentChannel == null || !_currentChannel!.hasMultipleSources) return;

    // 取消任何正在进行的自动检测
    _isAutoDetecting = false;
    _retryTimer?.cancel();

    final newIndex = (_currentChannel!.currentSourceIndex -
            1 +
            _currentChannel!.sourceCount) %
        _currentChannel!.sourceCount;
    _currentChannel!.currentSourceIndex = newIndex;

    ServiceLocator.log.d(
        'PlayerProvider: 手动切换到源 ${newIndex + 1}/${_currentChannel!.sourceCount}');

    // 只有在非自动切换时才重置（手动切换时重置）
    if (!_isAutoSwitching) {
      _retryCount = 0;
      ServiceLocator.log
          .d('PlayerProvider: Manual source switch, reset retry state');
    }

    // Play the new source
    _playCurrentSource();
  }

  /// Play the current source of the current channel
  Future<void> _playCurrentSource() async {
    if (_currentChannel == null) return;

    // 记录初始配置
    ServiceLocator.log.d('开始播放频道源', tag: 'PlayerProvider');
    ServiceLocator.log.d(
        '频道: ${_currentChannel!.name}, 源索引 ${_currentChannel!.currentSourceIndex}/${_currentChannel!.sourceCount}',
        tag: 'PlayerProvider');

    // 检测当前源是否可用
    final testService = ChannelTestService();
    final tempChannel = Channel(
      id: _currentChannel!.id,
      name: _currentChannel!.name,
      url: _currentChannel!.currentUrl,
      groupName: _currentChannel!.groupName,
      logoUrl: _currentChannel!.logoUrl,
      sources: [_currentChannel!.currentUrl],
      playlistId: _currentChannel!.playlistId,
    );

    ServiceLocator.log
        .i('检测源可用性: ${_currentChannel!.currentUrl}', tag: 'PlayerProvider');

    final result = await testService.testChannel(tempChannel);

    if (!result.isAvailable) {
      ServiceLocator.log.w('源不可用: ${result.error}', tag: 'PlayerProvider');
      _setError('源不可用: ${result.error}');
      return;
    }

    ServiceLocator.log
        .i('源可用，响应时间: ${result.responseTime}ms', tag: 'PlayerProvider');

    final url = _currentChannel!.currentUrl;
    final startTime = DateTime.now();

    _state = PlayerState.loading;
    _error = null;
    _lastErrorMessage = null;
    _errorDisplayed = false;
    _noVideoFallbackAttempted = false;
    notifyListeners();

    try {
      if (!_useNativePlayer) {
        // 解析真实播放地址（处理 302 重定向）
        ServiceLocator.log.i('>>> Source switch: start resolving redirect',
            tag: 'PlayerProvider');
        final redirectStartTime = DateTime.now();

        final realUrl =
            await ServiceLocator.redirectCache.resolveRealPlayUrl(url);

        final redirectTime =
            DateTime.now().difference(redirectStartTime).inMilliseconds;
        ServiceLocator.log.i('>>> 切换源: 302重定向解析完成，耗时: ${redirectTime}ms',
            tag: 'PlayerProvider');
        ServiceLocator.log
            .d('>>> 切换源: 使用播放地址: $realUrl', tag: 'PlayerProvider');

        final playStartTime = DateTime.now();
        _markPlayStart(playStartTime); // O5: 记录起播起点
        // 代际计数器已在 _resetDeinterlaceDetection() 中递增，确保旧回调不影响新流
        await _applyDeinterlaceFilter();
        // FCC 流禁用缓存以加速切台；普通流恢复默认缓冲（须在 open 前设置）
        await _applyBufferConfig(realUrl);
        // RTSP/RTMP 源先做有界 TCP 探测，避免不可达主机卡住后续播放
        await _guardSocketStream(realUrl);
        await _openSerialized(() async {
          await _mediaKitPlayer?.open(_createMedia(realUrl));
        });

        final playTime =
            DateTime.now().difference(playStartTime).inMilliseconds;
        final totalTime = DateTime.now().difference(startTime).inMilliseconds;
        ServiceLocator.log
            .i('>>> 切换源: 播放器初始化完成，耗时: ${playTime}ms', tag: 'PlayerProvider');
        ServiceLocator.log
            .i('>>> 切换源: 总耗时: ${totalTime}ms', tag: 'PlayerProvider');

        _state = PlayerState.playing;
        _scheduleNoVideoFallbackIfNeeded();
      }
      ServiceLocator.log.i('播放成功', tag: 'PlayerProvider');
    } catch (e) {
      final totalTime = DateTime.now().difference(startTime).inMilliseconds;
      ServiceLocator.log
          .e('播放失败 (${totalTime}ms)', tag: 'PlayerProvider', error: e);
      _setError('Failed to play source: $e');
      return;
    }
    notifyListeners();
  }

  /// Get current source index (1-based for display)
  int get currentSourceIndex => (_currentChannel?.currentSourceIndex ?? 0) + 1;

  /// Get total source count
  int get sourceCount => _currentChannel?.sourceCount ?? 1;

  /// Set current channel without starting playback (for native player coordination)
  void setCurrentChannelOnly(Channel channel) {
    _currentChannel = channel;
    notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    // 作废所有进行中的播放流程（302 解析 / open 等 await 之后的回调）
    _playbackGeneration++;
    _cancelPlayerSubscriptions();
    _videoParamsSubscription?.cancel();
    _videoParamsSubscription = null;
    _debugInfoTimer?.cancel();
    _retryTimer?.cancel();
    _windowsLoudness.dispose();
    _mediaKitPlayer?.dispose();
    _videoController = null;
    super.dispose();
  }

  void _scheduleNoVideoFallbackIfNeeded() {
    if (_useNativePlayer) return;
    if (!Platform.isWindows) return;
    if (_isSoftwareDecoding) return;
    if (!_allowSoftwareFallback) return;
    if (_noVideoFallbackAttempted) return;

    _noVideoFallbackAttempted = true;
    Future.delayed(const Duration(seconds: 3), () {
      if (_isDisposed) return;
      // 若已播放但仍无画面（宽度为0）且从未出现过画面，尝试解码回退
      // （一旦见过画面说明视频链路正常，不再触发，避免切台瞬间宽度为0误判）
      if (_state == PlayerState.playing &&
          !_hasSeenVideo &&
          _videoWidth == 0 &&
          _videoHeight == 0) {
        ServiceLocator.log
            .w('PlayerProvider: 音频帧变慢时画面卡顿，尝试软件回退', tag: 'PlayerProvider');
        unawaited(_attemptSoftwareFallback());
      }
    });
  }
}
