import 'dart:async';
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
      _fileSink!.writeln('---- session ${DateTime.now().toIso8601String()} ----');
    } catch (_) {
      _fileSink = null;
      _recordedPath = null;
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
