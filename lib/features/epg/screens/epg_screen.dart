import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n/app_strings.dart';
import '../../../core/models/channel.dart';
import '../../../core/navigation/app_router.dart';
import '../../../core/services/epg_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/tv_focusable.dart';
import '../../channels/providers/channel_provider.dart';
import '../../player/utils/catchup_url_builder.dart';
import '../providers/epg_provider.dart';

/// 节目时间线：单个频道一整天的节目单，带"现在"标记与回看入口。
///
/// 全平台共用同一套布局（手机 / 平板 / 电视 / Windows）：
/// - 日期可前后切换，"今天"一键跳回并滚动到当前节目；
/// - 正在播出的节目高亮，并用分隔线标出"现在"；
/// - 已播出的节目在频道配置了回看源时提供「回看 / 从头看」。
class EpgScreen extends StatefulWidget {
  const EpgScreen({
    super.key,
    this.channel,
    this.channelId,
    this.fromPlayer = false,
  });

  /// 直接传入的频道对象（优先），用于从频道卡片等处进入。
  final Channel? channel;

  /// 路由参数：仅知道频道 ID 时从 ChannelProvider 解析。
  final Object? channelId;

  /// 从播放器进入时，点击「看直播」直接返回播放器而不是再压一层路由。
  final bool fromPlayer;

  @override
  State<EpgScreen> createState() => _EpgScreenState();
}

class _EpgScreenState extends State<EpgScreen> {
  final ScrollController _scroll = ScrollController();
  final GlobalKey _nowMarker = GlobalKey();
  late DateTime _day = DateUtils.dateOnly(DateTime.now());
  bool _jumpToNow = true;
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    // 每 30 秒刷新一次状态标签与"现在"位置
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _selectDay(DateTime day, {bool jumpToNow = false}) {
    setState(() {
      _day = day;
      _jumpToNow = jumpToNow;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// 解析当前频道：优先使用入参对象，其次按 ID 从频道列表查找。
  Channel? _resolveChannel(ChannelProvider provider) {
    if (widget.channel != null) return widget.channel;
    final id = int.tryParse('${widget.channelId ?? ''}');
    if (id == null) return null;
    return provider.getChannelById(id);
  }

  Future<void> _playLive(Channel channel) async {
    if (widget.fromPlayer) {
      Navigator.of(context).pop(true);
      return;
    }
    await Navigator.of(context).pushNamed(AppRouter.player, arguments: {
      'channelUrl': channel.currentUrl,
      'channelName': channel.name,
      'channelLogo': channel.logoUrl,
      'isMultiScreen': false,
    });
  }

  Future<void> _playArchive(Channel channel, EpgProgram programme) async {
    final archiveUrl = buildCatchupUrl(channel, programme);
    if (archiveUrl == null || archiveUrl.isEmpty) {
      final strings = AppStrings.of(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(strings?.timelineNoArchive ?? 'No archive available'),
      ));
      return;
    }
    await Navigator.of(context).pushNamed(AppRouter.player, arguments: {
      'channelUrl': archiveUrl,
      'channelName': '${channel.name} · ${programme.title}',
      'channelLogo': channel.logoUrl,
      'isMultiScreen': false,
    });
  }

  void _showDetails(EpgProgram programme, String time) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.getSurfaceColor(dialogContext),
        title: Text(
          programme.title,
          style: TextStyle(color: AppTheme.getTextPrimary(dialogContext)),
        ),
        content: SingleChildScrollView(
          child: Text(
            [
              time,
              if (programme.description?.isNotEmpty == true)
                programme.description!,
            ].join('\n\n'),
            style: TextStyle(color: AppTheme.getTextSecondary(dialogContext)),
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(
              MaterialLocalizations.of(dialogContext).closeButtonLabel,
              style: TextStyle(color: AppTheme.getPrimaryColor(dialogContext)),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final epg = context.watch<EpgProvider>();
    final channelProvider = context.watch<ChannelProvider>();
    final material = MaterialLocalizations.of(context);
    final channel = _resolveChannel(channelProvider);
    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);

    // 可翻页范围：优先跟随 EPG 实际覆盖的日期，其次固定前后 7 天
    final availableDates =
        channel == null ? const <DateTime>[] : epg.getAvailableDates(channel.epgId, channel.name);
    final DateTime firstDay;
    final DateTime lastDay;
    if (availableDates.isNotEmpty) {
      final sorted = [...availableDates]..sort();
      firstDay = DateUtils.dateOnly(sorted.first);
      lastDay = DateUtils.dateOnly(sorted.last);
    } else {
      firstDay = DateUtils.addDaysToDate(today, -7);
      lastDay = DateUtils.addDaysToDate(today, 7);
    }
    final date = _day.isBefore(firstDay) ? firstDay : _day;
    final programmes = channel == null
        ? const <EpgProgram>[]
        : epg.getProgramsForDate(channel.epgId, channel.name, date);
    final onToday = DateUtils.isSameDay(date, today);
    final nowIndex = onToday
        ? programmes.indexWhere((programme) => programme.end.isAfter(now))
        : -1;

    if (_jumpToNow && nowIndex >= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final marker = _nowMarker.currentContext;
        if (!mounted || !_jumpToNow || marker == null) return;
        _jumpToNow = false;
        Scrollable.ensureVisible(marker, alignment: 0.18);
      });
    }

    return Scaffold(
      backgroundColor: AppTheme.getBackgroundColor(context),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: Text(
          strings?.programmeTimeline ?? 'Programme timeline',
          style: TextStyle(
            color: AppTheme.getTextPrimary(context),
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        channel?.name ?? '',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.getTextPrimary(context),
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (channel != null)
                      TVFocusable(
                        onSelect: () => _playLive(channel),
                        focusScale: 1.0,
                        showFocusBorder: false,
                        child: FilledButton.icon(
                          onPressed: () => _playLive(channel),
                          icon: const Icon(Icons.live_tv_rounded, size: 18),
                          label: Text(strings?.timelineLive ?? 'Watch live'),
                        ),
                      ),
                  ],
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    tooltip: strings?.timelinePreviousDay ?? 'Previous day',
                    onPressed: date.isAfter(firstDay)
                        ? () => _selectDay(DateUtils.addDaysToDate(date, -1))
                        : null,
                    icon: const Icon(Icons.chevron_left_rounded),
                    color: AppTheme.getTextPrimary(context),
                  ),
                  Text(
                    material.formatMediumDate(date),
                    style: TextStyle(
                      color: AppTheme.getTextPrimary(context),
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  IconButton(
                    tooltip: strings?.timelineNextDay ?? 'Next day',
                    onPressed: date.isBefore(lastDay)
                        ? () => _selectDay(DateUtils.addDaysToDate(date, 1))
                        : null,
                    icon: const Icon(Icons.chevron_right_rounded),
                    color: AppTheme.getTextPrimary(context),
                  ),
                  TextButton(
                    onPressed: () => _selectDay(today, jumpToNow: true),
                    child: Text(strings?.timelineToday ?? 'Today'),
                  ),
                ],
              ),
              Divider(
                height: 1,
                color: AppTheme.getGlassBorderColor(context),
              ),
              Expanded(
                child: programmes.isEmpty
                    ? Center(
                        child: epg.isLoading
                            ? const CircularProgressIndicator()
                            : Text(
                                epg.error == null
                                    ? (strings?.timelineNoProgrammes ??
                                        'No programmes listed for this day.')
                                    : (strings?.timelineGuideLoadFailed ??
                                        'Could not load the programme guide.'),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: AppTheme.getTextMuted(context),
                                ),
                              ),
                      )
                    : Scrollbar(
                        controller: _scroll,
                        child: SingleChildScrollView(
                          controller: _scroll,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Column(
                            children: [
                              for (final (index, programme)
                                  in programmes.indexed)
                                _programmeRow(
                                  channel!,
                                  programme,
                                  now,
                                  strings,
                                  material,
                                  isNowAnchor: index == nowIndex,
                                ),
                            ],
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _programmeRow(
    Channel channel,
    EpgProgram programme,
    DateTime now,
    AppStrings? strings,
    MaterialLocalizations material, {
    required bool isNowAnchor,
  }) {
    final future = programme.start.isAfter(now);
    final airing = !future && programme.end.isAfter(now);
    final time = [
      material
          .formatTimeOfDay(TimeOfDay.fromDateTime(programme.start.toLocal())),
      material.formatTimeOfDay(TimeOfDay.fromDateTime(programme.end.toLocal())),
    ].join(' – ');
    final canReplay = channel.hasCatchup && !future;
    final status = airing
        ? (strings?.timelineOnNow ?? 'On now')
        : future
            ? (strings?.timelineUpcoming ?? 'Upcoming')
            : (strings?.timelineAired ?? 'Aired');
    final primary = AppTheme.getPrimaryColor(context);

    return Column(
      key: isNowAnchor ? _nowMarker : null,
      children: [
        if (isNowAnchor)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Text(
                  strings?.timelineNow ?? 'Now',
                  style: TextStyle(
                    color: primary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(child: Divider(thickness: 2, color: primary)),
              ],
            ),
          ),
        TVFocusable(
          onSelect: () {
            if (airing) {
              _playLive(channel);
            } else if (canReplay) {
              _playArchive(channel, programme);
            } else {
              _showDetails(programme, time);
            }
          },
          focusScale: 1.0,
          showFocusBorder: false,
          child: ListTile(
            selected: airing,
            selectedTileColor: primary.withOpacity(0.14),
            leading: Icon(
              airing ? Icons.sensors_rounded : Icons.circle_outlined,
              size: airing ? 24 : 14,
              color: airing ? primary : AppTheme.getTextMuted(context),
            ),
            title: Text(
              programme.title,
              style: TextStyle(
                color: AppTheme.getTextPrimary(context),
                fontSize: 15,
                fontWeight: airing ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
            subtitle: Text(
              '$time · $status',
              style: TextStyle(
                color: AppTheme.getTextMuted(context),
                fontSize: 12,
              ),
            ),
            trailing: canReplay
                ? TextButton(
                    onPressed: () => _playArchive(channel, programme),
                    child: Text(
                      airing
                          ? (strings?.timelineStartOver ?? 'Start over')
                          : (strings?.timelineReplay ?? 'Replay'),
                    ),
                  )
                : null,
            onTap: () {
              if (airing) {
                _playLive(channel);
              } else if (canReplay) {
                _playArchive(channel, programme);
              } else {
                _showDetails(programme, time);
              }
            },
          ),
        ),
      ],
    );
  }
}
