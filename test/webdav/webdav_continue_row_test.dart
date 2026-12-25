import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_shelf_sections.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 继续收听卡片的封面必须和书架书格走同一份刮削封面，
/// 不能只传 bookPath 然后对「只有豆瓣图」的书显示占位符。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  testWidgets('继续收听卡片带刮削封面 URL', (tester) async {
    const bookPath = '/dav/封面书';
    WebDavMetadata.save(
      bookPath,
      const WebDavMeta(
        title: '封面书',
        author: '作者',
        description: '',
        coverUrl: 'https://example.com/cover.jpg',
      ),
    );

    const book = ShelfBook(path: bookPath, name: '封面书', section: '分类');
    final progress = WebDavProgress(
      bookPath: bookPath,
      fileIndex: 2,
      fileName: '03.mp3',
      filePath: '03.mp3',
      positionInFile: 30,
      fileDuration: 600,
      fileCount: 10,
      partialList: false,
      updatedAt: DateTime.now().toIso8601String(),
    );

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ContinueListeningRow(
          config: null,
          entries: [ContinueListeningEntry(progress: progress, book: book)],
          onPlay: (_) {},
          onOpen: (_) {},
        ),
      ),
    ));
    await tester.pump();

    final cover = tester.widget<BookCover>(find.byType(BookCover));
    expect(cover.metaCoverUrl, 'https://example.com/cover.jpg');
  });
}
