import 'dart:async';
import 'dart:io' show Platform;

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:audio_session/audio_session.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/material.dart' show AlertDialog, Text, TextButton;
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart' show ProcessingState;

import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/main.dart' show player;

/// 音频会话中断 / 耳机路由变化 → 自动续播与重连询问。
///
/// 与音源无关：WebDAV 书和百度网盘谁在播都走这一套。之前这套逻辑挂在
/// `WebDavPlayback` 里并以 `isCurrentSource`（只认 WebDAV）做闸门，百度播放
/// 接完电话/蓝牙重连不会续播——这里是那次审计的修复点。
class AudioRouteGuard {
  AudioRouteGuard._();

  static bool _inited = false;
  static final List<StreamSubscription<dynamic>> _subs = [];
  static bool _interruptedWhilePlaying = false;
  static bool _pausedByUserDuringInterruption = false;

  /// 本次打断开始时刻与最近一次已结束打断的时长（供恢复播放时按短/长打断分档回退）。
  static DateTime? _interruptionStartedAt;
  static Duration? _lastInterruptionDuration;
  static DateTime? _lastInterruptionEndedAt;

  /// 取走最近一次打断时长（一次性消费，避免多个状态事件重复触发回退）。
  /// 打断结束超过 [maxAge] 仍未续播的（例如自动续播失败、用户很久后才手动点播放），
  /// 不再当作这次播放的回退依据，避免旧打断污染后续普通起播。
  static Duration? consumeInterruptionDuration({
    DateTime Function()? now,
    Duration maxAge = const Duration(seconds: 10),
  }) {
    final value = _lastInterruptionDuration;
    final endedAt = _lastInterruptionEndedAt;
    _lastInterruptionDuration = null;
    _lastInterruptionEndedAt = null;
    if (value == null) return null;
    if (endedAt != null && (now ?? DateTime.now)().difference(endedAt) > maxAge) return null;
    return value;
  }

  @visibleForTesting
  static set interruptionDurationForTesting(Duration? value) {
    _lastInterruptionDuration = value;
    _lastInterruptionEndedAt = value == null ? null : DateTime.now();
  }

  /// 用户最后一次「主动暂停/主动播放」的时间：自动恢复（百度错误退避、
  /// 中断续播、蓝牙重连）靠它判断用户是否已经改变了意图。
  static DateTime? lastUserPauseAt;
  static DateTime? lastUserPlayAt;

  /// 用户主动暂停的单调序号：同毫秒内连续 pause 也能被等待方可靠识别。
  static int userPauseSeq = 0;
  static bool _dialogShowing = false;
  static DateTime? _pausedByRouteLossAt;

  /// 上一次从 playingStream 看到的播放状态：becomeNoisy 到达时 just_audio 已经把
  /// playing 置 false，用它判断「拔断前是否真的在播」。
  static bool _wasPlaying = false;

  /// 测试用：当前「因拔耳机/蓝牙断开而暂停」的标记时刻。
  @visibleForTesting
  static DateTime? get pausedByRouteLossAtForTesting => _pausedByRouteLossAt;

  /// 测试用：模拟一次 becomingNoisy 事件。
  @visibleForTesting
  static void debugNoteRouteLoss() => _noteRouteLoss();

  /// 拔耳机/蓝牙断开：记录时刻，供重连后问「继续听？」。
  static void _noteRouteLoss() {
    if (player.playing || _wasPlaying) {
      _pausedByRouteLossAt = DateTime.now();
      _wasPlaying = false;
    }
  }

  /// 用户明确按暂停时播放器正停在「播完（completed）」边界上：末尾按停后，
  /// 晚到的自动连播/错误恢复/回网续播/补集升级都必须让位（WebDAV 与百度共用
  /// 同一份意图记录，不再由各源从 playerState 猜测——平台可能自发在 completed
  /// 时把 playing 置回 false，靠状态推断会误伤正常自动连播）。
  static bool pausedAtCompleted = false;

  /// init/dispose 代际：AudioSession.instance 是异步的，dispose 之后才回来的
  /// 那次订阅不能再挂上去（热重启/测试里会泄漏并残留旧闭包）。
  static int _generation = 0;

  /// 播放器里有没有「本 App 的内容」在队列上（WebDAV/百度源都带 MediaItem tag）。
  static bool get hasLoadedSource => player.sequenceState.currentSource?.tag is MediaItem;

  /// 当前是否被系统音频中断（来电/别的 App 抢占）。连播的出声校验要避开它，
  /// 免得在通話期间把播放拉起来。
  static bool get isInterrupted => _interruptedWhilePlaying;

  /// 用户主动暂停：中断期间按过暂停，就不在中断结束后自动续播。
  static void noteUserPause() {
    _pausedByUserDuringInterruption = true;
    _interruptionStartedAt = null;
    _lastInterruptionDuration = null;
    _lastInterruptionEndedAt = null;
    // 用户主动暂停：之后的拔耳机/蓝牙断开不算「拔断前在播」。
    _wasPlaying = false;
    userPauseSeq++;
    lastUserPauseAt = DateTime.now();
    // 在「播完」边界上按停：记下来，晚到的自动连播/恢复路径必须让位。
    pausedAtCompleted = player.processingState == ProcessingState.completed;
    // 新的播放意图：之前还在跑的验收/恢复流程必须停手，不能再拿旧目标
    // 去 pause/play 把用户刚按下的暂停又拉起来。
    PlaybackController.beginIntent();
  }

  /// 用户主动发起播放：恢复「中断结束后可自动续播」的资格。
  /// 同时解除睡眠定时的「已停下」标记与末尾暂停标记：用户明确要出声，后续连播恢复正常。
  static void noteUserPlay() {
    _pausedByUserDuringInterruption = false;
    _interruptionStartedAt = null;
    _lastInterruptionDuration = null;
    _lastInterruptionEndedAt = null;
    // 用户明确要求播放：清掉可能残留在「中断中」的标记（部分机型/系统版本
    // 只给 begin 不给 end），否则后续切集/起播的 aborted() 守卫会一直命中
    // isInterrupted，表现为点了没反应、切集直接返回成功却没声。
    _interruptedWhilePlaying = false;
    lastUserPlayAt = DateTime.now();
    pausedAtCompleted = false;
    WebDavSleepTimer.clearStoppedByTimer();
    // 新的播放意图：旧验收/旧恢复看到序号变了就要停手，不能覆盖用户刚选的集。
    PlaybackController.beginIntent();
  }

  /// 新队列装载/换书时清掉末尾暂停标记（避免上一本书的意图污染新队列）。
  static void clearPausedAtCompleted() => pausedAtCompleted = false;

  static bool _playerAttached = false;

  /// App 启动时调一次；可安全重复调用。**可等待**：依次完成 AudioSession 获取
  /// 与 interruption/becomingNoisy/route 订阅登记后才返回，main 必须 await 它
  /// 再创建 AudioPlayer，保证事件监听顺序确定（不靠 microtask 抢跑）。
  ///
  /// 这里不读取全局 [player]（保持 AudioPlayer 在 AudioService.init 后才构造），
  /// playingStream 订阅由 [attachPlayer] 在播放器创建后补上。
  static Future<void> initAsync() async {
    if (_inited) return;
    _inited = true;
    final generation = ++_generation;
    bool stale() => generation != _generation;
    try {
      final session = await AudioSession.instance.timeout(const Duration(seconds: 5));
      if (stale()) return;
      // 被电话/其它 App 抢占时记标记，对方让出会话（退出/播完）时接着播。
      // just_audio 只对带 shouldResume 的 pause 型自动续播；「另一个音频 App
      // 被杀掉」这种结束往往不带 shouldResume，它就不处理——这里补上。
      //
      // ❗这份订阅必须先于 AudioPlayer 构造挂上（见 main()）：同一个中断事件按
      // 订阅顺序派发，just_audio 的监听器收到 begin 会在首个 await 之前把
      // playing 置回 false，排在它后面读到的 playing 永远是 false。
      _subs.add(session.interruptionEventStream.listen((event) {
        if (event.begin) {
          _pausedByUserDuringInterruption = false;
          // 播到末尾（completed 残留 playing=true）被电话打断没有「继续播」可言：
          // 中断结束应停在末尾等用户操作，不能把刚播完的书又拉起来。
          // duck（通知声之类的短促降音量）不暂停播放，不算「被打断」：算进去的话
          // 降音量那一两秒里连播/自动恢复会被 isInterrupted 挡掉。
          _interruptedWhilePlaying = event.type != AudioInterruptionType.duck &&
              player.playing &&
              player.processingState != ProcessingState.completed;
          if (_interruptedWhilePlaying) {
            _interruptionStartedAt ??= DateTime.now();
          } else if (event.type != AudioInterruptionType.duck) {
            // duck 是叠加在原有打断上的短降音量，不清掉仍在持续的打断起点。
            _interruptionStartedAt = null;
          }
          return;
        }
        final shouldResume =
            _interruptedWhilePlaying && !player.playing && !_pausedByUserDuringInterruption;
        _interruptedWhilePlaying = false;
        // duck end 叠加在持续打断中，不能提前结算并清掉原打断的起点。
        if (event.type != AudioInterruptionType.duck) {
          final startedAt = _interruptionStartedAt;
          _interruptionStartedAt = null;
          // 只有这次打断真的会触发自动续播时才记回退时长；中断中用户手动接管、
          // 队列已被卸载（不自动续播）等场景若也记下时长，会残留到很久以后被
          // 手动起播误消费，造成莫名其妙的回退。
          if (startedAt != null && shouldResume && hasLoadedSource) {
            final elapsed = DateTime.now().difference(startedAt);
            if (elapsed > Duration.zero) {
              _lastInterruptionDuration = elapsed;
              _lastInterruptionEndedAt = DateTime.now();
            }
          }
        }
        if (shouldResume && hasLoadedSource) {
          LogUtils.log('PLAYER', 'interruption ended, resume playback');
          // 统一收尾：pause+play 规范化（playing 残留 true 时直接 play 会被
          // just_audio 本地短路），并给暂停/换书留让位窗口。
          final pauseAtStart = lastUserPauseAt;
          unawaited(PlayerUtils.ensureAudibleAfterSkip(
            shouldAbort: () =>
                _interruptedWhilePlaying ||
                _pausedByUserDuringInterruption ||
                lastUserPauseAt != pauseAtStart ||
                !hasLoadedSource,
          ));
        }
      }, onError: (Object e) {
        // 流本身出错不能炸到 zone（表现为电话结束后不再自动续播）。
        LogUtils.loge('PLAYER', 'interruption stream error: $e');
      }));
      // 拔耳机/蓝牙断开那一刻系统自己会暂停，这里只记时间戳。
      //
      // ❗不能只看 `player.playing`：just_audio 自己的 becomingNoisy 监听比这里
      // 先注册、先执行，而且它调 `pause()` 时会**同步**把 playing 置 false——
      // 轮到本监听时读到的一律是 false，标记永远记不上，蓝牙/耳机重连后的
      // 「继续播放？」永远不弹。改用上一次播放状态（刚被拔断前还在播）。
      _subs.add(session.becomingNoisyEventStream.listen((_) {
        _noteRouteLoss();
      }, onError: (Object e) {
        LogUtils.loge('PLAYER', 'route noisy stream error: $e');
      }));
      // 路由变化事件只有 iOS 侧有实现。
      if (!kIsWeb && Platform.isIOS) {
        _subs.add(AVAudioSession().routeChangeStream.listen((change) {
          if (change.reason == AVAudioSessionRouteChangeReason.newDeviceAvailable) {
            unawaited(_maybeOfferResume());
          }
        }, onError: (Object e) {
          LogUtils.loge('PLAYER', 'route change stream error: $e');
        }));
      }
    } catch (e) {
      if (!stale()) _inited = false;
      LogUtils.loge('PLAYER', 'audio route guard init failed: $e');
    }
  }

  /// AudioPlayer 创建后补上 playingStream 订阅（记录拔断前是否在播）。
  static void attachPlayer() {
    if (_playerAttached || !_inited) return;
    _playerAttached = true;
    _wasPlaying = player.playing;
    _subs.add(player.playingStream.listen((playing) {
      // just_audio 的 becomingNoisy 会同步 pause() 并发出 playing=false；
      // 不能因这条 false 覆盖「拔断前在播」的记忆——只在真正起播时置 true，
      // 用户主动暂停由 noteUserPause()/路由事件收尾显式清零。
      if (playing) {
        _wasPlaying = true;
      } else if (WebDavSleepTimer.stoppedByTimer || player.processingState == ProcessingState.completed) {
        // 睡眠定时自动停 / 整集播完停：都不是拔耳机导致的中断。若不清掉 _wasPlaying，
        // 之后拔插耳机或重连蓝牙会把这次普通停播误记成路由丢失，误弹「继续播放？」。
        _wasPlaying = false;
      }
    }, onError: (Object e) {
      LogUtils.loge('PLAYER', 'playing stream error: $e');
    }));
  }

  /// 兼容旧调用：异步初始化；需要确保监听就绪的启动路径请直接 await [initAsync]。
  static void init() {
    unawaited(initAsync());
  }

  /// 测试/热重启退订入口。
  static void dispose() {
    _generation++;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    _inited = false;
    _playerAttached = false;
    _interruptedWhilePlaying = false;
    _pausedByUserDuringInterruption = false;
    _interruptionStartedAt = null;
    _lastInterruptionDuration = null;
    _lastInterruptionEndedAt = null;
    _dialogShowing = false;
    _pausedByRouteLossAt = null;
    _wasPlaying = false;
    lastUserPauseAt = null;
    lastUserPlayAt = null;
    pausedAtCompleted = false;
  }

  /// 蓝牙/耳机断开又重新连上时，问一声要不要接着听。
  ///
  /// 只在「刚才确实是因为拔/断开停的、且在 10 分钟内」才弹窗，免得早上进车里
  /// 弹昨晚停的那本。后台不弹（锁屏时没有可点的界面）。
  static Future<void> _maybeOfferResume() async {
    if (AppLifecycle.backgrounded || _dialogShowing) return;
    final markedAt = _pausedByRouteLossAt;
    if (markedAt == null || DateTime.now().difference(markedAt) > const Duration(minutes: 10)) return;
    if (player.playing || !hasLoadedSource) return;
    _dialogShowing = true;
    try {
      final resume = await Get.dialog<bool>(
        AlertDialog(
          content: Text('webdav.bt_resume'.tr()),
          actions: [
            TextButton(onPressed: () => Get.back<bool>(result: false), child: Text('webdav.cancel'.tr())),
            TextButton(
              onPressed: () => Get.back<bool>(result: true),
              child: Text('webdav.bt_resume_go'.tr()),
            ),
          ],
        ),
      );
      if (resume == true) {
        // 用户在弹窗里明确点了「继续播放」= 用户播放意图。
        noteUserPlay();
        final pauseAtStart = lastUserPauseAt;
        unawaited(PlayerUtils.ensureAudibleAfterSkip(
          shouldAbort: () => lastUserPauseAt != pauseAtStart || !hasLoadedSource,
        ));
      }
    } finally {
      _dialogShowing = false;
      _pausedByRouteLossAt = null;
    }
  }
}
