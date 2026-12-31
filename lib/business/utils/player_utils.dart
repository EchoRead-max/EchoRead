import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:just_audio/just_audio.dart' show LoopMode, ProcessingState;

import '../../main.dart';

class PlayerUtils {
  static MediaItem? getCurrentMediaItem() {
    final tag = player.sequenceState.currentSource?.tag;
    // 不是 WebDAV 的源可能没带 MediaItem tag：别让一个转型异常把进度节拍打断。
    return tag is MediaItem ? tag : null;
  }

  static Map<String, dynamic>? getCurrentExtraMap() {
    return getCurrentMediaItem()?.extras;
  }

  // 播放器调用兜底：真正的播放错误由 player.errorStream 统一恢复和提示，
  // 这里只防止 Future 抛错变成未处理异步异常（UI 层大量 fire-and-forget 调用）。

  /// 发起播放并立即返回。
  ///
  /// just_audio 的 `play()` Future 要到暂停/停止/播完才完成：`await` 它会把页面、
  /// 恢复链路、睡眠恢复全部挂在「播放中」，表现为点播放没反应、切书卡加载。
  /// 所有「发起播放」的入口都必须走这里；只有确实要等播放结束的场景才需要等待。
  static void startPlayback() {
    // 原生暂停还挂着时这里会拒绝下发 play（Dart 侧 playing=false 只能证明
    // 「Dart 记着停止」，证明不了原生层已经停住）——见 PlaybackController。
    PlaybackController.startPlayback();
  }

  /// 兼容旧调用：签名不变，但语义改为非阻塞启动（立即返回）。
  static Future<void> play() async {
    startPlayback();
  }

  /// 用户手点「播放」的统一入口（播放页 / 迷你条 / 队列面板 / 详情页 / 锁屏 /
  /// 耳机线控 / Siri）：发起播放并**出声验收**，验收不过就重新激活音频会话再
  /// 补一次 pause+play。
  ///
  /// 旧版这里只是 fire-and-forget 的 [startPlayback]：just_audio 的 play() 在
  /// `audioSession.setActive(true)` 返回 false 时会静默把 playing 翻回 false 且
  /// 根本不下发平台 play——点播放没反应、锁屏按了也不响，还没有任何重试。
  ///
  /// 已经在播（幂等「播放」）时直接返回 true，绝不 pause。
  /// 返回的 Future 在验收结束（成功 / 失败 / 被新意图顶掉）后完成。
  static Future<bool> playWithVerify({
    Duration timeout = const Duration(seconds: 4),
    int maxRetries = 1,
  }) async {
    // 已经在播（幂等「播放」）：什么都不做，绝不能 pause。
    // idle+playing=true 是出错后的死状态（播放器实际空转），不能当已出声直接放行。
    // 全局串行队列里还压着命令（比如排队中的 pause）时不能走这条快路：
    // 那个 pause 晚一点执行会把刚判定「在播」的播放停下，用户的「播放」就被吞了；
    // 落到下面的完整路径，startPlayback 的命令会重新校验意图并让位给在途 pause。
    if (player.playing &&
        !PlaybackController.busy &&
        player.processingState != ProcessingState.completed &&
        player.processingState != ProcessingState.idle) {
      return true;
    }
    final token = PlaybackController.intent;
    final firesAtStart = WebDavSleepTimer.fires;
    var retries = 0;
    bool aborted() =>
        !PlaybackController.isCurrentIntent(token) ||
        AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        // 验收期间播完了：不再重试，交给连播 / 恢复链。
        player.processingState == ProcessingState.completed;

    while (true) {
      if (aborted()) return false;
      if (retries > 0) {
        // 上一轮没出声：先重新激活音频会话（setActive 失败时 play() 会静默
        // 翻回 false），再把可能残留的 playing=true 规范成 pause，否则下一次
        // play() 会被 just_audio 本地短路。
        await PlaybackController.reactivateAudioSession();
        if (aborted()) return false;
        final pauseConfirmed = await PlaybackController.pauseBeforePlay();
        if (!pauseConfirmed) {
          LogUtils.loge('PLAYER', 'user play verify retry: pause not confirmed (native busy)');
          return false;
        }
        if (aborted()) return false;
      }
      PlaybackController.startPlayback(intentToken: token);
      final audible = await _awaitAudibleProgress(null, timeout, aborted);
      if (audible) return true;
      if (aborted()) return false;
      if (retries >= maxRetries) {
        LogUtils.loge(
          'PLAYER',
          'user play verify failed: state=${player.processingState.name} playing=${player.playing} '
              'pos=${player.position.inMilliseconds}ms',
        );
        return false;
      }
      retries++;
      LogUtils.logw(
        'PLAYER',
        'user play verify retry $retries: state=${player.processingState.name} playing=${player.playing}',
      );
    }
  }

  /// 「播完/残留 true 之后让它出声」的专用入口：规范化 pause + play + 出声验收。
  ///
  /// just_audio 的 `play()` 开头就有 `if (playing) return`（0.10.6 源码 1084
  /// 行）：Dart 侧的 playing 标志在 completed 后是残留的 true，直接调 play()
  /// 会在本地短路、**根本不会发到平台**——「切到下一集/回卷了却没声」的真根因。
  ///
  /// 旧版 pause 带 2s 超时，但超时后仍盲目 play：iOS 原生层正在切集时 pause
  /// 没及时返回、Dart 侧 playing 未清零，紧随的 play 被本地短路，界面已切到
  /// 下一集却不出声。现在 pause 超时/未确认时**不盲目发 play**，返回 false
  /// 让调用方走重建队列/错误恢复；确认暂停后再起播，并以「目标集 + 进度推进」
  /// 验收是否真的出声，未按窗口出声则按 [maxRetries] 补一次规范化 pause+play。
  ///
  /// 返回是否验收通过。调用方若只关心发起播放可 [unawaited] 本 Future；
  /// 自动连播已有自己的出声校验调度时传 `verify: false`，避免双重验收。
  static Future<bool> ensureAudibleAfterSkip({
    int? expectedIndex,
    bool Function()? shouldAbort,
    Duration timeout = const Duration(seconds: 4),
    int maxRetries = 1,
    bool verify = false,
  }) async {
    // 本次验收绑定在哪个「播放意图」上：期间用户又切集 / 暂停 / 换书 → 序号变了，
    // 旧验收必须停手，不能拿旧目标去 pause/play 覆盖用户的新意图。
    final token = PlaybackController.intent;
    bool aborted() => (shouldAbort?.call() ?? false) || !PlaybackController.isCurrentIntent(token);

    var retries = 0;
    while (true) {
      if (aborted()) return false;
      // 起播前必须确认原生暂停真的完成了：Dart 侧 playing=false 是 just_audio
      // 在发平台请求**之前**就置上的，不能当暂停确认。确认不了就直接返回 false，
      // 让调用方走重建队列 / 错误恢复——绝不在这时叠发 play。
      final pauseConfirmed = await PlaybackController.pauseBeforePlay();
      if (!pauseConfirmed) {
        LogUtils.loge('PLAYER', 'skip play aborted: pause not confirmed (native busy)');
        return false;
      }
      if (aborted()) return false;
      if (retries > 0) {
        // 上一轮验收没过：先重新激活音频会话——just_audio 的 play() 在
        // setActive 返回 false 时会把 playing 翻回 false 且根本不下发平台 play。
        await PlaybackController.reactivateAudioSession();
        if (aborted()) return false;
      }
      PlaybackController.startPlayback(intentToken: token);
      if (!verify) return true;
      final audible = await _awaitAudibleProgress(expectedIndex, timeout, aborted);
      if (audible) return true;
      if (aborted()) return false;
      if (retries >= maxRetries) {
        LogUtils.loge(
          'PLAYER',
          'audible verify failed at ${expectedIndex ?? player.currentIndex} '
              'state=${player.processingState.name} playing=${player.playing} '
              'pos=${player.position.inMilliseconds}ms',
        );
        return false;
      }
      retries++;
      LogUtils.logw(
        'PLAYER',
        'audible verify retry $retries at ${expectedIndex ?? player.currentIndex} '
            'state=${player.processingState.name} playing=${player.playing}',
      );
    }
  }

  /// 在 [timeout]（外加缓冲宽限）内确认目标集真的在「往外走」。
  ///
  /// 旧版只看 `playing && index == 目标 && position > 0`：上一集残留的非零
  /// 位置、还没同步的进度事件都能满足这三个条件，把「其实没出声」当成功而
  /// 不再走恢复。这里改成采样同一集的位置并要求**连续推进** ≥ 阈值；进度推进
  /// 之后还要确认音频输出路由存在（时钟在走 ≠ 扬声器有声音）。
  static Future<bool> _awaitAudibleProgress(
    int? expectedIndex,
    Duration timeout,
    bool Function() aborted,
  ) async {
    final probe = PlaybackProgressProbe();
    final deadline = DateTime.now().add(timeout);
    // loading/buffering 是合法启动中（网络流首帧/缓冲慢）：不能按超时直接判
    // 「静默失败」，否则弱网切集会被误报错误并走恢复打断正常加载。
    var bufferingGrace = const Duration(seconds: 10);
    while (true) {
      if (aborted()) return false;
      final state = player.processingState;
      final indexOk = expectedIndex == null ||
          (player.sequenceState.currentIndex ?? player.currentIndex) == expectedIndex;
      if (player.playing && indexOk) {
        if (probe.sample(player.position)) {
          final route = await PlaybackController.audioOutputState();
          switch (route) {
            case AudioOutputRouteState.ready:
              return true;
            case AudioOutputRouteState.unsupported:
              // 平台/插件不支持查询路由：兼容放行，但记录不确定状态。
              LogUtils.logw('PLAYER', 'progress advancing, audio route query unsupported');
              return true;
            case AudioOutputRouteState.unavailable:
            case AudioOutputRouteState.failed:
              // 进度在走但没有输出设备，或路由查询失败：都不能当作出声验收通过。
              LogUtils.logw('PLAYER', 'progress advancing but audio output ${route.name}');
              return false;
          }
        }
      } else {
        probe.reset();
      }
      if (state == ProcessingState.completed) break;
      if (!DateTime.now().isBefore(deadline)) {
        final stillStarting = state == ProcessingState.loading || state == ProcessingState.buffering;
        if (stillStarting && bufferingGrace > Duration.zero) {
          bufferingGrace -= const Duration(milliseconds: 400);
        } else {
          break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    return false;
  }

  /// 真正暂停并返回结果。睡眠定时 / 失败恢复需要知道「是否真的停住了」，
  /// 不能像旧版那样吞掉异常后当成暂停成功。
  ///
  /// 走 PlaybackController.pause：串行 + 等平台回话确认，并把这笔 pause 挂账
  /// 直到原生回话（超时不等于取消）。
  static Future<bool> pauseWithResult() {
    // 任何显式暂停都必须让此前排队的旧 play 意图失效（防睡眠定时/暂停后
    // 旧 play 迟到执行又自己响起来）。内部验收用的 pauseBeforePlay 不经过这里，
    // 不会误伤 ensureAudibleAfterSkip 自己的播放意图。
    PlaybackController.beginIntent();
    return PlaybackController.pause(timeout: const Duration(seconds: 3));
  }

  static Future<void> pause() async {
    await pauseWithResult();
  }

  static Future<void> seek(Duration position, {int? index}) async {
    await seekWithResult(position, index: index);
  }

  /// 真正 seek 并返回是否成功：睡眠恢复需要知道「有没有真的跳到记录的位置」，
  /// 失败时不能把停止记录清掉。
  ///
  /// ⚠️ just_audio 的 `seek()` 在 `processingState == loading` 时会**静默空操作**：
  /// 它的实现是 `switch (processingState) { case ProcessingState.loading: return; ... }`，
  /// 不抛异常、也不换 index。切集刚好撞上上一集/上一次切集的装载期时，旧代码
  /// 拿到的 `true` 是假成功——界面已切到下一集，实际 index 没动、也不出声。
  /// 这里先等 loading 过去再下 seek 指令。
  static Future<bool> seekWithResult(Duration position, {int? index}) async {
    // loading 时 just_audio 的 seek 会静默空操作：先在队列外等 loading 过去，
    // 别把串行队列（用户的暂停/播放也都排在里面）堵在一个最长 8 秒的等待上。
    if (player.processingState == ProcessingState.loading) {
      final ready = await _waitLoadingDone();
      if (!ready || player.processingState == ProcessingState.idle) {
        LogUtils.logw('PLAYER', 'seek dropped: player not ready (index=$index)');
        return false;
      }
    }
    // 会改动原生播放状态的操作排进同一条串行队列：pause / seek / play 不在
    // 原生层交错（Dart 侧看不到原生层的排队与回包时序）。
    return PlaybackController.serialized('seek', () => _seekPlayer(position, index: index));
  }

  static Future<bool> _seekPlayer(Duration position, {int? index}) async {
    try {
      // 已在全局串行锁内：绝不再 await 最长 8 秒的 _waitLoadingDone（等锁期间刚进入
      // loading 时，会把排在后面的用户暂停/播放全堵住）。外层 seekWithResult 已在
      // 锁外等过一轮；这里再撞上 loading/idle 直接判失败交上层重载。
      if (player.processingState == ProcessingState.loading || player.processingState == ProcessingState.idle) {
        LogUtils.logw('PLAYER', 'seek dropped: player not ready in queue (index=$index, state=${player.processingState.name})');
        return false;
      }
      // 原生 seek 也必须有期限：Future 永久不返回会把整条串行队列堵死。
      // 超时只代表未确认，不当作取消；上层按失败走重载/恢复。
      await player.seek(position, index: index).timeout(const Duration(seconds: 5));
      if (index == null) return true;
      // just_audio.seek(index:) 的平台事件是异步回来的；即使没收到异常，
      // 也要确认 currentIndex 真的落到目标集，防「loading 竞态/原生拒绝」的
      // 静默空操作被当成切集成功。超时返回 false 让上层重载队列。
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        final current = player.sequenceState.currentIndex ?? player.currentIndex;
        if (current == index) return true;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      LogUtils.logw(
        'PLAYER',
        'seek index not applied: want=$index current=${player.currentIndex} '
            'state=${player.processingState.name}',
      );
      return false;
    } catch (e) {
      LogUtils.loge('PLAYER', 'seek failed: $e');
      return false;
    }
  }

  /// 等 loading 过去（切集/装载通常 1–3 秒，最多等 8 秒）：`seek()` 只在
  /// loading 以外的状态才真正下发；等不到就返回 false 让调用方走重载。
  static Future<bool> _waitLoadingDone() async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (player.processingState == ProcessingState.loading) {
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return true;
  }

  static Future<void> setSpeed(double speed) async {
    try {
      await player.setSpeed(speed);
    } catch (e) {
      LogUtils.loge('PLAYER', 'setSpeed failed: $e');
    }
  }

  static Future<void> setLoopMode(LoopMode mode) async {
    try {
      await player.setLoopMode(mode);
    } catch (e) {
      LogUtils.loge('PLAYER', 'setLoopMode failed: $e');
    }
  }

  /// 下一集：返回是否真正执行并成功（loading 超时/idle/平台拒绝均为 false）。
  static Future<bool> next() async {
    // seekToNext 内部调的就是 seek()：loading 时会被 just_audio 静默吞掉。
    // loading 等待放在串行锁外，别把用户的暂停/播放堵在最长 8 秒等待上。
    if (player.processingState == ProcessingState.loading) {
      if (!await _waitLoadingDone()) return false;
    }
    return PlaybackController.serialized('next', () async {
      if (player.processingState == ProcessingState.loading || player.processingState == ProcessingState.idle) {
        return false;
      }
      // 原生命令必须有期限：永久不返回会把整条全局串行队列堵死（同 _seekPlayer）。
      await player.seekToNext().timeout(const Duration(seconds: 5));
      return true;
    });
  }

  /// 上一集：返回是否真正执行并成功。
  static Future<bool> previous() async {
    if (player.processingState == ProcessingState.loading) {
      if (!await _waitLoadingDone()) return false;
    }
    return PlaybackController.serialized('previous', () async {
      if (player.processingState == ProcessingState.loading || player.processingState == ProcessingState.idle) {
        return false;
      }
      // 原生命令必须有期限：永久不返回会把整条全局串行队列堵死（同 _seekPlayer）。
      await player.seekToPrevious().timeout(const Duration(seconds: 5));
      return true;
    });
  }

  static Future<void> setVolume(double volume) async {
    try {
      await player.setVolume(volume);
    } catch (e) {
      LogUtils.loge('PLAYER', 'setVolume failed: $e');
    }
  }
}
