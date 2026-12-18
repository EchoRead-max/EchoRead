import 'dart:async';

import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 「跳过片头片尾」设置：每本书各记一份，播放时自动生效。
///
/// 片头：这一集开播时自动快进到片头结束处；面板里也能对本集立即跳一次。
/// 片尾：快到片尾时自动切下一集（最后一集不切，要正常播完才算「听完」）。
class PlayerSkipSheet extends StatefulWidget {
  const PlayerSkipSheet({super.key});

  static Future<void> show(BuildContext context) =>
      showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const PlayerSkipSheet());

  @override
  State<PlayerSkipSheet> createState() => _PlayerSkipSheetState();
}

class _PlayerSkipSheetState extends State<PlayerSkipSheet> {
  static const List<int> _presets = [10, 15, 30, 60];
  static const int _step = 5;
  static const int _minSeconds = 5;
  static const int _maxSeconds = 600;

  String? _bookKey;
  String _bookName = '';
  bool _introEnabled = false;
  int _introSeconds = 30;
  bool _outroEnabled = false;
  int _outroSeconds = 20;

  @override
  void initState() {
    super.initState();
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    _bookKey = WebDavPlayback.skipBookKey(extras);
    final item = PlayerUtils.getCurrentMediaItem();
    _bookName = (item?.album?.trim().isNotEmpty ?? false) ? item!.album!.trim() : (item?.title ?? '');
    final settings = _bookKey == null ? null : WebDavStore.loadSkip(_bookKey!);
    if (settings != null) {
      _introEnabled = settings.introEnabled;
      _introSeconds = settings.introSeconds;
      _outroEnabled = settings.outroEnabled;
      _outroSeconds = settings.outroSeconds;
    }
  }

  void _save() {
    final key = _bookKey;
    if (key == null) return;
    WebDavStore.saveSkip(
      key,
      WebDavSkipSettings(
        introEnabled: _introEnabled,
        introSeconds: _introEnabled ? _introSeconds : 0,
        outroEnabled: _outroEnabled,
        outroSeconds: _outroEnabled ? _outroSeconds : 0,
      ),
    );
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
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                AppIconBox(icon: Icons.content_cut_rounded, color: primary, size: 42),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'player.skip_title'.tr(),
                        style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                      ),
                      if (_bookName.isNotEmpty)
                        Text(
                          _bookName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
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
                style: TextStyle(fontSize: 13.5, color: AppUi.textSecondary(context)),
              ),
            ] else ...[
              const SizedBox(height: 12),
              _buildBlock(context, intro: true),
              const SizedBox(height: 10),
              _buildBlock(context, intro: false),
              const SizedBox(height: 10),
              Text(
                'player.skip_outro_note'.tr(),
                style: TextStyle(fontSize: 12, height: 1.5, color: AppUi.textTertiary(context)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBlock(BuildContext context, {required bool intro}) {
    final primary = Theme.of(context).colorScheme.primary;
    final enabled = intro ? _introEnabled : _outroEnabled;
    final seconds = intro ? _introSeconds : _outroSeconds;
    return Container(
      padding: EdgeInsets.fromLTRB(14, 6, 8, intro && enabled ? 4 : 12),
      decoration: BoxDecoration(color: AppUi.fillColor(context), borderRadius: BorderRadius.circular(14)),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  intro ? 'player.skip_intro_auto'.tr() : 'player.skip_outro_auto'.tr(),
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: AppUi.textPrimary(context)),
                ),
              ),
              Switch(
                value: enabled,
                onChanged: (value) {
                  setState(() {
                    if (intro) {
                      _introEnabled = value;
                    } else {
                      _outroEnabled = value;
                    }
                  });
                  _save();
                },
              ),
            ],
          ),
          if (enabled) ...[
            const SizedBox(height: 2),
            Row(
              children: [
                for (final preset in _presets)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(
                        '$preset',
                        style: TextStyle(
                          fontSize: 12,
                          color: seconds == preset ? primary : AppUi.textSecondary(context),
                        ),
                      ),
                      selected: seconds == preset,
                      selectedColor: AppUi.primaryContainer(context),
                      backgroundColor: AppUi.cardColor(context),
                      showCheckmark: false,
                      side: BorderSide(color: seconds == preset ? primary.withValues(alpha: 0.5) : Colors.transparent),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onSelected: (_) => _setSeconds(intro: intro, seconds: preset),
                    ),
                  ),
                const Spacer(),
                IconButton(
                  tooltip: '-$_step s',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _setSeconds(intro: intro, seconds: seconds - _step),
                  icon: const Icon(Icons.remove_circle_outline_rounded, size: 22),
                ),
                SizedBox(
                  width: 58,
                  child: Center(
                    child: Text(
                      'player.skip_seconds'.tr(namedArgs: {'n': '$seconds'}),
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: primary),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '+$_step s',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _setSeconds(intro: intro, seconds: seconds + _step),
                  icon: const Icon(Icons.add_circle_outline_rounded, size: 22),
                ),
              ],
            ),
            if (intro)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () {
                    unawaited(PlayerUtils.seek(Duration(seconds: seconds)));
                    if (mounted) Navigator.of(context).pop();
                  },
                  icon: const Icon(Icons.fast_forward_rounded, size: 18),
                  label: Text('player.skip_intro_now'.tr(), style: const TextStyle(fontSize: 13)),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
