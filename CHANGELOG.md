# Changelog

All notable changes to FlutterIPTV will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.7.0] - 2026-12-10

### Added
- **自建媒体引擎**：`media_kit` / `media_kit_video` 切换至自建构建，由 Dart 构建钩子直接提供 libmpv（mpv `1eb941f`，含 AVS3 解码、去交错支持与 gpu-next D3D11 渲染路径），不再依赖 `media_kit_libs_*` 平台包。/ **Self-built media engine**: media_kit now uses a self-built branch whose Dart build hook ships libmpv (mpv `1eb941f`, with AVS3 decoding, deinterlacing and the gpu-next D3D11 render path) instead of the `media_kit_libs_*` platform packages.
- **播放诊断日志**：新增 1080i 判定输入与依据（尺寸 / codec / 交错标记 / 帧率 / 场序 / 色彩）、HDR 判定结果与 hwdec「配置值 vs 实际值」留痕，便于回溯画面异常。/ **Playback diagnostics**: added 1080i decision inputs and basis (resolution, codec, interlaced flag, frame rate, field order, color space), HDR detection results, and configured-vs-actual hwdec logging.

### Changed
- **窗口管理迁移**：改用 `window_manager 0.7` 的原生 `Window` API，移除 `WindowListener` 混入；关闭窗口改为拦截关闭请求、先停止 DLNA 服务再放行。/ **Native window API**: migrated to `window_manager 0.7`'s `Window` API and dropped the `WindowListener` mixin; closing the window now cancels the request, stops the DLNA service, then closes.
- **去交错配置不再阻塞**：滤镜链验证改为「设置后立即返回 + 后台验证」，并加入代际校验，失败回退不会作用到已切走的频道；单屏与分屏行为一致。/ **Non-blocking deinterlace setup**: filter-chain verification now returns immediately and validates in the background with generation checks, so fallbacks never affect an already-switched channel.
- **依赖升级**：`file_picker 13.1.0`、`cupertino_icons 2.0.0`、`wakelock_plus 1.8.2`、`screen_retriever 0.4.0`、`window_manager 0.7.0`，并随 Flutter 3.50 / Dart 3.14 调整插件；`flutter pub upgrade` 升级 31 个依赖；移除未使用的 `video_player` 与 `media_kit_libs_*` 平台包。/ **Dependency upgrades**: bumped file_picker, cupertino_icons, wakelock_plus, screen_retriever and window_manager, adapted plugins for Flutter 3.50 / Dart 3.14, upgraded 31 packages and dropped the unused `video_player` and `media_kit_libs_*` packages.
- **Android 构建工具链升级**：Gradle `8.14` → `9.5.0`、AGP `8.11.1` → `9.3.1`、Kotlin `2.2.20` → `2.4.20`，满足 Flutter 3.50 的最低版本要求；Kotlin 编译选项迁移到 `kotlin { compilerOptions }`，并去掉 AGP 9 已内置的 `kotlin-android` 插件。/ **Android toolchain upgrade**: Gradle `8.14` → `9.5.0`, AGP `8.11.1` → `9.3.1`, Kotlin `2.2.20` → `2.4.20` to meet Flutter 3.50's minimum versions; Kotlin options moved to `kotlin { compilerOptions }` and the now-built-in `kotlin-android` plugin removed.
- **CI 构建环境**：Flutter `3.44.8` → `3.50.2`（Dart 3.14），与本地开发环境对齐（`screen_retriever 0.4.0` 要求 Dart ≥ 3.14）。/ **CI**: Flutter `3.44.8` → `3.50.2` (Dart 3.14), aligned with the local dev environment since `screen_retriever 0.4.0` requires Dart ≥ 3.14.

### Fixed
- **1080p25 逐行源被误判为 1080i**：交错标记读取为空时不再当作「非逐行」放行，改为「已知交错 / 已知逐行 / 未知」三态判定；1080 源最多延迟重读 2 次交错标记；codec 改读 `video-codec` 并在为空时回退轨道信息，避免逐行频道被强制去交错导致运动画面发糊。/ **1080p25 misdetected as 1080i**: a missing `interlaced` value is no longer treated as "not progressive"; detection is now tri-state with limited delayed re-reads and a codec fallback to track info.
- **停播时误报「视频解码失败」**：仅在实际仍在播放且宽度由非 0 变为 0 时才判定为解码失败。/ **Spurious decode-failure report**: only reported while playback is actually running and the width drops from non-zero to zero.
- **切台残留上一频道画面**：新增切台过渡遮罩，当前流视频链就绪前用不透明黑底盖住纹理。/ **Stale frame on channel switch**: a transition mask covers the video layer until the new stream's video chain is ready.
- **切台后黑屏（hwdec 泄漏）**：1080i 临时改写的 hwdec 会被下一路流继承，现记录实际写入值并在 `open()` 前按需归位。/ **Black screen after zapping (hwdec leak)**: hwdec values temporarily rewritten for 1080i no longer leak into the next stream.
- **软解流起播后转圈**：AVS3 等无硬件解码器的流不再被重写 hwdec，避免触发解码器重建与缓冲重填。/ **Post-startup buffering on software-decoded streams**: streams without a hardware decoder no longer get hwdec rewritten, avoiding decoder rebuilds.
- **快速来回切台回到需软解的频道仍黑屏**：记住「必须软解」的频道，再次进入时直接以软解重建，不再依赖被节流的错误回调。/ **Black screen when returning to a software-only channel**: such channels are remembered and reopen in software mode directly.
- **1080i 软件去交错兜底从未生效**：`lavfi:yadif=...` 语法被 mpv 拒绝（option not found），改为 `lavfi=[yadif=...]`。/ **1080i software-deinterlace fallback never applied**: the invalid `lavfi:` syntax is replaced with `lavfi=[yadif=...]`.
- **滤镜配置错误被当成播放故障**：动态改写 `vf` 失败不再触发整路重试或多屏换源，交由滤镜层重试与回退处理。/ **Filter config errors treated as playback failures**: `vf` misconfiguration no longer triggers full retries or source switching.
- **日志整段重复**：`flush()` 改为先同步取走缓冲内容再写盘，消除并发刷新与同步写入重复落盘的竞态。/ **Duplicated log blocks**: `flush()` now detaches the buffer before awaiting the write.
- **HUD 硬解标识误报**：不再把 auto-copy 的候选探测日志当成实际 hwdec，消除 `hevc-nvdec → d3d11va-copy` 的假切换显示。/ **Wrong hwdec indicator**: auto-copy candidate probing is no longer mistaken for the active hwdec.
- **标题栏难以唤出**：顶部触发区 8 → 26 逻辑像素，避开 Windows 窗口缩放热区。/ **Hard-to-reveal title bar**: the top trigger area is widened past the Windows resize hot zone.
- **FCC 组播探测期日志刷屏**：过滤 PPS/SPS 越界等探测期正常告警。/ **Log spam during FCC multicast probing**: filtered expected PPS/SPS out-of-range warnings.

## [1.6.4] - 2026-09-13

### Added
- **EPG 面板宽度缓存**：按（频道 + 选中日 + EPG 版本）缓存面板宽度，仅数据变化时重算，避免每帧 `TextPainter` 全量布局。/ **EPG panel width cache**: panel width is cached by (channel + date + EPG version) and only recomputed on data change, avoiding per-frame `TextPainter` layout.
- **回看 URL 占位符补齐 rtp2httpd 规范**：支持 `|UTC` 后缀、短格式 `YmdHMS`、开始/结束 `timestamp` 等，并修正短格式判定（避免 `{utc:HHmm}` 误判）。/ **Catchup placeholders per rtp2httpd**: added `|UTC` suffix, short-form `YmdHMS`, start/end timestamps, and fixed short-form detection.

### Fixed
- **快速连续切台起播失败/黑屏**：`Player.open` 串行化、会话级无画面守卫与软回退 8 秒节流，避免切台瞬间宽高重置被误判"无画面"而反复触发软回退重建（起播慢/黑屏/崩溃）；见过画面后不再误触发。/ **Fast channel switching**: serialized `open`, session-level no-video guard and 8s software-fallback throttle eliminate the rebuild loop that caused slow startup/black screen after rapid zapping.
- **快速连续切台播错流**：引入播放代际校验，被取代的请求在 302 解析 / `open()` 完成后自我作废，不再把旧流写进播放器或覆盖当前状态。/ **Playback-generation guard**: superseded requests discard themselves after awaiting, instead of opening a stale stream or overwriting current state.
- **软解回退不可逆**：偶发一次硬解失败不再把会话永久钉死在软解；回退现在只对当次播放生效，换频道即恢复设置的解码模式。/ **Irreversible software fallback**: a transient HW-decode failure no longer locks the whole session to software; fallback is scoped to the current playback and reverted on channel switch.
- **软解回退后黑屏**：回退与缓冲强度变更会等待播放器重建完成后再起播，并在重建前取消全部订阅与释放旧参数流。/ **Software fallback black screen**: playback waits for player rebuild and cancels all subscriptions/streams beforehand.
- **起播丢包误触发软解回退**：由码流不完整（缺 PPS/SPS、丢 NALU）引发的错误不再触发回退——软解对丢包无效。/ **Stream errors triggering fallback**: errors from an incomplete stream no longer trigger fallback, since software decoding cannot fix packet loss.
- **HLG 源颜色发灰**：`vo=libmpv` 下 mpv 探测不到显示器能力而"不转换"；现显式下变换到 SDR（bt.709 / bt.1886 / bt.2390），软解与硬解路径一致。/ **Washed-out HLG colors**: conversion to SDR is now explicit (bt.709/bt.1886/bt.2390), identical across software and hardware decode.
- **HLG 4K/8K 画面偏亮**：HLG 走默认映射，仅显式指定色域(bt.709)+目标伽马(bt.1886)，`tone-mapping`/`target-peak` 走 `auto`，让 HLG 自带 OOTF 自然适配 SDR，修正中间调/高光被整体抬亮。/ **HLG too bright**: HLG now uses default tone mapping (bt.709 + bt.1886 target only), letting its native OOTF adapt to SDR, fixing lifted midtones/highlights.
- **刷新播放列表丢失观看历史**：刷新改为增量 upsert（按「名称 + URL」复用既有频道 id），不再整表删除重建，收藏与观看记录不再被级联清空。/ **Watch history lost on refresh**: playlist refresh now upserts in place by reusing existing ids, so favorites and history are no longer cascade-deleted.
- **EPG 频道匹配失败**：查询侧与解析侧一致规范化 channelId，大小写/符号不一致或仅含 `<programme>` 的源不再长久"暂无节目单"。/ **EPG channel matching**: channel ids normalized on both sides, fixing case/symbol mismatches and sources without `<channel>` nodes.
- **EPG 解析错误静默返回 null**：畸形/空 EPG 现携带具体原因并经 `EpgService.lastError` 上屏。/ **EPG parse errors**: the specific reason now surfaces via `EpgService.lastError` instead of a null fail.
- **EPG 失败原因上屏**：播放器 EPG 面板加载失败时显示红色错误条 + 具体原因 + 重试按钮；`EpgProvider` 新增 `retry()` 复用上次 URL。/ **EPG error surfaced**: the player EPG panel now shows a red error banner with the reason and a retry button.
- **播放列表导入错误文案**：内部错误键（`errorTimeout`/`errorNetwork`/404/403 等）映射为友好本地化文案，导入对话框与刷新提示均使用。/ **Playlist import error text**: raw error keys are now mapped to friendly, localized messages.
- **播放列表 URL 导入重复下载**：整份列表被下载两次且无超时/取消；现只下载复用一次，并加连接/接收超时与 `CancelToken`（可中止导入）。/ **Playlist double-download**: import now fetches once and supports timeouts plus `CancelToken` abort.

### Changed
- **软解时渲染恒定走 GPU**：解码与渲染解耦，软解不再连带切到软渲染（避免 4K→1080p 降级与色彩偏差），单屏/分屏表现一致。/ **Software decode now keeps GPU rendering**: decoding and rendering are decoupled, so software decode no longer downgrades to 4K→1080p or shifts colors.
- **设置界面联动**：解码模式选「软件」时隐藏 Windows 硬解方案及专属 d3d11vpp 选项，消除无效选项误导。/ **Settings linkage**: choosing Software decode now hides the Windows HW-decoder and d3d11vpp options.
- **频道首尾循环换台**：下一个/上一个频道在首尾处回绕循环，切台不中断。/ **Looping channel zapping**: next/previous now wrap around at the first/last channel.
- **频道/分类滚动台标暂停真正生效**：滚动时挂起待加载队列降低卡顿（桌面端已禁用，避免台标卡住）。/ **Logo scroll pause** now actually defers loads while scrolling; disabled on Windows where it would stall.
- **8K FCC 缓冲提升**：`demuxer-max-bytes` 10M→64M，满足 CCTV8K（约 100Mbps）demuxer 队列，避免读取不足/花屏。/ **8K FCC buffering**: raised `demuxer-max-bytes` 10M→64M for ~100Mbps 8K streams.
- **EPG 查询性能**：当前/下一个节目由线性扫描改为二分查找 + 缓存。/ **EPG lookup performance**: current/next lookups now use binary search plus a cache.
- **`getAvailableDates` 缓存**：按频道缓存日历日窗口，随数据版本失效。/ **getAvailableDates cache**: cached per channel, invalidated by data version.
- **解析 isolate 阈值下调**：M3U/TXT 解析阈值 500KB→100KB，减少低端设备主线程掉帧。/ **Parser isolate threshold**: lowered from 500KB to 100KB.
- **设置监听器泄漏**：统一使用具名方法配对移除监听器，避免退出时累积。/ **Settings listener leak**: now uses matched named methods so listeners no longer accumulate.
- **多屏退出原生资源泄漏**：退出时异步触发 4 个 mpv 实例释放并兜底捕获异常。/ **Multi-screen native leak**: mpv instances are now released asynchronously on exit with error handling.
- **数据库迁移异常被吞**：迁移失败以 `log.e` 暴露真实错误，并以幂等列检查与 `onDowngrade` 兜底。/ **DB migration errors**: failures now logged at error level with idempotent column checks and an `onDowngrade` fallback.
- **静默 catch 升级**：DLNA 状态持久化失败的日志由 debug 升为 warning，避免无感知。/ **Silent catches**: DLNA persistence failures now logged at warning level.
- **手动「修复数据库」入口**：设置备份页新增"修复数据库"按钮，触发性清理孤儿行（启动清理已降级为一次性）。/ **Manual DB repair**: a "Repair database" button triggers orphan cleanup on demand.
- **启动孤儿行全表扫描**：由每次冷启动降级为一次性标志位，避免无谓全表扫描。/ **Startup orphan scan**: now gated behind a one-time flag since incremental refresh prevents orphans.
- **多屏释放竞态防护**：异步释放后仅当屏幕仍指向同一 player 才置空，避免新播放器被旧释放误清空。/ **Multi-screen dispose race**: async dispose no longer clobbers a newer player.
- **依赖升级**：file_picker 升级至 12.3.0（Windows/macOS/Android 平台实现包同步）。/ **Dependency**: upgraded file_picker to 12.3.0 with federated platform packages.

## [1.6.3] - 2026-09-08

### Added
- **频道实时快照预览**：悬停（Windows 鼠标）或聚焦（TV）频道时预览实时画面，离开/失焦自动回退为台标，可在设置中开关；需 rtp2httpd 服务端开启 `video-snapshot` 才能生效。/ **Channel live snapshot preview**: preview the live frame on hover (Windows mouse) or focus (TV), auto-fall back to the logo on leave, toggleable in Settings; requires the `video-snapshot` option enabled on the rtp2httpd server.

### Changed
- **直播起播优化**：优化直播流起播速度与缓冲策略，并收敛非关键日志噪声。/ **Live streaming optimization**: improved live-stream startup speed and buffering strategy, and reduced non-critical log noise.
- **大文件拆分重构**：将设置页、频道页、首页与播放器页拆分为独立组件，提升可维护性与可读性。/ **Modular refactor**: split the Settings, Channels, Home and Player pages into standalone components for better maintainability and readability.
- **启动性能与测试**：优化启动性能，并为 EPG 逻辑补充纯逻辑单元测试。/ **Startup performance & tests**: improved startup performance and added pure-logic unit tests for the EPG logic.
- **依赖升级**：file_picker、wakelock_plus、cached_network_image、material_ui/cupertino_ui、logger 升级至最新稳定版。/ **Dependency upgrades**: bumped file_picker, wakelock_plus, cached_network_image, material_ui/cupertino_ui and logger to the latest stable versions.

### Fixed
- **台标渲染锯齿**：logo 缩小采样时提升质量，消除边缘锯齿。/ **Logo aliasing**: higher sampling quality when scaling, eliminating edge aliasing.
- **EPG 跨天节目日期窗口**：日期窗口末尾跨天节目（如 22:00→00:00）不再导致多出一天空节目页面。/ **EPG overnight programs**: programs crossing midnight at the end of the date window no longer add an extra empty-day page.
- **EPG 自动滚动定位**：修复自动定位受窗口高度影响导致滚动不准的问题。/ **EPG auto-scroll**: fixed inaccurate scrolling caused by window height.
- **稳定性**：启动初始化失败时不再错误跳转首页、启用 SQLite 外键级联删除并清理遗留数据、修复多处监听器泄漏、为全局未捕获异常增加兜底处理、修复小窗渲染溢出、修复 README 语言切换与字体设置不一致问题。/ **Stability**: no longer incorrectly navigating to Home after init failure, enabled SQLite FK cascade + orphan-data cleanup, fixed listener leaks, added a global uncaught-exception fallback, fixed small-window render overflow, and fixed README language-switch and font-setting inconsistencies.

## [1.6.2] - 2026-08-22

### Added
- **首页/分类页字体调节**：可选节目名称与 EPG 节目单字体大小（80%~120%），不影响其他位置字体，并修复放大字体导致的底部溢出。/ **Home & Category font scaling**: configurable channel name and EPG program guide font size (80%~120%), isolated from other UI, with bottom-overflow fix at large font.
- **电子节目单（EPG）增强**：回看日期由 EPG 数据动态反推（自动适配 8+1 等源）、竖排日期列、面板宽度自适应最长节目名、自动定位当前时段并高亮（直播 + 回放高亮/回放中标识）。/ **EPG program guide enhancements**: catchup date range derived dynamically from EPG data (auto adapts to 8+1 style sources), vertical date column, panel width auto-fits the longest program name, auto-scroll & highlight of the current program (live highlight + catchup highlight with playing indicator).
- **回看（catchup）时间参数**：对齐 Kodi pvr.iptvsimple 标准与 rtp2httpd（`${utc}/${utcend}/${timestamp}/${duration}`、`${(b/e)yyyyMMddHHmmss:UTC}`、`${offset}`、`{utc:格式}` 等）。/ **Catchup time parameters**: aligned with Kodi pvr.iptvsimple and rtp2httpd (`${utc}/${utcend}/${timestamp}/${duration}`, `${(b/e)yyyyMMddHHmmss:UTC}`, `${offset}`, `{utc:format}`, etc.).
- **硬解配置增强**：自动（安全）硬解方案下可配置 `vf=d3d11vpp` 去交错参数（bob/adaptive/mocomp/off）。/ **HW-decoding config**: configurable `vf=d3d11vpp` deinterlace parameters (bob/adaptive/mocomp/off) under Auto (Safe) hardware-decode mode.

### Changed
- **UI 迁移**：迁移至独立 material_ui/cupertino_ui 包（随 Flutter 设计系统解耦）、升级 shimmer 至 4.0.0、适配 file_picker 正式版 API。/ **UI migration**: moved to standalone material_ui/cupertino_ui packages (design-system decoupling), upgraded shimmer to 4.0.0, adapted file_picker stable API.
- **EPG 面板视觉**：背景改为渐变透明，对齐播放器分类面板。/ **EPG panel visuals**: background changed to transparent gradient, aligned with the player category panel.
- **版本链接**：全部指向新仓库 KLGIT886/FlutterIPTV。/ **Version links**: all point to the new repository KLGIT886/FlutterIPTV.

### Fixed
- **EPG 规范化串扰**：4K/8K 频道（如 CCTV4K/CCTV8K/beijingstv_4k）不再与标清版本错误串扰；高清频道优先匹配自有节目单，无数据时回落到标清版本。/ **EPG normalization conflating 4K/8K channels** (CCTV4K/CCTV8K/beijingstv_4k) with SD versions; HD channels now prefer their own program list and fall back to SD when absent.
- **EPG 自动滚动失效**：修复懒加载下 ensureVisible 无法定位当前节目。/ **EPG auto-scroll broken**: fixed ensureVisible failing to locate the current program under lazy loading.

### Removed
- **Vulkan 硬解方案**：h264 Vulkan 解码初始化崩溃。/ **Vulkan hardware-decode mode**: h264 Vulkan decode init crashed.

## [1.1.30] - 2024-12-21

### Added
- **Player Category Panel**: Press LEFT key to open category/channel panel in player
- Auto-locate current playing channel when opening category panel
- Double-press BACK to exit player (prevents accidental exit)

### Changed
- Category order now preserves M3U file original order (instead of alphabetical)
- Disabled LEFT/RIGHT seek for live streams (not applicable)

### Fixed
- Fixed status indicator color not updating (LIVE/Buffering/Offline)
- Fixed category selection highlight not clearing properly

## [1.1.28] - 2024-12-21

### Added
- **Lotus Theme UI**: Pure black background with pink/purple gradient accents
- **TV Sidebar Navigation**: Auto-collapsing sidebar (expands on focus)
- **Native ExoPlayer**: Media3 ExoPlayer for Android TV 4K playback
- Glassmorphism style cards for desktop/mobile
- Channel long-press menu on TV (favorite/test)
- Default channel logo for missing thumbnails
- Recommended channels with refresh button

### Changed
- TV interface optimized: removed animations for smooth performance
- Home screen redesigned with compact header and horizontal category chips
- Channel rows show max 7 items with "More" button
- Favorites section moved to bottom (only shows if has favorites)

### Fixed
- Fixed recommended channels not showing on first load
- Fixed Android TV app icon not using custom icon

## [1.0.15] - 2024-12-14

### Added
- Added video resolution display in player status bar
- Added fullscreen toggle button in player controls
- Added favorite toggle button in player top bar

### Changed
- Removed limit on Home screen categories (shows all now)
- Changed Home screen "All Channels" section to show 10 random channels

## [1.0.13] - 2024-12-14

### Fixed
- Fixed URL parsing for M3U lines containing specific suffix formats (e.g. `$`)

## [1.0.12] - 2024-12-14

### Added
- Added support for local channel logos (images from local storage)
- Improved channel logo rendering support

## [1.0.11] - 2024-12-14

### Fixed
- Fixed player controls not disappearing when mouse leaves the window
- Fixed player status getting stuck on "Buffering" or "Loading" after playback starts
- Fixed issue where pause/play was required to sync player state

## [1.0.10] - 2024-12-14

### Fixed
- Fixed navigation bar disappearing on Windows (added mouse hover detection)
- Fixed issue where video audio continues playing after exiting player screen
- Improved player controls visibility logic

## [1.0.9] - 2024-12-14

### Fixed
- Fixed issue where channel list would not update after adding/importing a playlist until restart
- Improved UI responsiveness during playlist operations

## [1.0.8] - 2024-12-14

### Fixed
- Fixed database migration error (`no such column: channel_count`) for existing users
- Updated database schema version to 2

## [1.0.7] - 2024-12-14

### Fixed
- Fixed "Database not initialized" error on Windows by initializing FFI engine early in `main.dart`
- Implemented "From File" playlist import functionality with performance optimization

## [1.0.6] - 2024-12-14

### Fixed
- Upgraded Gradle Wrapper to 8.0 to fix Android build failure

## [1.0.5] - 2024-12-14

### Fixed
- Fixed GitHub Actions ZIP creation failure by adding `-Force` parameter

## [1.0.4] - 2024-12-14

### Fixed
- Fixed GitHub Actions build failure by aligning Flutter version (3.16.9) with local environment
- Resolved `win32` compatibility issues

## [1.0.3] - 2024-12-14

### Fixed
- Fixed critical startup crash (LateInitializationError)
- Fixed "app not responding" during M3U import using batch database insert
- Fixed video playback continuing after exiting player screen (audio playing in background)
- Fixed Windows CI build failure due to package name casing
- Optimized cold start time significantly by moving heavy initialization to Splash Screen
- Switched to Dio for more robust playlist downloading

## [1.0.2] - 2024-12-13

### Fixed
- Fixed Android build configuration (SDK version and Gradle settings)
- Fixed Windows CI build by auto-generating platform files
- Updated compileSdk to 34 to support latest dependencies

## [1.0.1] - 2024-12-13

### Fixed
- Fixed multiple import path errors in providers and screens
- Fixed `TVFocusable` widget const constructor issues
- Removed unused `google_fonts` dependency
- Fixed `shortcuts` map type issue in `main.dart`

## [1.0.0] - 2024-12-13

### Added
- Initial release of FlutterIPTV
- **Multi-Platform Support**
  - Windows (PC) with keyboard/mouse navigation
  - Android Mobile with touch-optimized interface
  - Android TV with full D-Pad/Remote navigation
- **Video Player**
  - High-quality playback using media_kit (libmpv)
  - Support for HLS, DASH, RTMP/RTSP streams
  - Hardware-accelerated decoding
  - Playback speed control (0.5x - 2.0x)
  - Volume control with mute toggle
- **Playlist Management**
  - Import M3U/M3U8 playlists from URL
  - Import local playlist files
  - Automatic playlist refresh
  - Multiple playlist support
- **Channel Features**
  - Automatic grouping by categories
  - Channel search by name or group
  - Favorites with drag-and-drop reordering
  - Watch history tracking
- **Settings**
  - Playback buffer configuration
  - Auto-play preferences
  - Last channel memory
  - Parental control with PIN
- **UI/UX**
  - Beautiful dark theme optimized for TV
  - Smooth animations and transitions
  - Focus-based navigation for TV remotes
  - Responsive design for all screen sizes

### Technical
- Flutter 3.x compatible
- Provider state management
- SQLite local database
- MediaKit video player integration
- Platform channel for Android TV detection

---

## [Unreleased]

### Planned Features
- EPG (Electronic Program Guide) support
- Channel logos caching
- Multiple audio track selection
- Subtitle support
- Picture-in-Picture mode (Android)
- Chromecast support
- Recording functionality
