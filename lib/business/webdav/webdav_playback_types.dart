part of 'webdav_playback.dart';

/// 一次载入请求的结果。
enum WebDavPlayResult {
  /// 载入成功。
  ok,

  /// 载入失败（断网、服务器出错、文件播不了）。
  failed,

  /// 被后来的请求顶掉了（用户又选了别的书），界面不用提示。
  superseded,
}

/// 当前播放到哪儿了（书、文件相对路径、文件内秒数）。
typedef WebDavPlayPoint = ({
  String scopeKey,
  String bookPath,
  String bookName,
  String filePath,
  int index,
  double position,
});

/// 全 App 唯一的一条「1 秒播放位置节拍」。
///
/// main() 用 [ensure] 注册自己的处理逻辑（跳片头片尾、落盘、界面广播）；
/// 睡眠定时的「按章停」等只需要节拍的模块订阅 [ticks]——不要再各自
/// `createPositionStream`，否则锁屏时会多出一条每秒唤醒的流。
class WebDavPositionTicker {
  WebDavPositionTicker._();

  static StreamController<Duration>? _controller;
  static StreamSubscription<Duration>? _sub;
  static AudioPlayer? _player;
  static void Function(Duration)? _handler;

  /// 每秒一拍的位置流（有订阅者时才广播）。
  static Stream<Duration> get ticks => (_controller ??= StreamController<Duration>.broadcast()).stream;

  /// main() 里调一次；睡眠定时在测试/无 main 场景下也会幂等兜底调用。
  /// 同一个 player 不会重复建流；换 player（测试重开）时自动换绑。
  static void ensure(AudioPlayer player, {void Function(Duration)? onTick}) {
    if (onTick != null) _handler = onTick;
    if (identical(_player, player) && _sub != null) return;
    _sub?.cancel();
    _player = player;
    _sub = player
        .createPositionStream(steps: 1, minPeriod: const Duration(seconds: 1), maxPeriod: const Duration(seconds: 1))
        .listen((position) {
      _handler?.call(position);
      final controller = _controller;
      if (controller != null && controller.hasListener) controller.add(position);
    });
  }

  @visibleForTesting
  static void resetForTesting() {
    _sub?.cancel();
    _sub = null;
    _player = null;
    _handler = null;
    _controller?.close();
    _controller = null;
  }
}

/// 正在播放的这一集的 WebDAV 上下文，供界面读取。
class WebDavNowPlaying {
  final String bookPath;
  final String bookName;
  final int fileIndex;
  final int fileCount;

  /// 当前文件相对书目录的路径（多碟的书是 `CD2/03.mp3`）。
  final String filePath;

  /// 队列只是已缓存的子集（离线时的兜底），联网后会自动换成完整队列。
  final bool partial;

  /// 封面地址，没有封面时为空串。
  final String coverUrl;

  /// 封面在 WebDAV 上，取图时要带认证头。
  final bool coverNeedsAuth;

  /// 当前队列所属书库（服务器/根路径/账号）的隔离键；旧数据可能为空。
  final String scopeKey;

  const WebDavNowPlaying({
    required this.bookPath,
    required this.bookName,
    required this.fileIndex,
    required this.fileCount,
    required this.filePath,
    required this.partial,
    required this.coverUrl,
    required this.coverNeedsAuth,
    this.scopeKey = '',
  });

  /// 这本书的身份：书库 + 路径（旧数据 scope 为空）。
  BookIdentity get identity => BookIdentity(scopeKey: scopeKey, bookPath: bookPath);
}

