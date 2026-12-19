import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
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
    final config = WebDavStore.loadConfig();
    if (config == null) {
      if (mounted) {
        setState(() => _busy = false);
        ToastUtils.showError(context, 'webdav.backup_no_server'.tr());
      }
      return;
    }
    final result = await WebDavProgressBackup.backupNow(config);
    if (!mounted) return;
    setState(() => _busy = false);
    if (result.ok) {
      ToastUtils.showSuccess(context, 'webdav.backup_done'.tr(namedArgs: {'n': '${result.books}'}));
    } else {
      ToastUtils.showError(context, result.errorKey?.tr() ?? 'webdav.backup_failed'.tr());
    }
    if (mounted) setState(() {});
  }

  Future<void> _restore() async {
    if (_busy) return;
    final config = WebDavStore.loadConfig();
    if (config == null) {
      ToastUtils.showError(context, 'webdav.backup_no_server'.tr());
      return;
    }
    setState(() => _busy = true);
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
    final result = WebDavProgressBackup.merge(data);
    if (!mounted) return;
    setState(() => _busy = false);
    ToastUtils.showSuccess(context, 'webdav.backup_restored'.tr(namedArgs: {
      'n': '${result.progressApplied}',
      'f': '${result.favoritesAdded}',
      'b': '${result.metaFilled}',
    }));
    if (mounted) setState(() {});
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
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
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
