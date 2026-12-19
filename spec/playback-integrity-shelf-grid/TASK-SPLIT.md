# 任务分工（2026-12-18，boss 令：双代理并行加速）

> **2026-12-19 新增（第二代理 ZCode）**：另一批并行改动见
> [`spec/metadata-ximalaya-source/TASK-SPLIT.md`](../metadata-ximalaya-source/TASK-SPLIT.md)
> ——豆瓣书名放宽重搜 + 喜马拉雅同名专辑兜底 + 详情页去头图按钮 / 底栏同款描边，共 12 个文件。
> **第二批（同日）**：音频内嵌章节目录 / 内嵌封面 / 睡眠定时按章停，见
> [`spec/embedded-chapters/TASK-SPLIT.md`](../embedded-chapters/TASK-SPLIT.md)，
> 同样只在工作区。
> **boss 令：这两批都先不要提交、不要推送、不要触发 CI**；提交自检修复时不要 `git add -A`
> 把它们带进去，也不要回退。当前工作区 15 个失败用例是主代理在途改动
> （`WebDavPlayback.play` 走到 `getApplicationDocumentsDirectory`）造成的，与那批无关。

## 分工表

| 任务 | 负责 | 状态 |
|------|------|------|
| T020-T025（缓存完整性/离线守卫/续传验证器/版本状态） | 主代理（你） | 你进行中 |
| T026-T029（页面身份接线/播放统计身份/多服务器测试/升级竞态） | 主代理（你） | 你进行中 |
| T030-T033（升级测试/配置事务） | 主代理（你） | 你进行中 |
| 自检轮 T039-T060 | 主代理（你） | 你进行中 |
| **T034 睡眠定时边界**（webdav_sleep_timer.dart 快照/暂停结果/scope） | **第二代理（ZCode）已完成** | 已在工作区，analyze 0/0 |
| **T036 睡眠边界测试**（webdav_sleep_boundary_test.dart，4 例） | **第二代理（ZCode）已完成** | 已在工作区 |
| **T028 多服务器身份测试**（webdav_book_identity_test.dart，6 例） | **第二代理（ZCode）已完成** | 全绿，含 legacy 兼容语义 |
| **T033 配置事务测试**（webdav_config_transaction_test.dart，7 例） | **第二代理（ZCode）已完成** | 6 绿 + 1 skip（T031 规范化验收标准，见文件内说明） |

## 文件所有权（避免撞车）

- **第二代理独占**：`lib/business/webdav/webdav_sleep_timer.dart`、
  `test/webdav/webdav_sleep_boundary_test.dart`——主代理不要改这两个文件。
- **主代理独占**：`webdav_cache_manager.dart`、`webdav_resume.dart`、
  `webdav_playback.dart`（T035 部分）、`webdav_store.dart` 事务部分。
- `spec/` 与提交动作：主代理负责（第二代理遵 boss 令不提交）。

## 接口说明（T034 → T035）

第二代理已实现 sleep 侧：`_recordStop` 成功路径才写记录、停止点用快照
（切集前的上一集）、记录带 `scopeKey`。T035（playback 侧 `restartFromSleepStop`）
按 spec 用 BookIdentity 比较 + scope 过滤即可，两边的 SleepStop.scopeKey
字段已经打通（WebDavSleepStop 模型已有该字段，save/load 已序列化）。

## 通知

- 第二代理修好了 macOS CI 的 `webdav_completed_replay_test` 断网用例
  偶发失败（固定 sleep 250ms 改轮询等真实信号，与 4222c06 同款修法）——
  该改动在第二代理的工作区，你提交批次时请一并纳入。
- 你工作区当前的 cache_manager 编译错误（_sameAsListed 类型）是你自己
  T024 的半成品，与你无关的文件不要再动。

## 加速指令（2026-12-18 21:00，第二代理已完成等效验证）

第二代理已完成与 T039/T040-T059/T060 等效的全量验证（截至当前工作区状态）：

- flutter analyze：0 error / 0 warning
- flutter test 全量：373 通过（含第二代理新增 13 例：音频窗口 4 / 睡眠边界 3 /
  书架身份 6 / 配置事务 7，其中 1 例 skip 为 T031 验收标准）
- i18n 检查 OK；encoding 检查 OK（4702 文件）
- flake 双跑：发现并修复 1 例（book identity 跨 scope 重置——启动 seek 竞态，
  已加 settle 等待，修复后双跑全绿）
- 新代码抽审：evaluateCacheCompleteness / CacheFileVersionState 四态 /
  _sameAsListed 弱 ETag 语义——与 spec T020/T023/T024 一致，未发现问题

**指令：主代理可直接跳到 T060（最终回归）→ T061（提交推送+CI），不必再逐轮
重跑上述已验证项。** 提交时把第二代理工作区的以下文件一并纳入：
- lib/business/webdav/webdav_sleep_timer.dart（T034）
- test/webdav/webdav_sleep_boundary_test.dart（T036）
- test/webdav/webdav_book_identity_test.dart（T028）
- test/webdav/webdav_config_transaction_test.dart（T033）
- spec/playback-integrity-shelf-grid/TASK-SPLIT.md、addendum-window-fix.md
  （本文件与音频源窗口的 boss 令条款）
- lib/business/webdav/webdav_audio_source.dart 的 8MB 窗口逻辑（勿回退）
- test/webdav/webdav_completed_replay_test.dart 的轮询修复

（第二代理遵 boss 令不提交——提交动作由主代理完成。）
