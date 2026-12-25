import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart' show ProcessingState;

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_login_page.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/main.dart' show player;
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';

/// 百度网盘文件夹视图（官方 API 直连）：从网盘入口进来，一层层往下翻，
/// 点音频即播（目录即书，目录内音频自动成队列连播）。
class BaiduFolderPage extends StatefulWidget {
  const BaiduFolderPage({super.key, this.initialPath = '/'});

  final String initialPath;

  @override
  State<BaiduFolderPage> createState() => _BaiduFolderPageState();
}

class _BaiduFolderPageState extends State<BaiduFolderPage> {
  late String _path = widget.initialPath;
  List<BaiduEntry> _entries = [];
  bool _loading = true;
  String? _error;
  int _generation = 0;

  /// 手动缓存进度（仅用户主动点击时置位；自动预取不经过这里）。
  bool _caching = false;
  bool _cancelCache = false;
  final ValueNotifier<(int done, int total)> _cacheProgress = ValueNotifier((0, 0));

  /// 当前目录里已经有合格本地缓存的 fsId（驱动单集下载按钮的对勾态）。
  final Set<int> _cachedFsIds = <int>{};

  BaiduPanApi _api() => BaiduPanApi(
        tokenProvider: () async {
          final token = await BaiduStore.validAccessToken();
          if (token == null) throw const BaiduAuthRequired();
          return token;
        },
      );

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    // 页面退出时立刻叫停在途手动缓存，别让它在后台继续下完。
    _cancelCache = true;
    if (_caching) BaiduCacheManager.instance.cancelManualCacheOf(_path);
    _generation++;
    _cacheProgress.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await _api().list(_path);
      final cachedIds = await _resolveCachedIds(entries);
      if (generation != _generation || !mounted) return;
      setState(() {
        _entries = entries;
        _cachedFsIds
          ..clear()
          ..addAll(cachedIds);
        _loading = false;
      });
    } on BaiduAuthRequired {
      if (generation != _generation || !mounted) return;
      setState(() {
        _loading = false;
        _error = 'webdav.baidu_need_reauth';
      });
    } catch (e) {
      if (generation != _generation || !mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _enter(BaiduEntry folder) async {
    if (!_path.endsWith('/')) _path = '$_path/';
    await _navigateTo('$_path${folder.name}');
  }

  Future<void> _navigateTo(String path) async {
    if (!mounted) return;
    setState(() => _path = path);
    await _refresh();
  }

  Future<void> _goUp() async {
    if (_path == '/') return;
    final trimmed = _path.endsWith('/') ? _path.substring(0, _path.length - 1) : _path;
    final slash = trimmed.lastIndexOf('/');
    await _navigateTo(slash <= 0 ? '/' : trimmed.substring(0, slash + 1));
  }

  /// 授权失效（refresh_token 被吊销）时的逃生口：重新走授权页。
  /// 只靠「刷新」会永远绕回同一错误——刷新用的还是那份失效凭据。
  Future<void> _reauthorize() async {
    final ok = await Get.to<bool>(() => const BaiduLoginPage());
    // 登录页期间本页可能已被返回栈弹掉，先确认还挂着再刷新。
    if (ok == true && mounted) await _refresh();
  }

  static String _mb(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

  /// 退出登录：清本机令牌（Keychain/Keystore），停掉百度源播放与自动恢复。
  /// 缓存文件保留（不含凭据，可离线回放）。
  Future<void> _logout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.baidu_logout'.tr(), style: const TextStyle(fontSize: 16)),
        content: Text('webdav.baidu_logout_confirm'.tr(), style: const TextStyle(fontSize: 13.5)),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text('webdav.cancel'.tr())),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('webdav.confirm'.tr(), style: TextStyle(color: AppUi.danger(dialogContext))),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (BaiduPlayback.isCurrentSource) {
      await PlayerUtils.pause();
    }
    BaiduPlayback.forgetQueue();
    await BaiduStore.clear();
    if (!mounted) return;
    ToastUtils.showSuccess(context, 'webdav.baidu_logged_out'.tr());
    Navigator.of(context).pop();
  }

  /// 网盘缓存管理：本书/全部两级清理（与 WebDAV 缓存完全无关的独立树）。
  ///
  /// 「本书」的口径：正在播的百度队列目录优先（playlistFolder）——按弹层
  /// 打开时页面浏览的目录算，用户从别处打开弹层就会显示 0，被当成「没有缓存」。
  Future<void> _openCacheSheet() async {
    final cache = BaiduCacheManager.instance;
    final bookFolder = cache.playlistFolder ?? _path;
    final bookBytes = await cache.folderSize(bookFolder);
    final totalBytes = await cache.totalSize();
    final records = await cache.cachedRecordsFor(bookFolder);
    final gateBlocked = cache.gateBlockedNow;
    if (!mounted) return;
    final action = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          // 记录多/横屏矮屏时可滚动，避免底部按钮被挤出屏幕。
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
              Text('webdav.baidu_cache_title'.tr(),
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppUi.textPrimary(sheetContext))),
              const SizedBox(height: 14),
              _cacheRow(sheetContext, 'webdav.baidu_cache_book'.tr(), _mb(bookBytes)),
              _cacheRow(sheetContext, 'webdav.baidu_cache_total'.tr(), _mb(totalBytes)),
              // 「为什么有播放没缓存」的头号答案：仅 Wi-Fi+蜂窝时预取全部让路，
              // 且播放本身不受影响——不提示的话用户只会看到零缓存一头雾水。
              if (gateBlocked) ...[
                const SizedBox(height: 8),
                Text('webdav.baidu_cache_gate_hint'.tr(),
                    style: TextStyle(fontSize: 12.5, height: 1.35, color: AppUi.textTertiary(sheetContext))),
              ],
              if (records.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  'webdav.baidu_cache_records'.tr(namedArgs: {'n': '${records.length}'}),
                  style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(sheetContext)),
                ),
                const SizedBox(height: 4),
                // 记录列表：最多展示 5 条，剩下的折叠成一行。
                for (final r in records.take(5))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(r.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(sheetContext))),
                        ),
                        Text(_mb(r.size),
                            style: TextStyle(
                                fontSize: 12.5,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: AppUi.textTertiary(sheetContext))),
                      ],
                    ),
                  ),
                if (records.length > 5)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text('webdav.baidu_cache_more'.tr(namedArgs: {'n': '${records.length - 5}'}),
                        style: TextStyle(fontSize: 12, color: AppUi.textTertiary(sheetContext))),
                  ),
              ],
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _caching ? null : () => Navigator.of(sheetContext).pop('cache_folder'),
                icon: const Icon(Icons.download_for_offline_rounded, size: 18),
                label: Text('webdav.baidu_cache_manual_folder'.tr()),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: bookBytes <= 0 ? null : () => Navigator.of(sheetContext).pop('book'),
                child: Text('webdav.baidu_cache_clear_book'.tr()),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: totalBytes <= 0 ? null : () => Navigator.of(sheetContext).pop('all'),
                child: Text('webdav.baidu_cache_clear_all'.tr()),
              ),
            ],
            ),
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;
    // 手动缓存是「下载」，不是「清理」：必须先分流，否则会落到下面的
    // clearAll() 把用户全部离线缓存误删。
    if (action == 'cache_folder') {
      unawaited(_startManualCache());
      return;
    }
    final freed = action == 'book' ? await cache.clearFolder(bookFolder) : await cache.clearAll();
    if (!mounted) return;
    ToastUtils.showSuccess(
      context,
      'webdav.baidu_cache_cleared'.tr(namedArgs: {'n': _mb(freed)}),
    );
  }

  Widget _cacheRow(BuildContext context, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(child: Text(label, style: TextStyle(fontSize: 13.5, color: AppUi.textSecondary(context)))),
          Text(value,
              style: TextStyle(
                  fontSize: 13.5, fontFeatures: const [FontFeature.tabularFigures()], color: AppUi.textPrimary(context))),
        ],
      ),
    );
  }

  /// 手动缓存：把当前目录的音频（或单集 [single]）下到本机，离线可听。
  /// 与自动预取（仅 Wi-Fi、只取接下来 3 集）不同，手动缓存尊重用户意图，
  /// 不受自动下载门控；显示进度弹层，可随时取消。
  Future<void> _startManualCache({BaiduEntry? single}) async {
    if (_caching || !mounted) return;
    final entries = single != null
        ? [single]
        : BaiduAudioFilter.audioEntriesOf(_entries);
    if (entries.isEmpty) {
      ToastUtils.showInfo(context, 'webdav.netdisk_empty'.tr());
      return;
    }
    setState(() => _caching = true);
    _cancelCache = false;
    _cacheProgress.value = (0, entries.length);
    // dialogOpen 记录进度弹层是否还开着：弹层已关时绝不能再 pop，
    // 否则会把页面本身弹掉（Navigator.canPop() 此时仍为 true）。
    var dialogOpen = true;
    final progressDialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text('webdav.baidu_cache_manual_title'.tr(), style: const TextStyle(fontSize: 16)),
          content: ValueListenableBuilder<(int done, int total)>(
            valueListenable: _cacheProgress,
            builder: (_, value, __) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(
                  value: value.$2 > 0 ? value.$1 / value.$2 : null,
                ),
                const SizedBox(height: 12),
                Text(
                  'webdav.baidu_cache_manual_progress'.tr(
                    namedArgs: {'done': '${value.$1}', 'total': '${value.$2}'},
                  ),
                  style: const TextStyle(fontSize: 13.5),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                // 只置标志要等当前文件下完才会停：同时把这一集在途下载中断。
                _cancelCache = true;
                BaiduCacheManager.instance.cancelManualCacheOf(_path);
              },
              child: Text('webdav.baidu_cache_manual_cancel'.tr()),
            ),
          ],
        ),
      ),
    ).whenComplete(() => dialogOpen = false);
    try {
      final result = await BaiduCacheManager.instance.cacheEntries(
        folderPath: _path,
        entries: entries,
        onProgress: (done, total) => _cacheProgress.value = (done, total),
        shouldCancel: () => _cancelCache,
      );
      if (dialogOpen && mounted) {
        dialogOpen = false;
        Navigator.of(context).pop();
      }
      await progressDialog;
      if (!mounted) return;
      final cachedIds = await _resolveCachedIds(_entries);
      if (!mounted) return;
      setState(() => _cachedFsIds
        ..clear()
        ..addAll(cachedIds));
      if (_cancelCache) {
        // 用户中途取消：已经下好的集保留，但别报「已缓存 X/Y 集」的成功提示。
        ToastUtils.showInfo(context, 'webdav.download_cancelled'.tr());
      } else if (result.failed > 0) {
        // 部分集失败：不能弹绿色成功提示误导用户以为整目录都下好了。
        ToastUtils.showInfo(
          context,
          'webdav.baidu_cache_manual_partial'.tr(
            namedArgs: {
              'done': '${result.done}',
              'total': '${result.total}',
              'failed': '${result.failed}',
            },
          ),
        );
      } else {
        ToastUtils.showSuccess(
          context,
          'webdav.baidu_cache_manual_done'.tr(
            namedArgs: {'done': '${result.done}', 'total': '${result.total}'},
          ),
        );
      }
    } catch (_) {
      if (dialogOpen && mounted) {
        dialogOpen = false;
        Navigator.of(context).pop();
      }
      await progressDialog;
      if (mounted) ToastUtils.showError(context, 'webdav.baidu_cache_manual_failed'.tr());
    } finally {
      if (mounted) setState(() => _caching = false);
    }
  }

  /// 查当前目录里哪些音频已有合格本地缓存（清单+文件大小校验，由
  /// BaiduCacheManager.cachedFileFor 负责）。用于单集下载按钮的对勾态。
  Future<Set<int>> _resolveCachedIds(List<BaiduEntry> entries) async {
    final cache = BaiduCacheManager.instance;
    final ids = <int>{};
    for (final e in entries) {
      if (e.isDirectory) continue;
      final file = await cache.cachedFileFor(e.fsId, e.path);
      if (file != null) ids.add(e.fsId);
    }
    return ids;
  }

  /// 单集手动缓存：列表里的下载按钮。与整目录缓存共用 _caching 互斥，
  /// 直接走 cacheOne（不受自动下载门控），完成后刷新对勾态。
  Future<void> _downloadSingle(BaiduEntry entry) async {
    if (_caching || !mounted) return;
    setState(() => _caching = true);
    try {
      final ok = await BaiduCacheManager.instance.cacheOne(_path, entry);
      if (!mounted) return;
      if (ok) {
        final cachedIds = await _resolveCachedIds(_entries);
        if (!mounted) return;
        setState(() => _cachedFsIds
          ..clear()
          ..addAll(cachedIds));
        ToastUtils.showSuccess(context, 'webdav.baidu_cache_manual_single_done'.tr());
      } else {
        ToastUtils.showError(context, 'webdav.baidu_cache_manual_failed'.tr());
      }
    } catch (_) {
      if (mounted) ToastUtils.showError(context, 'webdav.baidu_cache_manual_failed'.tr());
    } finally {
      if (mounted) setState(() => _caching = false);
    }
  }

  Future<void> _playFrom(int index) async {
    final audio = BaiduAudioFilter.audioEntriesOf(_entries);
    if (index < 0 || index >= audio.length) return;
    try {
      // 与冷启恢复 / 离线子集升级共用队列写锁：换书不会被在途的旧队列升级盖掉。
      await BaiduPlayback.runQueueWrite(() async {
        // 先登记缓存窗口再装载队列：装载过程会触发 currentIndex 事件，此刻
        // 监听器若还拿着上一本书的快照，会把旧书的集下进旧目录。
        BaiduCacheManager.instance.setPlaylist(folderPath: _path, entries: audio, startIndex: index);
        // 播放中途断流恢复要用到队列快照（重装当前集、从原位置续播）。
        BaiduPlayback.rememberQueue(_path, audio);
        // 上一队列播完时 playing 是残留 true：先 pause，装好新队列后
        // ensureAudibleAfterSkip 才能真的把 play 发到平台。
        if (player.processingState == ProcessingState.completed) {
          await PlayerUtils.pause();
        }
        final privacy = WebDavPrefs.privacyMode;
        await player.setAudioSources(
          [
            for (var i = 0; i < audio.length; i++)
              BaiduStreamAudioSource(
                fsId: audio[i].fsId,
                path: audio[i].path,
                name: audio[i].name,
                size: audio[i].size,
                privacy: privacy,
                privacyTitle: '♪ ${i + 1}/${audio.length}',
              ),
          ],
          initialIndex: index,
        );
        await PlayerUtils.ensureAudibleAfterSkip();
        // 装载成功才记「上次在听」：装载失败的书不该下次启动又被恢复出来。
        // 百度开播 = 「最后听的是百度」（同时互斥清掉 WebDAV 记录）。
        BaiduPlayback.saveLastPlaying(folderPath: _path, entries: audio, index: index);
      });
      if (mounted) unawaited(Get.to<void>(() => const Player()));
    } on BaiduAuthRequired {
      if (mounted) ToastUtils.showError(context, 'webdav.baidu_need_reauth'.tr());
    } catch (e) {
      if (mounted) ToastUtils.showError(context, '${'errors.play_failed'.tr()}\n$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final dirs = _entries.where((e) => e.isDirectory).toList();
    final audio = BaiduAudioFilter.audioEntriesOf(_entries);
    final titleSegments = _path.split('/').where((s) => s.isNotEmpty).toList();
    // 空路径/`/`/多余斜杠都不能让 .last 抛 StateError。
    final title = titleSegments.isEmpty ? 'webdav.netdisk'.tr() : titleSegments.last;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        toolbarHeight: 64,
        titleSpacing: AppUi.gutter,
        title: Text(title, style: AppUi.pageTitleStyle(context), maxLines: 1, overflow: TextOverflow.ellipsis),
        leading: IconButton(
          icon: const Icon(Icons.chevron_left_rounded),
          onPressed: () {
            if (_path != '/') {
              unawaited(_goUp());
            } else {
              Navigator.of(context).pop();
            }
          },
        ),
        actions: [
          IconButton(
            tooltip: 'webdav.baidu_cache_title'.tr(),
            icon: Icon(Icons.cleaning_services_rounded, color: AppUi.textPrimary(context)),
            onPressed: () => unawaited(_openCacheSheet()),
          ),
          IconButton(
            tooltip: 'webdav.refresh'.tr(),
            icon: Icon(Icons.refresh_rounded, color: AppUi.textPrimary(context)),
            onPressed: _loading ? null : () => unawaited(_refresh()),
          ),
          IconButton(
            tooltip: 'webdav.baidu_logout'.tr(),
            icon: Icon(Icons.logout_rounded, color: AppUi.textPrimary(context)),
            onPressed: () => unawaited(_logout()),
          ),
        ],
      ),
      bottomNavigationBar: const WebDavMiniPlayer(),
      body: _buildBody(context, dirs: dirs, audio: audio),
    );
  }

  Widget _buildBody(BuildContext context, {required List<BaiduEntry> dirs, required List<BaiduEntry> audio}) {
    if (_loading) {
      return const Center(child: AppLoadingIndicator());
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 42, color: AppUi.textTertiary(context)),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
              child: Text(
                _error == 'webdav.baidu_need_reauth' ? 'webdav.baidu_need_reauth'.tr() : '$_error',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, color: AppUi.textSecondary(context)),
              ),
            ),
            const SizedBox(height: 12),
            if (_error == 'webdav.baidu_need_reauth')
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: FilledButton(
                  onPressed: () => unawaited(_reauthorize()),
                  child: Text('webdav.baidu_reauth'.tr()),
                ),
              ),
            OutlinedButton(onPressed: _refresh, child: Text('webdav.refresh'.tr())),
          ],
        ),
      );
    }
    if (dirs.isEmpty && audio.isEmpty) {
      return Center(
        child: Text('webdav.netdisk_empty'.tr(), style: TextStyle(fontSize: 13.5, color: AppUi.textTertiary(context))),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 96),
      children: [
        for (final folder in dirs)
          ListTile(
            leading: Icon(Icons.folder_rounded, color: Theme.of(context).colorScheme.primary),
            title: Text(folder.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () => unawaited(_enter(folder)),
          ),
        for (var i = 0; i < audio.length; i++)
          ListTile(
            leading: Icon(Icons.music_note_rounded, color: AppUi.textSecondary(context)),
            title: Text(audio[i].name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              '${(audio[i].size / 1024 / 1024).toStringAsFixed(1)} MB',
              style: TextStyle(fontSize: 12, color: AppUi.textTertiary(context)),
            ),
            trailing: _caching
                ? const SizedBox(
                    width: 24,
                    height: 24,
                    child: Center(child: AppLoadingIndicator(size: 16, strokeWidth: 2)),
                  )
                : IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: _cachedFsIds.contains(audio[i].fsId)
                        ? 'webdav.baidu_cache_manual_cached'.tr()
                        : 'webdav.baidu_cache_manual_single'.tr(),
                    icon: Icon(
                      _cachedFsIds.contains(audio[i].fsId)
                          ? Icons.check_circle_outline_rounded
                          : Icons.download_for_offline_outlined,
                      size: 20,
                      color: _cachedFsIds.contains(audio[i].fsId)
                          ? AppUi.success(context)
                          : AppUi.textTertiary(context),
                    ),
                    onPressed: () => unawaited(_downloadSingle(audio[i])),
                  ),
            onTap: () => unawaited(_playFrom(i)),
          ),
      ],
    );
  }
}
