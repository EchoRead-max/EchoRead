import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_history_page.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 历史真实位置：开段带真实位置、播放节拍刷新当前首条位置、暂停结算持久化、
/// 历史续播优先本机该集进度、否则回退历史自身位置。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  var clock = DateTime(2026, 12, 20, 10);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavListenLog.resetSession();
    WebDavListenLog.resetCache();
    WebDavListenLog.useTimer = false;
    clock = DateTime(2026, 12, 20, 10);
    WebDavListenLog.now = () => clock;
  });

  MediaItem dav(String bookPath, String filePath) => MediaItem(
        id: 'webdav_${bookPath}_$filePath',
        title: '第1集',
        album: '书',
        extras: {
          'sourceType': WebDavPlayback.sourceType,
          'webdavBookPath': bookPath,
          'webdavBookName': '书',
          'webdavFileIndex': 0,
          'webdavFilePath': filePath,
        },
      );

  test('开段记录真实起始位置，节拍更新当前位置且不新增历史条数、不改开始时间', () async {
    WebDavListenLog.onPlayerState(true, dav('/b', 'a.mp3'), positionSeconds: 123.5);
    expect(WebDavListenLog.history().single.positionSeconds, 123.5);
    final startedAt = WebDavListenLog.history().single.at;

    clock = clock.add(const Duration(minutes: 3));
    WebDavListenLog.notePosition(303.25);
    expect(WebDavListenLog.history(), hasLength(1));
    expect(WebDavListenLog.history().single.positionSeconds, 303.25);
    expect(WebDavListenLog.history().single.at, startedAt, reason: '位置刷新不能把条目时间改成最新心跳时间');

    // 暂停结算后位置落盘：清内存缓存重读仍在。
    WebDavListenLog.onPlayerState(false, dav('/b', 'a.mp3'), positionSeconds: 305);
    WebDavListenLog.resetCache();
    await Future<void>.delayed(Duration.zero);
    expect(WebDavListenLog.history().single.positionSeconds, 305);
  });

  test('换集后旧集残余节拍位置不写进新集历史', () {
    WebDavListenLog.onPlayerState(true, dav('/b', 'a.mp3'), positionSeconds: 10);
    WebDavListenLog.onPlayerState(true, dav('/b', 'b.mp3'), positionSeconds: 2);
    WebDavListenLog.notePosition(999);
    final list = WebDavListenLog.history();
    expect(list.first.filePath, 'b.mp3');
    expect(list.first.positionSeconds, 999);
    expect(list[1].filePath, 'a.mp3');
    expect(list[1].positionSeconds, 10, reason: 'a 集离开时的位置保持为最后已知位置，不被 b 集覆盖');
  });

  test('resolveResumeSeconds：本机该集进度优先，否则回退历史位置并做有限值保护', () {
    final progress = WebDavProgress(
      bookPath: '/b',
      fileIndex: 0,
      fileName: 'a.mp3',
      positionInFile: 50,
      fileDuration: 300,
      fileCount: 2,
      updatedAt: '2026-12-20T09:00:00.000',
    );
    expect(
      WebDavHistoryPage.resolveResumeSeconds(progress: progress, filePath: 'a.mp3', historyPositionSeconds: 120),
      50,
    );
    // 本机进度停在另一集：用历史条目自己那一集的位置。
    expect(
      WebDavHistoryPage.resolveResumeSeconds(progress: progress, filePath: 'b.mp3', historyPositionSeconds: 120),
      120,
    );
    // 没有进度、历史位置异常（负数/NaN）：回 0。
    expect(
      WebDavHistoryPage.resolveResumeSeconds(progress: null, filePath: 'b.mp3', historyPositionSeconds: -5),
      0,
    );
    expect(
      WebDavHistoryPage.resolveResumeSeconds(progress: null, filePath: 'b.mp3', historyPositionSeconds: double.nan),
      0,
    );
  });
}
