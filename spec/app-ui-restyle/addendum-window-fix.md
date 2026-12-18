# Addendum：大文件窗口修复属于 boss 令范围（2026-12-18）

## 结论（不要再回退）

`lib/business/webdav/webdav_audio_source.dart` 的 **8MB 窗口取数逻辑**与
`test/webdav/webdav_audio_source_window_test.dart` 是 **boss 亲自下令修复的
「大文件无法播放」bug**（2026-12-17 报告、12-17/18 三次确认保留：
bd28e25 → 21c6c07 → 92e55f5）。它**不属于**本 spec（app-ui-restyle）的
「范围外改动」——FR-014「播放行为不变」指的是**功能行为**
（播放/暂停/切集/进度/队列等可感知行为），底层取数窗口属于传输实现细节，
用户可感知行为没有任何变化。

## 事实依据

- 根因：播放器初始 Range 是「到文件尾」开放区间，照单全收会把整本书拉进
  just_audio 本地代理内存 → 大文件内存暴涨；且消费端（AVPlayer）缓冲满
  停止读取后，`Stream.timeout(45s)` 按事件间隔误判「服务器停滞」把流杀掉
  → 表现为大文件播到中途/暂停后恢复即断流。
- 修复：单次向服务器只请求 8MB 窗口；播放器按 Content-Range 全长按需
  发起后续 Range。功能行为零变化。
- 回归测试：`test/webdav/webdav_audio_source_window_test.dart`（4 例）。

## 对执行代理的指令

1. **禁止**再以「范围外/恢复 FR-014」为由回退上述两文件。
2. 交付批次若与窗口改动同文件冲突，**保留窗口逻辑**再叠加自己的改动。
3. 升级 just_audio 版本时回归跑 `webdav_audio_source_window_test.dart`。
4. 有疑问先问 boss，不要自行回退。
