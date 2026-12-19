import 'dart:async';

import 'package:echoread/TAG.dart';
import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/app_locale.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/widgets/foot_header/music_footer.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:easy_refresh/easy_refresh.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_awesome_logger/flutter_awesome_logger.dart';
import 'package:audio_service/audio_service.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio_background/just_audio_background.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:just_audio/just_audio.dart';
import 'business/widgets/animated_play_button.dart';
import 'business/widgets/foot_header/music_header.dart';

EventBus eventBus = EventBus();
final player = AudioPlayer();
var playStatus = PlayButtonState.none;
final navigatorKey = GlobalKey<NavigatorState>();

/// Siri / 快捷指令入口（iOS AppIntents 通过原生 channel 转过来）。
const _intentsChannel = MethodChannel('echoread/intents');

/// 睡前自动睡眠定时：开始播放时如果处在设定时段内（支持跨午夜），且没有别的
/// 定时器在跑，就自动开一个。
void _maybeAutoSleepTimer() {
  try {
    if (!WebDavPrefs.autoSleepTimer) return;
    if (WebDavSleepTimer.isActive) return;
    if (WebDavPrefs.isWithinAutoSleepWindow(DateTime.now())) {
      WebDavSleepTimer.start(Duration(minutes: WebDavPrefs.autoSleepMinutes));
      LogUtils.log(TAG.PLAYER, 'auto sleep timer armed: ${WebDavPrefs.autoSleepMinutes}min');
    }
  } catch (e) {
    LogUtils.loge(TAG.PLAYER, 'auto sleep timer check failed: $e');
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await EasyLocalization.ensureInitialized();
  eventBus = EventBus();
  WebDavCacheManager.bindEventBus(eventBus);
  // 必须先于第一次访问 [player]。后台播放和锁屏控制是在 AudioPlayer 构造时挂上去的，
  // 顺序反了播放器就只剩前台播放。
  await JustAudioBackground.init(androidNotificationChannelId: 'com.echoread.listener', androidNotificationChannelName: 'Audio playback', androidNotificationOngoing: true);
  // 耳机/车载蓝牙断开又重连时弹「继续播放」。
  WebDavPlayback.watchBtResume();
  WebDavPlayback.watchInterruptions();

  // Siri / 快捷指令：原生 AppIntents 转过来的播放控制。
  _intentsChannel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'playpause':
        if (player.processingState == ProcessingState.completed) {
          // 播到末尾：completed 时 play() 是空操作，回卷到开头重播。
          WebDavPlayback.noteUserPlay();
          unawaited(WebDavPlayback.replayFromStart());
        } else if (player.playing) {
          WebDavPlayback.noteUserPause();
          await PlayerUtils.pause();
        } else {
          WebDavPlayback.noteUserPlay();
          PlayerUtils.startPlayback();
        }
      case 'next':
        if (player.hasNext) await PlayerUtils.next();
      case 'prev':
        if (player.hasPrevious) await PlayerUtils.previous();
    }
    return null;
  });

  SPUtils.prefs = await SharedPreferences.getInstance();
  // 凭据的安全存储先就绪，再把老版本明文写在配置里的 WebDAV 密码搬进去删掉。
  await SecureStore.init();
  await WebDavStore.migrateLegacyPassword();
  AppTheme.initFromPrefs();
  await WebDavNetwork.init();
  // 低电量模式感知：后台批量网络活动（自动缓存/更新检查/体检）据此让路。
  unawaited(WebDavEnergySaver.init());
  // 暂停播放后自动把进度备份到书库根目录（一天最多一次）。
  WebDavProgressBackup.init(player);
  // 要在 prefs 就绪之后，否则读到的永远是默认倍速。
  unawaited(PlayerUtils.setSpeed(SPUtils.getPlaySpeed()));

  /**
   * 监听播放进度
   *
   * 这一路只干「跳片头片尾 + 落盘 + （前台时）广播给界面」，1 秒一个节拍就够
   * （锁屏听书时 200ms 一个节拍是纯耗电）；播放页的进度条用自己的
   * player.positionStream，平滑度不受影响。
   */
  player.createPositionStream(steps: 1, minPeriod: const Duration(seconds: 1), maxPeriod: const Duration(seconds: 1)).listen((position) {
    try {
      var map = PlayerUtils.getCurrentExtraMap();
      if (map != null) {
        // 跳过片头片尾：按每本书的设置自动跳。
        WebDavPlayback.maybeAutoSkip(map, position);
        // 进度落盘 + （前台时）广播给界面。
        WebDavPlayback.handlePositionTick(map, position);
      }
    } catch (e) {
      LogUtils.loge(TAG.PLAYER, 'position tick failed: $e');
    }
  });
  player.playerStateStream.listen((state) {
    LogUtils.log(TAG.PLAYER_STATUS, "播放状态变更为：${player.playerState}");
    // WebDAV 源：暂停即落盘、恢复播放时按需回退、整本播完记「听完」
    WebDavPlayback.trackState(state);
    // just_audio 播完后 playing 仍为 true：completed 要按「播完」而不是「在播」显示，
    // 否则播放键会停在暂停图标上，点一下只是 pause，永远不会重播。
    if (state.playing && state.processingState != ProcessingState.completed) {
      playStatus = PlayButtonState.playing;
      _maybeAutoSleepTimer();
    } else {
      switch (state.processingState) {
        case ProcessingState.idle:
          playStatus = PlayButtonState.none;
          break;
        case ProcessingState.loading:
          playStatus = PlayButtonState.loading;
          break;
        case ProcessingState.buffering:
          playStatus = PlayButtonState.loading;
          break;
        case ProcessingState.ready:
          playStatus = PlayButtonState.paused;
          break;
        case ProcessingState.completed:
          playStatus = PlayButtonState.none;
          break;
      }
    }
    eventBus.fire(PlayStatusEvent(state: playStatus));
  });
  // 加载/播放出错（401、断网、格式不支持）不能只停在转圈，要让界面知道。
  player.errorStream.listen((error) {
    LogUtils.loge(TAG.PLAYER, '播放出错 code=${error.code} index=${error.index}: ${error.message}');
    // WebDAV 的书：先自动恢复（断网等网络回来、偶发出错重新载入）。能处理的就不弹提示。
    if (WebDavPlayback.handleError(error)) return;
    eventBus.fire(PlayErrorEvent(error.message ?? ''));
  });
  WebDavSleepTimer.init(player);

  EasyRefresh.defaultHeaderBuilder = () => MusicHeader();
  EasyRefresh.defaultFooterBuilder = () => MusicFooter();

  // 把上次在听的书载入播放器（播不播看设置），然后清掉已听完的缓存。
  // 顺序不能反：清缓存要等网络、要扫目录，先做的话续播会被拖慢；而清理本来就
  // 跳过当前这本，晚一点做没有影响。
  unawaited(Future.microtask(_prepareWebDavOnLaunch));

  runApp(
    EasyLocalization(
      supportedLocales: AppLocale.supported,
      path: 'assets/translations',
      fallbackLocale: AppLocale.enUS,
      startLocale: _resolveStartLocale(),
      saveLocale: true,
      child: const MyApp(),
    ),
  );
}

Locale _resolveStartLocale() {
  final tag = SPUtils.getAppLanguage();
  if (tag == null || tag.isEmpty) {
    return AppLocale.fromPlatform();
  }
  final parsed = AppLocale.fromTag(tag);
  if (parsed != null && AppLocale.isSupportedLocale(parsed)) {
    return parsed;
  }
  return AppLocale.fromPlatform();
}

/// 启动序：恢复上次在听的书（播不播看设置），然后清掉已听完的缓存。
Future<void> _prepareWebDavOnLaunch() async {
  try {
    final lastBookPath = WebDavStore.loadLastPlaying()?['bookPath'];
    final scope = WebDavStore.currentScopeKey;
    await WebDavPlayback.resumeLastOnLaunch(autoPlay: WebDavPrefs.resumeOnLaunch);
    await WebDavCacheManager.cleanupFinishedIfEnabled(
      exceptBookPath: lastBookPath,
      exceptScopeKey: scope.isEmpty ? null : scope,
      launch: true,
    );
    // 用户设了缓存上限时，启动顺手把超出的旧缓存淘汰掉（0=不限，直接返回）。
    await WebDavCacheManager.enforceCacheLimit();
  } catch (e) {
    LogUtils.loge(TAG.PLAYER, 'prepare on launch failed: $e');
  }
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  StreamSubscription<bool>? _notificationClickSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 手动缓存因空间不足被暂停：给一次可见提示（自动缓存只记日志，避免打扰）。
    WebDavCacheManager.onStorageLow = () {
      final ctx = navigatorKey.currentContext;
      if (ctx != null) ToastUtils.showError(ctx, 'webdav.storage_low'.tr());
    };
    _notificationClickSub = AudioService.notificationClicked.listen((clicked) {
      if (!clicked) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        Get.to(() => const Player());
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _notificationClickSub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 前台/后台标记：后台时界面类的定时工作（进度广播、书架刷新）会自己停。
    AppLifecycle.update(state);
    // 退到后台、被系统回收之前把没落盘的进度补上：进度平时 5 秒存一次，
    // 被杀掉时最多丢 5 秒；这里补一下，就只丢最后一瞬间。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      unawaited(WebDavPlayback.flush());
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep a single stable [GetMaterialApp] / Navigator: wrapping the whole app in
    // [ValueListenableBuilder] and rebuilding [GetMaterialApp] on theme changes can
    // duplicate overlay GlobalKeys ([_OverlayEntryWidgetState]). Apply seed color
    // updates via [builder] + nested [Theme] instead. 深色模式走同一条路：只换嵌套的
    // Theme，不重建 GetMaterialApp。
    return FlutterAwesomeLogger(
      enabled: false,
      child: GetMaterialApp(
        title: 'EchoRead',
        navigatorKey: navigatorKey,
        localizationsDelegates: context.localizationDelegates,
        supportedLocales: context.supportedLocales,
        locale: context.locale,
        theme: AppTheme.buildTheme(AppTheme.currentColor.value),
        builder: (context, child) {
          return ValueListenableBuilder<Color>(
            valueListenable: AppTheme.currentColor,
            builder: (context, seedColor, _) {
              return ValueListenableBuilder<bool>(
                valueListenable: AppTheme.isDarkMode,
                builder: (context, dark, _) {
                  // 状态栏/系统导航栏图标明暗随主题切换：深色浅图标、浅色深图标。
                  final overlay = dark
                      ? const SystemUiOverlayStyle(
                          statusBarColor: Colors.transparent,
                          statusBarIconBrightness: Brightness.light,
                          statusBarBrightness: Brightness.dark,
                          systemNavigationBarColor: AppTheme.darkBackground,
                          systemNavigationBarIconBrightness: Brightness.light,
                          systemNavigationBarDividerColor: Colors.transparent,
                        )
                      : const SystemUiOverlayStyle(
                          statusBarColor: Colors.transparent,
                          statusBarIconBrightness: Brightness.dark,
                          statusBarBrightness: Brightness.light,
                          systemNavigationBarColor: AppTheme.lightBackground,
                          systemNavigationBarIconBrightness: Brightness.dark,
                          systemNavigationBarDividerColor: Colors.transparent,
                        );
                  return AnnotatedRegion<SystemUiOverlayStyle>(
                    value: overlay,
                    child: Theme(
                      data: dark ? AppTheme.buildDarkTheme(seedColor) : AppTheme.buildTheme(seedColor),
                      child: child ?? const SizedBox.shrink(),
                    ),
                  );
                },
              );
            },
          );
        },
        home: const WebDavHomeGate(),
      ),
    );
  }
}
