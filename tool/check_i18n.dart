// i18n 一致性检查（CI 固化，源自 2026-12-15 审计建议）：
//   1) zh-CN 与 en-US 扁平化后的 key 集合完全一致；
//   2) 双语值非空；
//   3) lib/ 代码里 `'xxx.yyy'.tr` 字面量引用的 key 必须存在于翻译文件。
// 任一不满足即退出码 1，让 CI 挂掉，防止「加了代码忘了加翻译」回归。
// 用法：dart run tool/check_i18n.dart [repoRoot]（默认当前目录）。
import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  final repoRoot = args.isNotEmpty ? args.first : '.';
  final zh = _loadKeys('$repoRoot/assets/translations/zh-CN.json');
  final en = _loadKeys('$repoRoot/assets/translations/en-US.json');
  var failed = false;

  final onlyZh = zh.keys.toSet().difference(en.keys.toSet()).toList()..sort();
  final onlyEn = en.keys.toSet().difference(zh.keys.toSet()).toList()..sort();
  if (onlyZh.isNotEmpty) {
    stderr.writeln('only in zh-CN (${onlyZh.length}): ${onlyZh.join(', ')}');
    failed = true;
  }
  if (onlyEn.isNotEmpty) {
    stderr.writeln('only in en-US (${onlyEn.length}): ${onlyEn.join(', ')}');
    failed = true;
  }

  final emptyZh = zh.entries.where((e) => e.value.trim().isEmpty).map((e) => e.key).toList()..sort();
  final emptyEn = en.entries.where((e) => e.value.trim().isEmpty).map((e) => e.key).toList()..sort();
  if (emptyZh.isNotEmpty) {
    stderr.writeln('empty values in zh-CN (${emptyZh.length}): ${emptyZh.join(', ')}');
    failed = true;
  }
  if (emptyEn.isNotEmpty) {
    stderr.writeln('empty values in en-US (${emptyEn.length}): ${emptyEn.join(', ')}');
    failed = true;
  }

  // 同一个 key 在两种语言里的占位符必须一致：中文用 {n}、英文写成 {count}
  // 会让 easy_localization 运行时拿到 null。
  final placeholderMismatch = <String>[];
  for (final key in zh.keys) {
    final enValue = en[key];
    if (enValue == null) continue;
    final zhSet = _placeholders(zh[key]!);
    final enSet = _placeholders(enValue);
    if (!_sameSet(zhSet, enSet)) {
      final zhList = zhSet.toList()..sort();
      final enList = enSet.toList()..sort();
      placeholderMismatch.add('$key zh=$zhList en=$enList');
    }
  }
  if (placeholderMismatch.isNotEmpty) {
    stderr.writeln('placeholder mismatch (${placeholderMismatch.length}):');
    for (final item in placeholderMismatch) {
      stderr.writeln('  $item');
    }
    failed = true;
  }

  // 代码字面量引用：'a.b.c'.tr（含 .tr() / .tr(namedArgs:) 变体）；动态拼接无法静态检查，不在范围。
  final refPattern = RegExp("'([a-zA-Z0-9_]+(?:\\.[a-zA-Z0-9_]+)+)'\\.tr");
  final refs = <String>{};
  final libDir = Directory('$repoRoot/lib');
  for (final entity in libDir.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final source = entity.readAsStringSync();
    for (final match in refPattern.allMatches(source)) {
      refs.add(match.group(1)!);
    }
  }
  final missing = refs.where((k) => !zh.containsKey(k)).toList()..sort();
  if (missing.isNotEmpty) {
    stderr.writeln('code refs missing from translations (${missing.length}): ${missing.join(', ')}');
    failed = true;
  }

  stdout.writeln('zh keys: ${zh.length}  en keys: ${en.length}  code refs: ${refs.length}');
  if (failed) {
    stderr.writeln('i18n check FAILED');
    exitCode = 1;
  } else {
    stdout.writeln('i18n check OK');
  }
}

Set<String> _placeholders(String text) =>
    RegExp(r'\{([A-Za-z0-9_]+)\}').allMatches(text).map((match) => match.group(1)!).toSet();

bool _sameSet(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);

/// 读取翻译 JSON 并按 easy_localization 的嵌套结构扁平化为 'a.b.c' -> value。
Map<String, String> _loadKeys(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    stderr.writeln('translation file not found: $path');
    exit(1);
  }
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map<String, dynamic>) {
    stderr.writeln('$path is not a JSON object');
    exit(1);
  }
  return _flatten(decoded);
}

Map<String, String> _flatten(Map<String, dynamic> map, [String prefix = '']) {
  final result = <String, String>{};
  map.forEach((k, v) {
    final key = prefix.isEmpty ? k : '$prefix.$k';
    if (v is Map<String, dynamic>) {
      result.addAll(_flatten(v, key));
    } else if (v is String) {
      result[key] = v;
    } else {
      result[key] = jsonEncode(v);
    }
  });
  return result;
}
