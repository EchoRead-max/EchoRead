import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/check_release_artifacts.dart';

void main() {
  test('真实项目 AndroidManifest 通过权限、allowBackup 与导出组件门禁', () async {
    final file = File('android/app/src/main/AndroidManifest.xml');
    expect(await file.exists(), isTrue);
    final result = checkAndroidManifestText(await file.readAsString(), isMerged: false);
    expect(result.errors, isEmpty, reason: result.errors.join('; '));
    expect(result.ok, isTrue);
    expect(result.notes.any((n) => n.contains('WebDavCleartext')), isTrue);
  });

  test('缺失关键权限、allowBackup=true、导出组件无 intent-filter 均被拦截', () {
    const bad = '''
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
  <uses-permission android:name="android.permission.INTERNET" />
  <application android:allowBackup="true" android:usesCleartextTraffic="false">
    <service android:name=".MyService" android:exported="true" />
    <receiver android:name=".OkReceiver" android:exported="true">
      <intent-filter><action android:name="x" /></intent-filter>
    </receiver>
  </application>
</manifest>''';
    final result = checkAndroidManifestText(bad, isMerged: true);
    expect(result.ok, isFalse);
    expect(result.errors.any((e) => e.contains('FOREGROUND_SERVICE')), isTrue);
    expect(result.errors.any((e) => e.contains('allowBackup')), isTrue);
    expect(result.errors.any((e) => e.contains('MyService')), isTrue);
    expect(result.errors.any((e) => e.contains('OkReceiver')), isFalse);
  });

  group('SHA256SUMS 生成与校验', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('sha256_tool_test_');
      await File('${temp.path}/app.apk').writeAsBytes(<int>[1, 2, 3, 4]);
      await File('${temp.path}/app.ipa').writeAsBytes(<int>[9, 8, 7]);
      await File('${temp.path}/notes.txt').writeAsString('not an artifact');
    });

    tearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    test('只哈希 apk/aab/ipa，写标准格式并可通过 verify 复核', () async {
      final sums = await writeSha256Sums(temp);
      final text = await sums.readAsString();
      expect(text.contains('app.apk'), isTrue);
      expect(text.contains('app.ipa'), isTrue);
      expect(text.contains('notes.txt'), isFalse);
      expect(text.split('\n').where((l) => l.trim().isNotEmpty), hasLength(2));
      final mismatches = await verifySha256Sums(sums);
      expect(mismatches, isEmpty);
    });

    test('篡改产物或路径穿越条目会被检出', () async {
      final sums = await writeSha256Sums(temp);
      await File('${temp.path}/app.apk').writeAsBytes(<int>[1, 2, 3, 4, 5]);
      var mismatches = await verifySha256Sums(sums);
      expect(mismatches, contains('app.apk'));

      // 恶意相对路径行：不能读出 dist 目录之外的文件
      final evil = File('${temp.path}/evil.sums');
      final outside = File('${temp.path}/outside.txt')..writeAsStringSync('outside');
      final outsideHash = await sha256OfFile(outside);
      await evil.writeAsString('$outsideHash  ../outside.txt\n');
      mismatches = await verifySha256Sums(evil);
      expect(mismatches, isNotEmpty);
      expect(mismatches.first, contains('非法文件名'));
    });

    test('空目录无产物时抛 StateError 而不是生成空 SHA256SUMS', () async {
      final empty = Directory('${temp.path}/empty')..createSync();
      expect(() => writeSha256Sums(empty), throwsA(isA<StateError>()));
    });
  });
}
