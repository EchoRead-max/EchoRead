import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 音频格式支持矩阵：FLAC/WAV 双端可用；Ogg/Opus 仅 Android；AIFF/CAF 仅 iOS；
/// APE/WMA 两端都没有原生解码器，列表里不假装可播。
void main() {
  WebDavEntry entry(String name) => WebDavEntry(
        hrefPath: '/dav/$name',
        name: name,
        isCollection: false,
      );

  test('WebDAV 播放列表按平台过滤', () {
    bool ios(String name) => isPlayableEntry(entry(name), ios: true);
    bool android(String name) => isPlayableEntry(entry(name), ios: false);

    expect(ios('01.flac'), isTrue);
    expect(android('01.flac'), isTrue);
    expect(ios('01.wav'), isTrue);
    expect(android('01.wav'), isTrue);

    expect(ios('01.aiff'), isTrue, reason: 'AVFoundation 原生支持 AIFF');
    expect(android('01.aiff'), isFalse, reason: 'ExoPlayer 没有 AIFF 提取器');
    expect(ios('01.caf'), isTrue);
    expect(android('01.caf'), isFalse);
    expect(ios('01.m4r'), isTrue);
    expect(android('01.m4r'), isTrue);

    expect(ios('01.ogg'), isFalse, reason: 'AVPlayer 不支持 Ogg');
    expect(android('01.ogg'), isTrue);
    expect(ios('01.opus'), isFalse);
    expect(android('01.opus'), isTrue);

    expect(ios('01.ape'), isFalse, reason: 'APE 无原生解码器');
    expect(android('01.ape'), isFalse);
    expect(ios('01.wma'), isFalse);
    expect(android('01.wma'), isFalse);
  });

  test('百度网盘音频过滤与 WebDAV 同口径', () {
    expect(BaiduAudioFilter.isAudio('/a/01.flac', ios: true), isTrue);
    expect(BaiduAudioFilter.isAudio('/a/01.flac', ios: false), isTrue);
    expect(BaiduAudioFilter.isAudio('/a/01.ogg', ios: true), isFalse);
    expect(BaiduAudioFilter.isAudio('/a/01.ogg', ios: false), isTrue);
    expect(BaiduAudioFilter.isAudio('/a/01.opus', ios: true), isFalse);
    expect(BaiduAudioFilter.isAudio('/a/01.opus', ios: false), isTrue);
    expect(BaiduAudioFilter.isAudio('/a/01.aiff', ios: true), isTrue);
    expect(BaiduAudioFilter.isAudio('/a/01.aiff', ios: false), isFalse);
    expect(BaiduAudioFilter.isAudio('/a/01.caf', ios: true), isTrue);
    expect(BaiduAudioFilter.isAudio('/a/01.caf', ios: false), isFalse);
    expect(BaiduAudioFilter.isAudio('/a/01.ape', ios: true), isFalse);
    expect(BaiduAudioFilter.isAudio('/a/01.ape', ios: false), isFalse);
    expect(BaiduAudioFilter.isAudio('/a/01.wma', ios: false), isFalse);
  });

  test('isPlayablePath 与 WebDAV 播放列表同口径（百度委托给它，单一真相源）', () {
    for (final name in [
      '01.mp3', '01.flac', '01.wav', '01.m4a', '01.m4b', '01.aac', '01.m4r',
      '01.aiff', '01.caf', '01.ogg', '01.oga', '01.opus', '01.ape', '01.wma',
    ]) {
      expect(isPlayablePath(name, ios: true), isPlayableEntry(entry(name), ios: true), reason: name);
      expect(isPlayablePath(name, ios: false), isPlayableEntry(entry(name), ios: false), reason: name);
      expect(BaiduAudioFilter.isAudio('/x/$name', ios: true), isPlayableEntry(entry(name), ios: true), reason: name);
      expect(BaiduAudioFilter.isAudio('/x/$name', ios: false), isPlayableEntry(entry(name), ios: false), reason: name);
    }
    // 大小写不敏感 + 无扩展名/无关后缀不误判。
    expect(isPlayablePath('01.MP3', ios: true), isTrue);
    expect(isPlayablePath('cover.jpg', ios: true), isFalse);
    expect(isPlayablePath('notes', ios: true), isFalse);
  });

  test('audioMimeType 单一真相源：常见格式给标准 MIME，未知给 octet-stream', () {
    expect(audioMimeType('01.mp3'), 'audio/mpeg');
    expect(audioMimeType('01.m4a'), 'audio/mp4');
    expect(audioMimeType('01.aac'), 'audio/aac');
    expect(audioMimeType('01.flac'), 'audio/flac');
    expect(audioMimeType('01.wav'), 'audio/wav');
    expect(audioMimeType('01.ogg'), 'audio/ogg');
    expect(audioMimeType('01.opus'), 'audio/opus');
    expect(audioMimeType('01.aiff'), 'audio/aiff');
    expect(audioMimeType('01.caf'), 'audio/x-caf');
    expect(audioMimeType('cover.jpg'), 'application/octet-stream');
    expect(audioMimeType('01.FLAC'), 'audio/flac');
  });
}
