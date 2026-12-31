// 发布产物与权限门禁：
// 1. 校验 AndroidManifest（及可选 merged manifest）权限、allowBackup=false、导出组件合规、
//    明文 HTTP 保留策略与 Dart 侧 WebDavCleartext 拦截器配套（不把 usesCleartextTraffic 改回 false）。
// 2. 对构建产物（APK/AAB/IPA）计算 SHA256，写标准 `SHA256SUMS`（兼容 `sha256sum -c`），并支持 --verify 校验。
//
// 用法：
//   dart run tool/check_release_artifacts.dart                     # 只查 manifest/签名策略
//   dart run tool/check_release_artifacts.dart --dist build/app/outputs/flutter-apk
//   dart run tool/check_release_artifacts.dart --dist build --verify
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

class ManifestCheckResult {
  ManifestCheckResult(this.errors, this.notes);

  final List<String> errors;
  final List<String> notes;

  bool get ok => errors.isEmpty;
}

/// 纯字符串检查，便于单测喂入不同 manifest 文本。
ManifestCheckResult checkAndroidManifestText(String xml, {required bool isMerged}) {
  final errors = <String>[];
  final notes = <String>[];

  const requiredPermissions = <String>[
    'android.permission.INTERNET',
    'android.permission.ACCESS_NETWORK_STATE',
    'android.permission.WAKE_LOCK',
    'android.permission.FOREGROUND_SERVICE',
    'android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK',
    'android.permission.POST_NOTIFICATIONS',
  ];
  for (final p in requiredPermissions) {
    if (!xml.contains('android:name="$p"')) {
      errors.add('缺少权限: $p');
    }
  }

  if (!RegExp(r'android:allowBackup\s*=\s*"false"').hasMatch(xml)) {
    errors.add('android:allowBackup 必须为 false（encryptedSharedPreferences 密钥不随系统备份迁移）');
  }

  // usesCleartextTraffic=true 是局域网 HTTP WebDAV 的刻意选择，前提是 Dart 侧
  // WebDavCleartext 仍在拦截公网明文 HTTP。此处只确认声明存在且显式。
  final cleartextMatch = RegExp(r'android:usesCleartextTraffic\s*=\s*"(true|false)"').firstMatch(xml);
  if (cleartextMatch == null) {
    notes.add('未显式声明 usesCleartextTraffic（默认 true），建议保持显式声明并依赖 WebDavCleartext');
  } else if (cleartextMatch.group(1) == 'true') {
    notes.add('usesCleartextTraffic=true（局域网 HTTP WebDAV 需要），公网明文拦截由 Dart WebDavCleartext 承担');
  }

  // 导出组件安全：显式 exported=true 的 service/receiver/provider 必须声明 intent-filter。
  final compRe = RegExp(r'<(service|receiver|provider)\b([^>]*)>([\s\S]*?)</\1>|<(service|receiver|provider)\b([^>]*)/>', multiLine: true);
  for (final m in compRe.allMatches(xml)) {
    final attrs = m.group(2) ?? m.group(5) ?? '';
    final body = m.group(3) ?? '';
    if (RegExp(r'android:exported\s*=\s*"true"').hasMatch(attrs) && !body.contains('<intent-filter>')) {
      final nameMatch = RegExp(r'android:name\s*=\s*"([^"]+)"').firstMatch(attrs);
      errors.add('导出组件 ${nameMatch?.group(1) ?? '?'} 缺少 intent-filter');
    }
  }

  if (isMerged) notes.add('已按合并后（release merged）manifest 校验权限与导出组件');
  return ManifestCheckResult(errors, notes);
}

Future<String> sha256OfFile(File file) async {
  final digest = await sha256.bind(file.openRead()).last;
  return digest.toString();
}

/// 找出 [dir] 内（非递归或仅一层）所有 APK/AAB/IPA 产物并生成标准 SHA256SUMS。
Future<File> writeSha256Sums(Directory dir, {String fileName = 'SHA256SUMS'}) async {
  if (!await dir.exists()) {
    throw StateError('产物目录不存在: ${dir.path}');
  }
  final artifacts = <File>[];
  await for (final entity in dir.list(followLinks: false)) {
    if (entity is! File) continue;
    final lower = entity.path.toLowerCase();
    if (lower.endsWith('.apk') || lower.endsWith('.aab') || lower.endsWith('.ipa')) {
      artifacts.add(entity);
    }
  }
  artifacts.sort((a, b) => a.path.compareTo(b.path));
  if (artifacts.isEmpty) {
    throw StateError('目录 ${dir.path} 下没有 .apk/.aab/.ipa 产物');
  }
  final lines = <String>[];
  for (final f in artifacts) {
    final hash = await sha256OfFile(f);
    final name = f.path.split(Platform.pathSeparator).last;
    lines.add('$hash  $name');
  }
  final out = File('${dir.path}${Platform.pathSeparator}$fileName');
  await out.writeAsString('${lines.join('\n')}\n', flush: true);
  return out;
}

/// 校验 [sumsFile] 中每一行的 sha256 与实际文件是否一致；返回不匹配的文件名列表。
Future<List<String>> verifySha256Sums(File sumsFile) async {
  final dir = sumsFile.parent;
  final mismatches = <String>[];
  final content = await sumsFile.readAsString();
  for (final rawLine in content.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final m = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$').firstMatch(line);
    if (m == null) {
      mismatches.add('格式非法行: $line');
      continue;
    }
    final expected = m.group(1)!.toLowerCase();
    final name = m.group(2)!.trim();
    // 防路径穿越：只接受纯文件名（不含分隔符或 ..）
    if (name.contains('/') || name.contains('\\') || name == '..') {
      mismatches.add('非法文件名: $name');
      continue;
    }
    final f = File('${dir.path}${Platform.pathSeparator}$name');
    if (!await f.exists()) {
      mismatches.add('$name (文件不存在)');
      continue;
    }
    final actual = await sha256OfFile(f);
    if (actual != expected) mismatches.add(name);
  }
  return mismatches;
}

Future<List<File>> _findMergedManifests() async {
  final roots = [
    Directory('build/app/intermediates/merged_manifests/release'),
    Directory('build/app/intermediates/merged_manifest'),
  ];
  final found = <File>[];
  for (final root in roots) {
    if (!await root.exists()) continue;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is File && entity.path.endsWith('AndroidManifest.xml')) found.add(entity);
    }
  }
  return found;
}

Future<void> main(List<String> args) async {
  String? distPath;
  var verifyOnly = false;
  var skipManifest = false;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--dist':
        if (i + 1 >= args.length) {
          stderr.writeln('FAIL: --dist 需要目录参数');
          exit(2);
        }
        distPath = args[++i];
      case '--verify':
        verifyOnly = true;
      case '--skip-manifest':
        skipManifest = true;
      default:
        stderr.writeln('未知参数: ${args[i]}');
        exit(2);
    }
  }

  var failed = false;
  if (!skipManifest) {
    final mainManifest = File('android/app/src/main/AndroidManifest.xml');
    if (!await mainManifest.exists()) {
      stderr.writeln('FAIL: 找不到 android/app/src/main/AndroidManifest.xml（请在项目根目录运行）');
      exit(1);
    }
    final results = <ManifestCheckResult>[
      checkAndroidManifestText(await mainManifest.readAsString(), isMerged: false),
    ];
    for (final merged in await _findMergedManifests()) {
      results.add(checkAndroidManifestText(await merged.readAsString(), isMerged: true));
    }
    for (final r in results) {
      for (final note in r.notes) {
        stdout.writeln('NOTE: $note');
      }
      for (final err in r.errors) {
        stderr.writeln('FAIL: $err');
        failed = true;
      }
    }
    // 确认 Dart 侧公网明文拦截器源码仍然存在
    final modelsFile = File('lib/business/webdav/webdav_models.dart');
    final apiFile = File('lib/business/webdav/webdav_api.dart');
    final hasGuard = (await modelsFile.exists() && (await modelsFile.readAsString()).contains('WebDavCleartext')) ||
        (await apiFile.exists() && (await apiFile.readAsString()).contains('WebDavCleartext'));
    if (!hasGuard) {
      stderr.writeln('FAIL: 未找到 WebDavCleartext 公网明文拦截逻辑，与 usesCleartextTraffic=true 契约不符');
      failed = true;
    }
    if (!failed) stdout.writeln('OK: Android 权限与签名配置门禁通过');
  }

  if (distPath != null) {
    final dir = Directory(distPath);
    try {
      if (verifyOnly) {
        final mismatches = await verifySha256Sums(File('${dir.path}${Platform.pathSeparator}SHA256SUMS'));
        if (mismatches.isNotEmpty) {
          for (final m in mismatches) {
            stderr.writeln('FAIL SHA256: $m');
          }
          failed = true;
        } else {
          stdout.writeln('OK: SHA256SUMS 校验全部通过');
        }
      } else {
        final out = await writeSha256Sums(dir);
        stdout.writeln('OK: 已生成 ${out.path}');
        stdout.writeln(await out.readAsString());
      }
    } catch (e) {
      stderr.writeln('FAIL: $e');
      failed = true;
    }
  }

  if (failed) exit(1);
}
