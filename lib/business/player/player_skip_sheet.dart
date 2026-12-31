import 'dart:async';
import 'dart:io';

import 'package:echoread/main.dart' show player;
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_silence_skipper.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

/// 「跳过片头片尾」设置：每本书各记一份，播放时自动生效。
///
/// 片头：这一集开播时自动快进到片头结束处；面板里也能对本集立即跳一次。
/// 片尾：快到片尾时自动切下一集（最后一集不切，要正常播完才算「听完」）。
class PlayerSkipSheet extends StatefulWidget {
  const PlayerSkipSheet({super.key});

  static Future<void> show(BuildContext context) => showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (_) => const PlayerSkipSheet(),
  );

  @override
  State<PlayerSkipSheet> createState() => _PlayerSkipSheetState();
}

class _PlayerSkipSheetState extends State<PlayerSkipSheet> {
  static const List<int> _presets = [10, 15, 30, 60];
  static const int _step = 5;
  static const int _minSeconds = 5;
  static const int _maxSeconds = 600;

  String? _bookKey;
  String? _scopeKey;
  String _bookName = '';
  bool _introEnabled = false;
  int _introSeconds = 30;
  bool _outroEnabled = false;
  int _outroSeconds = 20;
  bool _skipSilence = false;
  bool _loudnessNormalize = false;
  bool _scanning = false;
  int _volumeBoostLevel = 0;
  bool _voiceEnhance = false;
  bool _isBaidu = false;

  @override
  void initState() {
    super.initState();
    final extras =
        PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    _isBaidu = WebDavPlayback.isBaiduExtras(extras);
    _bookKey = WebDavPlayback.skipBookKey(extras);
    _scopeKey = WebDavPlayback.skipScopeKey(extras);
    final item = PlayerUtils.getCurrentMediaItem();
    _bookName = (item?.album?.trim().isNotEmpty ?? false)
        ? item!.album!.trim()
        : (item?.title ?? '');
    final baiduFolder = extras['baiduFolderPath'];
    if (baiduFolder is String && baiduFolder.isNotEmpty) {
      final segments = baiduFolder
          .split('/')
          .where((s) => s.isNotEmpty)
          .toList();
      _bookName = segments.isEmpty ? 'webdav.netdisk'.tr() : segments.last;
    }
    final settings = _bookKey == null
        ? null
        : WebDavStore.loadSkip(_bookKey!, scopeKey: _scopeKey);
    if (settings != null) {
      _introEnabled = settings.introEnabled;
      _introSeconds = settings.introSeconds;
      _outroEnabled = settings.outroEnabled;
      _outroSeconds = settings.outroSeconds;
      _skipSilence = settings.skipSilence;
      _loudnessNormalize = settings.loudnessNormalize;
      _volumeBoostLevel = settings.volumeBoostLevel;
      _voiceEnhance = settings.voiceEnhance;
    }
  }

  void _save() {
    final key = _bookKey;
    if (key == null) return;
    WebDavStore.saveSkip(
      key,
      // 关掉开关也保留秒数：开关本身决定是否生效，秒数清零会让下次打开时
      // 「开了等于没开」。
      WebDavSkipSettings.compose(
        introEnabled: _introEnabled,
        introSeconds: _introSeconds,
        outroEnabled: _outroEnabled,
        outroSeconds: _outroSeconds,
        skipSilence: _skipSilence,
        loudnessNormalize: _loudnessNormalize,
        volumeBoostLevel: _volumeBoostLevel,
        voiceEnhance: _voiceEnhance,
      ),
      scopeKey: _scopeKey,
    );
    WebDavSilenceSkipper.onSettingsChanged();
  }

  void _setSeconds({required bool intro, required int seconds}) {
    setState(() {
      final clamped = seconds.clamp(_minSeconds, _maxSeconds);
      if (intro) {
        _introSeconds = clamped;
      } else {
        _outroSeconds = clamped;
      }
    });
    _save();
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                AppIconBox(
                  icon: Icons.graphic_eq_rounded,
                  color: primary,
                  size: 42,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'player.skip_title'.tr(),
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                          color: AppUi.textPrimary(context),
                        ),
                      ),
                      if (_bookName.isNotEmpty)
                        Text(
                          _bookName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppUi.textSecondary(context),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            if (_bookKey == null) ...[
              const SizedBox(height: 24),
              Text(
                'player.skip_none_hint'.tr(),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  color: AppUi.textSecondary(context),
                ),
              ),
            ] else ...[
              const SizedBox(height: 12),
              if (!_isBaidu && !Platform.isIOS) ...[
                _buildPlatformNote(context),
                const SizedBox(height: 10),
              ],
              _buildBlock(context, intro: true),
              const SizedBox(height: 10),
              _buildBlock(context, intro: false),
              if (!_isBaidu) ...[
                const SizedBox(height: 10),
                Text(
                  'player.audio_enhance_title'.tr(),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppUi.textSecondary(context),
                  ),
                ),
                const SizedBox(height: 6),
                _buildSilenceBlock(context),
                const SizedBox(height: 10),
                _buildLoudnessBlock(context),
                const SizedBox(height: 10),
                _buildBoostBlock(context),
                const SizedBox(height: 10),
                _buildVoiceEnhanceBlock(context),
                const SizedBox(height: 10),
              ] else
                const SizedBox(height: 10),
              Text(
                !_isBaidu && _skipSilence
                    ? 'player.skip_silence_note_on'.tr()
                    : 'player.skip_outro_note'.tr(),
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: AppUi.textTertiary(context),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 当前平台没有原生音频扫描时的说明：相关开关保留但禁用，避免“开了没效果”。
  Widget _buildPlatformNote(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: AppUi.fillColor(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(
        'player.audio_scan_ios_only'.tr(),
        style: TextStyle(
          fontSize: 12,
          height: 1.45,
          color: AppUi.textSecondary(context),
        ),
      ),
    );
  }

  /// 需要平均响度的开关打开时，扫一次当前已缓存的本集；没缓存就等播放节拍补扫。
  void _scanIfNeeded() {
    if (!Platform.isIOS || _scanning) return;
    setState(() => _scanning = true);
    unawaited(() async {
      try {
        await WebDavSilenceSkipper.scanCurrentBook(_bookPathForScan());
      } catch (_) {
        // 扫描失败静默收尾：下面 finally 把 _scanning 复位，转圈不能一直转下去。
      } finally {
        if (mounted) setState(() => _scanning = false);
      }
    }());
  }

  /// 「音量增益」块：三档选择。
  Widget _buildBoostBlock(BuildContext context) {
    const labels = {
      0: 'player.boost_off',
      1: 'player.boost_std',
      2: 'player.boost_strong',
    };
    final enabled = Platform.isIOS;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 12),
      decoration: BoxDecoration(
        color: AppUi.fillColor(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'player.volume_boost'.tr(),
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w500,
              color: AppUi.textPrimary(context),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'player.volume_boost_sub'.tr(),
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: AppUi.textTertiary(context),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              for (final level in [0, 1, 2])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(
                      labels[level]!.tr(),
                      style: TextStyle(
                        fontSize: 12,
                        color: _volumeBoostLevel == level
                            ? Theme.of(context).colorScheme.primary
                            : AppUi.textSecondary(context),
                      ),
                    ),
                    selected: _volumeBoostLevel == level,
                    selectedColor: AppUi.primaryContainer(context),
                    backgroundColor: AppUi.cardColor(context),
                    showCheckmark: false,
                    side: BorderSide(
                      color: _volumeBoostLevel == level
                          ? Theme.of(context).colorScheme.primary
                                .withValues(alpha: 0.5)
                          : Colors.transparent,
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: enabled
                        ? (_) {
                            setState(() => _volumeBoostLevel = level);
                            _save();
                            if (level > 0) _scanIfNeeded();
                          }
                        : null,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 「语音增强」块：开关。
  Widget _buildVoiceEnhanceBlock(BuildContext context) {
    final enabled = Platform.isIOS;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 12),
      decoration: BoxDecoration(
        color: AppUi.fillColor(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'player.voice_enhance'.tr(),
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: AppUi.textPrimary(context),
                  ),
                ),
                Text(
                  'player.voice_enhance_sub'.tr(),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: AppUi.textTertiary(context),
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: _voiceEnhance,
            onChanged: enabled
                ? (value) {
                    setState(() => _voiceEnhance = value);
                    _save();
                    // 即时切换 AudioSession 模式（iOS spokenAudio 模式真人声增强）。
                    WebDavSilenceSkipper.applyVoiceEnhance(value);
                  }
                : null,
          ),
        ],
      ),
    );
  }

  /// 「跳过静音段」块：开关 + 扫描状态。
  Widget _buildSilenceBlock(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final enabled = Platform.isIOS;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 12),
      decoration: BoxDecoration(
        color: AppUi.fillColor(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'player.skip_silence'.tr(),
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: AppUi.textPrimary(context),
                  ),
                ),
              ),
              Switch(
                value: _skipSilence,
                onChanged: enabled
                    ? (value) {
                        setState(() => _skipSilence = value);
                        _save();
                        // 打开就扫当前这一集：有本地缓存才有段表，播到静音段才会跳。
                        if (value) _scanIfNeeded();
                      }
                    : null,
              ),
            ],
          ),
          if (_scanning)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: primary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'player.skip_silence_scanning'.tr(),
                    style: TextStyle(
                      fontSize: 12,
                      color: AppUi.textSecondary(context),
                    ),
                  ),
                ],
              ),
            )
          else if (_skipSilence)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                'player.skip_silence_note'.tr(),
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: AppUi.textTertiary(context),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 「响度均衡」块。
  Widget _buildLoudnessBlock(BuildContext context) {
    final enabled = Platform.isIOS;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 12),
      decoration: BoxDecoration(
        color: AppUi.fillColor(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'player.loudness_norm'.tr(),
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: AppUi.textPrimary(context),
                  ),
                ),
                Text(
                  'player.loudness_norm_sub'.tr(),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: AppUi.textTertiary(context),
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: _loudnessNormalize,
            onChanged: enabled
                ? (value) {
                    setState(() => _loudnessNormalize = value);
                    _save();
                    if (value) _scanIfNeeded();
                  }
                : null,
          ),
        ],
      ),
    );
  }

  /// 扫描用的是正在播的这本书。
  String _bookPathForScan() {
    final point = WebDavPlayback.currentPoint();
    return point?.bookPath ?? '';
  }

  Widget _buildBlock(BuildContext context, {required bool intro}) {
    final primary = Theme.of(context).colorScheme.primary;
    final enabled = intro ? _introEnabled : _outroEnabled;
    final seconds = intro ? _introSeconds : _outroSeconds;
    return Container(
      padding: EdgeInsets.fromLTRB(14, 6, 8, intro && enabled ? 4 : 12),
      decoration: BoxDecoration(
        color: AppUi.fillColor(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  intro
                      ? 'player.skip_intro_auto'.tr()
                      : 'player.skip_outro_auto'.tr(),
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: AppUi.textPrimary(context),
                  ),
                ),
              ),
              Switch(
                value: enabled,
                onChanged: (value) {
                  setState(() {
                    if (intro) {
                      _introEnabled = value;
                      if (value) {
                        _introSeconds = WebDavSkipSettings.normalizeOnEnable(
                          _introSeconds,
                          fallback: 30,
                          min: _minSeconds,
                        );
                      }
                    } else {
                      _outroEnabled = value;
                      if (value) {
                        _outroSeconds = WebDavSkipSettings.normalizeOnEnable(
                          _outroSeconds,
                          fallback: 20,
                          min: _minSeconds,
                        );
                      }
                    }
                  });
                  _save();
                },
              ),
            ],
          ),
          if (enabled) ...[
            const SizedBox(height: 2),
            // 窄屏/大字号下四档预设 + 加减按钮可能超过行宽：横滑兜底，不让整行溢出。
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final preset in _presets)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        label: Text(
                          '$preset',
                          style: TextStyle(
                            fontSize: 12,
                            color: seconds == preset
                                ? primary
                                : AppUi.textSecondary(context),
                          ),
                        ),
                        selected: seconds == preset,
                        selectedColor: AppUi.primaryContainer(context),
                        backgroundColor: AppUi.cardColor(context),
                        showCheckmark: false,
                        side: BorderSide(
                          color: seconds == preset
                              ? primary.withValues(alpha: 0.5)
                              : Colors.transparent,
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: (_) =>
                            _setSeconds(intro: intro, seconds: preset),
                      ),
                    ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '-$_step s',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        _setSeconds(intro: intro, seconds: seconds - _step),
                    icon: const Icon(
                      Icons.remove_circle_outline_rounded,
                      size: 22,
                    ),
                  ),
                  SizedBox(
                    width: 58,
                    child: Center(
                      child: Text(
                        'player.skip_seconds'.tr(namedArgs: {'n': '$seconds'}),
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: primary,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '+$_step s',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        _setSeconds(intro: intro, seconds: seconds + _step),
                    icon: const Icon(
                      Icons.add_circle_outline_rounded,
                      size: 22,
                    ),
                  ),
                ],
              ),
            ),
            if (intro)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () {
                    // 位置守卫：已经过了片头的用户不往回抽。
                    if (player.position < Duration(seconds: seconds)) {
                      // 只有本来就在播（或 completed 残留播放态需要重新出声）才在
                      // 跳完补 play；暂停态跳片头只移动位置，不能自己响起来。
                      final wasActive =
                          player.playing ||
                          player.processingState == ProcessingState.completed;
                      final firesAtStart = WebDavSleepTimer.fires;
                      final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
                      bool aborted() =>
                          WebDavSleepTimer.fires != firesAtStart ||
                          AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
                          AudioRouteGuard.isInterrupted;
                      unawaited(() async {
                        final ok = await PlayerUtils.seekWithResult(
                          Duration(seconds: seconds),
                        );
                        if (!ok || !wasActive || aborted()) return;
                        // completed 态下 startPlayback 会被 just_audio 本地短路
                        // （playing 残留 true）——pause+play 才真正出声。等待
                        // loading 期间用户按了暂停/定时收尾则让位，不能又响起来。
                        await PlayerUtils.ensureAudibleAfterSkip(
                          shouldAbort: aborted,
                        );
                      }());
                    }
                    if (mounted) Navigator.of(context).pop();
                  },
                  icon: const Icon(Icons.fast_forward_rounded, size: 18),
                  label: Text(
                    'player.skip_intro_now'.tr(),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
