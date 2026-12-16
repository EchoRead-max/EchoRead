---
description: "Task list for crashguard-settings-shelf"
---

# Tasks: 崩溃防御加固 + 设置页拆分 + 书架 UI 参考 audiobookshelf

**Input**: Design documents from `spec/crashguard-settings-shelf/`
**Prerequisites**: plan.md（D1-D10）、spec.md（US1-US7 / FR-001~015）
**项目根**: `C:\Users\Administrator\Downloads\ipa_analysis\webdav_work\app_src`（Flutter，本机 SDK `C:\Users\Administrator\fl\flutter`）
**回归红线**: `test/webdav/` 下全部既有测试（16 文件）必须保持全绿；`assets/translations/` 双语 key 必须同步；不新增/不迁移任何 prefs 持久化键

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependencies)
- **[Story]**: Which user story this task belongs to (e.g., US1, US2, US3)
- Include exact file paths in descriptions

## Path Conventions

- 单 Flutter 工程：`lib/business/webdav/` 为 WebDAV 业务代码根，`test/webdav/` 为测试根，`assets/translations/` 为 i18n 资源
- 路径均相对项目根 `app_src`；新增文件按既有「一页/一面板一文件」惯例平铺于 `lib/business/webdav/`

## Phase 1: Setup

- [x] T001 基线验证：在项目根运行 `flutter analyze` 与 `flutter test`，确认既有测试全绿、analyze 无 error/warning 起点（工作树允许有本 spec 目录未跟踪文件，不提交）

## Phase 2: Foundational（阻塞全部用户故事）

- [x] T002 [P] 新建 `lib/business/webdav/webdav_shelf_sections.dart`：文件级纯函数 `buildContinueListening(List<WebDavProgress>, List<ShelfBook>)`（过滤 isFinished、按 updatedAt 降序、上限 10、跳过不在书架的进度）与 `groupShelfBySection(List<ShelfBook>, {ShelfFilterState? filter})`（按 section 分组、空节剔除）；配套 `ShelfFilterState` 与 `ContinueListeningEntry` 视图模型类定义
- [x] T003 [P] 补齐 i18n key（zh-CN 与 en-US 同步）：设置根页入口/子页标题、关于/版本、继续收听行标题、筛选抽屉（状态/分类/排序/重置/摘要）、封面角标「完」——写入 `assets/translations/zh-CN.json` 与 `assets/translations/en-US.json`
- [x] T004 [P] `lib/business/webdav/webdav_ui.dart` 的 `BookCover` 增加可选参数 `progressFraction`（`double?`，null=不显示角标；≥1=完成态样式），右下角百分比角标风格与现有离线角标一致；现有调用点不传参行为不变

## Phase 3: User Story 1 - 播放底层错误不闪退 (P1) 🎯 MVP

**Goal**: 播放加载异常不外抛、不中断应用，错误可提示可恢复
**Independent Test**: 模拟错误音源加载失败，应用不退出、出现提示、可重试换集

- [x] T005 [US1] `lib/business/webdav/webdav_playback.dart` `_load` 的 `setAudioSources` 段（约 514-527 行）增加 `on PlayerException` 分支：记日志、返回 `WebDavPlayResult.failed`、错误经既有 errorStream → `handleError` 链路给出用户提示；外层 `catch (e)`（约 569 行）保持兜底
- [x] T006 [US1] 全库排查 `items[`/`files[`/`sources[` 直接下标访问点（重点 `webdav_playback.dart`），逐一确认有界，无界的加 clamp 收口

**Checkpoint**: US1 独立可测——错误音源场景应用不退出

## Phase 4: User Story 2 - 索引越界防护 (P1)

**Goal**: 队列/章节/续播恢复的索引访问全部有界，非法值回退安全值
**Independent Test**: 越界/损坏进度调用 resolveStart 与加载路径，回退安全值不抛异常

- [x] T007 [US2] `lib/business/webdav/webdav_playback.dart` `_load` 内使用 `index`/`position` 前 clamp（index 至 `[0, items.length-1]`，position 非负），`items[index]`（约 509 行）等访问点在 clamp 之后
- [x] T008 [US2] 新建 `test/webdav/webdav_playback_guard_test.dart`：`resolveStart` 越界回归（fileIndex 超界/负数、fileCount=0、损坏 positionInFile）、进度归一化、索引 clamp 纯逻辑用例

**Checkpoint**: US2 独立可测——防御测试全绿

## Phase 5: User Story 3 - 设置页拆分 (P2)

**Goal**: 设置页拆成根页 + 子页，任意设置项 ≤2 次点击可达，prefs 键零迁移
**Independent Test**: 根页导航到任一子页修改设置，行为与拆分前一致；`webdav_home_gate_nav_test.dart` 保持全绿

- [x] T009 [US3] `lib/business/webdav/webdav_config_page.dart` 瘦身为「服务器连接」子页：保留类名 `WebDavConfigPage` 与全部服务器表单功能（URL 拆解、HTTP 警告确认、测试连接、保存、记住密码、断开连接），移除网络/缓存播放/睡眠/外观/存储区块
- [x] T010 [P] [US3] 新建 `lib/business/webdav/webdav_settings_network_page.dart`：网络与流量子页（网络状态卡、仅 Wi-Fi、蜂窝下载警告、蜂窝播放警告，逻辑自 `webdav_config_page.dart` 迁移）
- [x] T011 [P] [US3] 新建 `lib/business/webdav/webdav_settings_playback_page.dart`：缓存与播放子页（自动缓存、自动删除、自动续播、自动回退、隐私模式）
- [x] T012 [P] [US3] 新建 `lib/business/webdav/webdav_settings_sleep_page.dart`：睡前定时子页（开关、起止时间选择、时长档位）
- [x] T013 [P] [US3] 新建 `lib/business/webdav/webdav_settings_appearance_page.dart`：外观与语言子页（主题色、深色模式、语言）
- [x] T014 [US3] 新建 `lib/business/webdav/webdav_settings_root_page.dart`：设置根页 `WebDavSettingsPage`——入口行（服务器连接→WebDavConfigPage、网络与流量、缓存与播放、睡前定时、外观与语言、存储→既有 WebDavCacheManagePage、关于=根页底部版本+构建行）
- [x] T015 [US3] `lib/business/webdav/webdav_library_page.dart` 书架齿轮入口（约 1038 行）改推 `WebDavSettingsPage`；核对 `lib/business/webdav/webdav_home_gate.dart`：未配置服务器时仍直达 `WebDavConfigPage`（首屏路径不变），`test/webdav/webdav_home_gate_nav_test.dart` 全绿

**Checkpoint**: US3 独立可测——根页导航 + 各子页设置行为一致

## Phase 6: User Story 4 - 继续收听行 (P2)

**Goal**: 书架顶部横向卡片行展示在听的书，可直接续播
**Independent Test**: 多本在听书时书架顶部按最近收听排序展示卡片，播放钮直接续播

- [x] T016 [US4] `lib/business/webdav/webdav_shelf_sections.dart` 增加继续收听行 widget（横向卡片：封面 + 书名 + 进度百分比 + 播放圆钮，数据来自 T002 纯函数），并集成到 `webdav_library_page.dart` 书架视图最顶部（置顶分区之上）；点播放钮复用书架现有点书续播路径，点卡片主体进详情页；无在听书时整行不占位

**Checkpoint**: US4 独立可测——继续收听行完整可用

## Phase 7: User Story 5 - 封面进度角标 (P3)

**Goal**: 书架书格封面右下角显示进度百分比角标
**Independent Test**: 未听/在听/听完三种书角标规则正确

- [x] T017 [US5] `lib/business/webdav/webdav_library_page.dart` 书架书格接入 `BookCover.progressFraction`（T004）：按书的 `WebDavProgress.fraction` 传参，未听不传（无角标），听完传 ≥1（「完」样式）；继续收听卡片（T016）同步接入

**Checkpoint**: US5 独立可测——角标三种状态正确

## Phase 8: User Story 6 - 筛选抽屉 (P3)

**Goal**: 状态+分类+排序收敛到底部抽屉，顶部一个筛选按钮显摘要
**Independent Test**: 抽屉内切换筛选书架即时刷新，摘要正确，可重置

- [x] T018 [US6] 新建 `lib/business/webdav/webdav_shelf_filter_sheet.dart`：底部筛选抽屉 `WebDavShelfFilterSheet`——状态（全部/在听/听完/离线）、分类（含未分类，单选）、排序（最近收听/书名）三组 + 重置；入参为 `ShelfFilterState` 快照与分类列表，`onChanged` 即时回调、`onReset` 重置
- [x] T019 [US6] `lib/business/webdav/webdav_library_page.dart` 顶部筛选控件收敛为一个筛选按钮：显示激活筛选摘要（如「在听 · 玄幻修仙」，来自 T003 i18n key），点击弹 T018 抽屉，回调即时刷新书架；替换原有零散 chips/入口

**Checkpoint**: US6 独立可测——筛选抽屉完整可用

## Phase 9: User Story 7 - 分类分节书架 (P3)

**Goal**: 书架按一级目录分节滚动，置顶分区保留，筛选/搜索兼容
**Independent Test**: 多分类书按节展示、置顶最上、空节隐藏、搜索不分节

- [x] T020 [US7] `lib/business/webdav/webdav_library_page.dart` 书架视图 body 改 `CustomScrollView`：继续收听行（T016）→ 置顶分区（如有）→ 按 T002 `groupShelfBySection` 分节（节标题 + SliverGrid 书格）；文件夹视图不动
- [x] T021 [US7] `lib/business/webdav/webdav_library_page.dart` 筛选/搜索与分节叠加：筛选（T019 状态）作用于节内书籍、空节跳过；搜索激活时回退现有搜索结果展示（不分节）

**Checkpoint**: US7 独立可测——分节书架完整可用

## Phase 10: Polish

- [x] T022 [P] 新建 `test/webdav/webdav_shelf_sections_test.dart`：T002 纯函数用例——继续收听（排序/上限 10/过滤 isFinished/跳过不在架）、分节（分组/空节剔除/筛选叠加）
- [x] T023 全量本地回归：`flutter analyze`（0 error/0 warning）+ `flutter test`（既有 16 文件 + 新增 2 文件全绿），修复所有回归

## Phase 11: Verification

<!-- verification_scope: build-only -->

- [x] T024 本地构建验证：`flutter analyze` 0 error/0 warning、`flutter test` 全绿；如有编译/测试错误修复后重跑（fix → build 循环直至通过）（本地复验：analyze 0 error/0 warning——177 条全 info；test 215 用例全绿）
- [x] T025 提交推送全部改动到 `cloud master` 触发 GitHub CI，`gh run` 轮询监控至全绿（flutter analyze + test + APK + 未签名 IPA 产物上传）；失败则定位修复重推（fix 循环，产物必须包含可安装 IPA/APK）（run 49536738853 @ cda8b21：android + build 双 job 全绿，APK 与未签名 IPA 均已上传）
- [x] T026 CI 全绿后勾选本 Verification 阶段任务（T024-T026）并提交推送；报告最终 run id 与产物状态（最终 run id 49536738853，commit cda8b21）

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: 无依赖，立即开始
- **Foundational (Phase 2)**: 依赖 Setup；阻塞全部用户故事
- **User Stories (Phase 3-9)**: 依赖 Foundational；可按优先级（P1→P2→P3）或并行推进
- **Polish (Phase 10)**: 依赖全部用户故事完成
- **Verification (Phase 11)**: 依赖 Polish；严格串行 T024→T025→T026

### 📊 Dependency Graph

```mermaid
graph TD
  T001 --> T002
  T001 --> T003
  T001 --> T004
  T001 --> T005
  T005 --> T006
  T007 --> T008
  T009 --> T010
  T009 --> T011
  T009 --> T012
  T009 --> T013
  T010 --> T014
  T011 --> T014
  T012 --> T014
  T013 --> T014
  T003 --> T014
  T014 --> T015
  T002 --> T016
  T004 --> T016
  T016 --> T017
  T003 --> T018
  T018 --> T019
  T002 --> T020
  T016 --> T020
  T019 --> T021
  T020 --> T021
  T002 --> T022
  T006 --> T023
  T008 --> T023
  T015 --> T023
  T017 --> T023
  T021 --> T023
  T022 --> T023
  T023 --> T024
  T024 --> T025
  T025 --> T026
```

### ⚡ Parallel Execution Guide

| Phase | Tasks | Required Files | Execution Notes |
|---|---|---|---|
| Foundational | T002, T003, T004 | webdav_shelf_sections.dart（新）、translations/*.json、webdav_ui.dart | 三任务不同文件，可并行 |
| US1/US2 | T005-T008 | webdav_playback.dart、guard 测试（新） | T005→T006 顺序；T007→T008 顺序；两条线共享 `webdav_playback.dart`，单人执行建议 T005→T006→T007→T008 串行 |
| US3 子页 | T010-T013 | 四个新子页文件 | 四任务互不相同文件，可并行（T009 先行瘦身腾出迁移源） |
| 书架线 | T016→T017 与 T018→T019 与 T020→T021 | library_page / shelf_sections / filter_sheet | 三条子线共享 `webdav_library_page.dart`，单人执行建议 T016→T017→T018→T019→T020→T021 串行 |
| Polish | T022 | shelf_sections_test（新） | 依赖 T002，可与书架线尾部并行 |
| Verification | T024→T025→T026 | 全部 | 严格串行 |

## Parallel Example: 书架线单人执行

```text
# 串行主线（共享 webdav_library_page.dart）：
Task T016: 继续收听行 widget + 集成（shelf_sections + library_page）
Task T017: 书格接入 BookCover.progressFraction（library_page）
Task T018: 筛选抽屉（filter_sheet 新文件，可与 T017 无冲突穿插）
Task T019: 顶部筛选按钮接线（library_page）
Task T020: CustomScrollView 分节重构（library_page）
Task T021: 筛选/搜索叠加（library_page）

# 可并行支线（不同文件）：
Task T022: shelf_sections 纯函数测试（test/webdav/ 新文件）
```

## Implementation Strategy

### MVP First（US1/US2 崩溃防御）

1. 完成 Phase 1 Setup（T001 基线）
2. 完成 Phase 2 Foundational（T002-T004）
3. 完成 US1/US2（T005-T008）
4. **STOP and VALIDATE**: `flutter test` 全绿，防御测试通过
5. 可先提交推送一个安全网 commit

### Incremental Delivery

1. Setup + Foundational → 基础就绪
2. US1/US2 崩溃防御 → 独立验证（MVP）
3. US3 设置页拆分 → 独立验证（home_gate_nav 测试全绿）
4. US4-US7 书架四项 → 逐故事验证
5. Polish（T022-T023）→ 全量回归
6. Verification（T024-T026）→ CI 全绿

## Notes

- 总任务数 26（T001-T026）；按故事：US1×2、US2×2、US3×7、US4×1、US5×1、US6×2、US7×2、Setup×1、Foundational×3、Polish×2、Verification×3
- MVP 范围：T001-T008（Setup + Foundational + 崩溃防御）为可独立交付的最小安全网
- [P] 任务 = 不同文件、无依赖；书架线共享 `webdav_library_page.dart`，单人实施内部串行
- 每故事 Checkpoint 即独立验证点；commit 建议按故事分组
- 回归红线见文件头；验证范围 build-only（无 UI 验证任务）
