/// 跳过片头片尾：每本书自己的设置 + 纯判断逻辑。
///
/// 判断是纯函数，不依赖播放器，单独测试；真正的 seek 在播放层做
/// （[WebDavPlayback.maybeAutoSkip]）。设置由 [WebDavStore] 按书存取。
class WebDavSkipSettings {
  const WebDavSkipSettings({
    this.introEnabled = false,
    this.introSeconds = 0,
    this.outroEnabled = false,
    this.outroSeconds = 0,
  });

  final bool introEnabled;
  final int introSeconds;
  final bool outroEnabled;
  final int outroSeconds;

  /// 两个开关都关着：界面上等于没设置，持久化里直接清掉。
  bool get isEmpty => !introEnabled && !outroEnabled;

  Map<String, dynamic> toJson() => {
        'i': introEnabled,
        'is': introSeconds,
        'o': outroEnabled,
        'os': outroSeconds,
      };

  static WebDavSkipSettings? fromJson(Object? json) {
    if (json is! Map) return null;
    int intOf(Object? value) => value is int ? value : (value is num ? value.toInt() : 0);
    return WebDavSkipSettings(
      introEnabled: json['i'] == true,
      introSeconds: intOf(json['is']).clamp(0, 3600),
      outroEnabled: json['o'] == true,
      outroSeconds: intOf(json['os']).clamp(0, 3600),
    );
  }
}

/// 现在该不该自动跳片头。要跳的话返回目标位置（毫秒）。
///
/// 位置已经过了片头（续播落在中段、或者用户自己拖过）就不动；片头设置得比整集
/// 只差几秒也不动——那等于把整集跳掉，多半是设错了。
int? skipIntroTargetMs({
  required WebDavSkipSettings? settings,
  required Duration position,
  required Duration? duration,
}) {
  if (settings == null || !settings.introEnabled) return null;
  final intro = Duration(seconds: settings.introSeconds);
  if (intro <= Duration.zero || position >= intro) return null;
  if (duration != null && duration > Duration.zero && intro >= duration - const Duration(seconds: 5)) {
    return null;
  }
  return intro.inMilliseconds;
}

/// 现在该不该跳到下一集（片尾）。
///
/// 没有下一集就不跳：最后一集要正常播完，才能正确记成「整本听完」。
/// 只差一点点的时候也不抢，让它自然播完、自然切集，免得和自动连播打架。
bool shouldSkipOutro({
  required WebDavSkipSettings? settings,
  required Duration position,
  required Duration duration,
  required bool hasNext,
}) {
  if (settings == null || !settings.outroEnabled) return false;
  final outro = Duration(seconds: settings.outroSeconds);
  if (outro <= Duration.zero || !hasNext) return false;
  if (duration <= Duration.zero) return false;
  final remaining = duration - position;
  if (remaining <= Duration.zero || remaining > outro) return false;
  if (remaining < const Duration(milliseconds: 300)) return false;
  // 片头 + 片尾把整集占满的话，刚跳完片头就会被立刻送走，这种设置等于没用。
  if (settings.introEnabled &&
      Duration(seconds: settings.introSeconds) + outro >= duration) {
    return false;
  }
  return true;
}
