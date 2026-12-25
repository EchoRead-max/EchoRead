import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:flutter_test/flutter_test.dart';

/// 百度源锁屏/通知标题：正常模式清掉推广尾巴，隐私模式不露文件名/书名。
void main() {
  test('正常模式：文件名清理后再进 MediaItem', () {
    final source = BaiduStreamAudioSource(
      fsId: 1,
      path: '/书/01.mp3',
      name: 'H｜侯-卫-东-官-场-笔-记｜01｜---------更多免费素材-公众号【广告】.mp3',
      size: 100,
    );
    final tag = source.tag as MediaItem;
    expect(tag.title, isNot(contains('公众号')));
    expect(tag.title, isNot(contains('更多免费')));
    expect(tag.title, contains('侯卫东官场笔记'));
    expect(tag.album, '百度网盘');
  });

  test('隐私模式：锁屏只显示占位标题，不露书名/文件名', () {
    final source = BaiduStreamAudioSource(
      fsId: 1,
      path: '/书/01.mp3',
      name: '侯卫东官场笔记 第01集.mp3',
      size: 100,
      privacy: true,
      privacyTitle: '♪ 2/10',
    );
    final tag = source.tag as MediaItem;
    expect(tag.title, '♪ 2/10');
    expect(tag.title, isNot(contains('侯卫东')));
    expect(tag.album, 'EchoRead');
  });
}
