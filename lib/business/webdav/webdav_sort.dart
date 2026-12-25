/// 文件名排序：按“人读的顺序”排。`第2回` 排在 `第10回` 前面，`第十一回` 排在
/// `第二十回` 前面。
///
/// 把名字拆成一串片段，逐片段比较：
/// * 数字片段按数值比。阿拉伯数字、全角数字、圈码（①…⑳）、中文数字（一二三…十百千万亿，
///   含大写壹贰叁）都算数字，所以 `第1回` 和 `第一回` 是相等的。
/// * 文字片段不分大小写、全角转半角后按字典序。
/// * 数字片段排在文字片段前面。这一条定死了顺序是严格全序（有传递性），
///   否则中文数字按数值比、又按原文字典序和别的字比，三者放一起会打架。
///
/// 这是纯函数，不依赖 Flutter，方便单独测试。书架、章节列表、离线重建都用它。
library;

const Map<String, int> _zhDigits = {
  '零': 0, '〇': 0,
  '一': 1, '二': 2, '两': 2, '三': 3, '四': 4,
  '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
  '壹': 1, '贰': 2, '叁': 3, '肆': 4, '伍': 5,
  '陆': 6, '柒': 7, '捌': 8, '玖': 9,
};

const Map<String, int> _zhUnits = {
  '十': 10, '拾': 10,
  '百': 100, '佰': 100,
  '千': 1000, '仟': 1000,
};

/// 两个名字在同一位置的片段都以这些字开头时，按这里的先后比：「上卷 / 中卷 / 下卷」
/// 排成上中下。只在两边都命中时才生效，其它标题不受影响。
const Map<String, int> _ordinalWords = {'上': 0, '中': 1, '下': 2, '前': 0, '后': 2};

const Map<String, int> _zhBigUnits = {
  '万': 10000, '萬': 10000,
  '亿': 100000000, '億': 100000000,
};

/// 比较两个文件名，负数表示 [a] 排前面。
int compareNames(String a, String b) {
  final left = _tokenize(a);
  final right = _tokenize(b);
  final common = left.length < right.length ? left.length : right.length;
  for (var i = 0; i < common; i++) {
    final x = left[i];
    final y = right[i];
    if (x.value != null && y.value != null) {
      var result = x.value!.compareTo(y.value!);
      if (result != 0) return result;
      // 数值一样时补零少的排前面：`1` 在 `01` 前。
      result = x.leadingZeros.compareTo(y.leadingZeros);
      if (result != 0) return result;
    } else if (x.value != null) {
      return -1; // 数字片段排在文字片段前面
    } else if (y.value != null) {
      return 1;
    } else {
      // 序数字先后不同就按它；一样（「上册」对「上海往事」）再退回字典序。
      final rank = (x.ordinal == null || y.ordinal == null) ? 0 : x.ordinal!.compareTo(y.ordinal!);
      if (rank != 0) return rank;
      final result = x.text.compareTo(y.text);
      if (result != 0) return result;
    }
  }
  // 前面都一样时短的排前面：`1` 在 `1b` 前。
  return left.length - right.length;
}

class _Tok {
  _Tok.text(this.text)
      : value = null,
        leadingZeros = 0,
        ordinal = _ordinalOf(text);

  const _Tok.number(this.text, this.value, this.leadingZeros)
      : ordinal = null;

  /// 归一化后的原文（小写、全角转半角）。
  final String text;

  /// 数字片段的数值；文字片段为 null。
  final BigInt? value;
  final int leadingZeros;

  /// 序数字（上/中/下/前/后）的先后；别的片段为 null。
  final int? ordinal;
}

bool _isAsciiDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

bool _isZhNumeral(int codeUnit) {
  final char = String.fromCharCode(codeUnit);
  return _zhDigits.containsKey(char) || _zhUnits.containsKey(char) || _zhBigUnits.containsKey(char);
}

/// 归一化：全角数字/字母转半角、圈码转数字、转小写、去掉零宽字符。逐字符一比一替换。
String _normalize(String name) {
  final out = StringBuffer();
  for (final rune in name.runes) {
    if (rune > 0xFFFF) {
      out.writeCharCode(rune); // emoji 等，原样保留
    } else if (rune >= 0xFF10 && rune <= 0xFF19) {
      out.writeCharCode(rune - 0xFF10 + 0x30);
    } else if (rune >= 0xFF21 && rune <= 0xFF3A) {
      out.writeCharCode(rune - 0xFF21 + 0x41);
    } else if (rune >= 0xFF41 && rune <= 0xFF5A) {
      out.writeCharCode(rune - 0xFF41 + 0x61);
    } else if (rune >= 0x2460 && rune <= 0x2473) {
      out.write('${rune - 0x2460 + 1}');
    } else if (rune >= 0x3251 && rune <= 0x325F) {
      out.write('${rune - 0x3251 + 21}');
    } else if (rune == 0x200B || rune == 0x200C || rune == 0x200D || rune == 0xFEFF) {
      // 零宽字符：丢掉
    } else {
      out.writeCharCode(rune);
    }
  }
  return out.toString().toLowerCase();
}

List<_Tok> _tokenize(String name) {
  final text = _normalize(name);
  final tokens = <_Tok>[];
  final buffer = StringBuffer();
  var kind = _Kind.none;

  void flush() {
    if (buffer.isEmpty) return;
    final raw = buffer.toString();
    if (kind == _Kind.digits) {
      var zeros = 0;
      while (zeros < raw.length && raw.codeUnitAt(zeros) == 0x30) {
        zeros++;
      }
      final digits = raw.substring(zeros);
      tokens.add(_Tok.number(raw, BigInt.parse(digits.isEmpty ? '0' : digits), digits.isEmpty ? 0 : zeros));
    } else if (kind == _Kind.zh) {
      tokens.add(_Tok.number(raw, _parseZh(raw), 0));
    } else {
      tokens.add(_Tok.text(raw));
    }
    buffer.clear();
  }

  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    final next = _isAsciiDigit(unit)
        ? _Kind.digits
        : _isZhNumeral(unit)
            ? _Kind.zh
            : _Kind.text;
    if (next != kind && buffer.isNotEmpty) flush();
    kind = next;
    buffer.writeCharCode(unit);
  }
  flush();
  return tokens;
}

/// 文字片段以序数字开头时返回它的序号，否则 null。
int? _ordinalOf(String text) {
  if (text.isEmpty) return null;
  return _ordinalWords[String.fromCharCode(text.codeUnitAt(0))];
}

enum _Kind { none, text, digits, zh }

/// 解析中文数字。`二十一` = 21，`十二` = 12，`十` = 10，`一百零三` = 103，
/// `十万` = 100000，`二〇二四` = 2024（中间没有位权的连续数字按逐位读）。
BigInt _parseZh(String raw) {
  var total = BigInt.zero;
  var section = BigInt.zero;
  var number = BigInt.zero;
  var previousWasDigit = false;
  for (final rune in raw.runes) {
    final char = String.fromCharCode(rune);
    final digit = _zhDigits[char];
    if (digit != null) {
      final d = BigInt.from(digit);
      if (previousWasDigit) {
        // 「二〇二四」这种逐位写的年份式数字
        number = number * BigInt.from(10) + d;
      } else {
        number = d;
      }
      previousWasDigit = true;
      continue;
    }
    previousWasDigit = false;
    final unit = _zhUnits[char];
    if (unit != null) {
      // 「十二」「十」前面没有数字时按「一十二」「一十」算
      section += (number == BigInt.zero ? BigInt.one : number) * BigInt.from(unit);
      number = BigInt.zero;
      continue;
    }
    final big = _zhBigUnits[char];
    if (big != null) {
      section = (section + number) * BigInt.from(big);
      total += section;
      section = BigInt.zero;
      number = BigInt.zero;
    }
  }
  return total + section + number;
}

/// 一串中文数字的值：`二十一` = 21、`十二` = 12、`二〇二四` = 2024。
/// 只要有一个不是数字的字就返回 null。给集号识别用（文件名里的 `第十二回`）。
/// 超过 9 位的超大数字不当集号（与 episodeNumberOf 的上限一致）。
int? parseZhNumeral(String raw) {
  if (raw.isEmpty) return null;
  for (final rune in raw.runes) {
    if (rune > 0xFFFF || !_isZhNumeral(rune)) return null;
  }
  final value = _parseZh(raw);
  final max = BigInt.from(999999999);
  if (value <= BigInt.zero || value > max) return null;
  return value.toInt();
}
