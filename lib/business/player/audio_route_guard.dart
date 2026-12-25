import 'dart:async';
import 'dart:io' show Platform;

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:audio_session/audio_session.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart' show AlertDialog, Text, TextButton;
import 'package:get/get.dart' hide Trans;

import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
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

  /// 用户最后一次「主动暂停/主动播放」的时间：自动恢复（百度错误退避、
  /// 中断续播、蓝牙重连）靠它判断用户是否已经改变了意图。
  static DateTime? lastUserPauseAt;
  static DateTime? lastUserPlayAt;
  static bool _dialogShowing = false;
  static DateTime? _pausedByRouteLossAt;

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
    lastUserPauseAt = DateTime.now();
  }

  /// 用户主动发起播放：恢复「中断结束后可自动续播」的资格。
  static void noteUserPlay() {
    _pausedByUserDuringInterruption = false;
    lastUserPlayAt = DateTime.now();
  }

  /// App 启动时调一次；可安全重复调用。
  static void init() {
    if (_inited) return;
    _inited = true;
    final generation = ++_generation;
    bool stale() => generation != _generation;
    try {
      unawaited(AudioSession.instance.then((session) {
        if (stale()) return;
        // 被电话/其它 App 抢占时记标记，对方让出会话（退出/播完）时接着播。
        // just_audio 只对带 shouldResume 的 pause 型自动续播；「另一个音频 App
        // 被杀掉」这种结束往往不带 shouldResume，它就不处理——这里补上。
        _subs.add(session.interruptionEventStream.listen((event) {
          if (event.begin) {
            _pausedByUserDuringInterruption = false;
            if (player.playing) _interruptedWhilePlaying = true;
            return;
          }
          final shouldResume = _interruptedWhilePlaying && !player.playing && !_pausedByUserDuringInterruption;
          _interruptedWhilePlaying = false;
          if (shouldResume && hasLoadedSource) {
            LogUtils.log('PLAYER', 'interruption ended, resume playback');
            PlayerUtils.startPlayback();
          }
        }, onError: (Object e) {
          // 流本身出错不能炸到 zone（表现为电话结束后不再自动续播）。
          LogUtils.loge('PLAYER', 'interruption stream error: $e');
        }));
        // 拔耳机/蓝牙断开那一刻系统自己会暂停，这里只记时间戳。
        _subs.add(session.becomingNoisyEventStream.listen((_) {
          if (player.playing) _pausedByRouteLossAt = DateTime.now();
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
      }).catchError((Object e) {
        // AudioSession.instance 本身挂了：重置标记，下次调用允许重试。
        if (!stale()) _inited = false;
        LogUtils.loge('PLAYER', 'audio route guard init failed: $e');
      }));
    } catch (e) {
      _inited = false;
      LogUtils.loge('PLAYER', 'audio route guard subscribe failed: $e');
    }
  }

  /// 测试/热重启退订入口。
  static void dispose() {
    _generation++;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    _inited = false;
    _interruptedWhilePlaying = false;
    _pausedByUserDuringInterruption = false;
    _dialogShowing = false;
    _pausedByRouteLossAt = null;
    lastUserPauseAt = null;
    lastUserPlayAt = null;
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
      if (resume == true) PlayerUtils.startPlayback();
    } finally {
      _dialogShowing = false;
      _pausedByRouteLossAt = null;
    }
  }
}
