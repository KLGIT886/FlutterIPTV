import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/channel_logo_widget.dart';
import '../../../core/widgets/auto_scroll_text.dart';
import '../../../core/platform/platform_detector.dart';
import '../../../core/platform/windows_pip_channel.dart';
import '../../../core/platform/windows_fullscreen_native.dart';
import '../../../core/i18n/app_strings.dart';
import '../../../core/services/service_locator.dart';
import '../providers/multi_screen_provider.dart';
import '../../settings/providers/settings_provider.dart';
import '../../channels/providers/channel_provider.dart';
import 'multi_screen_channel_name_overlay.dart';
import '../../player/widgets/audio_track_selector_section.dart';
import '../../../core/utils/audio_track_selector.dart';
import 'multi_screen_top_bar.dart';

part 'multi_screen_channel_selector.dart';

class MultiScreenPlayer extends StatefulWidget {
  final VoidCallback? onExitMultiScreen;
  final VoidCallback? onBack;

  const MultiScreenPlayer({
    super.key,
    this.onExitMultiScreen,
    this.onBack,
  });

  @override
  State<MultiScreenPlayer> createState() => _MultiScreenPlayerState();
}

class _MultiScreenPlayerState extends State<MultiScreenPlayer> {

  /// 供 part 扩展文件（频道选择器等）刷新 UI：setState 为 protected，扩展内不可直接调用。
  void refreshMultiScreenUi(void Function() fn) => setState(fn);
  bool _showControls = true;
  bool _showChannelSelector = false;
  int _targetScreenIndex = 0;
  String? _selectedCategory;
  Timer? _hideControlsTimer;
  bool _isWindowFullscreen = false;
  DateTime? _lastFullScreenToggle;
  int? _hoveredScreenIndex;

  @override
  void initState() {
    super.initState();
    _syncWindowFullscreenState();
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    super.dispose();
  }

  Future<void> _syncWindowFullscreenState() async {
    if (!mounted) return;
    if (PlatformDetector.isWindows) {
      setState(
          () => _isWindowFullscreen = WindowsFullscreenNative.isFullScreen());
      return;
    }
    if (PlatformDetector.isDesktop) {
      final isFullscreen =
          WindowManager.instance.getCurrent()?.isFullScreen ?? false;
      if (!mounted) return;
      setState(() => _isWindowFullscreen = isFullscreen);
    }
  }

  void _toggleWindowFullscreen() {
    if (!PlatformDetector.isDesktop) return;
    if (PlatformDetector.isWindows) {
      final now = DateTime.now();
      if (_lastFullScreenToggle != null &&
          now.difference(_lastFullScreenToggle!).inMilliseconds < 200) {
        return;
      }
      _lastFullScreenToggle = now;

      final success = WindowsFullscreenNative.toggleFullScreen();
      if (success) {
        Future.microtask(() {
          if (mounted) {
            setState(() {
              _isWindowFullscreen = WindowsFullscreenNative.isFullScreen();
            });
          }
        });
      } else {
        ServiceLocator.log.d(
            'MultiScreenPlayer: Native fullscreen failed, falling back to window_manager');
        final window = WindowManager.instance.getCurrent();
        if (window != null) window.isFullScreen = !window.isFullScreen;
        Future.microtask(() {
          if (mounted) {
            setState(() => _isWindowFullscreen =
                WindowManager.instance.getCurrent()?.isFullScreen ?? false);
          }
        });
      }
      return;
    }

    final window = WindowManager.instance.getCurrent();
    if (window != null) window.isFullScreen = !window.isFullScreen;
    Future.microtask(() {
      if (mounted) {
        setState(() => _isWindowFullscreen =
            WindowManager.instance.getCurrent()?.isFullScreen ?? false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<MultiScreenProvider>(
      builder: (context, multiScreenProvider, _) {
        final isMiniMode = WindowsPipChannel.isInPipMode;

        return MouseRegion(
          cursor: (!isMiniMode && !_showControls)
              ? SystemMouseCursors.none
              : SystemMouseCursors.basic,
          onHover: (_) {
            if (!isMiniMode) _showControlsTemporarily();
          },
          onExit: (_) {
            if (mounted && !isMiniMode) {
              _hideControlsTimer?.cancel();
              _hideControlsTimer = Timer(const Duration(milliseconds: 300), () {
                if (mounted) setState(() => _showControls = false);
              });
            }
          },
          child: GestureDetector(
            // Mini模式下整个区域可拖动
            onPanStart: isMiniMode
                ? (_) => WindowManager.instance.getCurrent()?.startDragging()
                : null,
            onTap: () {
              if (_showChannelSelector) {
                setState(() => _showChannelSelector = false);
              } else if (!isMiniMode) {
                _showControlsTemporarily();
              }
            },
            child: Stack(
              children: [
                // 2x2 网格
                Container(
                  color: Colors.black,
                  child: Column(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            _buildScreenCell(context, 0, multiScreenProvider),
                            _buildScreenCell(context, 1, multiScreenProvider),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Row(
                          children: [
                            _buildScreenCell(context, 2, multiScreenProvider),
                            _buildScreenCell(context, 3, multiScreenProvider),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                // 顶部儴控制埗栏（紙非濵ini模式紡（?
                if (_showControls && !isMiniMode)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: MultiScreenTopBar(
                      onBack: widget.onBack,
                      onExitMultiScreen: widget.onExitMultiScreen,
                      isWindowFullscreen: _isWindowFullscreen,
                      onToggleFullscreen: _toggleWindowFullscreen,
                    ),
                  ),

                // Mini模式紡控制埗按挳（最彸上婅（屽终堟樉绀猴級
                if (isMiniMode)
                  Positioned(
                    top: 4,
                    right: 4,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          onTap: () async {
                            await WindowsPipChannel.exitPipMode();
                            setState(() {});
                          },
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: Colors.black.withOpacity(0.6),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Icon(Icons.fullscreen,
                                color: Colors.white, size: 14),
                          ),
                        ),
                        const SizedBox(width: 4),
                        GestureDetector(
                          onTap: () {
                            WindowsPipChannel.exitPipMode();
                            widget.onBack?.call();
                          },
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: Colors.black.withOpacity(0.6),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Icon(Icons.close,
                                color: Colors.white, size: 14),
                          ),
                        ),
                      ],
                    ),
                  ),

                // 频道选择器
                if (_showChannelSelector)
                  _buildChannelSelector(context, multiScreenProvider),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showControlsTemporarily() {
    _hideControlsTimer?.cancel();
    setState(() => _showControls = true);
    _hideControlsTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() => _showControls = false);
      }
    });
  }

  Widget _buildScreenControlsOverlay(
    BuildContext context,
    MultiScreenProvider multiScreenProvider,
    int index,
    ScreenPlayerState screen,
    SettingsProvider settings,
  ) {
    final channel = screen.channel;
    if (channel == null) return const SizedBox.shrink();

    final durationSeconds = screen.duration.inSeconds;
    final showProgress = settings.progressBarMode != 'never' &&
        ((settings.progressBarMode == 'always' && durationSeconds > 0) ||
            (settings.progressBarMode == 'auto' &&
                channel.isSeekable &&
                durationSeconds > 0 &&
                durationSeconds <= 86400));
    final maxDuration = durationSeconds > 0 ? durationSeconds.toDouble() : 1.0;
    final currentPosition =
        screen.position.inSeconds.toDouble().clamp(0.0, maxDuration).toDouble();

    return Container(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [
            Colors.black.withOpacity(0.8),
            Colors.black.withOpacity(0.3),
            Colors.transparent,
          ],
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showProgress) ...[
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                activeTrackColor: AppTheme.getPrimaryColor(context),
                inactiveTrackColor: const Color(0x33FFFFFF),
                thumbColor: Colors.white,
              ),
              child: Slider(
                value: currentPosition,
                max: maxDuration,
                onChanged: (value) {
                  multiScreenProvider.setActiveScreen(index);
                  multiScreenProvider
                      .seekActiveScreen(Duration(seconds: value.toInt()));
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _formatDuration(screen.position),
                    style:
                        const TextStyle(color: Color(0xCCFFFFFF), fontSize: 10),
                  ),
                  Text(
                    _formatDuration(screen.duration),
                    style:
                        const TextStyle(color: Color(0xCCFFFFFF), fontSize: 10),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 2),
          ],
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 110,
                child: Row(
                  children: [
                    const Icon(Icons.volume_up_rounded,
                        color: Colors.white, size: 18),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.5,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5),
                          overlayShape:
                              const RoundSliderOverlayShape(overlayRadius: 10),
                        ),
                        child: Slider(
                          value: multiScreenProvider.volume,
                          max: 1.0,
                          min: 0.0,
                          onChanged: (value) {
                            multiScreenProvider.setActiveScreen(index);
                            multiScreenProvider.setVolume(value);
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 36,
                width: 36,
                child: FilledButton.tonal(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white.withOpacity(0.14),
                    foregroundColor: Colors.white,
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: () {
                    multiScreenProvider.setActiveScreen(index);
                    multiScreenProvider.togglePlayPauseOnActiveScreen();
                  },
                  child: Icon(
                    screen.isPlaying
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    size: 22,
                  ),
                ),
              ),
              if (channel.hasMultipleSources) ...[
                const SizedBox(width: 8),
                SizedBox(
                  height: 36,
                  child: FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white.withOpacity(0.14),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: () {
                      multiScreenProvider.setActiveScreen(index);
                      multiScreenProvider.switchToNextSourceOnActiveScreen();
                    },
                    child: Text(
                      '${AppStrings.of(context)?.source ?? 'Source'} ${channel.currentSourceIndex + 1}/${channel.sourceCount}',
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
                ),
              ],
              if (screen.audioTracks.isNotEmpty) ...[
                const SizedBox(width: 8),
                SizedBox(
                  height: 36,
                  width: 36,
                  child: FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white.withOpacity(0.14),
                      foregroundColor: Colors.white,
                      padding: EdgeInsets.zero,
                    ),
                    onPressed: () => _showScreenAudioTrackSheet(context, index),
                    child: const Icon(Icons.audiotrack_rounded, size: 20),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// 分屏单格的音轨选择面板
  void _showScreenAudioTrackSheet(BuildContext context, int screenIndex) {
    showModalBottomSheet(
      context: context,
      backgroundColor: AppTheme.getSurfaceColor(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return Consumer<MultiScreenProvider>(
          builder: (context, provider, _) {
            final screen = provider.getScreen(screenIndex);
            final activeTrack = screen.audioTracks.isEmpty
                ? null
                : screen.audioTracks.firstWhere(
                    (track) => track.id == screen.activeAudioTrackId,
                    orElse: () =>
                        AudioTrackSelector.defaultActiveTrack(
                          screen.audioTracks,
                        ) ??
                        screen.audioTracks.first,
                  );
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          screen.channel?.name ??
                              (AppStrings.of(context)?.audioTrack ?? '音轨选择'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.getTextPrimary(context),
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(sheetContext).pop(),
                        icon: Icon(
                          Icons.close_rounded,
                          color: AppTheme.getTextSecondary(context),
                          size: 20,
                        ),
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  AudioTrackSelectorSection(
                    audioTracks: screen.audioTracks,
                    selectedTrack: screen.selectedAudioTrack,
                    activeTrack: activeTrack,
                    isAutoSelectedHealthy:
                        screen.autoSelectedHealthyAudioTrack,
                    onSelectTrack: (track) => provider.setAudioTrackForScreen(
                      screenIndex,
                      track,
                      userInitiated: true,
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  String _formatDuration(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);

    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  Widget _buildScreenCell(BuildContext context, int index,
      MultiScreenProvider multiScreenProvider) {
    final screen = multiScreenProvider.getScreen(index);
    final isActive = multiScreenProvider.activeScreenIndex == index;
    final settingsProvider = context.watch<SettingsProvider>();
    final isMiniMode = WindowsPipChannel.isInPipMode;
    final forceAutoScroll = PlatformDetector.isWindows || PlatformDetector.isTV;
    final nameWidth = forceAutoScroll ? 110.0 : 60.0;

    return Expanded(
      child: MouseRegion(
        onEnter: (_) {
          if (!isMiniMode) {
            setState(() {
              _hoveredScreenIndex = index;
              _showControls = true;
            });
            _showControlsTemporarily();
          }
        },
        onHover: (_) {
          if (!isMiniMode && _hoveredScreenIndex != index) {
            setState(() => _hoveredScreenIndex = index);
          }
        },
        onExit: (_) {
          if (!isMiniMode && _hoveredScreenIndex == index) {
            setState(() => _hoveredScreenIndex = null);
          }
        },
        child: GestureDetector(
          onTap: () {
            multiScreenProvider.setActiveScreen(index);
            if (screen.channel == null && !isMiniMode) {
              setState(() {
                _targetScreenIndex = index;
                _showChannelSelector = true;
              });
            }
          },
          onDoubleTap: () {
            if (screen.channel != null) {
              multiScreenProvider.clearScreen(index);
            }
          },
          child: Container(
            margin: EdgeInsets.all(isMiniMode ? 1 : 2),
            decoration: BoxDecoration(
              border: Border.all(
                color: isActive
                    ? AppTheme.getPrimaryColor(context)
                    : Colors.grey.withOpacity(0.3),
                width: isActive ? (isMiniMode ? 2 : 3) : 1,
              ),
            ),
            child: Stack(
              children: [
                if (screen.channel != null && screen.videoController != null)
                  ExcludeSemantics(
                    // Exclude semantics from video texture widget to prevent AXTree update
                    // errors when the platform video surface rebuilds.
                    child: Video(
                      controller: screen.videoController!,
                      fill: Colors.black,
                      controls: NoVideoControls,
                    ),
                  )
                else if (screen.channel != null)
                  _buildLoadingPlaceholder(screen)
                else
                  _buildEmptyScreenPlaceholder(context, index, isMiniMode),
                if (!isMiniMode) ...[
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: isActive
                            ? AppTheme.getPrimaryColor(context)
                            : Colors.black54,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        '${index + 1}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                  if (screen.channel != null)
                    Positioned(
                      top: 8,
                      right: 8,
                      child:
                          _buildInfoOverlay(context, screen, settingsProvider),
                    ),
                  if (screen.channel != null)
                    Positioned(
                      left: 0,
                      bottom: 0,
                      right: 0,
                      child: ChannelNameOverlay(
                        screen: screen,
                        nameWidth: nameWidth,
                        forceAutoScroll: forceAutoScroll,
                      ),
                    ),
                  if (_showControls &&
                      _hoveredScreenIndex == index &&
                      screen.channel != null)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: _buildScreenControlsOverlay(
                        context,
                        multiScreenProvider,
                        index,
                        screen,
                        settingsProvider,
                      ),
                    ),
                ],
                if (screen.isLoading)
                  Center(
                    child: SizedBox(
                      width: isMiniMode ? 16 : 32,
                      height: isMiniMode ? 16 : 32,
                      child: CircularProgressIndicator(
                        color: AppTheme.getPrimaryColor(context),
                        strokeWidth: 2,
                      ),
                    ),
                  ),
                if (screen.error != null)
                  Center(
                    child: Icon(
                      Icons.error_outline,
                      color: Colors.red,
                      size: isMiniMode ? 16 : 32,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInfoOverlay(BuildContext context, ScreenPlayerState screen,
      SettingsProvider settings) {
    final showAny = settings.showClock || settings.showVideoInfo;
    if (!showAny) return const SizedBox.shrink();

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (settings.showClock)
            StreamBuilder(
              stream: Stream.periodic(const Duration(seconds: 1)),
              builder: (context, snapshot) {
                return _buildInfoChip(_getCurrentTime(), Colors.blue);
              },
            ),
          if (settings.showVideoInfo &&
              screen.videoWidth > 0 &&
              screen.videoHeight > 0)
            _buildInfoChip(
                '${screen.videoWidth}x${screen.videoHeight}', Colors.purple),
        ],
      ),
    );
  }

  Widget _buildInfoChip(String text, Color color) {
    return Container(
      margin: const EdgeInsets.only(left: 4),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      decoration: BoxDecoration(
        color: color.withOpacity(0.3),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        text,
        style: const TextStyle(
            color: Colors.white, fontSize: 9, fontWeight: FontWeight.w500),
      ),
    );
  }

  String _getCurrentTime() {
    final now = DateTime.now();
    return '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
  }

  Widget _buildLoadingPlaceholder(ScreenPlayerState screen) {
    return Container(
      color: Colors.black,
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: AppTheme.getPrimaryColor(context)),
            const SizedBox(height: 8),
            Text(
              screen.channel?.name ??
                  (AppStrings.of(context)?.loading ?? 'Loading...'),
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyScreenPlaceholder(
      BuildContext context, int index, bool isMiniMode) {
    if (isMiniMode) {
      return Container(color: Colors.grey[900]);
    }

    return Container(
      color: Colors.grey[900],
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add_circle_outline, size: 36, color: Colors.grey[600]),
            const SizedBox(height: 8),
            Text(
                (AppStrings.of(context)?.screenNumber ?? 'Screen {number}')
                    .replaceAll('{number}', '${index + 1}'),
                style: TextStyle(color: Colors.grey[600], fontSize: 12)),
            Text(
                AppStrings.of(context)?.clickToAddChannel ??
                    'Click to add channel',
                style: TextStyle(color: Colors.grey[700], fontSize: 10)),
          ],
        ),
      ),
    );
  }
}
