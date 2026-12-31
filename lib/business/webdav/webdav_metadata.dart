import 'dart:convert';

import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_douban.dart';
import 'package:echoread/business/webdav/webdav_apple.dart';
import 'package:echoread/business/webdav/webdav_baike.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ximalaya.dart';

/// 一本书的元数据：书名、作者、简介、封面，以及文件夹名里带出来的演播和标签。
class WebDavMeta {
  final String title;
  final String author;
  final String description;
  final String coverUrl;

  /// 演播 / 主播（文件夹名里带的才有）。
  final String narrator;

  /// 出版年（豆瓣给的才有）。
  final String year;

  /// 分类或标签：豆瓣给的分类，或者文件夹名里的「多人 / 完结」这类标记。
  final List<String> genres;

  const WebDavMeta({
    required this.title,
    required this.author,
    required this.description,
    required this.coverUrl,
    this.narrator = '',
    this.year = '',
    this.genres = const [],
  });

  Map<String, dynamic> toJson() => {
        'title': title,
        'author': author,
        'description': description,
        'coverUrl': coverUrl,
        'narrator': narrator,
        'year': year,
        'genres': genres,
      };

  static WebDavMeta? fromJson(Object? json) {
    if (json is! Map) return null;
    return WebDavMeta(
      title: _text(json['title']),
      // 早期版本把这个字段存成 artist。
      author: _text(json['author'] ?? json['artist']),
      description: _text(json['description']),
      coverUrl: _text(json['coverUrl']),
      narrator: _text(json['narrator']),
      year: _text(json['year']),
      genres: json['genres'] is List
          ? (json['genres'] as List).map(_text).where((genre) => genre.isNotEmpty).toList(growable: false)
          : const [],
    );
  }

  WebDavMeta copyWith({
    String? title,
    String? author,
    String? description,
    String? coverUrl,
    String? narrator,
    String? year,
    List<String>? genres,
  }) =>
      WebDavMeta(
        title: title ?? this.title,
        author: author ?? this.author,
        description: description ?? this.description,
        coverUrl: coverUrl ?? this.coverUrl,
        narrator: narrator ?? this.narrator,
        year: year ?? this.year,
        genres: genres ?? this.genres,
      );

  static String _text(Object? value) => (value ?? '').toString().trim();
}

/// 书的元数据：联网匹配的结果 + 从文件夹名里认出来的信息。
///
/// 刮削分三层：
/// 1. 用户在详情页挑过的（存过就是它，优先级最高）；
/// 2. 从文件夹名认出来的 —— 书架上的目录多半是 `A书名_作者_演播_多人_完结` 这种
///    整理过的格式，书名、作者、演播不用联网就有；
/// 3. 都没有，就当文件夹名是书名。
class WebDavMetadata {
  WebDavMetadata._();

  static String _key(String bookPath) => 'webdav_meta_${WebDavApi.djb2Hex(bookPath)}';

  /// 用户亲手匹配/保存过的。没存过返回 null。
  static WebDavMeta? load(String bookPath) {
    final json = WebDavStore.readScopedRecord(_key(bookPath));
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavMeta.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  static void save(String bookPath, WebDavMeta meta) {
    WebDavStore.writeScopedRecord(_key(bookPath), jsonEncode(meta.toJson()));
  }

  static void clear(String bookPath) {
    WebDavStore.removeScopedRecord(_key(bookPath));
    // 清掉以后，下次打开这本书再自动找一遍。
    WebDavStore.removeScopedRecord(_autoKey(bookPath));
  }

  // ------------------------------------------------------------ 自动匹配

  static String _autoKey(String bookPath) => 'webdav_meta_auto_${WebDavApi.djb2Hex(bookPath)}';

  /// 打开这本书时自动找过、没找着（豆瓣没有，或者书名作者对不上）。
  /// 记一笔，下次打开不再白搜；用户自己动手匹配不受影响。
  static bool autoChecked(String bookPath) => WebDavStore.readScopedFlag(_autoKey(bookPath));

  static void markAutoChecked(String bookPath) => WebDavStore.writeScopedFlag(_autoKey(bookPath), true);

  /// 比较书名用的：只留字母和汉字数字，去掉空格和标点，不分大小写；
  /// 全角数字、罗马数字卷号（Ⅱ）换成普通数字。
  static String normalizeTitle(String text) {
    final buffer = StringBuffer();
    for (final rune in text.toLowerCase().runes) {
      if (rune >= 0xFF10 && rune <= 0xFF19) {
        buffer.writeCharCode(0x30 + rune - 0xFF10);
      } else if (rune >= 0x2160 && rune <= 0x216B) {
        buffer.write(rune - 0x2160 + 1);
      } else if (rune >= 0x2170 && rune <= 0x217B) {
        buffer.write(rune - 0x2170 + 1);
      } else {
        final char = String.fromCharCodes([rune]);
        if (_letterOrDigit.hasMatch(char)) buffer.write(char);
      }
    }
    return buffer.toString();
  }

  static final RegExp _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// 出版社会加在书名上的卷数标记，去掉以后再比书名。
  static final List<RegExp> _markedVolumeMarks = [
    // （全十册）（共四册）（套装共3册）（上册）
    RegExp(r'\s*[（(\[【]\s*(?:套装\s*)?(?:全|共)?\s*[0-9０-９一二三四五六七八九十百]+\s*(?:册|卷|部|季|集|本)\s*[）)\]】]'),
    // （上）（中）（全）
    RegExp(r'\s*[（(\[【]\s*(?:[上中下全])\s*[）)\]】]'),
    // ·壹·幸福小区
    RegExp(r'\s*[·・]\s*(?:[0-9０-９一二三四五六七八九十壹贰叁肆零〇]+|[上中下])\s*[·・].*$'),
    // 分卷名跟在卷号后面：二号首长第一部：官场笔记。只认明写的「第 X 部」，
    // 不砍正标题里的冒号（「重生：我的1979」砍成「重生」会贴到另一本书上）。
    RegExp(r'\s*第\s*[0-9０-９一二三四五六七八九十百千零〇两]+\s*(?:部曲|部|季|卷|辑|篇|册)\s*[：:].*$'),
    // 三体 Ⅱ
    RegExp(r'\s*[ⅠⅡⅢⅣⅤⅥⅦⅧⅨⅩⅪⅫ]+\s*$'),
    // 没有括号的卷 / 部 / 季：二号首长第一部、庆余年第二季、雪中悍刀行 上册
    RegExp(r'\s*第\s*[0-9０-９一二三四五六七八九十百千零〇两]+\s*(?:部曲|部|季|卷|辑|篇|册)$'),
    RegExp(r'\s*[上中下前后]册$'),
    // 凡人修仙传大结局、某某全集
    RegExp(r'\s*(?:全集|大结局|完结篇)$'),
  ];

  /// 结尾的裸数字（卷号）：求魔1、雪中悍刀行 1、这游戏也太真实了1-2。
  ///
  /// 必须保证数字前面是「非数字」：`重生：我的1979` 里的 1979 是年份，不能从
  /// 末尾一位一位地当卷号剥掉。1–3 位也避免把 4 位年份当卷号。
  /// 「非数字」要连全角一起排除：`\D` 只认 ASCII 数字，`重生：我的１９７９`
  /// 会被剥成「重生：我的１」。
  static final RegExp _bareVolumeTail = RegExp(
    r'^(.*?[^0-9０-９])\s*[0-9０-９]{1,3}\s*(?:[-~－]\s*[0-9０-９]{1,3})?\s*$',
  );

  static String _stripBareVolume(String title) {
    final match = _bareVolumeTail.firstMatch(title.trim());
    if (match == null) return title;
    final prefix = match.group(1)!.trimRight();
    // 去掉后只剩数字/范围（书名本身就是「1-2」）：保持原样。
    if (prefix.isEmpty || RegExp(r'^[0-9０-９\s\-~－]+$').hasMatch(prefix)) return title;
    return prefix;
  }

  /// 冒号后面的副标题：采珠勿惊龙：鬼雨法螺。只用于「候选书名」归一化
  /// （[stripVolumeMarks]）；不能拿它放宽用户书名——「重生：我的1979」砍成
  /// 「重生」会贴到同名的另一本书上。
  static final RegExp _candidateSubtitle = RegExp(r'\s*[：:].*$');

  /// 只认卷号 / 第 X 部后面的冒号副标题，给「有作者把关」的书名放宽用：
  /// 唐砖1：初入大唐 → 唐砖1。普通冒号副标题不动。第 1 组是冒号前的书名。
  static final RegExp _markedSubtitle = RegExp(
    r'^(.*(?:[0-9０-９]+|第\s*[0-9０-９一二三四五六七八九十百千零〇两]+\s*(?:部曲|部|季|卷|辑|篇|册)))\s*[：:].*$',
  );

  /// 去掉书名上的卷数标记（明写的 + 候选书名副标题 + 结尾裸数字）；去掉后空了就
  /// 原样返回（书名本身就只是个数字）。
  static String stripVolumeMarks(String title) =>
      _stripBareVolume(_stripUntilStable(title, [..._markedVolumeMarks, _candidateSubtitle]));

  /// 只去掉明写的卷 / 部 / 季标记，结尾的裸数字不动。
  static String stripSequelMarks(String title) => _stripUntilStable(title, _markedVolumeMarks);

  static String _stripUntilStable(String title, List<RegExp> marks) {
    var result = title.trim();
    while (true) {
      final next = marks.fold(result, (text, mark) => text.replaceFirst(mark, '')).trim();
      if (next == result || next.isEmpty) return result;
      result = next;
    }
  }

  /// 整名搜不到时的下一级书名：`二号首长第一部` → `二号首长`。豆瓣和喜马拉雅对带
  /// 卷 / 部 / 季标记的整名常常一个结果都不给。第一项永远是原书名。
  ///
  /// 有作者把关时再去掉结尾的裸数字（`唐砖1` → `唐砖`）；没有作者就不去——砍掉数字
  /// 以后很容易变成另一本书。
  static List<String> relaxedTitles(String title, {bool guardedByAuthor = false}) {
    var current = title.trim();
    final out = <String>[current];
    final noSequel = stripSequelMarks(current);
    if (noSequel != current) {
      out.add(noSequel);
      current = noSequel;
    }
    if (guardedByAuthor) {
      // 有作者把关才允许再放宽一级：先去卷号后的副标题（唐砖1：初入大唐 → 唐砖1），
      // 再去结尾裸数字（唐砖1 → 唐砖）。两步分开记，别一步跳到底。
      final subtitle = _markedSubtitle.firstMatch(current);
      final noSubtitle = subtitle?.group(1)?.trim() ?? current;
      if (noSubtitle.isNotEmpty && noSubtitle != current) {
        out.add(noSubtitle);
        current = noSubtitle;
      }
      final noVolume = _stripBareVolume(current);
      if (noVolume != current) out.add(noVolume);
    }
    return out;
  }

  /// 两个书名写法是不是一样（不看空格、标点、全角半角）。
  static bool sameTitle(String a, String b) => a.isNotEmpty && b.isNotEmpty && normalizeTitle(a) == normalizeTitle(b);

  static final WebDavMeta _nothing = WebDavMeta(title: '', author: '', description: '', coverUrl: '');

  /// 打开一本书时自动刮：拿文件夹名里认出来的书名去搜，书名和作者都对得上的那条直接用上。
  ///
  /// 整名对不上、书名又带着「第一部」这类卷 / 部 / 季标记的，去掉标记再搜一次。
  /// 返回 null = 没找到（这时调用方记一笔，下次不再搜）；豆瓣没正常响应时抛出，不记。
  static Future<DoubanBook?> autoMatch(
    String bookName, {
    Future<List<DoubanBook>> Function(String keyword)? search,
  }) async {
    final guess = guessFromName(bookName) ?? _nothing;
    final keyword = guess.title.isNotEmpty ? guess.title : bookName.trim();
    if (normalizeTitle(keyword).length < 2) return null;
    final lookup = search ?? DoubanApi.search;
    for (final word in relaxedTitles(keyword, guardedByAuthor: guess.author.isNotEmpty)) {
      final hit = pickAutoMatch(await lookup(word), title: word, author: guess.author);
      if (hit != null) return hit;
    }
    return null;
  }

  /// 自动匹配的口径，宁可漏不可错：
  /// * 书名一样（不看卷数标记：「求魔1」「将夜（全十册）」和「求魔」「将夜」算一样），并且作者对得上；
  ///   作者对不上就是同名的另一部书，不贴；
  /// * 文件夹名里没认出作者时，只认书名一模一样、或者结尾只多个卷号的（「唐砖1」）；
  /// * 必须带封面 —— 自动匹配就是为了封面，没封面的留给用户自己看。
  static DoubanBook? pickAutoMatch(List<DoubanBook> books, {required String title, required String author}) {
    final key = normalizeTitle(title);
    if (key.length < 2) return null;
    final authorKey = normalizeTitle(author);
    for (final book in books) {
      if (!book.hasCover) continue;
      final candidate = normalizeTitle(book.title);
      if (candidate != key && normalizeTitle(stripVolumeMarks(book.title)) != key) continue;
      if (authorKey.isNotEmpty) {
        if (!normalizeTitle(book.author).contains(authorKey)) continue;
      } else if (candidate != key && !_plainVolumeTail.hasMatch(book.title)) {
        // 没有作者把关：只认书名一模一样，或者结尾只多了个卷号的。
        continue;
      }
      return book;
    }
    return null;
  }

  /// 只在结尾多了个卷号：唐砖1、雪中悍刀行 1。
  static final RegExp _plainVolumeTail = RegExp(r'^.*\S\s*[0-9０-９]+$');

  /// 界面上显示用的那份：挑过的 → 文件夹名认出来的 → 文件夹名当书名。
  static WebDavMeta display(String bookPath, String bookName) {
    final saved = load(bookPath);
    if (saved != null && saved.title.isNotEmpty) return saved;
    return guessFromName(bookName) ??
        WebDavMeta(title: bookName.trim(), author: '', description: '', coverUrl: '');
  }

  /// 去豆瓣搜书，给用户挑。整名搜不到（书名带卷 / 部 / 季标记时常常这样）就去掉
  /// 标记再搜一次。网络等异常原样抛出，由面板提示。
  static Future<List<DoubanBook>> search(
    String keyword, {
    Future<List<DoubanBook>> Function(String keyword)? lookup,
  }) async {
    final base = keyword.trim();
    if (base.isEmpty) return const [];
    final find = lookup ?? DoubanApi.search;
    final books = await find(base);
    final words = relaxedTitles(base);
    return books.isNotEmpty || words.length < 2 ? books : find(words[1]);
  }

  /// 用户挑了豆瓣的一条：书名/作者/出版年/封面用豆瓣的，简介随后单独补。
  static WebDavMeta fromDouban(DoubanBook book, {WebDavMeta? fallback}) => WebDavMeta(
        title: book.title,
        author: book.author.isNotEmpty ? book.author : fallback?.author ?? '',
        description: '',
        coverUrl: book.coverUrl,
        narrator: fallback?.narrator ?? '',
        year: book.year,
        genres: fallback?.genres ?? const [],
      );

  static Future<String> fetchDescription(String subjectId) => DoubanApi.fetchDescription(subjectId);

  /// 豆瓣的封面要带 Referer 才能加载。
  static Map<String, String>? coverHeaders(String url) => DoubanApi.headersForCover(url);

  // ------------------------------------------------------------ 有声书专辑（喜马拉雅）

  /// 豆瓣对不上时用：专辑标题里必须有一段（不看卷 / 部 / 季标记）正好是书名，才算
  /// 同一本书。专辑标题是拿「｜」「【】」拼了很多宣传词的，「首长红人|仕途升迁|
  /// 二号首长大秘」只是提到了书名，不算。
  static XimalayaAlbum? pickAutoAlbum(List<XimalayaAlbum> albums, {required String title}) {
    final key = normalizeTitle(stripSequelMarks(title));
    if (key.length < 2) return null;
    for (final album in albums) {
      if (!album.hasCover) continue;
      for (final segment in _titleSegments(album.title)) {
        if (normalizeTitle(stripSequelMarks(segment)) == key) return album;
      }
    }
    return null;
  }

  /// 专辑标题按「｜」「【】」这些拼接触发的分隔符切开。
  ///
  /// 刻意不按空格、冒号、斜杠、连字符切：`三体-黑暗森林`、`三体：黑暗森林`、
  /// `三体 黑暗森林` 都是第二部，切出「三体」会把它们错认成第一部。
  static final RegExp _segmentSplit = RegExp(r'[｜|丨\[\]【】《》「」『』（）()·・_,，、;；]+');

  static Iterable<String> _titleSegments(String title) =>
      title.split(_segmentSplit).where((segment) => segment.trim().isNotEmpty);

  /// 豆瓣没有这本书（多半是有声书才有的名字）时，去喜马拉雅找同名专辑，只拿来补
  /// 封面和简介。返回 null = 没找到；喜马拉雅没正常响应时抛出，不记。
  static Future<XimalayaAlbum?> autoMatchAlbum(
    String bookName, {
    Future<List<XimalayaAlbum>> Function(String keyword)? search,
  }) async {
    final guess = guessFromName(bookName) ?? _nothing;
    final keyword = guess.title.isNotEmpty ? guess.title : bookName.trim();
    if (normalizeTitle(keyword).length < 2) return null;
    final lookup = search ?? XimalayaApi.search;
    for (final word in relaxedTitles(keyword)) {
      final hit = pickAutoAlbum(await lookup(word), title: keyword);
      if (hit != null) return hit;
    }
    return null;
  }

  /// 去喜马拉雅搜专辑，给用户挑。这个接口匹配很死板，名字差一点就搜不到：整名
  /// 搜不到就去掉卷 / 部 / 季标记再搜一次。结果不做自动取舍。
  static Future<List<XimalayaAlbum>> searchAlbums(
    String keyword, {
    Future<List<XimalayaAlbum>> Function(String keyword)? lookup,
  }) async {
    final base = keyword.trim();
    if (base.isEmpty) return const [];
    final find = lookup ?? XimalayaApi.search;
    final albums = await find(base);
    final words = relaxedTitles(base);
    return albums.isNotEmpty || words.length < 2 ? albums : find(words[1]);
  }

  /// 自动刮削的多级兜底：豆瓣 → 喜马拉雅 → 苹果播客（百科用于补简介/封面）。
  /// 任一源异常不让整条链断掉，另一个源仍然要试；[failed] 为 true 表示至少
  /// 一个源没正常响应（调用方不能记「搜过没找到」）。
  static Future<({DoubanBook? hit, XimalayaAlbum? album, ApplePodcast? podcast, BaikeEntry? baike, bool failed})>
      autoMatchAny(
    String bookName, {
    Future<DoubanBook?> Function(String bookName)? doubanMatch,
    Future<XimalayaAlbum?> Function(String bookName)? albumMatch,
    Future<List<ApplePodcast>> Function(String keyword)? podcastSearch,
    Future<BaikeEntry?> Function(String keyword)? baikeLookup,
  }) async {
    var failed = false;
    DoubanBook? hit;
    try {
      hit = await (doubanMatch ?? autoMatch)(bookName);
    } catch (_) {
      failed = true;
    }
    if (hit != null) {
      return (hit: hit, album: null, podcast: null, baike: null, failed: failed);
    }
    XimalayaAlbum? album;
    try {
      album = await (albumMatch ?? autoMatchAlbum)(bookName);
    } catch (_) {
      failed = true;
    }
    // 百科永远一起查（简介源，与专辑命中与否独立——专辑给了封面但缺简介时补简介）。
    BaikeEntry? baike;
    try {
      baike = await (baikeLookup ?? BaikeApi.lookup)(bookName);
    } catch (_) {
      // 百科是补简介/封面的源：它没正常响应也不能记「搜过没找到」，
      // 否则下次打开不再重试，这本书永远缺简介。
      failed = true;
    }
    if (album != null) {
      return (hit: null, album: album, podcast: null, baike: baike, failed: failed);
    }
    // 专辑没命中 → 苹果播客再试一轮（有声书常以播客形式上架）。
    ApplePodcast? podcast;
    try {
      final podcasts = await (podcastSearch ?? ApplePodcastApi.search)(bookName);
      // 和豆瓣/专辑同一口径（宁可漏不可错）：模糊搜索的第一条可能只是「提到书名」
      // 的无关播客，而自动匹配的结果会被永久贴到书上。
      final guess = guessFromName(bookName) ?? _nothing;
      podcast = pickAutoPodcast(podcasts, title: guess.title.isNotEmpty ? guess.title : bookName.trim());
    } catch (_) {
      failed = true;
    }
    return (hit: null, album: null, podcast: podcast, baike: baike, failed: failed);
  }

  /// 自动匹配用的播客挑选：标题按「作者」「作品」等拆段，有一段归一化后正好是
  /// 书名才认（与 [pickAutoAlbum] 同口径，不看封面）。
  static ApplePodcast? pickAutoPodcast(List<ApplePodcast> podcasts, {required String title}) {
    final key = normalizeTitle(stripSequelMarks(title));
    if (key.length < 2) return null;
    for (final podcast in podcasts) {
      for (final segment in _titleSegments(podcast.title)) {
        if (normalizeTitle(stripSequelMarks(segment)) == key) return podcast;
      }
    }
    return null;
  }
  /// 播客搜索（匹配面板第三源）。
  static Future<List<ApplePodcast>> searchPodcasts(
    String keyword, {
    Future<List<ApplePodcast>> Function(String keyword)? lookup,
  }) {
    return (lookup ?? ApplePodcastApi.search)(keyword);
  }

  /// 苹果播客 → 元数据：封面用 600x600 大图，作者当主播带上。
  static WebDavMeta fromApple(ApplePodcast podcast, {required WebDavMeta fallback}) => fallback.copyWith(
        coverUrl: podcast.bigArtworkUrl,
        narrator: podcast.author,
      );

  /// 喜马拉雅专辑 → 元数据：书名、作者、标签沿用 [fallback] 里的，换封面、补简介。
  ///
  /// [withNarrator]：用户亲手挑的就是这个版本，主播当演播带上；自动匹配不乱猜。
  static Future<WebDavMeta> fromXimalaya(
    XimalayaAlbum album, {
    required WebDavMeta fallback,
    bool withNarrator = false,
    Future<String> Function(String albumId)? fetchIntro,
  }) async {
    var intro = await (fetchIntro ?? XimalayaApi.fetchIntro)(album.albumId);
    // 详情页没给完整简介：退回搜索结果里那一小段。
    if (intro.isEmpty) intro = album.intro;
    return fallback.copyWith(
      description: intro,
      coverUrl: album.hasCover ? album.coverUrl : fallback.coverUrl,
      narrator: withNarrator && album.anchor.isNotEmpty ? album.anchor : fallback.narrator,
    );
  }

  // ------------------------------------------------------------ 从名字认

  /// 文件夹名尾巴上的标记：`多人` `单播` `完结` `三季` `第一季完结` `多人完结` `完结(1)`。
  static final RegExp _tailTag = RegExp(
    r'^(第?[0-9０-９一二三四五六七八九十百]+[季部集卷])?(多人剧|多人|单播|双播|广播剧|有声剧)?(未完结|完结|连载中|连载|完)?([（(][0-9]+[）)])?$',
  );

  /// 拼音首字母前缀：`A奥术神座`（后面必须是汉字或数字；`S.7Truth` 这种带点的不算）。
  static final RegExp _letterPrefix = RegExp(r'^[A-Za-z](?=[^\x00-\x7F])');

  /// `《书名》著：作者 播：演播 1381集完` 这一类。
  static final RegExp _quoted = RegExp(r'《([^《》]+)》');
  static final RegExp _quotedAuthor = RegExp(r'(?:著|作者)[:：]\s*([^\s:：]+)');
  static final RegExp _quotedNarrator = RegExp(r'(?:主播|演播|双播|播)[:：]\s*([^\s:：]+)');

  static final RegExp _audiobookSuffix = RegExp(r'(有声小说|有声书|广播剧)$');
  static final RegExp _authorSuffix = RegExp(r'作者$');

  /// 书名后面套着的括注，只有这几种是整理时加的标记，才去掉。
  static final RegExp _junkBracket = RegExp(
    r'[（(](?:有声小说|有声书|广播剧|完结|未完结|全集|全[0-9一二三四五六七八九十]+部?)[）)]$',
  );

  /// 从文件夹名认书名 / 作者 / 演播 / 标签。认不出来返回 null（调用方就拿原名当书名）。
  static WebDavMeta? guessFromName(String rawName) {
    var name = rawName.trim();
    if (name.isEmpty) return null;
    if (name.contains('_')) return _guessFromUnderscored(name);
    return _guessFromPlain(name);
  }

  /// `A奥术神座_爱潜水的乌贼_北冥有声_多人_完结`
  static WebDavMeta? _guessFromUnderscored(String name) {
    final segments = name.split('_').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    if (segments.length < 2) return _guessFromPlain(segments.isEmpty ? name : segments.first);

    // 尾巴上的「多人 / 完结」摘出来当标签；一个都没有说明不是这种命名，不乱猜作者。
    final tags = <String>[];
    while (segments.length > 1 && _tailTag.hasMatch(segments.last)) {
      tags.insert(0, segments.removeLast());
    }
    if (tags.isEmpty) return _guessFromPlain(segments.first);

    final title = _cleanTitle(segments.first);
    if (title.isEmpty) return null;
    return WebDavMeta(
      title: title,
      author: segments.length > 1 ? segments[1] : '',
      description: '',
      coverUrl: '',
      narrator: segments.length > 2 ? segments[2] : '',
      genres: tags.where((tag) => tag != '完').toList(growable: false),
    );
  }

  /// 没有下划线的：`《官居一品》著：三戒大师 播：血凝 1381集完`、`J金庸全集有声小说`、`全职高手`。
  static WebDavMeta? _guessFromPlain(String name) {
    final quoted = _quoted.firstMatch(name);
    if (quoted != null) {
      final title = _stripBrackets(quoted.group(1)!.trim());
      if (title.isNotEmpty) {
        return WebDavMeta(
          title: title,
          author: _group(_quotedAuthor, name),
          description: '',
          coverUrl: '',
          narrator: _group(_quotedNarrator, name),
        );
      }
    }

    var title = name.replaceFirstMapped(_letterPrefix, (m) => '');
    title = title.replaceAll(_audiobookSuffix, '').trim();
    title = _stripBrackets(title);
    if (title.isEmpty || title == name) return null;
    return WebDavMeta(title: title, author: '', description: '', coverUrl: '');
  }

  /// 第一段：去掉拼音首字母前缀和多余的「作者」两个字。
  static String _cleanTitle(String segment) {
    var title = segment.replaceFirstMapped(_letterPrefix, (m) => '');
    title = title.replaceFirst(_authorSuffix, '').trim();
    return _stripBrackets(title);
  }

  /// 书名后面套着的 `（有声小说）` `(完结)` 这类整理时加的括注。
  static String _stripBrackets(String title) {
    var result = title;
    while (true) {
      final cut = result.replaceFirst(_junkBracket, '').trim();
      if (cut == result || cut.isEmpty) return result;
      result = cut;
    }
  }

  static String _group(RegExp pattern, String text) => pattern.firstMatch(text)?.group(1)?.trim() ?? '';
}
