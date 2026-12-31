import 'dart:async';

import 'package:echoread/business/background/background_task_scheduler.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_change_notice_bar.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

/// 后台检查服务器上的更新，有就在页面顶上挂一条横幅。
///
/// 包在五 Tab 主壳的内容外面：回到前台、每隔一段 [WebDavChangeMonitor.recheckInterval]
/// 各查一次（在听的书 + 书架），查出来的更新条挂在内容上方，点一下进书，
/// 「知道了」收起。开关在 [WebDavPrefs]（`changeMonitor`）。
class WebDavChangeWatcher extends StatefulWidget {
  const WebDavChangeWatcher({super.key, required this.config, required this.child});

  final WebDavConfig config;
  final Widget child;

  @override
  State<WebDavChangeWatcher> createState() => _WebDavChangeWatcherState();
}

class _WebDavChangeWatcherState extends State<WebDavChangeWatcher> {
  WebDavChangeMonitor get _monitor => WebDavChangeMonitor.instance;

  Timer? _timer;
  Timer? _first;
  DateTime? _lastRun;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    // 上次没看完的更新先挂出来。
    _monitor.activate(widget.config);
    AppLifecycle.notifier.addListener(_onLifecycle);
    _arm();
  }

  @override
  void dispose() {
    AppLifecycle.notifier.removeListener(_onLifecycle);
    _disarm();
    super.dispose();
  }

  /// 后台把定时器整个撤掉：锁屏听书时音频把进程保活，Timer.periodic 每个周期
  /// 都会唤醒一次 CPU，而后台什么都不查——那不如让它干脆不响。回前台重建，
  /// 并立刻查一次（[_run] 里的间隔防抖挡住和刚查过的重复）。
  void _onLifecycle() {
    if (AppLifecycle.backgrounded) {
      _disarm();
    } else {
      _arm();
      unawaited(_run());
    }
  }

  void _arm() {
    _first ??= Timer(_monitor.firstRunDelay, _run);
    _timer ??= Timer.periodic(_monitor.recheckInterval, (_) => _run());
  }

  void _disarm() {
    _timer?.cancel();
    _timer = null;
    _first?.cancel();
    _first = null;
  }

  Future<void> _run() async {
    // 后台不查：iOS 定时器本来会挂起，Android 上也没必要为了几条更新在后台耗电。
    // 节能让路、与自动缓存/体检/备份互斥统一交给全局后台调度器；条件不满足
    // 时这轮直接跳过（调度器自己会在策略恢复后重试排队任务）。
    if (AppLifecycle.backgrounded) return;
    // 定时器和前台恢复事件撞上时只跑一轮，不并发查两遍。
    if (_running) return;
    final now = DateTime.now();
    final last = _lastRun;
    if (last != null && now.difference(last) < _monitor.minRunGap) return;
    _lastRun = now;
    _running = true;
    final config = widget.config;
    try {
      final ranNow = await BackgroundTaskScheduler.instance.schedule(
        key: 'changeMonitor',
        kind: BackgroundTaskKind.scan,
        task: () async {
          await _monitor.checkWatched(config);
          if (!mounted) return;
          await _monitor.checkShelf(config);
        },
      );
      // 被延后（false）不算「这轮已查过」：清掉节流时刻，策略放行后的下一轮
      // 定时/前台恢复能立刻补查，不必再等一个完整 minRunGap。
      if (!ranNow) _lastRun = null;
    } catch (e) {
      // 这轮没跑完：别让异常把下一次检查挡在 minRunGap 外面。
      _lastRun = null;
      LogUtils.loge('WEBDAV', 'change monitor failed: $e');
    } finally {
      _running = false;
    }
  }

  void _openBook(WebDavChangeNotice notice) {
    final config = widget.config;
    unawaited(_monitor.dismissNotice(config, notice.bookPath));
    unawaited(Get.to<void>(
      () => WebDavBookDetailPage(config: config, bookPath: notice.bookPath, bookName: notice.bookName),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<WebDavChangeNotice>>(
      valueListenable: _monitor.notices,
      builder: (context, notices, _) {
        final notice = notices.isEmpty ? null : notices.first;
        final book = notice != null && !notice.isShelf;
        return Column(
          children: [
            AnimatedSize(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: notice == null
                  ? const SizedBox(width: double.infinity)
                  : SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 8, AppUi.gutter, 8),
                        child: WebDavChangeNoticeBar(
                          notice: notice,
                          hint: book ? 'webdav.change_hint'.tr() : 'webdav.change_shelf_hint'.tr(),
                          onTap: book ? () => _openBook(notice) : null,
                          onDismiss: () => _monitor.dismissNotice(widget.config, notice.bookPath),
                        ),
                      ),
                    ),
            ),
            Expanded(child: widget.child),
          ],
        );
      },
    );
  }
}
