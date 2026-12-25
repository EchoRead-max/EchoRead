// 版本号三方一致性检查：pubspec.yaml ↔ 设置页字符串 ↔ README。
// 机制性问题：版本号三处各自手写，每次发版都要人肉同步，已经实际漂移过两次
// （1.2.7→1.2.8 漏设置页、1.2.8→1.2.9 又漏）。挂在 CI encoding 门旁边，漂移即红。
import 'dart:io';

void main() {
  final pubspec = File('pubspec.yaml').readAsStringSync();
  final versionMatch = RegExp(r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)$', multiLine: true).firstMatch(pubspec);
  if (versionMatch == null) {
    stderr.writeln('FAIL: pubspec.yaml 缺 version: x.y.z+n 行');
    exit(1);
  }
  final version = versionMatch.group(1)!;
  final build = versionMatch.group(2)!;
  final full = '$version+$build';
  var failed = false;

  // 设置页：lib/ 下硬编码的版本字符串必须等于 pubspec 的版本名。
  final settings = File('lib/business/webdav/webdav_settings_root_page.dart').readAsStringSync();
  final settingsMatch = RegExp(r"'version':\s*'(\d+\.\d+\.\d+)'").firstMatch(settings);
  if (settingsMatch == null) {
    stderr.writeln('FAIL: 设置页找不到版本字符串（webdav_settings_root_page.dart）');
    failed = true;
  } else if (settingsMatch.group(1) != version) {
    stderr.writeln('FAIL: 设置页版本 ${settingsMatch.group(1)} != pubspec $version');
    failed = true;
  }

  // README：`版本：\`x.y.z+n\``。
  final readme = File('README.md').readAsStringSync();
  // 不写死主版本号：升到 2.x/0.x 时这里不该先失效。
  final readmeMatch = RegExp(r'版本：`(\d+\.\d+\.\d+\+\d+)`').firstMatch(readme);
  if (readmeMatch == null) {
    stderr.writeln('FAIL: README 找不到「版本：`x.y.z+n`」行');
    failed = true;
  } else if (readmeMatch.group(1) != full) {
    stderr.writeln('FAIL: README 版本 ${readmeMatch.group(1)} != pubspec $full');
    failed = true;
  }

  if (failed || readmeMatch == null) {
    stderr.writeln('发版时三处要一起改: pubspec.yaml / webdav_settings_root_page.dart / README.md');
    exit(1);
  }
  stdout.writeln('version check OK: $full (settings=$version, readme=${readmeMatch.group(1)})');
}
