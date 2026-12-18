import 'package:echoread/business/player/player_controls_section.dart';
import 'package:echoread/business/player/player_progress_section.dart';
import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/widgets/animated_play_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// 播放页控制区/进度区结构回归：实心珊瑚大播放键、图标+文字次要操作、
/// 选中态珊瑚色、粗圆角进度条与等宽时间。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrap(Widget child) {
    return MaterialApp(
      theme: AppTheme.buildDarkTheme(AppTheme.defaultColor),
      home: Scaffold(backgroundColor: const Color(0xFF0A0B0E), body: Center(child: child)),
    );
  }

  PlayerControlsSection controls({
    PlayButtonState playState = PlayButtonState.paused,
    double speed = 1.0,
    LoopMode loopMode = LoopMode.off,
    VoidCallback? onPlay,
    VoidCallback? onLoop,
  }) {
    return PlayerControlsSection(
      playState: playState,
      speed: speed,
      loopMode: loopMode,
      onPreviousTap: () {},
      onNextTap: () {},
      onPlayPauseTap: onPlay ?? () {},
      onQueueTap: () {},
      onSpeedTap: () {},
      onLoopTap: onLoop ?? () {},
      onRewind15Tap: () {},
      onForward15Tap: () {},
    );
  }

  testWidgets('播放键为 92-96pt 实心珊瑚圆钮，图标随状态切换，点击回调', (tester) async {
    var taps = 0;
    await tester.pumpWidget(wrap(controls(onPlay: () => taps++)));
    await tester.pump();

    final key = find.byKey(const ValueKey<String>('player_play_button'));
    expect(key, findsOneWidget);
    final size = tester.getSize(key);
    expect(size.width, inInclusiveRange(92, 96));
    expect(size.height, inInclusiveRange(92, 96));

    final box = tester.widget<Container>(key);
    final decoration = box.decoration! as BoxDecoration;
    final scheme = Theme.of(tester.element(key)).colorScheme;
    expect(decoration.color, scheme.primary);
    expect(decoration.shape, BoxShape.circle);

    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    await tester.tap(key);
    expect(taps, 1);

    await tester.pumpWidget(wrap(controls(playState: PlayButtonState.playing)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
  });

  testWidgets('次要操作为图标+文字；选中项珊瑚色且命中区不小于 44pt', (tester) async {
    await tester.pumpWidget(wrap(controls(speed: 1.5, loopMode: LoopMode.all)));
    await tester.pump();

    expect(find.text('1.5×'), findsOneWidget);
    expect(find.text('player.loop_short'), findsOneWidget);
    expect(find.text('player.queue_short'), findsOneWidget);
    expect(find.byIcon(Icons.speed_rounded), findsOneWidget);
    expect(find.byIcon(Icons.repeat_rounded), findsOneWidget);

    final scheme = Theme.of(tester.element(find.text('player.loop_short'))).colorScheme;
    final loopText = tester.widget<Text>(find.text('player.loop_short'));
    expect(loopText.style?.color, scheme.primary);
    final speedText = tester.widget<Text>(find.text('1.5×'));
    expect(speedText.style?.color, scheme.primary);

    final loopTouch = tester.getSize(
      find.ancestor(of: find.text('player.loop_short'), matching: find.byType(AnimatedContainer)).first,
    );
    expect(loopTouch.width, greaterThanOrEqualTo(44));
    expect(loopTouch.height, greaterThanOrEqualTo(44));
  });

  testWidgets('进度区使用珊瑚轨道并显示等宽时间标签', (tester) async {
    await tester.pumpWidget(wrap(PlayerProgressSection(onSeek: (_) {})));
    await tester.pump();

    final seek = tester.widget<AppSeekBar>(find.byType(AppSeekBar));
    final scheme = Theme.of(tester.element(find.byType(AppSeekBar))).colorScheme;
    expect(seek.activeColor, scheme.primary);
    expect(seek.trackColor, AppTheme.darkTrack);
    expect(seek.trackHeight, greaterThanOrEqualTo(8));

    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('-00:00'), findsOneWidget);
  });
}
