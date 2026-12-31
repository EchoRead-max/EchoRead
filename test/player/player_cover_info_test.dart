import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/player_cover_info_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 播放页封面/标题排版回归：超长文件名不能把整块内容缩成小字小封面。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('cleanTrackTitle：去扩展名/推广尾巴，中文之间的规避连字符合并', () {
    expect(cleanTrackTitle('01.mp3'), '01');
    expect(
      cleanTrackTitle('H｜侯-卫-东-官-场-笔-记｜韩-长-生｜01｜初-R-官-C｜12｜---------更多免费素材-唯心阁【VXG点CN】'),
      'H · 侯卫东官场笔记 · 韩长生 · 01 · 初-R-官-C · 12',
    );
    expect(cleanTrackTitle('普通书名 第01集'), '普通书名 第01集');
  });

  testWidgets('超长文件名不会让 FittedBox 把封面缩小', (tester) async {
    final item = MediaItem(
      id: 'long',
      title: 'H｜侯-卫-东-官-场-笔-记｜韩-长-生｜01｜初-R-官-C｜12｜---------更多免费素材-唯心阁【VXG点CN】---------公众号【唯心鸽】',
      album: '侯卫东官场笔记',
      artist: '小桥老树',
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 390,
          height: 700,
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: PlayerCoverInfoSection(mediaItem: item, playing: false, coverSide: 280),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    final aspect = find.byType(AspectRatio);
    expect(aspect, findsOneWidget);
    final size = tester.getSize(aspect);
    expect(size.width, closeTo(280, 1), reason: '封面宽度应保持 280，不能被长标题带着缩小');
    expect(size.height, closeTo(280 * 4 / 3, 1));
  });
}
