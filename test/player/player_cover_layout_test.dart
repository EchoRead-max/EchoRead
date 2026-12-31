import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/player_cover_info_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 播放页封面布局回归：超长/带分隔符的文件名不能把整块内容撑宽，导致外层
/// FittedBox 把封面和文字整体缩成小方块。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('超长文件名下封面仍是正常尺寸', (tester) async {
    const rawTitle =
        'H | 侯-卫-东-官-场-笔-记 | 韩-长-生 | /01 | 初-R-官-C / 12 | --------更多免费素材--唯心阁【VXg点CN】--------公众号【唯心鸽】';
    const item = MediaItem(
      id: 'baidu_1',
      title: rawTitle,
      album: '侯卫东官场笔记',
      artist: '韩长生',
    );

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        backgroundColor: Colors.black,
        body: SizedBox(
          width: 430,
          height: 600,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: PlayerCoverInfoSection(mediaItem: item, playing: false, coverSide: 280),
          ),
        ),
      ),
    ));
    await tester.pump();

    final cover = find.descendant(
      of: find.byType(PlayerCoverInfoSection),
      matching: find.byType(AspectRatio),
    );
    expect(cover, findsOneWidget);
    final rect = tester.getRect(cover);
    // 封面设计宽度 280：即使被 FittedBox 轻微缩放，也不该缩到 200 以下。
    expect(rect.width, greaterThan(200), reason: '长文件名不能把封面缩成小方块');
    expect(rect.height, greaterThan(260), reason: '封面应为 3:4 竖版');
  });
}
