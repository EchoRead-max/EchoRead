import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_store.dart';

/// 本地备份：进度/置顶/元数据/服务器配置 一键导出为 JSON 文件（分享出去），
/// 换机后从文件导入恢复。与「服务器备份」（WebDavProgressBackup）互补：
/// 那个走 WebDAV 书库根目录，这个落在用户自己的文件里。
///
/// `includeSecrets`：是否把 WebDAV 密码一起导出。**导出文件是明文 JSON**，
/// 关掉时服务器配置仍会恢复，但密码要重新输入。
class LocalBackup {
  LocalBackup._();

  static const int version = 1;

  /// 组装备份内容（不落盘）。
  static Future<Map<String, dynamic>> build({required bool includeSecrets}) async {
    final serverDump = WebDavProgressBackup.dump();
    final config = WebDavStore.loadConfig();
    Map<String, dynamic>? configJson;
    String? password;
    if (config != null) {
      configJson = config.toJson();
      password = SecureStore.read(SecureStore.webdavPassword);
      if (password != null && password.isEmpty) password = null;
      // 未勾选「记住密码」时密码只活在会话内存（WebDavStore 合并进 loadConfig），
      // SecureStore 读不到；此时导出勾选「包含密码」也应带上当前会话密码。
      password ??= config.password.isNotEmpty ? config.password : null;
    }
    return {
      'kind': 'echoread-local-backup',
      'v': version,
      'at': DateTime.now().toIso8601String(),
      // 服务器备份同构（进度/置顶/元数据），恢复走同一条 merge 链。
      'server': jsonDecode(serverDump) as Map<String, dynamic>,
      if (config != null) 'config': configJson,
      if (includeSecrets && password != null) 'secrets': {'webdavPassword': password},
    };
  }

  /// 恢复：进度/置顶/元数据走服务器备份同一条 merge 链；服务器配置原样
  /// 重建（密码进 Keychain）。返回恢复的条数摘要。[configFailed] 为 true 表示
  /// 备份里带着服务器配置、但没能保存成（钥匙串/本机存储写不进或解析失败）。
  static Future<
      ({int progressApplied, int favoritesAdded, bool configRestored, bool configFailed})>
      restore(Map<String, dynamic> payload) async {
    var progressApplied = 0;
    var favoritesAdded = 0;
    var configRestored = false;
    var configFailed = false;
    final configJson = payload['config'];
    if (configJson is Map<String, dynamic>) {
      try {
        final secret = payload['secrets'];
        final password = secret is Map && secret['webdavPassword'] is String
            ? secret['webdavPassword'] as String
            : '';
        // 不含密码的备份导回同一账号时，不能把本机已存的密码顺手删了；
        // 只有换了服务器/账号才清空，避免把旧密码发给另一台服务器。
        // 用 WebDavConfig 自己算 displayHost：IPv6 需要方括号，手拼字符串
        // 会得出 `::1:8443` 这种与原配置永远不相等的形式。
        final existing = WebDavStore.loadConfig();
        final probe = WebDavConfig.fromJson(<String, dynamic>{
          ...configJson,
          'password': '',
          'rememberPassword': false,
        });
        final sameAccount = existing != null &&
            existing.scheme == probe.scheme &&
            existing.displayHost == probe.displayHost &&
            existing.rootPath == probe.rootPath &&
            existing.username == probe.username;
        final effectivePassword = password.isNotEmpty ? password : (sameAccount ? existing.password : '');
        final rememberPassword = password.isNotEmpty || (sameAccount && existing.rememberPassword);
        final withSecret = <String, dynamic>{
          ...configJson,
          'password': effectivePassword,
          'rememberPassword': rememberPassword,
        };
        final config = WebDavConfig.fromJson(withSecret);
        if (config.host.trim().isNotEmpty) {
          // 以实际结果为准：钥匙串写不进/配置落盘失败时不能报「已恢复」。
          configRestored = await WebDavStore.saveConfig(config);
          configFailed = !configRestored;
        }
      } catch (e) {
        configFailed = true;
        LogUtils.loge('BACKUP', 'restore config failed: ${e.runtimeType}');
      }
    }
    // 备份携带服务器配置但没能恢复成功：绝不能把备份里的进度合并到当前
    // 另一台服务器的书库空间（会导致进度串库/归属错误）。
    if (configJson is Map<String, dynamic> && configFailed) {
      LogUtils.loge('BACKUP', 'config restore failed, skip progress merge to avoid wrong scope');
      return (
        progressApplied: 0,
        favoritesAdded: 0,
        configRestored: false,
        configFailed: true,
      );
    }
    // 先恢复服务器配置再合并进度：进度按当前书库 scope 落盘，顺序反了会把
    // 备份里的书全写进旧/空 scope，换机导入后看不到。
    final server = payload['server'];
    if (server is Map<String, dynamic>) {
      final data = WebDavBackupData.parse(jsonEncode(server));
      if (data != null) {
        final result = await WebDavProgressBackup.mergeExclusive(data);
        progressApplied = result.progressApplied;
        favoritesAdded = result.favoritesAdded;
      }
    }
    // merge 内部 saveProgress 是排队写入：返回前必须等真正落盘，界面不能提前报成功。
    await WebDavStore.flushWrites();
    return (
      progressApplied: progressApplied,
      favoritesAdded: favoritesAdded,
      configRestored: configRestored,
      configFailed: configFailed,
    );
  }

  /// 导出：写到 Documents 并返回文件（调用方用分享面板交 给用户）。
  static Future<File?> exportToFile({required bool includeSecrets}) async {
    try {
      final payload = await build(includeSecrets: includeSecrets);
      final docs = await getApplicationDocumentsDirectory();
      final stamp = DateTime.now();
      final name = 'echoread-backup-${stamp.year}${_two(stamp.month)}${_two(stamp.day)}-'
          '${_two(stamp.hour)}${_two(stamp.minute)}.json';
      final file = File('${docs.path}${Platform.pathSeparator}$name');
      await file.writeAsString(const JsonEncoder.withIndent('  ').convert(payload), flush: true);
      LogUtils.log('BACKUP', 'local backup exported: $name');
      return file;
    } catch (e) {
      LogUtils.loge('BACKUP', 'local backup export failed: ${e.runtimeType}');
      return null;
    }
  }

  /// 导入：从用户选择的文件恢复。
  static Future<
      ({int progressApplied, int favoritesAdded, bool configRestored, bool configFailed})?>
      importFromFile(String path) async {
    try {
      final file = File(path);
      // 备份是纯 JSON 文本：正常几十 KB。超过 20MB 的「备份」按损坏处理，
      // 避免用户误选大文件把内存打爆。
      if (await file.length() > 20 * 1024 * 1024) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic> || decoded['kind'] != 'echoread-local-backup') {
        return null;
      }
      return await restore(decoded);
    } catch (e) {
      LogUtils.loge('BACKUP', 'local backup import failed: ${e.runtimeType}');
      return null;
    }
  }

  static String _two(int n) => n.toString().padLeft(2, '0');
}
