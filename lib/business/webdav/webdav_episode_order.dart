import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_sort.dart';

/// 集号体检：从文件名里认集号，查缺集、重号、乱序。
///
/// 只看文件名，不碰网络也不碰文件本身。文件名本来就没规律的书不乱报——
/// 一个文件夹里大多数文件都写了集号，才拿它下结论。
///
/// 这里只负责「认出来、查出来、给界面显示用」；播放顺序还是 [compareNames] 那一套，
/// 发现乱序只提醒，不自己改排序。

/// 文件名里认出来的集号。
class EpisodeNumber {
  const EpisodeNumber(this.value, this.text, {this.disc});

  /// 集号。
  final int value;

  /// 文件名里写的那个样子（`01` 还是 `01`，中文数字换成阿拉伯数字），给界面显示用。
  final String text;

  /// 碟号：`CD2-03`、`第2卷第5集` 这类名字里的那一张碟；名字里没有碟号时是 null。
  final String? disc;
}

final RegExp _zhEpisode = RegExp(
  r'第\s*([0-9]+|[零〇一二两三四五六七八九十百千壹贰叁肆伍陆柒捌玖拾佰仟]+)\s*[集回章讲话期节]',
);
final RegExp _zhDisc = RegExp(r'第\s*([0-9]+|[零〇一二两三四五六七八九十壹贰叁肆伍陆柒捌玖拾]+)\s*[部卷篇季]');
final RegExp _latinDisc = RegExp(r'(?<![a-z0-9])(?:cd|disc)\s*\.?\s*([0-9]{1,3})(?![0-9])');
final RegExp _latinEpisode = RegExp(
  r'(?<![a-z0-9])(?:(?:episode|track|no)\.?\s*([0-9]{1,5})|(?:ep|e)([0-9]{1,5}))(?![0-9])',
);
final RegExp _discTrack = RegExp(
  r'(?<![a-z0-9])(?:cd|disc)\s*\.?\s*([0-9]{1,3})\s*(?:[-_.]\s*|t\s*\.?\s*)([0-9]{1,4})(?![0-9])',
);
final RegExp _plainDiscTrack = RegExp(r'^([0-9]{1,2})[-_]([0-9]{1,4})(?![0-9])');
final RegExp _leading = RegExp(r'^\s*([0-9]{1,5})(?![0-9a-z])');
final RegExp _trailing = RegExp(r'(?<![0-9a-z*×])([0-9]{1,5})\s*$');

/// 全角数字 / 字母转半角，转小写。集号只认半角小写这一种写法。
String _normalize(String text) {
  final out = StringBuffer();
  for (final rune in text.runes) {
    if (rune >= 0xFF10 && rune <= 0xFF19) {
      out.writeCharCode(rune - 0xFF10 + 0x30);
    } else if (rune >= 0xFF21 && rune <= 0xFF3A) {
      out.writeCharCode(rune - 0xFF21 + 0x61);
    } else if (rune >= 0xFF41 && rune <= 0xFF5A) {
      out.writeCharCode(rune - 0xFF41 + 0x61);
    } else if (rune <= 0xFFFF) {
      out.write(String.fromCharCode(rune).toLowerCase());
    } else {
      out.writeCharCode(rune);
    }
  }
  return out.toString();
}

/// 文件名里写的那串数字：阿拉伯数字原样，中文数字换成阿拉伯数字。
String? _number(String raw) {
  final value = int.tryParse(raw);
  if (value != null) return value > 0 ? raw : null;
  final zh = parseZhNumeral(raw);
  return zh == null || zh <= 0 ? null : '$zh';
}

String? _discOf(String text) {
  for (final regex in [_zhDisc, _latinDisc]) {
    final match = regex.firstMatch(text);
    if (match != null) return _number(match.group(1)!);
  }
  return null;
}

/// 安全解析集号：超长数字（如 30 位校验码/哈希被当成数字）不当集号，
/// 避免 int.parse 直接抛 FormatException 把集号体检页打崩。
int? _safeInt(String raw) {
  if (raw.isEmpty || raw.length > 9) return null;
  return int.tryParse(raw);
}

/// 从文件名里认集号；认不出来返回 null。
///
/// 优先带字号的（`第12集`、`EP05`），其次开头的数字，最后结尾的数字。年份
/// （1900~2099 的四位数）、`1920x1080` 这类分辨率里的数字不算集号；`128k`、
/// `320kbps` 这种贴着字母的也不算。
EpisodeNumber? episodeNumberOf(String fileName) {
  final text = _normalize(displayName(fileName));
  if (text.isEmpty) return null;

  // `CD2-03`、`disc1_05`：碟号和集号一起写。
  final discTrack = _discTrack.firstMatch(text);
  if (discTrack != null) {
    final value = _number(discTrack.group(2)!);
    final number = value == null ? null : _safeInt(value);
    if (number != null) return EpisodeNumber(number, value!, disc: discTrack.group(1));
  }
  final disc = _discOf(text);

  // 带字号的集号。
  final zh = _zhEpisode.firstMatch(text);
  if (zh != null) {
    final value = _number(zh.group(1)!);
    final number = value == null ? null : _safeInt(value);
    if (number != null) return EpisodeNumber(number, value!, disc: disc);
  }
  final latin = _latinEpisode.firstMatch(text);
  if (latin != null) {
    final value = _number(latin.group(1) ?? latin.group(2)!);
    final number = value == null ? null : _safeInt(value);
    if (number != null) return EpisodeNumber(number, value!, disc: disc);
  }

  // `1-01`、`2_05`：碟号-集号。
  final plain = _plainDiscTrack.firstMatch(text);
  if (plain != null) {
    final number = _safeInt(plain.group(2)!);
    if (number != null) return EpisodeNumber(number, plain.group(2)!, disc: plain.group(1));
  }

  // 开头的数字；4 位年份（1900~2099）不当集号，免得把「2024 新年特辑」算成第 2024 集。
  final head = _leading.firstMatch(text);
  if (head != null) {
    final value = head.group(1)!;
    final number = _safeInt(value);
    if (number != null) {
      final isYear = value.length == 4 && number >= 1900 && number <= 2099;
      if (number > 0 && !isYear) return EpisodeNumber(number, value, disc: disc);
    }
  }

  // 结尾的数字；年份不算。
  final tail = _trailing.firstMatch(text);
  if (tail != null) {
    final value = tail.group(1)!;
    final number = _safeInt(value);
    if (number != null) {
      final isYear = value.length == 4 && number >= 1900 && number <= 2099;
      if (number > 0 && !isYear) return EpisodeNumber(number, value, disc: disc);
    }
  }

  // 只有「第 N 部 / 卷」没有集号的（一集一个文件，每集叫一部）：那个数就当集号。
  if (disc != null) {
    final number = _safeInt(disc);
    if (number != null) return EpisodeNumber(number, disc);
  }
  return null;
}

/// 一本书的集号体检结果。
class EpisodeOrder {
  const EpisodeOrder({
    required this.numbers,
    required this.missing,
    required this.duplicates,
    required this.outOfOrder,
    required this.recognized,
    required this.total,
  });

  /// 每个文件的集号（和传进来的播放顺序一致）：没认出来、或者所在文件夹的集号
  /// 不够整齐的，是 null。
  final List<EpisodeNumber?> numbers;

  /// 应该有却没有的集号，升序。
  final List<int> missing;

  /// 出现了不止一次的集号，升序。
  final List<int> duplicates;

  /// 乱序的集号（升序）：播放顺序里排在了集号比它大的文件后面的那些。
  final List<int> outOfOrder;

  /// 认出集号的文件数。
  final int recognized;

  /// 一共多少文件。
  final int total;

  /// 文件名里的集号够不够整齐，能不能拿它当这本书的集号用（行首显示、报异常）。
  bool get numbered => recognized >= 2 && recognized * 10 >= total * 6;

  bool get hasAnomaly => numbered && (missing.isNotEmpty || duplicates.isNotEmpty || outOfOrder.isNotEmpty);
}

/// 一段连着的编号之间多大的空档还当成「缺集」报：超过它就当成分碟重排的编号
/// （`101…112`、`201…212`），不算缺。
const int _maxReportedGap = 50;

/// 给一本书的播放清单做集号体检。
///
/// 一个文件夹（名字里带碟号的再加碟号）里的文件放在一起看：多碟的书每张碟都从
/// 01 重新编号，整本书放一起比会把它们都当成重号。
EpisodeOrder analyzeEpisodes(List<WebDavEntry> files, String bookPath) {
  final numbers = List<EpisodeNumber?>.filled(files.length, null);
  final missing = <int>{};
  final duplicates = <int>{};
  final outOfOrder = <int>{};
  var recognized = 0;
  final groups = <(String, String?), List<int>>{};
  for (var i = 0; i < files.length; i++) {
    final relPath = files[i].relPathUnder(bookPath);
    final slash = relPath.lastIndexOf('/');
    groups.putIfAbsent((slash < 0 ? '' : relPath.substring(0, slash), episodeNumberOf(files[i].name)?.disc), () => []).add(i);
  }
  for (final slots in groups.values) {
    final group = _analyzeGroup([for (final i in slots) files[i]]);
    // 集号不够整齐的文件夹不掺和：行首照旧显示 1、2、3，也不报异常。
    if (group.recognized < 2 || group.recognized * 10 < group.total * 6) continue;
    for (var i = 0; i < slots.length; i++) {
      numbers[slots[i]] = group.numbers[i];
    }
    recognized += group.recognized;
    missing.addAll(group.missing);
    duplicates.addAll(group.duplicates);
    outOfOrder.addAll(group.outOfOrder);
  }
  return EpisodeOrder(
    numbers: numbers,
    missing: missing.toList()..sort(),
    duplicates: duplicates.toList()..sort(),
    outOfOrder: outOfOrder.toList()..sort(),
    recognized: recognized,
    total: files.length,
  );
}

/// 一个文件夹（一张碟）里的体检。
EpisodeOrder _analyzeGroup(List<WebDavEntry> files) {
  final own = [for (final file in files) episodeNumberOf(file.name)];
  final recognized = own.nonNulls.length;
  final values = [for (final item in own) item?.value];
  final empty = EpisodeOrder(numbers: own, missing: const [], duplicates: const [], outOfOrder: const [], recognized: recognized, total: own.length);
  if (recognized < 2 || recognized * 10 < own.length * 6) return empty;

  // 重号。
  final count = <int, int>{};
  for (final value in values.nonNulls) {
    count[value] = (count[value] ?? 0) + 1;
  }
  final duplicates = count.entries.where((entry) => entry.value > 1).map((entry) => entry.key).toList()..sort();

  // 缺集：一段连着的编号里的空档；隔着几十上百号的当成换碟重排，不算。
  final sorted = count.keys.toList()..sort();
  final missing = <int>[];
  for (var i = 1; i < sorted.length; i++) {
    final gap = sorted[i] - sorted[i - 1];
    if (gap > 1 && gap <= _maxReportedGap) {
      for (var value = sorted[i - 1] + 1; value < sorted[i]; value++) {
        missing.add(value);
      }
    }
  }

  // 乱序：集号比前面出现过的最大的那个还小。
  final outOfOrder = <int>[];
  var peak = 0;
  for (final value in values) {
    if (value == null) continue;
    if (value < peak) outOfOrder.add(value);
    if (value > peak) peak = value;
  }
  return EpisodeOrder(numbers: own, missing: missing, duplicates: duplicates, outOfOrder: outOfOrder, recognized: recognized, total: own.length);
}

/// 一串集号写成人看的一行：连着的并成一段（`3、7-9、12`）。最多列 [limit] 段，
/// 再多就在最后写省略号。
String formatEpisodeNumbers(List<int> values, {int limit = 8, String more = '…'}) {
  final sorted = values.toSet().toList()..sort();
  if (sorted.isEmpty) return '';
  final ranges = <(int, int)>[];
  var start = sorted.first;
  var previous = start;
  for (var i = 1; i <= sorted.length; i++) {
    final value = i < sorted.length ? sorted[i] : null;
    if (value == previous + 1) {
      previous = value!;
      continue;
    }
    ranges.add((start, previous));
    if (value != null) {
      start = value;
      previous = value;
    }
  }
  final shown = ranges.take(limit).map((range) => range.$1 == range.$2 ? '${range.$1}' : '${range.$1}-${range.$2}');
  return shown.join('、') + (ranges.length > limit ? more : '');
}

// ---------------------------------------------------------------- 按集号重排

/// 按集号重排「播放顺序」（boss 批准的口径：只重排本次播放清单，缓存/离线
/// 重建的排序规则不动）。
///
/// [groups] 给出组（碟/文件夹）的切片：每片内部各自按集号升序重排（集号相同
/// 或没认出集号的按文件名排），片的先后不变——多碟书不会被并成一个序列。
/// 不给 [groups]（或组是空的）时按上级目录切片（离线重建的清单就是这样平铺的）。
/// 返回重排后的完整清单。
List<WebDavEntry> resortFilesByEpisode(
  List<WebDavEntry> files,
  List<WebDavBookGroup>? groups, {
  int maxDepthSlice = 0,
}) {
  final slices = <ListRange>[];
  if (groups != null && groups.isNotEmpty) {
    for (final group in groups) {
      // 目录变化后旧 group 切片可能越界：直接 sublist 会抛 RangeError 让整次排序失败。
      if (group.count > 0 &&
          group.startIndex >= 0 &&
          group.startIndex + group.count <= files.length) {
        slices.add(ListRange(group.startIndex, group.count));
      }
    }
  }
  if (slices.isEmpty) slices.addAll(_slicesByParent(files));
  final out = List<WebDavEntry>.of(files);
  for (final slice in slices) {
    final part = out.sublist(slice.start, slice.start + slice.count);
    part.sort(_episodeThenName);
    out.replaceRange(slice.start, slice.start + slice.count, part);
  }
  return out;
}

/// 一段连续切片（组或同一上级目录）。
class ListRange {
  const ListRange(this.start, this.count);
  final int start;
  final int count;
}

/// 相邻的同上级目录切片（离线平铺清单用）。
List<ListRange> _slicesByParent(List<WebDavEntry> files) {
  String parentOf(String hrefPath) {
    final cut = hrefPath.lastIndexOf('/');
    return cut <= 0 ? '/' : hrefPath.substring(0, cut);
  }

  final ranges = <ListRange>[];
  var start = 0;
  while (start < files.length) {
    final parent = parentOf(files[start].hrefPath);
    var end = start + 1;
    while (end < files.length && parentOf(files[end].hrefPath) == parent) {
      end++;
    }
    ranges.add(ListRange(start, end - start));
    start = end;
  }
  return ranges;
}

int _episodeThenName(WebDavEntry a, WebDavEntry b) {
  final va = episodeNumberOf(a.name)?.value;
  final vb = episodeNumberOf(b.name)?.value;
  if (va != null && vb != null && va != vb) return va.compareTo(vb);
  if (va != null && vb == null) return -1;
  if (va == null && vb != null) return 1;
  final byName = compareNames(a.name, b.name);
  return byName != 0 ? byName : a.hrefPath.compareTo(b.hrefPath);
}
