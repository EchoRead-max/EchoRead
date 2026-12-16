# Tasks: 书架分类 + 快捷指令 + 批量编辑移除 + 审计 Top-6 修复（EchoRead 整改批次）

**Input**: Design documents from `spec/shelf-categories-shortcuts-fix/`（spec.md v2 + plan.md v2）
**Prerequisites**: plan.md (required), spec.md (required for user stories)

**Tests**: 本批包含 3 个新测试文件（plan.md D9/D16 明确要求）：`webdav_category_test.dart`、`webdav_store_queue_test.dart`、`webdav_cache_safety_test.dart`。

**Organization**: 任务按用户故事分组。故事阶段执行顺序经依赖调整：US1 → US2 → US3 → US6(P0) → US7 → US11 → US8 → US9 → US10 → US4 → US5（US11 的缓存目录布局先于 US8 的清理适配；US4 的分类 UI 依赖 US1 腾出交互位；US12 即 Verification 阶段）。

## Format: `[ID] [P?] [Story] Description`

- **[P]**: 可并行（不同文件、无依赖）
- **[Story]**: 所属用户故事（US1-US12，映射 spec.md）
- 所有描述含精确文件路径

## Path Conventions

- **项目根**: `C:\Users\Administrator\Downloads\ipa_analysis\webdav_work\app_src`（Flutter 仓库根）
- **源码**: `lib/business/`（webdav 模块、player 模块、utils 模块）
- **测试**: `test/webdav/`
- **i18n**: `assets/translations/zh-CN.json` / `assets/translations/en-US.json`
- **iOS 工程**: `ios/Runner.xcodeproj/project.pbxproj`
- **CI**: `.github/workflows/ios_build.yml`

---

## Phase 1: Setup（基线确认）

**Purpose**: 确认项目与验证通道基线

- [X] T001 确认项目基线：git 工作树干净、master 分支、远程 `cloud` 可达、`.github/workflows/ios_build.yml` 存在（项目根 `C:\Users\Administrator\Downloads\ipa_analysis\webdav_work\app_src`）

---

## Phase 2: Foundational（阻塞性前置）

**Purpose**: 分类/标签的 i18n 与存储基础设施，US4/US5 的硬依赖

**⚠️ CRITICAL**: T002/T003 完成前 US4/US5 不得开工

- [X] T002 [P] i18n 键增删：`assets/translations/zh-CN.json` 与 `assets/translations/en-US.json` 删除 11 个 `webdav.batch_*` 键；新增分类/标签键（9 预设分类名 `webdav.category_fantasy_cultivation` 等、设分类/设标签/自定义分类/全部/未分类/清除分类等，zh/en 双语成对）
- [X] T003 [P] WebDavStore 分类/标签存储 API：`lib/business/webdav/webdav_store.dart` 增加 `presetCategoryKeys`/`categoryLabel`/`loadCustomCategories`/`addCustomCategory`/`categoryOf`/`setBookCategory`/`tagsOf`/`setBookTags`（SP 键：`webdav_custom_categories`、`webdav_book_category_map`、`webdav_book_tag_map`，键为 `djb2Hex(书路径)`）

**Checkpoint**: 分类存储与译文就绪

---

## Phase 3: User Story 1 - 删除书架批量编辑 (P1) 🎯

**Goal**: 批量编辑功能零残留，书架恢复纯浏览形态
**Independent Test**: 顶栏无批量编辑按钮、点书格直接进详情页、全局检索 `applyBatchEdit`/`batch_*` 零残留

- [X] T004 [US1] 删除书架页批量编辑全部逻辑（顶栏按钮、选择模式、底栏 5 操作、`applyBatchEdit` 调用点、`image_picker` import）：`lib/business/webdav/webdav_library_page.dart`
- [X] T005 [P] [US1] 删除 `applyBatchEdit` 方法：`lib/business/webdav/webdav_metadata.dart`
- [X] T006 [US1] 全局检索确认零残留（`applyBatchEdit`、`batch_`、批量编辑相关引用，含 i18n 与 import）

**Checkpoint**: 书架纯浏览形态，长按单本菜单保留

---

## Phase 4: User Story 2 - 播放页顶栏去重 (P1)

**Goal**: 仅删顶栏队列入口，底部入口功能不变
**Independent Test**: 顶栏仅剩 回首页/书签；底部队列按钮正常弹出面板

- [X] T007 [P] [US2] 删除 AppBar 队列按钮（保留底部 `PlayerControlsSection` 的 `onQueueTap` 与 `PlayerQueueSheet`）：`lib/business/player/player.dart`

---

## Phase 5: User Story 3 - 快捷指令 pbxproj 注册 (P1)

**Goal**: AppIntents.swift 编译进 iOS App，3 个快捷指令生效
**Independent Test**: pbxproj 四处引用齐备、UUID 全局唯一

- [X] T008 [P] [US3] 注册 `AppIntents.swift` 四处（PBXBuildFile / PBXFileReference / Runner 分组 children / Sources build phase），UUID 用未占用的 `7884E8` 系列、写入前全局查重（参照 `SceneDelegate.swift` 既有注册模式）：`ios/Runner.xcodeproj/project.pbxproj`

---

## Phase 6: User Story 6 - 播放启动不阻塞加载（BUG-01, P0）🎯 核心

**Goal**: `_load()` 源加载完成即返回，最近在听/自动缓存立即执行
**Independent Test**: 播放启动数秒内最近在听已保存、自动缓存已入队、播放中可切书

- [X] T009 [US6] `_load()` 内 `await player.play()`（535-541 行区域）改 fire-and-forget（错误经 `catchError` 记日志，沿用 `errorStream` 链路），`saveLastPlaying`/自动缓存/清理在加载成功后立即执行：`lib/business/webdav/webdav_playback.dart`

---

## Phase 7: User Story 7 - 播放列表截断保护（BUG-03, P1）

**Goal**: 截断列表显式标记为部分列表，不触发整本自动缓存
**Independent Test**: 超限书播放有提示、自动缓存不启动、手动缓存拦截保持

- [X] T010 [US7] 详情页 `partialList: _offline`（270 行）改为 `partialList: _offline || _truncated`，截断播放前 toast `webdav.folders_truncated`：`lib/business/webdav/webdav_book_detail_page.dart`
- [X] T011 [US7] 历史页 `playEntry` 捕获 `playlist.truncated`，经 `play(audioFiles: ...)` 重载以 `partialList` 传入（重载无此参数则补可选参数 `bool partialList = false`，默认值不影响既有调用方）：`lib/business/webdav/webdav_history_page.dart` + `lib/business/webdav/webdav_playback.dart`
- [X] T012 [US7] 书架 `prepareResume` 链路核实/补齐 `plan.partial` 推导包含 `truncated`；文件夹浏览播放路径核实单层列表截断上限（有则传播 partialList，无则注释说明）；`_load` 545 行 `if (!partialList)` 处加不变式注释：`lib/business/webdav/webdav_playback.dart` + `lib/business/webdav/webdav_folder_browse_page.dart`

**Checkpoint**: Top-3 播放核心修复（US6/US7）完成

---

## Phase 8: User Story 11 - 下载任务与缓存的书库身份隔离（BUG-12, P1）

**Goal**: 缓存目录嵌套 scope 层、任务按复合键去重、旧目录兼容迁移
**Independent Test**: 双服务器同路径书互不串扰；单服务器既有缓存迁移后可播放

- [X] T013 [US11] 缓存目录嵌套 `<scopeKey>/` 层（复用 `WebDavApi.scopeKey`）：`_bookDir`/`existingBookDir`/`cacheSummaryOf`/`cachedFileCountOf`/`deleteBook`/`downloadBook` 等路径方法增加 scope 参数并全调用点传播（含 `webdav_playback.dart`、`webdav_book_detail_page.dart`、`webdav_library_page.dart`、`webdav_history_page.dart` 的调用处）：`lib/business/webdav/webdav_cache_manager.dart` 及上述调用点文件
- [X] T014 [US11] `_DownloadJob` 增加 `scopeKey` 字段；队列合并判断（762 行区域）改为 `scopeKey|bookPath` 复合键；取消/进度事件映射键同步：`lib/business/webdav/webdav_cache_manager.dart`
- [X] T015 [US11] 旧目录兼容迁移：首次以某配置访问缓存时，将 `webdav_cache/` 根下旧版书目录（非 scope 目录、非 covers）整体移入当前 `<scopeKey>/` 子目录；移动失败保留原地并记日志；`listCachedBooks` 列所有 scope（磁盘视角）：`lib/business/webdav/webdav_cache_manager.dart`

---

## Phase 9: User Story 8 - 清理系统缓存不误删音频（BUG-04, P1）

**Goal**: 无 manifest 但含音频的目录在系统缓存清理中幸存
**Independent Test**: 删 manifest 留音频 → 清理系统缓存 → 音频完整保留

- [X] T016 [US8] `deleteSystemCache`（713-734 行区域）候选目录浅层音频识别（目录根 + 一级子目录，`audioExtensions.contains(extensionOf(name))`，复用 `webdav_book_files.dart` 导出）：命中即跳过不删；适配 T013 后的 scope 嵌套布局（scope 目录不作为残留删除）；covers 与散文件行为不变：`lib/business/webdav/webdav_cache_manager.dart`

---

## Phase 10: User Story 9 - 进度重置一致性（BUG-09, P1）

**Goal**: 重置进度立即生效且不复活（存储队列 + 播放器双端闭合）
**Independent Test**: 正在播放时重置 → 播放器归零、进度不再复活

- [X] T017 [US9] `clearProgress` 纳入 `_progressWrites` 串行链（保序、可被 `flushWrites` 等待）：`lib/business/webdav/webdav_store.dart`
- [X] T018 [US9] 新增 `WebDavPlayback.resetProgress(String bookPath)`：正在播放该书时 seek 第 1 集 0 秒、复位 `_pausedAt/_pausedItemId/_lastSavedAt/_lastSavedKey/_dirty/_holdPersistUntil/_skipIntroDone/_skipOutroDone`、按 `loadSleepStop()?.bookPath == bookPath` 条件调 `clearSleepStop()`；然后排队 `clearProgress` 并立即保存零进度：`lib/business/webdav/webdav_playback.dart`
- [X] T019 [US9] `_resetProgress`（341-352 行区域）改调 `WebDavPlayback.resetProgress(widget.bookPath)` 并刷新 UI：`lib/business/webdav/webdav_book_detail_page.dart`

---

## Phase 11: User Story 10 - 密码迁移不丢失（BUG-11, P1）

**Goal**: 钥匙串写失败时明文密码保留待重试
**Independent Test**: 模拟写失败 → 明文保留 → 重试成功后清除

- [X] T020 [P] [US10] `migrateLegacyPassword`（61-77 行）检查 `SecureStore.write` 返回值：失败记日志并 return（不清配置 JSON 明文，下次启动重试）；`rememberPassword != true` 时明文照常清除：`lib/business/webdav/webdav_store.dart`
- [X] T021 [P] [US10] `migrateLegacyPassword`（43-48 行，ABS 旧路径）同样修复：46 行写失败时记日志并 return，不执行 47 行 `prefs?.remove(_keyPassword)`：`lib/business/utils/sp_utils.dart`

**Checkpoint**: Top-6 修复全部完成

---

## Phase 12: User Story 4 - 书架分类体系 (P2)

**Goal**: 9 预设 + 输入即创建自定义分类 + 长按设分类 + 分类筛选
**Independent Test**: 长按书 → 设分类 → 选预设或输入自定义名 → 筛选该分类立即见此书

- [X] T022 [US4] 新建「设分类」底部面板 `WebDavCategorySheet.show(context, bookPath, bookName, onChanged)`：预设 9 项单选列表 + 自定义分类区 + 输入即创建（trim/非空/不重名）+ 清除分类：`lib/business/webdav/webdav_category_sheet.dart`（新文件）
- [X] T023 [US4] 书架长按菜单增加「设分类」入口（打开 T022 面板，`onChanged` 回调刷新行缓存与列表）：`lib/business/webdav/webdav_library_page.dart`
- [X] T024 [US4] 书架分类筛选 chip 行（状态筛选片下方横滚：全部/未分类/9 预设/自定义；选中非全部时走现有"结果区"网格路径；与搜索/排序/状态筛选 AND 叠加；空结果沿用 `search_empty` 空态）：`lib/business/webdav/webdav_library_page.dart`
- [X] T025 [P] [US4] 分类/标签存储单测（预设清单、自定义增删、书分类 set/get/清除、标签解析与存取、路径 hash 关联）：`test/webdav/webdav_category_test.dart`

**Checkpoint**: 分类体系完整可用

---

## Phase 13: User Story 5 - 自定义标签 (P3)

**Goal**: 长按设标签（逗号分隔多值），详情页展示，无标签不渲染
**Independent Test**: 添加两个标签后详情页可见；清空后标签区消失

- [X] T026 [US5] 长按菜单增加「设标签」AlertDialog（`[,，、]` 分割、去空白、丢弃空段，空输入=清空）：`lib/business/webdav/webdav_library_page.dart`
- [X] T027 [US5] 详情页元信息区 genres chips 后以主题色 chips 展示标签（`tagsOf` 读取，无标签不渲染该区）：`lib/business/webdav/webdav_book_detail_page.dart`

**Checkpoint**: 全部功能故事完成

---

## Phase 14: Polish（跨故事收尾）

**Purpose**: 测试补齐、一致性核对、全局自查

- [X] T028 [P] i18n zh/en 一致性核对：两侧键集合完全一致（删 11 增 N 后对齐）、新增键全部有译文：`assets/translations/zh-CN.json` + `assets/translations/en-US.json`
- [X] T029 [P] 新增单测两个文件：`webdav_store_queue_test.dart`（clearProgress 保序、迁移失败保留明文、迁移成功清除明文）与 `webdav_cache_safety_test.dart`（无 manifest 音频目录清理幸存、无音频残留目录被清、scope 目录命名、旧目录迁移入 scope）：`test/webdav/`
- [X] T030 全局代码自查：本批涉及文件残留引用、scope 参数传播遗漏、删除代码后的未用 import/变量、日志规范复核（`lib/business/webdav/`、`lib/business/player/`、`lib/business/utils/`）

---

## Phase 15: Verification（US12 - 全量复检与 CI 验证）

<!-- verification_scope: build-only -->

**Purpose**: 提交并经 GitHub CI 全量验证（本机无 Flutter SDK，CI 为唯一自动化验证通道；"deploy" = 推送 GitHub 触发构建）

- [X] T031 git 提交全部改动（语义化提交，按逻辑分组：功能删除/缺陷修复/新功能/测试/i18n），提交前检查 `git status` 与 `git diff` 确认无意外文件
- [X] T032 推送到 GitHub（远程 `cloud`，master 分支）触发 CI 工作流
- [X] T033 监控 CI 直至全绿：`flutter analyze`（--no-fatal-infos）零 error/warning、`flutter test` 100% 通过（含 3 个新测试文件）、APK 与未签名 IPA 构建成功；失败则定位修复后重推

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: 无依赖，立即开始
- **Foundational (Phase 2)**: 依赖 Phase 1；T002/T003 阻塞 US4/US5 全部任务
- **User Stories (Phase 3-13)**: 按 US1 → US2 → US3 → US6 → US7 → US11 → US8 → US9 → US10 → US4 → US5 顺序执行
- **Polish (Phase 14)**: 依赖全部功能故事完成
- **Verification (Phase 15)**: 依赖 Polish 完成

### User Story Dependencies

- **US1 → US4/US5**: 批量编辑删除腾出书架交互位（T004 先于 T023/T024/T026）
- **US6 → US7**: 同文件 `_load` 区域，先改阻塞再补截断传播
- **US11 → US8**: 缓存目录 scope 布局先落地，清理逻辑后适配
- **US9 内部**: T017（存储）→ T018（播放器）→ T019（接线）严格顺序
- **US10**: T020/T021 两处迁移路径互不依赖，可并行

### Within Each User Story

- 存储层先于 UI 层（T003 → T022/T026）
- 核心逻辑先于接线（T018 → T019）
- 单测与实现同故事内完成（T025、T029）

### Parallel Opportunities

- T002/T003（Foundational，不同文件）
- T004/T005（US1，不同文件）
- T007/T008（US2/US3，不同文件）
- T020/T021（US10，不同文件）
- T025/T028/T029（单测与 i18n 核对，不同文件）

### 📊 Dependency Graph

```mermaid
graph TD
    T001 --> T002
    T001 --> T003
    T002 --> T022
    T002 --> T023
    T002 --> T024
    T002 --> T026
    T003 --> T022
    T003 --> T025
    T003 --> T026
    T004 --> T006
    T005 --> T006
    T004 --> T023
    T004 --> T024
    T009 --> T010
    T009 --> T011
    T009 --> T012
    T012 --> T013
    T013 --> T014
    T014 --> T015
    T015 --> T016
    T017 --> T018
    T018 --> T019
    T022 --> T023
    T023 --> T024
    T024 --> T026
    T029 --> T031
    T030 --> T031
    T031 --> T032
    T032 --> T033
```

---

## Parallel Example: User Story 10（密码迁移）

```bash
# 两条迁移路径不同文件，可并行：
Task: "T020 migrateLegacyPassword 检查 SecureStore.write 返回值"  # lib/business/webdav/webdav_store.dart
Task: "T021 migrateLegacyPassword 同样修复"                      # lib/business/utils/sp_utils.dart
```

---

## Implementation Strategy

### MVP First（最小可交付）

1. 完成 Phase 1-2（Setup + Foundational）
2. 完成 US1/US2/US6（批量编辑删除 + 播放去重 + P0 修复）
3. **STOP and VALIDATE**: 代码级自查三项独立验收标准
4. 此时已交付用户三个明确诉求中的两个半

### Incremental Delivery

1. Setup + Foundational → 基础就绪
2. US1/US2/US3 → 用户指出的三个 UI/构建问题闭环
3. US6-US11（Top-6 修复）→ 审计整改闭环
4. US4/US5（分类/标签）→ 新功能交付
5. Polish + Verification（T031-T033）→ CI 全绿收官

### Sequential Execution Strategy（单人/单代理）

1. 严格按 T001 → T033 编号顺序执行（编号即已拓扑排序）
2. 遇 [P] 标记可批量处理（同轮编辑多个独立文件）
3. 每个 Checkpoint 处做一次代码级自查再前进

---

## Notes

- **总任务数**: 33（T001-T033）；按故事分布：US1:3 · US2:1 · US3:1 · US4:4 · US5:2 · US6:1 · US7:3 · US8:1 · US9:3 · US10:2 · US11:3 · US12:3（Verification）· Setup:1 · Foundational:2 · Polish:3
- 实现环境：本机无 Flutter SDK——所有验证依赖 CI，实现阶段做代码级自查
- 提交策略：T031 按逻辑分组多提交，便于 CI 失败时定位
- 本批明确不做：其余 30 项 BUG、18 项 OPT、BUG-34 指令队列、进度记录 scope 隔离、完整性枚举重构
- 验证范围：build-only（git push → GitHub CI：analyze + test + APK/IPA），无 UI 验证任务
