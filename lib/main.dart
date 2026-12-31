import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:echoread/tag.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_http.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/webdav/webdav_audio_scan.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_silence_skipper.dart';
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
import 'package:audio_session/audio_session.dart';
import 'package:get/get.dart' hide Trans;
import 'package:echoread/business/player/echo_audio_handler.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/player/playback_router.dart';
import 'package:echoread/business/player/audio_source_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:just_audio/just_audio.dart';
import 'package:echoread/business/events/play_button_state.dart';
import 'package:echoread/business/widgets/foot_header/music_header.dart';

EventBus eventBus = EventBus();
final player = AudioPlayer();
var playStatus = PlayButtonState.none;
final navigatorKey = GlobalKey<NavigatorState>();

/// Siri / 快捷指令入口（iOS AppIntents 通过原生 channel 转过来）。
const _intentsChannel = MethodChannel('echoread/intents');

/// Siri「播放」到达时队列还没装载（冷启竞态：启动恢复还在走网络）：
/// 挂待播标志，恢复完成后自动补播。
bool _pendingPlayIntent = false;

/// 启动恢复流程是否还在进行：只有在这段时间里到达的「播放」意图才值得挂起
/// 等恢复完成补播；恢复已结束仍没队列（没书记录/恢复失败）时再挂起就永远
/// 没人消费，静态标志会残留到下次冷启造成「没点播放却自己开播」。
bool _launchRestoring = true;

/// Siri / 快捷指令 / 蓝牙自动化共用的统一入口。
///
/// 「播放」「暂停」是幂等操作：播放只负责让它响——正在播时是空操作，**绝不暂停**；
/// 暂停只负责停——已暂停时是空操作，**绝不开播**。蓝牙连接自动化绑的就是这两个
/// 独立意图（旧版把播放/暂停/继续听全绑到按状态翻转的 playpause 上，正在播时执行
/// 「EchoRead 播放」反而会暂停）。playpause 保留给锁屏/耳机线控那类真正的切换语义。
Future<void> handleAppIntent(String method) async {
  await handleAppIntentConfirmed(method);
}

/// 与 [handleAppIntent] 相同的分发逻辑，但返回这次意图是否真的处理成功：
/// iOS AppIntents（AppIntents.swift）等这个结果再向系统反馈成功/失败，
/// 不再在 Flutter 还没处理完时就报成功。未知指令返回 false；
/// 被更新的用户意图取代不算失败。
Future<bool> handleAppIntentConfirmed(String method) async {
  switch (method) {
    case 'play':
      WebDavPlayback.noteUserPlay();
      if (player.processingState == ProcessingState.completed) {
        // 播到末尾：按既定规则回卷重播（按当前音源路由，百度队列不能固定
        // seek 到第 1 集；内部自带 pause+play 与暂停/定时让位守卫）。
        await PlaybackRouter.replayCurrent();
        return true;
      }
      // 冷启窗口队列还没装载（Siri 把 App 拉起，启动恢复还在走网络）：
      // startPlayback 在空队列上是空操作。挂「待播」，启动恢复完成后补播。
      if (player.sequenceState.sequence.isEmpty && _launchRestoring) {
        _pendingPlayIntent = true;
        return true;
      }
      // 出声验收 + 失败重试（见 PlayerUtils.playWithVerify）：手点播放不能
      // 因为音频会话激活失败静默停在暂停态。
      final playToken = PlaybackController.intent;
      final played = await PlayerUtils.playWithVerify();
      // 验收期间用户又切集/暂停：本次意图已被更新，不算失败。
      return played || !PlaybackController.isCurrentIntent(playToken);
    case 'pause':
      // 用户明确按停：即使此刻不在 playing（装载/重载/缓冲中），也要记下暂停
      // 意图并撤掉挂起的「待播」，否则恢复/重载完成会自动补播——按了暂停却响起来。
      _pendingPlayIntent = false;
      WebDavPlayback.noteUserPause();
      if (player.playing || player.processingState != ProcessingState.idle) {
        return await PlayerUtils.pauseWithResult();
      }
      return true;
    case 'playpause':
      if (player.processingState == ProcessingState.completed) {
        // 播到末尾：completed 时 play() 是空操作，回卷到当前集开头重播。
        WebDavPlayback.noteUserPlay();
        await PlaybackRouter.replayCurrent();
        return true;
      }
      if (player.playing) {
        _pendingPlayIntent = false;
        WebDavPlayback.noteUserPause();
        return await PlayerUtils.pauseWithResult();
      }
      WebDavPlayback.noteUserPlay();
      final toggleToken = PlaybackController.intent;
      final resumed = await PlayerUtils.playWithVerify();
      return resumed || !PlaybackController.isCurrentIntent(toggleToken);
    case 'next':
      // ❗不信 player.hasNext：completed（Siri 最常介入的时刻）上它经常给
      // false，next() 变空操作后 ensureAudible 反而重播当前集。统一走
      // skipEpisode——内部用 _files 下标 seekTo，completed/idle 边界都稳。
      return await PlaybackRouter.next();
    case 'prev':
      return await PlaybackRouter.previous();
    default:
      return false;
  }
}

/// 冷启恢复完成后补一次挂起的「播放」意图：进入恢复时 `autoPlay` 已经按值取走，
/// 恢复期间（列目录/等网络那几秒）才到的 Siri 播放如果只靠入口那次取值就会落空。
/// 队列已装载就开播；仍然没有可播队列（恢复失败/没书记录）则丢弃意图，避免残留
/// 标志污染后续启动恢复。
void _startPendingPlayIntent() {
  if (!_pendingPlayIntent) return;
  _pendingPlayIntent = false;
  if (player.sequenceState.sequence.isEmpty) return;
  // 恢复期间来电抢占：先别起播，通话结束后由 AudioRouteGuard 按中断逻辑决定。
  if (AudioRouteGuard.isInterrupted) return;
  if (player.processingState == ProcessingState.completed) {
    // 上次停在末尾（听完的书）：Siri「播放」语义与普通入口一致——回卷重播。
    unawaited(PlaybackRouter.replayCurrent());
    return;
  }
  unawaited(PlayerUtils.playWithVerify());
}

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
  // 全局错误兜底：Flutter 框架异常和未捕获的异步异常都写入日志系统，
  // 线上白屏/无声退出时至少留下可排查的堆栈；日志本身失败不能再抛。
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    try {
      LogUtils.loge(TAG.APP, 'FlutterError: ${details.exceptionAsString()}\n${details.stack ?? ''}');
    } catch (_) {}
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    try {
      LogUtils.loge(TAG.APP, 'Uncaught error: $error\n$stack');
    } catch (_) {}
    return true;
  };
  await EasyLocalization.ensureInitialized();
  eventBus = EventBus();
  WebDavCacheManager.bindEventBus(eventBus);
  BaiduCacheManager.bindEventBus(eventBus);
  // iOS 音频会话必须在首次 play()（just_audio 内部只调 setActive(true)、从不改
  // 类别）之前配成 .playback：iOS 默认类别是 soloAmbient（会被机身静音拨片静音、
  // 锁屏后台不保活）。若等首拍 applyVoiceEnhance 才切类别，开播头一两秒拨静音键
  // 没声、立刻锁屏可能断播。configure 只改类别不 setActive，不会抢停别的 App。
  try {
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
  } catch (e) {
    LogUtils.loge(TAG.PLAYER, 'audio session configure failed: $e');
  }
  // 中断/路由监听必须抢在 just_audio 自己的监听器之前挂上：AudioPlayer 构造时
  // （下面 AudioService.init 里）just_audio 会订阅同一个中断流，收到 begin 后在
  // 首个 await 之前就把 playing 置回 false。后订阅的 AudioRouteGuard 读到的
  // playing 恒为 false，「中断前正在播」永远记不上——中断结束不续播、拔耳机也
  // 不记时间戳。这一步只订阅事件流，不碰 player。
  await WebDavPlayback.watchInterruptions();
  // 必须先于第一次访问 [player]。后台播放和锁屏控制是在 AudioPlayer 构造时挂上去的，
  // 顺序反了播放器就只剩前台播放。
  await AudioService.init(
    builder: () => EchoAudioHandler(player: player, onCommand: handleAppIntent),
    config: EchoAudioHandler.config(),
  );
  // 耳机/车载蓝牙断开又重连时弹「继续播放」。
  // 百度队列断网放弃后的等网自动续播（WebDAV 有 _resumeWhenOnline 同款）。
  BaiduPlayback.init();
  WebDavPlayback.watchBtResume();

  SPUtils.prefs = await SharedPreferences.getInstance();
  // 凭据的安全存储先就绪，再把老版本明文写在配置里的 WebDAV 密码搬进去删掉。
  await SecureStore.init();
  // 卸载重装后 iOS Keychain 里的百度令牌还在：全新安装（本地偏好为空）时清掉，
  // 避免「删了 App 重装仍自动登录」。必须在任何 SP 写入/令牌迁移之前。
  await BaiduStore.clearStaleTokensOnFreshInstall();
  // 旧版百度 access_token 明文在 SP：先搬进 Keychain 并删除明文。
  await BaiduStore.migrateLegacyAccessToken();
  // 百度网盘 API 的 HTTP 实现注入（异常消息不带 query，防令牌进日志）。
  BaiduHttp.init();
  // 百度播放的自动缓存（预取接下来 3 集）：建目录 + 挂换集监听推进窗口。
  // 必须 await：随后的冷启恢复（尤其离线缓存子集）会读缓存清单，
  // 否则 `_base` 未就绪会把已有缓存当空，甚至清掉「上次在听」。
  await BaiduCacheManager.instance.init(player);
  // 错误/警告镜像到本地文件（插件日志只有内存缓冲，进程死了什么都没有）。
  unawaited(LogUtils.initFileSink());
  await WebDavStore.migrateLegacyPassword();
  AppTheme.initFromPrefs();
  await WebDavNetwork.init();
  // 静音段表的缓存目录必须在任何扫描/读取之前就绪：漏了这一步，扫描结果
  // 不落盘，每个节拍都读不到表，静音跳过/响度均衡会整个失效。
  await WebDavAudioScan.init();
  // 低电量模式感知：后台批量网络活动（自动缓存/更新检查/体检）据此让路。
  unawaited(WebDavEnergySaver.init());
  // 暂停播放后自动把进度备份到书库根目录（一天最多一次）。
  WebDavProgressBackup.init(player);
  // 静音跳过 + 响度均衡：挂全局 1 秒节拍，每书开关在「跳过片头片尾」面板里。
  WebDavSilenceSkipper.init(player);
  // 要在 prefs 就绪之后，否则读到的永远是默认倍速。
  unawaited(PlayerUtils.setSpeed(SPUtils.getPlaySpeed()));

  // Siri / 快捷指令：原生 AppIntents 转过来的播放控制。
  // ❗必须放在 prefs / 安全存储 / 缓存初始化之后：冷启瞬间到达的意图会走
  // handleAppIntent → noteUserPlay/noteUserPause/PlaybackRouter，早于 prefs
  // 就绪时读到的设置/缓存都是空的或 null。平台通道消息在 handler 注册前由
  // Flutter 缓冲，注册后补投，不会丢。
  // 返回值会通过 method channel 回给 AppIntents.swift：true = 已处理，
  // false/抛错 = 未处理（Siri 据此反馈成功/失败），未知指令明确回 false。
  // 异常仍要兜住并落盘日志，但必须转成 PlatformException 回给原生，不能静默吞掉。
  _intentsChannel.setMethodCallHandler((call) async {
    try {
      final handled = await handleAppIntentConfirmed(call.method);
      if (!handled) {
        throw PlatformException(
          code: 'intent_not_handled',
          message: 'unsupported intent: ${call.method}',
        );
      }
      return true;
    } on PlatformException {
      rethrow;
    } catch (e) {
      LogUtils.loge(TAG.PLAYER, 'app intent ${call.method} failed: $e');
      throw PlatformException(code: 'intent_failed', message: '${call.method} failed: $e');
    }
  });

  /**
   * 监听播放进度
   *
   * 这一路只干「跳片头片尾 + 落盘 + （前台时）广播给界面」，1 秒一个节拍就够
   * （锁屏听书时 200ms 一个节拍是纯耗电）；播放页的进度条用自己的
   * player.positionStream，平滑度不受影响。
   */
  WebDavPositionTicker.ensure(player, onTick: (position) {
    try {
      // 收听统计按「书 + 集」分段：自动连播换集时 playerState 不一定发新事件，
      // 每秒确认一次当前段，避免新一集的时长记到上一集头上（同一段只是空操作）。
      final buffering = player.processingState == ProcessingState.loading ||
          player.processingState == ProcessingState.buffering;
      WebDavListenLog.onPlayerState(
        player.playing,
        PlayerUtils.getCurrentMediaItem(),
        buffering: buffering,
      );
      // 进度落盘 / 自动预取 / 片头片尾跳过统一由音源注册表分发，不再在 main 手写源分支。
      AudioSourceProviders.handlePositionTick(position);
    } catch (e) {
      LogUtils.loge(TAG.PLAYER, 'position tick failed: $e');
    }
  });
  // 暂停→恢复回退已统一收口到 AudioSourceProviders.trackState（共享 ResumeRewindTracker）。
  bool notificationPermissionAsked = false;
  player.playerStateStream.listen((state) {
    LogUtils.log(TAG.PLAYER_STATUS, "播放状态变更为：${player.playerState}");
    // Android 13+ 首次开播时申请通知权限：保证通知栏媒体卡片（播放/暂停/切集按钮）
    // 能显示在通知抽屉里。只问一次，不阻塞播放；通道不存在（测试/其它平台）静默跳过。
    if (!notificationPermissionAsked &&
        state.playing &&
        state.processingState != ProcessingState.completed) {
      notificationPermissionAsked = true;
      if (Platform.isAndroid) {
        unawaited(const MethodChannel('echoread/notifications')
            .invokeMethod<void>('requestPermission')
            .catchError((Object _) {}));
      }
    }
    // 各音源统一分发：暂停即落盘、恢复播放时按需回退（WebDAV 在自身 trackState 内
    // 完成，非 WebDAV 由注册表内的 ResumeRewindCoordinator 完成，只回退一次）、整本播完记「听完」
    AudioSourceProviders.trackState(state);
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
    // 各音源依次尝试接管（WebDAV：断网等网/偶发出错重载；百度：dlink 过期/断流
    // 重新装队列续播）。任一能处理的就不弹提示。
    if (AudioSourceProviders.handleError(error)) return;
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
    // 缓存格式代数升级 → 清旧格式缓存（必须在恢复/预取之前）。
    await BaiduCacheManager.instance.invalidateOnSchemaChange();
    await WebDavCacheManager.invalidateOnSchemaChange();
    // 最后听的是百度书：走百度冷启恢复（WebDAV 的 lastPlaying 已在百度开播
    // 时被互斥清掉，这里不分流的话会错播上一本 WebDAV 书）。
    if (BaiduPlayback.hasLastPlaying) {
      final outcome = await BaiduPlayback.resumeLastOnLaunchDetailed(
        autoPlay: WebDavPrefs.resumeOnLaunch || _pendingPlayIntent,
      );
      if (outcome == BaiduResumeOutcome.resumed) {
        _startPendingPlayIntent();
        return;
      }
      // 只有记录本身无效（缺失/损坏/无有效条目）才清理，继续按 WebDAV 记录
      // 恢复，别让一条坏记录把启动恢复整段挡掉。离线无缓存 / 被其它源占用 /
      // 装载失败都属于「暂时恢复不了」，必须保留 lastPlaying，等回网后继续听。
      if (outcome == BaiduResumeOutcome.invalid) {
        BaiduPlayback.clearLastPlaying();
      } else {
        LogUtils.log(TAG.PLAYER, 'baidu cold-start resume skipped: ${outcome.name}');
      }
    }
    final lastBookPath = WebDavStore.loadLastPlaying()?['bookPath'];
    final scope = WebDavStore.currentScopeKey;
    await WebDavPlayback.resumeLastOnLaunch(autoPlay: WebDavPrefs.resumeOnLaunch || _pendingPlayIntent);
    // 恢复期间（列目录/等网络那几秒）才到的 Siri「播放」：autoPlay 在进入恢复时
    // 已经按值取走，这里补一次，别让冷启意图落空。
    _startPendingPlayIntent();
    await WebDavCacheManager.cleanupFinishedIfEnabled(
      exceptBookPath: lastBookPath,
      exceptScopeKey: scope.isEmpty ? null : scope,
      launch: true,
    );
    // 用户设了缓存上限时，启动顺手把超出的旧缓存淘汰掉（0=不限，直接返回）。
    await WebDavCacheManager.enforceCacheLimit();
  } catch (e) {
    LogUtils.loge(TAG.PLAYER, 'prepare on launch failed: $e');
  } finally {
    // 启动恢复流程结束：未被消费的「待播」意图不能留到下次启动——静态标志
    // 残留会让下一次冷启「没点播放却自己开播」。
    _launchRestoring = false;
    _pendingPlayIntent = false;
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
        // preventDuplicates：通知连点会叠多层播放页，返回要连按好几次。
        Get.to<void>(() => const Player(), preventDuplicates: true);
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
      unawaited(AudioSourceProviders.flushAll());
      unawaited(LogUtils.flush());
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
