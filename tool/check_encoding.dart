// 编码检查：源码 / 配置 / 文档里有非法 UTF-8 字节、替换字符、私用区字符或
// 双重编码乱码（UTF-8 被当 GBK 解码后留下的「伪汉字」）就退出码 1。
// 防止中文注释被错误转码后提交，在别的机器上显示成乱码。
// 用法：dart run tool/check_encoding.dart [repoRoot]（默认当前目录）。
import 'dart:convert';
import 'dart:io';

const Set<String> _skipDirs = {
  '.git',
  '.dart_tool',
  '.fvm',
  'build',
  'Pods',
  '.symlinks',
  '.gradle',
  '.kotlin',
  '.idea',
  'DerivedData',
};

/// 双重编码（UTF-8 文本被当 GBK/ANSI 解码）后高频出现的「伪汉字」。
/// 正常简体中文几乎不用这些字；一行里出现三个以上基本可以断定被转码坏了。
/// 用码点写：直接写这些字的话，检查脚本会把自己判成乱码。
const Set<int> _mojibakeCodepoints = {
  0x951B, 0x93B4, 0x9366, 0x93C4, 0x9428, 0x6D5C, 0x935C, 0x7487, 0x935A,
  0x5A34, 0x7ED4, 0x7F03, 0x7F07, 0x947B, 0x93C2, 0x9422, 0x9365, 0x93C3,
  0x93AC, 0x7ECB, 0x5997, 0x93CD, 0x95AB, 0x934F, 0x9352, 0x9354, 0x93BA,
  0x9429, 0x9427, 0x6434, 0x9473, 0x9359, 0x7EE0, 0x93BE, 0x6581, 0x9363,
  0x6B0F, 0x7039, 0x9225, 0x951F, 0x6FB6, 0x7F02, 0x64B4, 0x941C, 0x9350,
  0x93C7, 0x93C0, 0x93B5, 0x7F01, 0x56E7, 0x74E7, 0x95BF, 0x621D, 0x7AF7,
};

/// 私用区字符（U+E000–U+F8FF）在正常文案里不该出现：出现基本等于转码坏了。
final RegExp _privateUse = RegExp(r'[\uE000-\uF8FF]');

/// 一行里出现三个以上「伪汉字」→ 判定为双重编码乱码。
bool _hasMojibake(String line) {
  var hits = 0;
  for (final rune in line.runes) {
    if (_mojibakeCodepoints.contains(rune)) {
      hits++;
      if (hits >= 3) return true;
    }
  }
  return false;
}

const Set<String> _textExtensions = {
  '.dart',
  '.kt',
  '.kts',
  '.java',
  '.swift',
  '.m',
  '.h',
  '.c',
  '.cpp',
  '.gradle',
  '.xml',
  '.plist',
  '.pbxproj',
  '.xcconfig',
  '.strings',
  '.json',
  '.yaml',
  '.yml',
  '.md',
  '.txt',
  '.sh',
  '.ps1',
  '.html',
  '.css',
  '.js',
  '.ts',
  '.properties',
  '.conf',
};

void main(List<String> args) {
  final root = Directory(args.isNotEmpty ? args.first : '.');
  final bad = <String>[];
  var checked = 0;

  void walk(Directory dir) {
    List<FileSystemEntity> entities;
    try {
      entities = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final entity in entities) {
      final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
      if (entity is Directory) {
        if (_skipDirs.contains(name)) continue;
        walk(entity);
        continue;
      }
      if (entity is! File) continue;
      final dot = name.lastIndexOf('.');
      if (dot < 0) continue;
      final ext = name.substring(dot).toLowerCase();
      if (!_textExtensions.contains(ext)) continue;
      try {
        final bytes = entity.readAsBytesSync();
        if (bytes.length > 2 * 1024 * 1024) continue;
        final text = utf8.decode(bytes);
        if (text.contains('\uFFFD')) {
          bad.add('${entity.path}（含替换字符 U+FFFD）');
        } else if (_privateUse.hasMatch(text)) {
          bad.add('${entity.path}（含私用区字符，疑似双重编码乱码）');
        } else {
          final lines = const LineSplitter().convert(text);
          var hits = 0;
          for (var i = 0; i < lines.length && hits < 3; i++) {
            if (_hasMojibake(lines[i])) {
              bad.add('${entity.path}:${i + 1}（疑似双重编码乱码）');
              hits++;
            }
          }
          if (hits == 0) checked++;
        }
      } on FormatException {
        bad.add(entity.path);
      } catch (_) {
        // 读不了的文件（权限/占用）不阻塞编码检查。
      }
    }
  }

  walk(root);
  if (bad.isEmpty) {
    stdout.writeln('encoding check OK ($checked files)');
    return;
  }
  stderr.writeln('invalid UTF-8 / replacement chars / mojibake (${bad.length}):');
  for (final path in bad) {
    stderr.writeln('  $path');
  }
  exitCode = 1;
}
