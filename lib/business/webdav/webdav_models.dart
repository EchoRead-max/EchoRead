/// WebDAV href 路径工具。
///
/// 服务器返回的 href 形态不一：绝对 URL 或相对路径、百分号编码或原始 UTF-8、
/// 带或不带末尾斜杠。这里统一成「已解码、以 / 开头、除根以外不带末尾斜杠」的
/// 规范形式，App 内部只流转这种形式，发请求时再由 [WebDavConfig.uriFor] 编码。
class WebDavHref {
  WebDavHref._();

  static final RegExp _origin = RegExp(r'^https?://[^/]+', caseSensitive: false);

  /// 把任意形态的 href 规范化。根目录返回 `/`。
  ///
  /// `.` / `..` 段（包括百分号编码的 `%2e%2e`、编码斜杠拆出来的）一律丢弃：
  /// 服务器返回的 href 不能把请求带出配置的根路径。
  static String normalize(String raw) {
    final withoutOrigin = raw.trim().replaceFirst(_origin, '');
    final segments = <String>[];
    for (final rawSegment in withoutOrigin.split('/')) {
      if (rawSegment.isEmpty) continue;
      final decoded = decodeSegment(rawSegment);
      // 解码后可能带出 `/`（%2F）：再拆一次，逐段校验，别让一段里藏两级路径。
      for (final part in decoded.split('/')) {
        if (part.isEmpty || part == '.' || part == '..') continue;
        // NUL 在路径里没有意义，留着会污染落盘文件名和 URL。
        if (part.contains('\x00')) continue;
        segments.add(part);
      }
    }
    if (segments.isEmpty) return '/';
    return '/${segments.join('/')}';
  }

  /// 解码一段路径。服务器返回了未转义的 `%` 等非法转义时按原文返回，不让一个
  /// 文件名拖垮整个目录的解析。
  static String decodeSegment(String segment) {
    if (!segment.contains('%')) return segment;
    try {
      return Uri.decodeComponent(segment);
    } on FormatException {
      return segment;
    } on ArgumentError {
      return segment;
    }
  }

  static List<String> split(String path) =>
      path.split('/').where((s) => s.isNotEmpty).toList();

  static String nameOf(String path) {
    final parts = split(path);
    return parts.isEmpty ? '/' : parts.last;
  }
}

/// 一本书的唯一身份：书库隔离键（服务器/根路径/账号）+ 书路径。
///
/// 两台服务器可以存在完全相同的书路径，只比 [bookPath] 会把两本不同的书当成
/// 同一本（串队列、串进度、串封面、串统计）。所有「当前播放的是不是这本书」
/// 的判断都必须走 [BookIdentity]。
class BookIdentity {
  const BookIdentity({required this.scopeKey, required this.bookPath});

  /// 书库隔离键，见 [WebDavApi.scopeKey]；旧版本没有隔离的数据为空串。
  final String scopeKey;
  final String bookPath;

  bool get isEmpty => bookPath.isEmpty;

  /// 旧数据（scope 为空）按 [currentScopeKey] 兼容：只有当前配置的那本书才算同一本。
  bool matches(BookIdentity other, {String currentScopeKey = ''}) {
    if (bookPath.isEmpty || bookPath != other.bookPath) return false;
    if (scopeKey == other.scopeKey) return true;
    if (scopeKey.isEmpty && other.scopeKey == currentScopeKey) return true;
    if (other.scopeKey.isEmpty && scopeKey == currentScopeKey) return true;
    return false;
  }

  @override
  bool operator ==(Object other) =>
      other is BookIdentity && other.scopeKey == scopeKey && other.bookPath == bookPath;

  @override
  int get hashCode => Object.hash(scopeKey, bookPath);

  @override
  String toString() => '$scopeKey|$bookPath';
}

/// 明文 HTTP 的放行策略：只允许本机 / 局域网地址走 HTTP，公网地址必须 HTTPS。
///
/// 与 iOS `NSAllowsLocalNetworking` 对齐：自建 WebDAV（NAS / 软路由）常在局域网
/// 用 HTTP，这属于可信网络；公网明文会把 Basic Auth 账号密码和音频内容暴露给
/// 中间人，客户端直接拒绝。Android 的 network-security-config 无法表达 IP 段，
/// 因此在请求层统一强制。
class WebDavCleartext {
  WebDavCleartext._();

  static final RegExp _ipv4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');
  static final RegExp _ipv4Mapped = RegExp(r'^::ffff:(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$');

  /// 主机是否属于本机 / 局域网（允许明文 HTTP）。
  static bool isLocalHost(String rawHost) {
    var host = rawHost.trim().toLowerCase();
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (host.isEmpty) return false;
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.lan') ||
        host.endsWith('.internal') ||
        host.endsWith('.home.arpa')) {
      return true;
    }
    final v4 = _ipv4.firstMatch(host);
    if (v4 != null) {
      final parts = <int>[];
      for (var i = 1; i <= 4; i++) {
        final value = int.tryParse(v4.group(i)!);
        if (value == null || value < 0 || value > 255) return false;
        parts.add(value);
      }
      final a = parts[0];
      final b = parts[1];
      // 本网段 / 私有网段 / 回环 / 链路本地 / CGNAT（Tailscale 等组网常用）。
      return a == 0 ||
          a == 10 ||
          a == 127 ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168) ||
          (a == 169 && b == 254) ||
          (a == 100 && b >= 64 && b <= 127);
    }
    if (host.contains(':')) {
      final mapped = _ipv4Mapped.firstMatch(host);
      if (mapped != null) return isLocalHost(mapped.group(1)!);
      if (host == '::1' || host == '::') return true;
      final first = host.split(':').first;
      if (first.isEmpty) return false;
      final group = int.tryParse(first, radix: 16);
      if (group == null) return false;
      // fc00::/7（ULA）与 fe80::/10（链路本地）。
      return (group & 0xfe00) == 0xfc00 || (group & 0xffc0) == 0xfe80;
    }
    // 不带点的单段主机名（NAS 名等局域网主机名）按局域网处理。
    return !host.contains('.');
  }

  /// 这个 scheme + host 组合是否允许发起请求。
  static bool allows(String scheme, String host) =>
      scheme.toLowerCase() != WebDavConfig.schemeHttp || isLocalHost(host);
}

/// WebDAV 服务器配置。
class WebDavConfig {
  static const String schemeHttp = 'http';
  static const String schemeHttps = 'https';

  final String scheme;
  final String host;
  final int port;
  final String rootPath;
  final String username;
  final String password;
  final bool rememberPassword;

  const WebDavConfig({
    required this.scheme,
    required this.host,
    required this.port,
    required this.rootPath,
    required this.username,
    required this.password,
    required this.rememberPassword,
  });

  /// 规范化后的根路径段（已解码，去掉首尾斜杠）。
  List<String> get rootSegments => WebDavHref.split(rootPath);

  /// 展示用地址：scheme://host[:port][/root]，末尾不带斜杠。
  String get baseUrl {
    final root = rootSegments.map(Uri.encodeComponent).join('/');
    final authority = '$scheme://$authorityHost${port > 0 ? ':$port' : ''}';
    return root.isEmpty ? authority : '$authority/$root';
  }

  /// IPv6 字面量在 URL 里必须带方括号：`https://::1:8080/dav` 不是合法地址。
  String get authorityHost =>
      host.contains(':') && !host.startsWith('[') ? '[$host]' : host;

  String get displayHost => '$authorityHost${port > 0 ? ':$port' : ''}';

  /// 由规范路径拼出请求地址。[hrefPath] 是已解码的规范路径，这里逐段编码，
  /// 所以书名里的空格、`#`、`?`、`%` 都不会拼出坏链接。
  ///
  /// [trailingSlash] 用于目录请求：部分反向代理只匹配带斜杠的前缀。
  Uri uriFor(String hrefPath, {bool trailingSlash = false}) {
    final segments = <String>[...rootSegments, ...WebDavHref.split(hrefPath)];
    if (trailingSlash) segments.add('');
    return Uri(
      scheme: scheme,
      host: host,
      port: port > 0 ? port : null,
      pathSegments: segments,
    );
  }

  String urlFor(String hrefPath) => uriFor(hrefPath).toString();

  /// 解析响应里的 Location（可能是相对地址）。
  Uri resolveLocation(String location, Uri relativeTo) {
    final target = Uri.tryParse(location);
    if (target == null) return relativeTo;
    if (target.hasScheme) return target;
    return relativeTo.resolveUri(target);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'scheme': scheme,
        'host': host,
        'port': port,
        'rootPath': rootPath,
        'username': username,
        // 密码不进这份 JSON（走安全存储）；留空让老版本迁移逻辑认得出「已处理过」。
        'password': '',
        'rememberPassword': rememberPassword,
      };

  static WebDavConfig fromJson(Map<String, dynamic> json) {
    return WebDavConfig(
      // 非法/缺失的 scheme 一律按 https 处理，绝不明文回退 http。
      scheme: json['scheme'] == schemeHttp ? schemeHttp : schemeHttps,
      host: (json['host'] ?? '') as String,
      port: switch (json['port']) {
        int value => value,
        num value => value.toInt(),
        _ => int.tryParse('${json['port']}') ?? 0,
      },
      rootPath: (json['rootPath'] ?? '') as String,
      username: (json['username'] ?? '') as String,
      password: (json['password'] ?? '') as String,
      rememberPassword: json['rememberPassword'] == true,
    );
  }

  static final RegExp _portPattern = RegExp(r'^\d+$');
  static final RegExp _hostForbidden = RegExp(r'[\s/?#@%\\]');
  static final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

  /// 从表单字段组装并校验配置。
  ///
  /// 端口留空才用协议默认端口；显式填了非数字、0、负数或超过 65535 都拒绝，
  /// 绝不静默改成默认端口（那会连到错误的服务，而不是给出明确的配置错误）。
  static WebDavConfigDraft fromInput({
    required String scheme,
    required String host,
    required String port,
    required String rootPath,
    required String username,
    required String password,
    required bool rememberPassword,
  }) {
    var hostValue = host.trim();
    if (hostValue.startsWith('[') && hostValue.endsWith(']')) {
      hostValue = hostValue.substring(1, hostValue.length - 1);
    }
    if (hostValue.isEmpty) {
      return const WebDavConfigDraft._(errorKey: 'webdav.host_required');
    }
    if (_hostForbidden.hasMatch(hostValue) || _controlChars.hasMatch(hostValue)) {
      return const WebDavConfigDraft._(errorKey: 'webdav.host_invalid');
    }
    if (hostValue.contains(':')) {
      // IPv6 字面量：借 Uri 的解析器验一遍。含端口（a:b）或非法地址都会失败。
      try {
        final probe = Uri.parse('https://[$hostValue]/');
        if (probe.host != hostValue) {
          return const WebDavConfigDraft._(errorKey: 'webdav.host_invalid');
        }
      } catch (_) {
        return const WebDavConfigDraft._(errorKey: 'webdav.host_invalid');
      }
    } else if (hostValue.startsWith('.') ||
        hostValue.endsWith('.') ||
        hostValue.contains('..')) {
      return const WebDavConfigDraft._(errorKey: 'webdav.host_invalid');
    }

    final portText = port.trim();
    var portValue = 0;
    if (portText.isNotEmpty) {
      if (!_portPattern.hasMatch(portText)) {
        return const WebDavConfigDraft._(errorKey: 'webdav.port_invalid');
      }
      final parsed = int.tryParse(portText);
      if (parsed == null || parsed < 1 || parsed > 65535) {
        return const WebDavConfigDraft._(errorKey: 'webdav.port_invalid');
      }
      portValue = parsed;
    }

    final rootText = rootPath.trim();
    if (rootText.contains('?') || rootText.contains('#')) {
      return const WebDavConfigDraft._(errorKey: 'webdav.root_path_invalid');
    }

    return WebDavConfigDraft._(
      config: WebDavConfig(
        scheme: scheme == schemeHttp ? schemeHttp : schemeHttps,
        host: hostValue,
        port: portValue,
        rootPath: rootText.isEmpty ? '' : WebDavHref.normalize(rootText),
        username: username.trim(),
        password: password,
        rememberPassword: rememberPassword,
      ),
    );
  }
}

/// 表单校验结果：要么拿到可用配置，要么拿到可直接 `.tr()` 的错误 key。
class WebDavConfigDraft {
  const WebDavConfigDraft._({this.config, this.errorKey});

  final WebDavConfig? config;
  final String? errorKey;

  bool get ok => config != null;
}

/// PROPFIND 返回的一个目录条目。
class WebDavEntry {
  /// 已解码的规范路径，以 / 开头，不带末尾斜杠。
  final String hrefPath;

  /// 解码后的显示名。
  final String name;

  final bool isCollection;

  /// 文件字节数；目录或服务器未给出时为 null。
  final int? contentLength;

  /// 服务器给的文件版本标识（ETag）。为空表示服务器没给。
  /// 断点续传和「缓存还是不是服务器上那份」都靠它判断。
  final String etag;

  /// 服务器给的最后修改时间（HTTP-date）。没有 ETag 的服务器用它在续传前
  /// 做版本校验 / If-Range。
  final String lastModified;

  const WebDavEntry({
    required this.hrefPath,
    required this.name,
    required this.isCollection,
    this.contentLength,
    this.etag = '',
    this.lastModified = '',
  });

  /// 缓存清单等处的持久化形态。
  Map<String, dynamic> toJson() => {
        'href': hrefPath,
        'name': name,
        'dir': isCollection,
        'size': contentLength,
        'etag': etag,
        'lm': lastModified,
      };

  factory WebDavEntry.fromJson(Map<String, dynamic> json) => WebDavEntry(
        hrefPath: (json['href'] ?? '') as String,
        name: (json['name'] ?? '') as String,
        isCollection: json['dir'] == true,
        contentLength: json['size'] is int ? json['size'] as int : null,
        etag: (json['etag'] ?? '') as String,
        lastModified: (json['lm'] ?? '') as String,
      );

  /// 仅供缓存清单重建使用：路径未知时按书目录 + 相对路径拼出。
  factory WebDavEntry.under(
    String dirPath,
    String relPath, {
    int? size,
    String etag = '',
    String lastModified = '',
  }) {
    final base = dirPath == '/' ? '' : dirPath;
    return WebDavEntry(
      hrefPath: '$base/$relPath',
      name: WebDavHref.nameOf(relPath),
      isCollection: false,
      contentLength: size,
      etag: etag,
      lastModified: lastModified,
    );
  }

  /// 相对于书目录 [bookPath] 的路径。书目录里直接放的文件就是文件名；子文件夹里的
  /// 带目录（`CD2/03.mp3`）。收听进度和缓存清单都用它认文件——只看文件名的话，
  /// 不同碟里的同名文件（每张碟都有 `01.mp3`）会互相认错。
  String relPathUnder(String bookPath) {
    final base = bookPath == '/' ? '' : bookPath;
    if (hrefPath.length > base.length && hrefPath.startsWith('$base/')) {
      return hrefPath.substring(base.length + 1);
    }
    return name;
  }
}

/// 一本书的收听进度，只存本机（WebDAV 没有服务端进度）。
class WebDavProgress {
  final String bookPath;

  /// 当前文件在播放列表里的下标。
  final int fileIndex;

  /// 当前文件名（不含目录）。早期版本只存了它，新数据以 [filePath] 为准。
  final String fileName;

  /// 当前文件相对书目录的路径（`CD2/03.mp3`）。恢复播放时优先按它定位：
  /// 多碟的书每张碟都有 `01.mp3`，只看文件名会认到别的碟上。
  final String filePath;

  /// 文件内位置（秒）。
  final double positionInFile;

  /// 当前文件时长（秒），未知为 0。
  final double fileDuration;

  /// 保存进度时播放列表的文件数。
  final int fileCount;

  /// 播放列表只是已缓存的子集（离线）时为 true，这种进度不能判定「整本听完」。
  final bool partialList;

  /// 最后更新时间（ISO8601）。
  final String updatedAt;

  const WebDavProgress({
    required this.bookPath,
    required this.fileIndex,
    required this.fileName,
    this.filePath = '',
    required this.positionInFile,
    required this.fileDuration,
    required this.fileCount,
    required this.updatedAt,
    this.partialList = false,
  });

  /// 整本听完：最后一个文件播到末尾，且播放列表是完整列表。
  bool get isFinished =>
      !partialList &&
      fileCount > 0 &&
      fileIndex >= fileCount - 1 &&
      fileDuration > 0 &&
      positionInFile >= fileDuration - 2.0;

  /// 整本的收听比例 0~1（按「已听完的文件数 + 当前文件内比例」估算）。
  double get fraction {
    if (fileCount <= 0) return 0;
    final completed = fileIndex.clamp(0, fileCount);
    final inFile = fileDuration > 0 ? (positionInFile / fileDuration).clamp(0.0, 1.0) : 0.0;
    return ((completed + inFile) / fileCount).clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'bookPath': bookPath,
        'fileIndex': fileIndex,
        'fileName': fileName,
        'fp': filePath,
        'positionInFile': positionInFile,
        'fileDuration': fileDuration,
        'fileCount': fileCount,
        'partial': partialList,
        'updatedAt': updatedAt,
      };

  static WebDavProgress fromJson(Map<String, dynamic> json) {
    return WebDavProgress(
      bookPath: (json['bookPath'] ?? '') as String,
      fileIndex: switch (json['fileIndex']) {
        int value => value,
        num value => value.toInt(),
        _ => 0,
      },
      fileName: (json['fileName'] ?? '') as String,
      filePath: (json['fp'] ?? '') as String,
      positionInFile: switch (json['positionInFile']) {
        num value => value.toDouble(),
        _ => 0.0,
      },
      fileDuration: switch (json['fileDuration']) {
        num value => value.toDouble(),
        _ => 0.0,
      },
      fileCount: switch (json['fileCount']) {
        int value => value,
        num value => value.toInt(),
        _ => 0,
      },
      partialList: json['partial'] == true,
      updatedAt: (json['updatedAt'] ?? '') as String,
    );
  }

  /// 由保存的进度算出从哪里开始。已经整本听完的书从头开始。
  ///
  /// 优先按 [filePath] 认当前文件（多碟的书每张碟都有 `01.mp3`，只看文件名会认错）。
  /// 旧数据只有文件名：那时只有书目录里直接放的文件，文件名就是相对路径。
  ///
  /// 认不出来时还有两条退路——文件被挪进别的子文件夹（名字在整本书里只有一个）、
  /// 当时的下标——但只在清单完整时用（[allowIndexFallback]）。清单只是已缓存的
  /// 那一部分时，同名的文件、同一个下标都可能是另一集，宁可从头。
  static ({int index, double position}) resolveStart(
    WebDavProgress? progress,
    List<WebDavEntry> files,
    String bookPath, {
    bool allowIndexFallback = true,
  }) {
    if (progress == null || files.isEmpty || progress.isFinished) return (index: 0, position: 0);
    var index = -1;
    final relPath = progress.filePath;
    if (relPath.isNotEmpty) {
      index = files.indexWhere((file) => file.relPathUnder(bookPath) == relPath);
    }
    final fileName = progress.fileName;
    if (index < 0 && relPath.isEmpty && fileName.isNotEmpty) {
      index = files.indexWhere((file) => file.relPathUnder(bookPath) == fileName);
    }
    if (index < 0 && allowIndexFallback && fileName.isNotEmpty) {
      final sameName = [
        for (var i = 0; i < files.length; i++)
          if (files[i].name == fileName) i,
      ];
      if (sameName.length == 1) index = sameName.single;
    }
    if (index < 0 && allowIndexFallback && progress.fileIndex >= 0 && progress.fileIndex < files.length) {
      index = progress.fileIndex;
    }
    if (index < 0) return (index: 0, position: 0);
    return (index: index, position: progress.positionInFile < 0 ? 0.0 : progress.positionInFile);
  }

  /// 由保存的进度算出「手动缓存」从哪里开始。
  ///
  /// 和 [resolveStart] 不同：整本听完时也返回最后一集，而不是回到第 0 集——
  /// 已经听过的集不再缓存；从当前集往后缓存到最后一集即可。
  static int cacheStartIndex(WebDavProgress? progress, List<WebDavEntry> files, String bookPath) {
    if (progress == null || files.isEmpty) return 0;
    var index = -1;
    if (progress.filePath.isNotEmpty) {
      index = files.indexWhere((file) => file.relPathUnder(bookPath) == progress.filePath);
    }
    if (index < 0 && progress.fileName.isNotEmpty) {
      final sameName = [
        for (var i = 0; i < files.length; i++)
          if (files[i].name == progress.fileName) i,
      ];
      if (sameName.length == 1) index = sameName.single;
    }
    if (index < 0 && !progress.partialList && progress.fileIndex >= 0 && progress.fileIndex < files.length) {
      // partial 进度的下标是「缓存子集」里的位置，不能拿来套完整清单。
      index = progress.fileIndex;
    }
    return index < 0 ? 0 : index;
  }

  /// 把载入起点收口到安全范围：越界/负数下标回 0，非法位置（负数/NaN/∞）归 0。
  ///
  /// [resolveStart] 的输出已保证安全，这里是给非续播路径的 [index] 和后续
  /// 改动兜底的双保险——`Duration` 构造遇到 NaN/∞ 会直接抛异常。
  static ({int index, double position}) clampStart(int index, double position, int fileCount) {
    if (fileCount <= 0) return (index: 0, position: 0);
    if (index < 0 || index >= fileCount) index = 0;
    if (!position.isFinite || position < 0) position = 0;
    return (index: index, position: position);
  }
}

/// 睡眠定时停下时的现场：停在哪一集的什么位置，定时又是从哪一集的什么位置起起的。
///
/// 很多人开着定时就睡着了，第二天想从「定时开始的地方」重听，所以两个位置都记。
class WebDavSleepStop {
  const WebDavSleepStop({
    required this.bookPath,
    required this.bookName,
    this.scopeKey = '',
    required this.startFilePath,
    required this.startPosition,
    required this.stopFilePath,
    required this.stopPosition,
    required this.mode,
    required this.stoppedAt,
  });

  final String bookPath;
  final String bookName;

  /// 这本书属于哪个书库；旧数据为空，按当前配置兼容。
  final String scopeKey;

  BookIdentity get identity => BookIdentity(scopeKey: scopeKey, bookPath: bookPath);

  /// 定时开始时的文件（相对书目录的路径）和文件内位置（秒）。
  final String startFilePath;
  final double startPosition;

  /// 停下时的文件和位置（秒）。
  final String stopFilePath;
  final double stopPosition;

  /// `timer`：倒计时到点；`chapter`：当前这一集播完。
  final String mode;

  /// 停下的时间（ISO8601）。
  final String stoppedAt;

  DateTime? get stoppedTime => DateTime.tryParse(stoppedAt);

  Map<String, dynamic> toJson() => {
        'bookPath': bookPath,
        'bookName': bookName,
        'scope': scopeKey,
        'startFile': startFilePath,
        'startPos': startPosition,
        'stopFile': stopFilePath,
        'stopPos': stopPosition,
        'mode': mode,
        'at': stoppedAt,
      };

  static WebDavSleepStop? fromJson(Object? json) {
    if (json is! Map) return null;
    try {
      final bookPath = (json['bookPath'] ?? '') as String;
      if (bookPath.isEmpty) return null;
      double number(Object? value) => value is num ? value.toDouble() : 0.0;
      return WebDavSleepStop(
        bookPath: bookPath,
        bookName: (json['bookName'] ?? '') as String,
        scopeKey: (json['scope'] ?? '') as String,
        startFilePath: (json['startFile'] ?? '') as String,
        startPosition: number(json['startPos']),
        stopFilePath: (json['stopFile'] ?? '') as String,
        stopPosition: number(json['stopPos']),
        mode: json['mode'] == 'chapter' ? 'chapter' : 'timer',
        stoppedAt: (json['at'] ?? '') as String,
      );
    } catch (_) {
      return null;
    }
  }
}
