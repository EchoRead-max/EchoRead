import 'dart:async';

import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';

import 'package:echoread/business/webdav/local_backup.dart';
import 'package:file_selector/file_selector.dart';
import 'package:share_plus/share_plus.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 备份与恢复：把进度、置顶、分类标签、元数据备份到书库根目录的
/// `echoread-backup.json`，换手机 / 重装后从服务器找回来。
///
/// 恢复口径（见 WebDavProgressBackup）：只补缺、进度按较新的合并。
class WebDavBackupPage extends StatefulWidget {
  const WebDavBackupPage({super.key});

  @override
  State<WebDavBackupPage> createState() => _WebDavBackupPageState();
}

class _WebDavBackupPageState extends State<WebDavBackupPage> {
  bool _busy = false;

  Future<void> _backup() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final config = WebDavStore.loadConfig();
      if (config == null) {
        if (mounted) ToastUtils.showError(context, 'webdav.backup_no_server'.tr());
        return;
      }
      final result = await WebDavProgressBackup.backupNow(config);
      if (!mounted) return;
      if (result.ok) {
        ToastUtils.showSuccess(context, 'webdav.backup_done'.tr(namedArgs: {'n': '${result.books}'}));
      } else {
        ToastUtils.showError(context, result.errorKey?.tr() ?? 'webdav.backup_failed'.tr());
      }
    } catch (_) {
      // 网络/写盘异常不能让 _busy 永久留在 true，把按钮锁死。
      if (mounted) ToastUtils.showError(context, 'webdav.backup_failed'.tr());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore() async {
    if (_busy) return;
    final config = WebDavStore.loadConfig();
    if (config == null) {
      ToastUtils.showError(context, 'webdav.backup_no_server'.tr());
      return;
    }
    setState(() => _busy = true);
    try {
      final body = await WebDavProgressBackup.transport.get(config, '/${WebDavProgressBackup.fileName}');
      if (!mounted) return;
      setState(() => _busy = false);
      if (body == null) {
        ToastUtils.showInfo(context, 'webdav.backup_none'.tr());
        return;
      }
      final data = WebDavProgressBackup.parse(body);
      if (data == null) {
        ToastUtils.showError(context, 'webdav.backup_broken'.tr());
        return;
      }
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('webdav.backup_confirm_title'.tr(), style: const TextStyle(fontSize: 16)),
          contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
          content: Text(
            'webdav.backup_confirm_body'.tr(namedArgs: {'t': data.at, 'n': '${data.books.length}'}),
            style: TextStyle(fontSize: 14, height: 1.5, color: AppUi.textSecondary(dialogContext)),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text('webdav.cancel'.tr())),
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text('webdav.confirm'.tr())),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      setState(() => _busy = true);
      // 走互斥入口：等在途自动备份收尾、期间挂占位任务挡新备份；
      // 合并完通知播放器重载（否则几秒内的进度节拍会把恢复结果盖回去）。
      final result = await WebDavProgressBackup.mergeExclusive(data);
      unawaited(WebDavPlayback.onProgressRestored());
      if (!mounted) return;
      ToastUtils.showSuccess(context, 'webdav.backup_restored'.tr(namedArgs: {
        'n': '${result.progressApplied}',
        'f': '${result.favoritesAdded}',
        'b': '${result.metaFilled}',
      }));
    } catch (_) {
      // 读备份/合并异常不能把按钮永久锁死（_busy 由 finally 统一释放）。
      if (mounted) ToastUtils.showError(context, 'webdav.backup_failed'.tr());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _includeSecrets = false;

  Widget _buildLocalBackupCard(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppUi.cardColor(context),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppUi.divider(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.phone_iphone_rounded, size: 18, color: AppUi.textTertiary(context)),
              const SizedBox(width: 8),
              Expanded(
                child: Text('webdav.local_backup_title'.tr(),
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context))),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text('webdav.local_backup_desc'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: AppUi.textSecondary(context))),
          const SizedBox(height: 10),
          Row(
            children: [
              Switch(
                value: _includeSecrets,
                onChanged: (v) => setState(() => _includeSecrets = v),
              ),
              Expanded(child: Text('webdav.local_backup_secrets'.tr(),
                  style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)))),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : () => unawaited(_exportLocal()),
                  icon: const Icon(Icons.ios_share_rounded, size: 18),
                  label: Text('webdav.local_backup_export'.tr()),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : () => unawaited(_importLocal()),
                  icon: const Icon(Icons.file_open_rounded, size: 18),
                  label: Text('webdav.local_backup_import'.tr()),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _exportLocal() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await LocalBackup.exportToFile(includeSecrets: _includeSecrets);
      if (!mounted) return;
      setState(() => _busy = false);
      if (file == null) {
        ToastUtils.showError(context, 'webdav.local_backup_failed'.tr());
        return;
      }
      // 分享面板：存到「文件」/AirDrop/微信均可（导出文件是明文 JSON）。
      // iPad 必须给 sharePositionOrigin，否则 share_plus 会直接抛错。
      try {
        final box = context.findRenderObject() as RenderBox?;
        await SharePlus.instance.share(ShareParams(
          files: [XFile(file.path)],
          subject: file.uri.pathSegments.last,
          sharePositionOrigin: box == null ? null : box.localToGlobal(Offset.zero) & box.size,
        ));
      } catch (_) {
        // 分享面板拉起失败（平台不支持/用户取消后的异常）不能变成未捕获异步异常。
        if (mounted) ToastUtils.showError(context, 'webdav.local_backup_failed'.tr());
      }
    } catch (_) {
      if (mounted) ToastUtils.showError(context, 'webdav.local_backup_failed'.tr());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importLocal() async {
    if (_busy) return;
    // iOS 的文档选择器必须给 UTI；Android 用扩展名/MIME。只认 JSON 备份。
    const backupTypes = XTypeGroup(
      label: 'JSON',
      extensions: <String>['json'],
      mimeTypes: <String>['application/json'],
      uniformTypeIdentifiers: <String>['public.json'],
    );
    final XFile? picked;
    try {
      picked = await openFile(acceptedTypeGroups: const [backupTypes]);
    } catch (_) {
      // 选择器拉起失败（平台通道异常等）：给用户一个明确结果，不抛未捕获异常。
      if (mounted) ToastUtils.showError(context, 'webdav.backup_broken'.tr());
      return;
    }
    final path = picked?.path;
    if (path == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await LocalBackup.importFromFile(path);
      if (!mounted) return;
      if (result == null) {
        ToastUtils.showError(context, 'webdav.backup_broken'.tr());
        return;
      }
      if (!result.configFailed) unawaited(WebDavPlayback.onProgressRestored());
      final counts = <String, String>{'p': '${result.progressApplied}', 'f': '${result.favoritesAdded}'};
      if (result.configFailed) {
        // 进度和置顶已经合进去了，但服务器配置没保存成：不能只报「已恢复」。
        ToastUtils.showError(context, 'webdav.local_backup_config_failed'.tr(namedArgs: counts));
      } else {
        ToastUtils.showSuccess(context, 'webdav.local_backup_restored'.tr(namedArgs: counts));
      }
    } catch (_) {
      if (mounted) ToastUtils.showError(context, 'webdav.backup_broken'.tr());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _buildDeviceBackupCard(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppUi.cardColor(context),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppUi.divider(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.devices_rounded, size: 18, color: AppUi.textTertiary(context)),
              const SizedBox(width: 8),
              Expanded(
                child: Text('webdav.backup_device_title'.tr(),
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context))),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text('webdav.backup_device_desc'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: AppUi.textSecondary(context))),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey<String>('backup_device_now'),
                  onPressed: _busy ? null : () => unawaited(_backupDevice()),
                  icon: const Icon(Icons.devices_rounded, size: 18),
                  label: Text('webdav.backup_device_now'.tr()),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey<String>('backup_device_restore'),
                  onPressed: _busy ? null : () => unawaited(_restoreDevices()),
                  icon: const Icon(Icons.cloud_sync_rounded, size: 18),
                  label: Text('webdav.backup_device_restore'.tr()),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _backupDevice() async {
    if (_busy) return;
    final config = WebDavStore.loadConfig();
    if (config == null) {
      ToastUtils.showError(context, 'webdav.backup_no_server'.tr());
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await WebDavProgressBackup.backupToDeviceFile(config);
      if (!mounted) return;
      if (result.ok) {
        ToastUtils.showSuccess(context, 'webdav.backup_device_done'.tr());
      } else {
        ToastUtils.showError(context, result.errorKey?.tr() ?? 'webdav.backup_failed'.tr());
      }
    } catch (_) {
      if (mounted) ToastUtils.showError(context, 'webdav.backup_failed'.tr());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreDevices() async {
    if (_busy) return;
    final config = WebDavStore.loadConfig();
    if (config == null) {
      ToastUtils.showError(context, 'webdav.backup_no_server'.tr());
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await WebDavProgressBackup.restoreFromDevices(config);
      if (!mounted) return;
      if (result == null) {
        ToastUtils.showInfo(context, 'webdav.backup_none'.tr());
        return;
      }
      unawaited(WebDavPlayback.onProgressRestored());
      ToastUtils.showSuccess(context, 'webdav.backup_device_restored'.tr(namedArgs: {
        'p': '${result.progressApplied}',
        'b': '${result.bookmarksAdded}',
      }));
    } catch (_) {
      if (mounted) ToastUtils.showError(context, 'webdav.backup_failed'.tr());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final last = WebDavProgressBackup.lastBackupAt();
    final primary = Theme.of(context).colorScheme.primary;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(title: Text('webdav.backup_title'.tr())),
      body: ListView(
        padding: const EdgeInsets.all(AppUi.gutter),
        children: [
          Text(
            'webdav.backup_desc'.tr(),
            style: TextStyle(fontSize: 13, height: 1.6, color: AppUi.textSecondary(context)),
          ),
          const SizedBox(height: 16),
          _buildLocalBackupCard(context),
          const SizedBox(height: 16),
          _buildDeviceBackupCard(context),
          const SizedBox(height: 16),
          Row(
            children: [
              Icon(Icons.history_rounded, size: 18, color: AppUi.textTertiary(context)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  last == null
                      ? 'webdav.backup_never'.tr()
                      : 'webdav.backup_last'.tr(namedArgs: {'t': _formatTime(last)}),
                  style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  key: const ValueKey<String>('backup_now'),
                  style: FilledButton.styleFrom(backgroundColor: primary),
                  onPressed: _busy ? null : _backup,
                  icon: _busy
                      ? AppLoadingIndicator(
                          size: 16,
                          strokeWidth: 2,
                          color: Theme.of(context).colorScheme.onPrimary,
                        )
                      : const Icon(Icons.cloud_upload_rounded, size: 18),
                  label: Text('webdav.backup_now'.tr()),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey<String>('backup_restore'),
                  style: AppUi.secondaryButton(context),
                  onPressed: _busy ? null : _restore,
                  icon: const Icon(Icons.cloud_download_rounded, size: 18),
                  label: Text('webdav.backup_restore'.tr()),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          AppCard(
            child: AppSwitchRow(
              icon: Icons.autorenew_rounded,
              title: 'webdav.backup_auto'.tr(),
              subtitle: 'webdav.backup_auto_sub'.tr(),
              value: WebDavPrefs.autoBackup,
              onChanged: (value) => setState(() => WebDavPrefs.setAutoBackup(value)),
            ),
          ),
        ],
      ),
    );
  }

  static String _formatTime(DateTime time) {
    final local = time.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }
}
