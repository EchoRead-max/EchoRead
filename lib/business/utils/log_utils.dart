import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_awesome_logger/flutter_awesome_logger.dart';
import 'package:path_provider/path_provider.dart';

/// 统一日志出口：控制台走 flutter_awesome_logger（插件只有内存环形缓冲，
/// `enabled:false` 时连内存都不留）；**错误与警告再镜像一份到本地文件**
/// （`Documents/logs/app.log`，超 1MB 轮转成 .old）——线上白屏/无声退出后
/// 至少能把文件取回来排查。文件 sink 由 main() 显式初始化，单测不受影响。
class LogUtils {
  LogUtils._();

  static final logger = FlutterAwesomeLogger.loggingUsingLogger;

  static IOSink? _fileSink;
  static bool _fileInitTried = false;
  static String? _recordedPath;
  static const int _maxLogBytes = 1024 * 1024;
  static int _writtenBytes = 0;
  static bool _rotating = false;

  /// main() 里调用一次：尝试打开日志文件。失败（无目录权限/测试环境）静默
  /// 放弃——日志文件是锦上添花，不能反过来拖垮启动。
  static Future<void> initFileSink() async {
    if (_fileInitTried) return;
    _fileInitTried = true;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}${Platform.pathSeparator}logs');
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File('${dir.path}${Platform.pathSeparator}app.log');
      // 超限轮转：app.log → app.old（只留一代，不无限吃盘）。
      if (await file.exists() && await file.length() > _maxLogBytes) {
        final old = File('${file.path}.old');
        if (await old.exists()) await old.delete();
        await file.rename(old.path);
      }
      _fileSink = file.openWrite(mode: FileMode.append);
      _recordedPath = file.path;
      _writtenBytes = await file.exists() ? await file.length() : 0;
      _fileSink!.writeln('---- session ${DateTime.now().toIso8601String()} ----');
    } catch (_) {
      _fileSink = null;
      _recordedPath = null;
    }
  }

  /// 把缓冲的日志刷到磁盘（退后台/被系统回收前调用，尽量不丢最后几行）。
  static Future<void> flush() async {
    try {
      await _fileSink?.flush();
    } catch (_) {}
  }

  /// 运行期轮转：只在启动时检查一次大小的话，后台常驻多天会把 app.log 写成
  /// 无限大。超限时关闭当前 sink → 轮转成 .old → 重开继续写。
  static Future<void> _rotate() async {
    if (_rotating) return;
    _rotating = true;
    final path = _recordedPath;
    final old = _fileSink;
    _fileSink = null;
    _writtenBytes = 0;
    try {
      try {
        await old?.flush();
      } catch (_) {}
      try {
        await old?.close();
      } catch (_) {}
      if (path != null) {
        final file = File(path);
        final backup = File('$path.old');
        if (await backup.exists()) {
          try {
            await backup.delete();
          } catch (_) {}
        }
        if (await file.exists()) {
          try {
            await file.rename(backup.path);
          } catch (_) {}
        }
        _fileSink = File(path).openWrite(mode: FileMode.append);
      }
    } catch (_) {
      // 轮转失败也要尽量恢复写盘；日志不能反过来拖垮调用方。
      if (path != null && _fileSink == null) {
        try {
          _fileSink = File(path).openWrite(mode: FileMode.append);
        } catch (_) {}
      }
    } finally {
      _rotating = false;
    }
  }

  /// 日志文件路径（导出/排查用）；未初始化返回 null。
  static String? get logFilePath => _recordedPath;

  static void _toFile(String level, String tag, String msg) {
    final sink = _fileSink;
    if (sink == null) return;
    final line = '${DateTime.now().toIso8601String()} $level $tag>>$msg';
    try {
      sink.writeln(line);
      // 按落盘的 UTF-8 字节数计：line.length 是 UTF-16 码元数，中文每字 3 字节，
      // 按码元计的话日志以中文为主时文件会长到约 3MB 才轮转。
      _writtenBytes += utf8.encode(line).length + 1;
      if (_writtenBytes >= _maxLogBytes && !_rotating) unawaited(_rotate());
    } catch (_) {}
  }

  static void log(String tag, String msg) {
    logger.i('$tag>>$msg');
  }

  static void loge(String tag, String msg) {
    logger.e('$tag>>$msg');
    _toFile('E', tag, msg);
  }

  static void logd(String tag, String msg) {
    logger.d('$tag>>$msg');
  }

  static void logw(String tag, String msg) {
    logger.w('$tag>>$msg');
    _toFile('W', tag, msg);
  }
}
