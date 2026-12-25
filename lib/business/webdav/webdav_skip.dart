import 'dart:math' as math;

/// 跳过片头片尾 + 音频增强：每本书自己的设置 + 纯判断逻辑。
///
/// 判断是纯函数，不依赖播放器，单独测试；真正的 seek 在播放层做
/// （[WebDavPlayback.maybeAutoSkip]）。设置由 [WebDavStore] 按书存取。
class WebDavSkipSettings {
  const WebDavSkipSettings({
    this.introEnabled = false,
    this.introSeconds = 0,
    this.outroEnabled = false,
    this.outroSeconds = 0,
    this.skipSilence = false,
    this.loudnessNormalize = false,
    this.volumeBoostLevel = 0,
    this.voiceEnhance = false,
  });

  final bool introEnabled;
  final int introSeconds;
  final bool outroEnabled;
  final int outroSeconds;

  /// 跳过静音段（需先对本册做过扫描，段表缓存在本地）。
  final bool skipSilence;

  /// 响度均衡（衰减式）：扫描测得整册偏响时，播放音量自动压到目标响度。
  final bool loudnessNormalize;

  /// 音量增益档位（0=关 1=标准 2=加强）：扫描测得整册偏安静时应用音量到最大，
  /// 并记录需要的增益 dB。iOS AVPlayer 音量上限 1.0，boost 的价值是确保应用
  /// 音量最大 + 告知用户这本书偏安静。
  final int volumeBoostLevel;

  /// 语音增强：把 iOS AudioSession 模式切到 spokenAudio，系统对人声频段做优化。
  final bool voiceEnhance;

  /// 所有开关都关着：界面上等于没设置，持久化里直接清掉。
  bool get isEmpty =>
      !introEnabled && !outroEnabled && !skipSilence && !loudnessNormalize && volumeBoostLevel == 0 && !voiceEnhance;

  Map<String, dynamic> toJson() => {
        'i': introEnabled,
        'is': introSeconds,
        'o': outroEnabled,
        'os': outroSeconds,
        'ss': skipSilence,
        'ln': loudnessNormalize,
        'vb': volumeBoostLevel,
        've': voiceEnhance,
      };

  static WebDavSkipSettings? fromJson(Object? json) {
    if (json is! Map) return null;
    int intOf(Object? value) => value is int ? value : (value is num ? value.toInt() : 0);
    return WebDavSkipSettings(
      introEnabled: json['i'] == true,
      introSeconds: intOf(json['is']).clamp(0, 3600),
      outroEnabled: json['o'] == true,
      outroSeconds: intOf(json['os']).clamp(0, 3600),
      skipSilence: json['ss'] == true,
      loudnessNormalize: json['ln'] == true,
      volumeBoostLevel: intOf(json['vb']).clamp(0, 2),
      voiceEnhance: json['ve'] == true,
    );
  }
}

/// 目标响度（dBFS）。比它响的书开「响度均衡」后音量按比例压下来。
const double loudnessTargetDbfs = -16;

/// 现在该不该跳静音：position 落在某个静音段（毫秒）里 → 返回段尾之后一点点的
/// 目标位置（毫秒）；不在任何段里返回 null。
///
/// [lastSeekTargetMs]：刚 seek 过的目标。seek 完成前的重复节拍会再次命中同一
/// 段，靠它挡住（目标相差 1 秒以内视为同一次）。
int? silenceSeekTargetMs({
  required List<List<int>>? segmentsMs,
  required int positionMs,
  int? lastSeekTargetMs,
}) {
  if (segmentsMs == null || segmentsMs.isEmpty) return null;
  for (final seg in segmentsMs) {
    if (seg.length < 2 || seg[1] <= seg[0]) continue;
    final start = seg[0];
    final end = seg[1];
    if (positionMs < start || positionMs >= end - 80) continue;
    final target = end + 80;
    if (lastSeekTargetMs != null && (target - lastSeekTargetMs).abs() < 1000) return null;
    return target;
  }
  return null;
}

/// 响度均衡的音量系数（衰减式，永远 ≤1.0）：实测整册平均响度 [meanDbfs] 比
/// 目标响时按比例压下来；比目标安静或没有测量值 → 1.0（不动）。
double loudnessVolumeFactor(double? meanDbfs, {double targetDbfs = loudnessTargetDbfs}) {
  if (meanDbfs == null || meanDbfs <= targetDbfs) return 1.0;
  final factor = _dbToLinear(targetDbfs) / _dbToLinear(meanDbfs);
  return factor.clamp(0.05, 1.0);
}

/// 音量增益：本书平均响度比 boost 档位对应的「正常听感」低多少 dB。
/// 返回 null = 不需要 boost（本书响度正常或 boost 关着）。
/// iOS AVPlayer 音量上限 1.0，无法真正放大——这个值的用途：
///   1. 告知用户这本书偏安静（需要在设备侧调高媒体音量）；
///   2. 确保应用音量已经是 1.0（最大）；
///   3. 为将来换用原生音频引擎做真正的 boost 预留参数。
/// [boostLevel]: 0=关 1=标准(阈值 -22dBFS) 2=加强(阈值 -28dBFS)。
double? volumeBoostGainDb(double? meanDbfs, {required int boostLevel}) {
  if (meanDbfs == null || boostLevel <= 0) return null;
  final threshold = boostLevel >= 2 ? -28.0 : -22.0;
  if (meanDbfs >= threshold) return null;
  return threshold - meanDbfs;
}

/// 语音增强对应的 AudioSession 模式（iOS 原生 spokenAudio 模式）。
const String voiceEnhanceAudioMode = 'spokenAudio';

double _dbToLinear(double dbfs) {
  if (dbfs <= -100) return 0.0;
  return math.pow(10.0, dbfs / 20).toDouble();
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
  required bool armed,
}) {
  // 起播点已落在片尾窗口内 → 本次禁用（从片尾附近恢复收听，立刻又被踢去
  // 下一集非常突兀；outroArmed 取「本集见过的最小位置」判定）。
  if (!armed) return false;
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
