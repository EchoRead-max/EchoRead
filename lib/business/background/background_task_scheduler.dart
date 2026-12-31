import 'dart:async';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter/foundation.dart';

/// 后台任务类别：所有「可以缓一缓」的批量工作都归到这几类，统一走节能、网络
/// 与互斥策略，不再每处各写一套 if（自动缓存 / 体检 / 扫描 / 备份）。
enum BackgroundTaskKind {
  /// 自动缓存 / 预取（下载队列）。受节能与「仅 Wi-Fi」网络策略约束。
  autoCache,

  /// 音频体检（批量读文件头）。受节能与服务器可达约束。
  healthCheck,

  /// 批量扫描（静音段 / 响度分析、服务器更新检查等）。受节能约束，
  /// 是否需要网络由任务自身判断（有的只读本地缓存）。
  scan,

  /// 进度备份（上传到书库根目录）。受节能与自动下载网络策略约束。
  backup,
}

class _PendingTask {
  _PendingTask({
    required this.key,
    required this.kind,
    required this.task,
  });

  final String key;
  final BackgroundTaskKind kind;
  final Future<void> Function() task;
}

class _Activity {
  _Activity({required this.probe, this.onResume});

  final bool Function() probe;
  final VoidCallback? onResume;
}

/// 全局后台任务调度器。
///
/// 所有后台批量活共用三条策略：
/// * **节能让路**：低电量 / 智能节能命中时，自动任务不启动；已经在排队的等
///   解除后再跑（[WebDavEnergySaver]）。
/// * **网络策略**：自动缓存 / 备份要等「自动下载放行」的网络（离线、网络未知、
///   仅 Wi-Fi 下走蜂窝都不行）；体检要等服务器可达；扫描按任务自身判断。
/// * **互斥**：同一时刻只允许一类后台任务在跑。长任务（如缓存下载队列）通过
///   [registerActivity] 报告自己的活动状态，其它后台任务自动让路；后台任务
///   结束时回调长任务的 [onResume] 重新唤醒它。
///
/// 用户手动触发的任务走 [runManual]：不受节能/网络限制，立即执行，但期间
/// 仍登记为活动任务，后台自动任务会让路。
class BackgroundTaskScheduler {
  BackgroundTaskScheduler._();

  static final BackgroundTaskScheduler instance = BackgroundTaskScheduler._();

  static const String _tag = 'BACKGROUND';

  /// 排队任务被策略挡住时的复查间隔（电量/热状态靠决策点刷新，没有推送时
  /// 也要定期回来看一眼）。
  static const Duration wakeInterval = Duration(seconds: 30);

  /// 该类后台任务在当前节能 / 网络状态下是否允许运行。
  ///
  /// [manual] 为 true（用户手动触发）时一律允许。
  static bool policyAllows(BackgroundTaskKind kind, {bool manual = false}) {
    if (manual) return true;
    WebDavEnergySaver.ensureFresh();
    if (WebDavEnergySaver.blocking) return false;
    switch (kind) {
      case BackgroundTaskKind.autoCache:
      case BackgroundTaskKind.backup:
        return WebDavNetwork.allowsAutoDownload();
      case BackgroundTaskKind.healthCheck:
        return WebDavNetwork.canReachServer;
      case BackgroundTaskKind.scan:
        return true;
    }
  }

  final Map<BackgroundTaskKind, _Activity> _activities = {};
  final List<_PendingTask> _pending = [];
  final Map<BackgroundTaskKind, int> _manualActive = {};
  BackgroundTaskKind? _runningKind;
  String? _runningKey;
  Timer? _wakeTimer;
  bool _listening = false;
  bool _notifyingResume = false;

  /// 是否有后台任务在跑 / 排队 / 手动任务进行中（诊断与测试用）。
  bool get busy =>
      _runningKind != null ||
      _manualActive.values.any((count) => count > 0) ||
      _pending.isNotEmpty;

  /// 排队等待策略放行的任务数。
  int get pendingCount => _pending.length;

  /// 正在由调度器执行的后台任务类别（没有则 null）。
  BackgroundTaskKind? get runningKind => _runningKind;

  /// 注册某类长任务的「活动探测」：长任务不在调度器内部执行时（如缓存下载
  /// 队列），用它告诉调度器自己是否正在跑。[onResume] 在其它后台任务结束、
  /// 互斥解除时回调，用来重新唤醒被让路的长任务。
  void registerActivity(
    BackgroundTaskKind kind, {
    required bool Function() probe,
    VoidCallback? onResume,
  }) {
    _activities[kind] = _Activity(probe: probe, onResume: onResume);
  }

  /// 该类后台任务此刻是否处于活动状态（调度器内执行 / 手动执行 / 长任务探测）。
  bool isKindActive(BackgroundTaskKind kind) {
    if (_runningKind == kind) return true;
    if ((_manualActive[kind] ?? 0) > 0) return true;
    final activity = _activities[kind];
    if (activity == null) return false;
    try {
      return activity.probe();
    } catch (_) {
      return false;
    }
  }

  /// 是否有「别的类别」的后台任务正在活动（互斥判断用）。
  bool isOtherActive(BackgroundTaskKind kind) {
    for (final other in BackgroundTaskKind.values) {
      if (other != kind && isKindActive(other)) return true;
    }
    return false;
  }

  /// 当前是否允许立即运行某类后台任务（策略 + 互斥）。
  bool canRun(BackgroundTaskKind kind, {bool manual = false}) {
    if (!policyAllows(kind, manual: manual)) return false;
    if (manual) return true;
    // 同类别自动任务也不并发：否则运行中任务内部再 schedule 会覆盖
    // _runningKey/_runningKind，先结束的一方还会误清另一方的运行状态。
    if (_runningKind != null) return false;
    return !isOtherActive(kind);
  }

  /// 提交后台任务。
  ///
  /// 返回 true 表示条件满足、已立即执行并成功完成；false 表示被延后（节能/
  /// 网络策略让路、别的后台任务在跑，或同 key 已在排队）。被延后的任务在条件
  /// 满足后自动执行，调用方无需等待。
  Future<bool> schedule({
    required String key,
    required BackgroundTaskKind kind,
    required Future<void> Function() task,
  }) async {
    if (_runningKey == key) return false;
    _ensureListening();
    final pendingIdx = _pending.indexWhere((item) => item.key == key);
    if (pendingIdx >= 0) {
      // 同 key 已有延后任务：替换为最新回调并立即尝试 _pump。若策略已放行
      // （例如节能开关刚解除但没发推送），马上执行而不是干等 30s 唤醒定时器，
      // 同时避免「新触发被去重拒绝、旧任务又睡着」的空档。
      _pending[pendingIdx] = _PendingTask(key: key, kind: kind, task: task);
      _pump();
      return false;
    }
    if (!canRun(kind)) {
      _pending.add(_PendingTask(key: key, kind: kind, task: task));
      _armWake();
      LogUtils.log(
        _tag,
        'deferred ${kind.name}($key): energy=${WebDavEnergySaver.blocking} '
        'offline=${WebDavNetwork.isOffline} other=${isOtherActive(kind)}',
      );
      return false;
    }
    final ok = await _runNow<bool>(
      key: key,
      kind: kind,
      task: () async {
        await task();
        return true;
      },
      manual: false,
    );
    return ok ?? false;
  }

  /// 用户手动触发的任务：不受节能/网络策略限制，立即执行；期间仍登记为活动
  /// 任务，后台自动任务让路。任务抛异常时记日志并返回 null。
  Future<T?> runManual<T>({
    required String key,
    required BackgroundTaskKind kind,
    required Future<T> Function() task,
  }) async {
    _ensureListening();
    return _runNow<T>(key: key, kind: kind, task: task, manual: true);
  }

  /// 长任务活动状态变化（开始/结束）时通知调度器：被它挡住的后台任务可以跑了。
  void notifyActivityChanged() {
    _pump();
    if (_runningKind == null && !_hasManualActive()) _notifyResume();
  }

  Future<T?> _runNow<T>({
    required String key,
    required BackgroundTaskKind kind,
    required Future<T> Function() task,
    required bool manual,
  }) async {
    if (manual) {
      _manualActive[kind] = (_manualActive[kind] ?? 0) + 1;
    } else {
      _runningKind = kind;
      _runningKey = key;
    }
    try {
      return await task();
    } catch (e) {
      LogUtils.loge(_tag, '${kind.name}($key) failed: $e');
      return null;
    } finally {
      if (manual) {
        final left = (_manualActive[kind] ?? 1) - 1;
        if (left <= 0) {
          _manualActive.remove(kind);
        } else {
          _manualActive[kind] = left;
        }
      } else if (_runningKind == kind && _runningKey == key) {
        _runningKind = null;
        _runningKey = null;
      }
      _onActivityFinished();
    }
  }

  bool _hasManualActive() => _manualActive.values.any((count) => count > 0);

  void _onActivityFinished() {
    // 先看有没有被让路的排队任务可以接着跑；没有再唤醒长任务（如缓存队列）。
    _pump();
    if (_runningKind == null && !_hasManualActive()) _notifyResume();
  }

  void _notifyResume() {
    // 长任务被唤醒后可能同步回调 notifyActivityChanged：重入时直接返回，
    // 否则「唤醒 → 结束 → 再唤醒」会无限递归。
    if (_notifyingResume) return;
    _notifyingResume = true;
    try {
      _notifyResumeOnce();
    } finally {
      _notifyingResume = false;
    }
  }

  void _notifyResumeOnce() {
    for (final entry in _activities.entries) {
      final resume = entry.value.onResume;
      if (resume == null) continue;
      try {
        resume();
      } catch (e) {
        LogUtils.loge(_tag, 'resume ${entry.key.name} failed: $e');
      }
    }
  }

  void _pump() {
    if (_runningKind != null) return;
    for (var i = 0; i < _pending.length; i++) {
      final item = _pending[i];
      if (!canRun(item.kind)) continue;
      _pending.removeAt(i);
      // 不 await：一次只启动一个后台任务，结束后在 _onActivityFinished 里继续。
      unawaited(_runNow<bool>(
        key: item.key,
        kind: item.kind,
        task: () async {
          await item.task();
          return true;
        },
        manual: false,
      ));
      return;
    }
    if (_pending.isEmpty) {
      _wakeTimer?.cancel();
      _wakeTimer = null;
    } else {
      _armWake();
    }
  }

  void _armWake() {
    if (_pending.isEmpty || _wakeTimer != null) return;
    _wakeTimer = Timer(wakeInterval, () {
      _wakeTimer = null;
      _pump();
    });
  }

  void _onPolicyChanged() {
    _pump();
  }

  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    // 网络类型变化、服务器可达性恢复、节能状态（系统低电量/智能节能/设置开关）
    // 变化都会改变策略结果：立刻重试排队任务。
    WebDavNetwork.status.addListener(_onPolicyChanged);
    WebDavNetwork.reachabilityRevision.addListener(_onPolicyChanged);
    WebDavEnergySaver.powerRevision.addListener(_onPolicyChanged);
    WebDavEnergySaver.lowPower.addListener(_onPolicyChanged);
  }

  @visibleForTesting
  void resetForTesting() {
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _pending.clear();
    _runningKind = null;
    _runningKey = null;
    _manualActive.clear();
    _notifyingResume = false;
  }
}
