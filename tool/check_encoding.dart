// 编码检查：源码 / 配置 / 文档里有非法 UTF-8 字节或替换字符就退出码 1。
// 防止中文注释被错误转码（GBK/ANSI）后提交，在别的机器上显示成乱码。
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
          bad.add(entity.path);
        } else {
          checked++;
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
  stderr.writeln('invalid UTF-8 or replacement chars (${bad.length}):');
  for (final path in bad) {
    stderr.writeln('  $path');
  }
  exitCode = 1;
}
