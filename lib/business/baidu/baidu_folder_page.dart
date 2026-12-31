import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_login_page.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_cache_manage_page.dart';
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

  /// 单集手动缓存进行中（仅用户主动点击时置位；自动预取不经过这里）。
  bool _caching = false;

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
    _generation++;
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

  /// 统一缓存窗口入口：书架与百度网盘缓存都在同一个「缓存」窗口的双分区里
  /// 逐集展开、点播与清理；回到目录页时刷新单集对勾态。
  Future<void> _openCacheManager() async {
    if (!mounted) return;
    await Get.to<void>(() => const WebDavCacheManagePage(focusNetdisk: true));
    if (mounted) await _refresh();
  }

  /// 把缓存失败原因翻成可操作提示，而不是一律「缓存失败」。
  String _cacheFailureMessage() {
    switch (BaiduCacheManager.instance.lastFailure) {
      case BaiduCacheFailure.diskLow:
        return 'webdav.baidu_cache_fail_disk'.tr();
      case BaiduCacheFailure.authExpired:
        return 'webdav.baidu_need_reauth'.tr();
      case BaiduCacheFailure.network:
        return 'webdav.baidu_cache_fail_network'.tr();
      case BaiduCacheFailure.checksum:
        return 'webdav.baidu_cache_fail_checksum'.tr();
      default:
        return 'webdav.baidu_cache_manual_failed'.tr();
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

  /// 单集手动缓存：列表里的下载按钮。直接走 cacheOne（不受自动下载门控），
  /// 完成后刷新对勾态；整目录的手动缓存在统一缓存窗口里发起。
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
        ToastUtils.showError(context, _cacheFailureMessage());
      }
    } catch (_) {
      if (mounted) ToastUtils.showError(context, _cacheFailureMessage());
    } finally {
      if (mounted) setState(() => _caching = false);
    }
  }

  /// 手动缓存当前目录：填写要缓存的集数，从已缓存到的位置之后按顺序往后缓存。
  Future<void> _selectAndCache() async {
    final audio = BaiduAudioFilter.audioEntriesOf(_entries);
    if (audio.isEmpty || !mounted) return;
    var lastCachedIndex = -1;
    var cachedCount = 0;
    for (var i = 0; i < audio.length; i++) {
      if (_cachedFsIds.contains(audio[i].fsId)) {
        cachedCount++;
        lastCachedIndex = i;
      }
    }
    final start = lastCachedIndex >= 0 ? lastCachedIndex + 1 : 0;
    if (start >= audio.length) {
      ToastUtils.showSuccess(context, 'webdav.cache_done'.tr());
      return;
    }
    final count = await showCacheCountSheet(
      context,
      startIndex: start,
      total: audio.length,
      cachedCount: cachedCount,
    );
    if (count == null || count <= 0 || !mounted) return;
    final end = start + count > audio.length ? audio.length : start + count;
    final selected = audio.sublist(start, end);
    if (selected.isEmpty) return;
    ToastUtils.showInfo(context, 'webdav.cache_selected_done'.tr(namedArgs: {'n': '${selected.length}'}));
    final folder = _path;
    unawaited(() async {
      try {
        final result = await BaiduCacheManager.instance.cacheEntries(folderPath: folder, entries: selected);
        if (!mounted) return;
        if (result.failed == 0) {
          ToastUtils.showSuccess(
            context,
            'webdav.baidu_cache_manual_done'.tr(namedArgs: {
              'done': '${result.done}',
              'total': '${result.total}',
            }),
          );
        } else {
          ToastUtils.showError(
            context,
            'webdav.baidu_cache_manual_partial'.tr(namedArgs: {
              'done': '${result.done}',
              'total': '${result.total}',
              'failed': '${result.failed}',
            }),
          );
        }
        if (mounted && folder == _path) {
          // 只刷新本地缓存对勾态，不重新拉在线目录（避免整页 loading 闪烁，离线也能更新）。
          final cachedIds = await _resolveCachedIds(_entries);
          if (mounted && folder == _path) {
            setState(() {
              _cachedFsIds
                ..clear()
                ..addAll(cachedIds);
            });
          }
        }
      } catch (_) {
        if (mounted) ToastUtils.showError(context, _cacheFailureMessage());
      }
    }());
  }

  Future<void> _playFrom(int index) async {
    // 与统一缓存窗口共用同一份播放列表入口（目录直连/缓存点播范围与顺序一致）。
    final loaded = await BaiduPlayback.loadPlaylist(_path, onlineEntries: _entries);
    final audio = loaded.files;
    if (index < 0 || index >= audio.length) return;
    try {
      // 目录页的清单来自在线目录（partial=false）：把标记透传下去，
      // 万一之前留的是离线缓存子集的状态，这一下也能恢复正常。
      final ok = await BaiduPlayback.playQueue(
        folderPath: _path,
        audio: audio,
        index: index,
        partial: loaded.partial,
      );
      if (!ok) {
        if (mounted) ToastUtils.showError(context, 'errors.play_failed'.tr());
        return;
      }
      if (mounted) unawaited(openPlayerPage());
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
            tooltip: 'webdav.cache_manual_folder'.tr(),
            icon: Icon(Icons.playlist_add_check_rounded, color: AppUi.textPrimary(context)),
            onPressed: _loading || audio.isEmpty ? null : () => unawaited(_selectAndCache()),
          ),
          IconButton(
            tooltip: 'webdav.baidu_cache_title'.tr(),
            icon: Icon(Icons.cleaning_services_rounded, color: AppUi.textPrimary(context)),
            onPressed: () => unawaited(_openCacheManager()),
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
              _mb(audio[i].size),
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

