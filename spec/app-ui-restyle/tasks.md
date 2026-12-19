# Tasks: 全应用 UI 参考 ssts 风格改造（深色珊瑚）

> **SUPERSEDED（2026-12-19）**：书架纵向书行相关任务已由
> `spec/playback-integrity-shelf-grid/`（书架 3 列网格）取代。本文件仅作历史记录。

**Input**: Design documents from `spec/app-ui-restyle/`
**Prerequisites**: `spec.md`（US1-US8 / FR-001~018）、`plan.md`（D1-D14）
**项目根**: `C:\Users\Administrator\Downloads\ipa_analysis\webdav_work\app_src`（Flutter 3.50.3，本地 SDK `C:\Users\Administrator\fl\flutter`）
**参考基准**: `spec/app-ui-restyle/reference/`（library.jpg / player.jpg / discover.jpg / plugins.jpg）
**回归红线**: `test/webdav/` 全部既有测试（31 文件、283 用例）必须保持全绿；i18n 双语键必须同步；不新增/不迁移任何 prefs 持久化键；只改视觉与布局，不改播放/缓存/统计/凭据行为

## Format: `[ID] [P?] [Story] Description`

- **[P]**: 可在不同文件上并行（无未完成依赖、无同文件冲突）
- **[Story]**: 所属用户故事（US1-US8）
- 所有任务描述包含精确文件路径与验收要点

## Path Conventions

- 单 Flutter 工程：`lib/business/webdav/`（WebDAV 业务与页面）、`lib/business/player/`（播放页与面板）、`lib/business/utils/`（主题/对话框/Toast）、`lib/business/widgets/`（通用控件）
- 测试根：`test/webdav/`；i18n：`assets/translations/zh-CN.json` / `en-US.json`；CI：`.github/workflows/ios_build.yml`
- 路径均相对项目根 `app_src`

---

## Phase 1: Setup（基线与参考）

**Purpose**: 确认改造起点与参考素材，不改源码

- [x] T001 基线确认：核对 `spec/app-ui-restyle/reference/` 下 4 张参考图存在；在项目根运行 `flutter analyze --no-fatal-infos`、`flutter test`、`dart run tool/check_i18n.dart`、`dart run tool/check_encoding.dart`，记录基线（当前 283 测试全绿、analyze 58 条 info 无 error/warning、i18n 353/353、编码 175 文件通过）；确认工作区 WIP（五 Tab/列表书架/迷你播放条）未被回退

---

## Phase 2: Foundational（阻塞全部故事）

**Purpose**: 建立统一设计令牌与共享组件基座

**⚠️ CRITICAL**: T002-T004 完成前，任何用户故事不得开工

- [x] T002 [P] 主题层令牌：`lib/business/utils/app_theme.dart` 落地深/浅色 ThemeData 与参考色板（深色背景 `#101115`、表面 `#17181C`、主色 `#FF7A5B`、主色容器 `#4B2824`、文字 `#E8E9ED`/`#8F8F97`/`#5F6067`、轨道 `#492A27`；浅色按层级推导），配置 `appBarTheme`/`bottomSheetTheme`/`switchTheme`/`dividerTheme`/`snackBarTheme`；保持 6 个主题预设与默认珊瑚、默认深色
- [x] T003 [P] 令牌与共享组件：`lib/business/webdav/webdav_ui.dart` 扩展 `AppUi` 颜色/字号/圆角/间距访问器，重做 `AppPageHeader`（28-30pt/w800，可选 actions/文字切换）、`AppIconBox`（44pt/圆角 14/主色容器底）、`AppNavRow`（标题 16/600、副标题 13）、`AppSwitchRow`（珊瑚开关）、`AppSectionTitle`（13.5/700 主色）、`AppCard`、`AppStateView`，保持所有既有入参语义与调用点兼容
- [x] T004 [P] 系统栏与应用入口：`lib/main.dart` 统一状态栏/系统导航栏图标明暗、深色默认背景与 `GetMaterialApp` 主题装配；确保主题切换不重建整个应用、不丢失导航栈

**Checkpoint**: 令牌与共享组件就绪；现有 283 测试仍全绿（视觉断言可能待后续任务更新）

---

## Phase 3: User Story 1 - 统一主框架：五 Tab + 迷你播放条 (P1) 🎯 MVP

**Goal**: 参考风格的五 Tab 底栏与贴底迷你播放条
**Independent Test**: 冷启动进书架，切换五个 Tab 确认胶囊选中态与状态保持；播放后确认迷你播放条位置、进度线、按钮与跳转播放页

- [x] T005 [US1] 五 Tab 底栏：`lib/business/webdav/webdav_tab_shell.dart` 改为参考样式——高约 62pt + 安全区、选中项珊瑚胶囊底（约 52×28）+ 珊瑚图标/文字、未选中 `#9EA0AC`；保留书架/历史/统计/缓存/设置五项、`IndexedStack` 懒构建与保活、非书架 Tab 返回键先回书架、迷你播放条贴底栏上方
- [x] T006 [US1] 迷你播放条：`lib/business/webdav/webdav_ui.dart` 的 `WebDavMiniPlayer` 在 `attachedToNav` 下改为扁平贴底样式——顶部 2px 珊瑚进度线、44pt 圆角封面、书名 14/600、集名+时间 12 次级色、下一集与 38-40pt 圆形播放键；无内容不占位；保留播放完成回卷、订阅 dispose、点击进播放页；非主壳场景保留圆角卡片形态
- [x] T007 [US1] 主框架测试：更新 `test/webdav/webdav_tab_shell_test.dart`（五 Tab 可打开、选中态、返回书架状态保持）与 `test/webdav/webdav_mini_player_layout_test.dart`（迷你条在底栏上方、不遮挡内容、高度合理、无内容不占位），运行 `flutter test test/webdav/webdav_tab_shell_test.dart test/webdav/webdav_mini_player_layout_test.dart` 全绿

**Checkpoint**: US1 独立可测——主框架与迷你播放条完整可用

---

## Phase 4: User Story 2 - 书架列表与继续收听 (P1)

**Goal**: 参考风格的书架列表、继续收听、分节与筛选
**Independent Test**: 多本在听/未听/听完/离线书下，书行信息、封面比例、播放键、继续收听行、分节与筛选结果正确

- [x] T008 [US2] 书架标题区：`lib/business/webdav/webdav_library_page.dart` 顶栏改为超大标题（28-30pt/w800）+ 右侧搜索/操作图标；「书架 / 文件夹」改为文字切换（选中珊瑚色），移除旧的大 segmented 卡片；搜索输入框、筛选按钮保持可用并套用新风格
- [x] T009 [US2] 书行重构：`lib/business/webdav/webdav_library_page.dart` 的 `_BookTile` 改为参考书行——左侧 3:4 圆角封面（约 62×82、圆角 10）、书名 17/600 最多两行、作者/来源 13 次级色、状态行 13 珊瑚色（集数/进度/未收听）、右侧 36-40pt 圆形主色播放键；保留置顶星标、播放中指示、进度角标、离线角标、点击进详情、长按菜单、播放/暂停回调
- [x] T010 [US2] 书架其余区块：`lib/business/webdav/webdav_library_page.dart` + `lib/business/webdav/webdav_shelf_sections.dart` + `lib/business/webdav/webdav_shelf_filter_sheet.dart` 统一继续收听横向卡片、置顶区、分类分节标题（13.5/700 主色）、筛选抽屉与筛选按钮摘要、搜索/空态/加载态/离线提示条；保留筛选/排序/搜索/分节/置顶全部行为
- [x] T011 [P] [US2] 文件夹视图：`lib/business/webdav/webdav_folder_browse_page.dart` 统一面包屑、目录/音频行、播放/缓存操作与空态样式；行为不变
- [x] T012 [US2] 书架测试：新增 `test/webdav/webdav_shelf_row_test.dart`（书行结构/封面比例/标题/状态/播放键回调/长按），更新 `test/webdav/webdav_shelf_sections_test.dart` 与 `test/webdav/webdav_listen_pages_test.dart` 的布局断言；运行相关测试全绿

**Checkpoint**: US2 独立可测——书架列表、继续收听、筛选与文件夹视图完整可用

---

## Phase 5: User Story 3 - 沉浸式播放页 (P1)

**Goal**: 参考风格的播放页，功能零缺失
**Independent Test**: 播放任意书，封面比例、标题层级、进度条拖动、播放/暂停、切集、±15 秒、倍速/定时/循环/跳片头尾/队列/书签全部可用且风格统一

- [x] T013 [US3] 播放页头图与顶栏：`lib/business/player/player.dart` + `lib/business/player/player_cover_info_section.dart` 改为 3:4 大封面（最大约 280pt 宽、圆角 24）、集名 24/700、书名/作者 13.5 次级色；顶栏为下拉箭头 + 居中专辑名 + 队列/书签图标；背景保持近黑沉浸并可保留轻微主色光晕；横屏/小屏紧凑布局继续可用
- [x] T014 [US3] 播放进度：`lib/business/player/player_progress_section.dart` + `lib/business/webdav/webdav_ui.dart` 的 `AppSeekBar` 改为参考粗圆角轨道（高 8-10、已播珊瑚、轨道 `#492A27`、白色圆钮、缓冲层次），保留拖动松手才 seek；时间标签 12.5 等宽数字
- [x] T015 [US3] 播放控制区：`lib/business/player/player_controls_section.dart` 改为 92-96pt 实心珊瑚播放键（白色图标/加载转圈）、上一集/下一集与 ±15 秒两侧布局、底部倍速/定时/循环/跳片头尾/队列等次要操作统一为图标+文字、选中珊瑚色；保留全部回调与禁用态
- [x] T016 [P] [US3] 播放面板：`lib/business/player/player_queue_sheet.dart` + `lib/business/player/player_bookmark_sheet.dart` + `lib/business/player/player_skip_sheet.dart` 统一深色圆角表面、标题层级、选中珊瑚色、列表行与按钮样式；行为不变
- [x] T017 [P] [US3] 睡眠定时面板：`lib/business/webdav/webdav_sleep_sheet.dart` 统一新风格（开关、时长档位、起止时间、章节结束选项），行为不变
- [x] T018 [US3] 播放页测试：新增 `test/webdav/webdav_player_ui_test.dart`（`PlayerControlsSection` 播放键尺寸/图标/回调、次要操作选中态、`PlayerProgressSection` 时间格式），更新受布局影响的既有播放测试；运行相关测试全绿

**Checkpoint**: US3 独立可测——播放页完整可用

---

## Phase 6: User Story 4 - 书籍详情页 (P2)

**Goal**: 参考风格的详情页，章节与缓存功能不变
**Independent Test**: 打开任意书详情，封面/元信息/标签/章节行/缓存状态/底部续播栏符合规范，点击章节与缓存操作正确

- [x] T019 [US4] 详情页头图：`lib/business/webdav/webdav_book_detail_page.dart` 顶部改为 3:4 封面 + 书名/作者/分类/标签的紧凑头图，主操作按钮为珊瑚色大按钮（继续收听/开始播放）；元数据/匹配/编辑入口保留
- [x] T020 [US4] 章节与底部栏：`lib/business/webdav/webdav_book_detail_page.dart` 章节列表改为统一行式（集号、标题、时长、收听/缓存状态、当前集珊瑚高亮），缓存范围/下载/删除入口与底部续播栏统一新风格；章节与缓存逻辑不变
- [x] T021 [US4] 详情页测试：新增 `test/webdav/webdav_detail_ui_test.dart`（详情页标题/封面比例/主按钮/章节行结构），必要时用最小配置与 mock prefs 渲染；运行相关测试全绿

**Checkpoint**: US4 独立可测——详情页完整可用

---

## Phase 7: User Story 5 - 设置体系 (P2)

**Goal**: 设置根页与子页统一参考风格，配置行为不变
**Independent Test**: 从设置根页进入每个子页，修改一项设置并重启，值生效且所有既有入口与文案完整

- [x] T022 [US5] 设置根页：`lib/business/webdav/webdav_settings_root_page.dart` 改为超大标题 + 分组卡片 + 珊瑚图标块行（服务器连接/网络与流量/缓存与播放/睡前定时/外观与语言/存储/重复检查），底部版本构建号；嵌入式无返回箭头；入口与顺序不变
- [x] T023 [P] [US5] 设置子页：`lib/business/webdav/webdav_settings_network_page.dart` + `lib/business/webdav/webdav_settings_playback_page.dart` + `lib/business/webdav/webdav_settings_sleep_page.dart` + `lib/business/webdav/webdav_settings_appearance_page.dart` 统一标题、卡片、图标块、珊瑚开关与选择项；所有 prefs 键与默认值不变
- [x] T024 [P] [US5] 服务器配置页：`lib/business/webdav/webdav_config_page.dart` 统一表单、测试连接/保存/断开按钮、HTTP 警告与错误提示样式；URL 拆解、记住密码、断开逻辑不变
- [x] T025 [US5] 设置测试：新增 `test/webdav/webdav_settings_ui_test.dart`（根页入口行/图标块/嵌入无返回箭头/开关配色），更新 `test/webdav/webdav_home_gate_nav_test.dart` 如需；运行相关测试全绿

**Checkpoint**: US5 独立可测——设置体系完整可用

---

## Phase 8: User Story 6 - 历史、统计、缓存与重复检查 (P2)

**Goal**: 数据页统一参考风格，口径与操作不变
**Independent Test**: 分别打开历史/统计/缓存/重复检查，列表/图表/操作与改造前行为一致，仅视觉变化

- [x] T026 [P] [US6] 历史页：`lib/business/webdav/webdav_history_page.dart` 改为按天分组行式记录、3:4 小封面、珊瑚进度/集数、圆形播放键、左滑删除；空态与清空入口统一
- [x] T027 [P] [US6] 统计页：`lib/business/webdav/webdav_stats_page.dart` 统一超大标题、日/周/月/年区间胶囊、汇总卡、柱状图/热力图/书目珊瑚色系；数据计算与切换逻辑不变
- [x] T028 [P] [US6] 缓存管理页：`lib/business/webdav/webdav_cache_manage_page.dart` 统一汇总卡、下载中/已缓存行、珊瑚进度与开关、删除/取消/清空按钮；下载与清理逻辑不变
- [x] T029 [P] [US6] 重复检查页：`lib/business/webdav/webdav_duplicates_page.dart` 统一分组行、封面/书名/路径、清理入口与空态
- [x] T030 [US6] 数据页测试：更新 `test/webdav/webdav_listen_pages_test.dart` 的布局断言；新增 `test/webdav/webdav_cache_page_ui_test.dart`（缓存页标题/汇总卡/行结构）；运行相关测试全绿

**Checkpoint**: US6 独立可测——数据页完整可用

---

## Phase 9: User Story 7 - 弹层、对话框与反馈 (P3)

**Goal**: 所有弹层与反馈统一参考风格
**Independent Test**: 逐一打开队列/倍速/定时/书签/跳片头尾/筛选/设分类/设标签/确认对话框/Toast，样式一致且交互不变

- [x] T031 [US7] 弹层与反馈基座：`lib/business/webdav/webdav_ui.dart`（`showAppSheet`/`AppSheetHeader`/`showAppActionSheet`/`AppGradientButton`）、`lib/business/utils/dialog_utils.dart`、`lib/business/utils/toast_utils.dart` 统一表面色、24/16 圆角、标题字号、珊瑚主操作与选中态、Toast 圆角与配色
- [x] T032 [P] [US7] 业务面板：`lib/business/webdav/webdav_category_sheet.dart` + `lib/business/webdav/webdav_shelf_filter_sheet.dart` + `lib/business/webdav/webdav_match_sheet.dart` 统一标题、选项、选中态、重置/确认按钮；行为不变
- [x] T033 [US7] 弹层测试：新增 `test/webdav/webdav_sheet_style_test.dart`（底部面板表面/圆角/标题、确认对话框形状、Toast 圆角），运行相关测试全绿

**Checkpoint**: US7 独立可测——弹层与反馈完整可用

---

## Phase 10: User Story 8 - 浅色模式与可访问性 (P3)

**Goal**: 双主题完整可用，字号/安全区/触控目标达标
**Independent Test**: 切换浅色/深色、放大系统字号、横竖屏切换，逐页检查无溢出、无遮挡、文字可读、按钮可点

- [x] T034 [US8] 浅色模式走查与修复：逐页检查 `lib/business/webdav/` 与 `lib/business/player/` 的硬编码颜色，全部改走 `AppUi.*`/`colorScheme`；播放页保持深色沉浸；确保浅色下卡片、文字、图表、开关、选中胶囊可读
- [x] T035 [US8] 响应式与可访问性：检查系统字号 1.3 倍、窄屏、横屏、刘海/手势条安全区；修复书行/设置行/播放页/底栏的溢出与遮挡；确保可点击控件 ≥44pt 等效命中区
- [x] T036 [US8] 主题与可访问性测试：新增 `test/webdav/webdav_theme_test.dart`（深/浅色令牌存在、正文对比度、默认深色/珊瑚、6 个预设），并补充底栏/书行最小命中区断言

**Checkpoint**: US8 独立可测——双主题与可访问性达标

---

## Phase 11: Polish（跨故事收尾）

**Purpose**: 清理、文档与全量回归

- [x] T037 全局视觉清理：检索 `lib/business/` 残留硬编码颜色/旧卡片样式/过期注释/未用 import，统一到令牌与共享组件；不改变行为
- [x] T038 [P] README 更新：`README.md` 的界面/功能描述补充五 Tab、列表书架、深色珊瑚风格与播放页布局（保持既有功能描述准确）
- [x] T039 全量本地回归：运行 `flutter analyze --no-fatal-infos`（0 error/0 warning）、`flutter test`（既有 283 + 新增测试全绿）、`dart run tool/check_i18n.dart`、`dart run tool/check_encoding.dart`；修复全部回归并记录最终计数

---

## Phase 12: Verification（构建与 CI 出包）

<!-- verification_scope: build-only -->

**Purpose**: 本地构建验证、推送 CI、产出 APK/IPA（不创建 Release）

- [x] T040 本地构建验证：在项目根运行 `flutter build apk --release`，修复编译/资源错误；确认 APK 产物生成（iOS 由 CI 构建）
  - 结果：本机未安装 Android SDK（`No Android SDK found`），本地 APK 构建不可用；改为由 CI 的 Android job 完成 APK 构建与 artifact 上传（最终 run 50229809748，成功）。
- [x] T041 提交推送与 CI 监控：检查 `git status`/`git diff`，按逻辑分组提交（令牌/主壳书架/播放详情/设置数据页/弹层/测试/文档），推送 `origin main` 触发 GitHub Actions；用 `gh run` 轮询直至 analyze/test/i18n/encoding/APK/IPA 全部成功；失败则定位修复重推
  - 结果：UI 批次 `5e2ca10`/`4acb9d2`/`5fbdf9e`/`0046d97`；大文件播放修复 `21c6c07`；macOS 偶发前置/断网重装超时修复 `4222c06`、`e98d217`；最终 run `50229809748` 双 job 全绿（Android 与 macOS 均 309 测试通过）。
- [x] T042 验证收尾：报告最终 commit、run id、APK/IPA artifact 状态；确认无新增 prefs 键、无 Release/tag；汇总未覆盖项（本机无移动设备，UI 走查以组件/布局测试代替）
  - 结果：最终代码 commit `e98d217`，spec 收尾 commit `20e06d0`（含 `addendum-window-fix.md`）；run `50229809748` success；artifact `echoread-apk`（46,966,823 B）与 `echoread-ipa`（27,274,444 B）均上传；无 tag/Release；无新增/迁移 prefs 键；本机无移动设备，未做真机截图验证。
  - 本地验证：analyze 65 条 info、0 error/0 warning；test 309/309 通过；i18n 361/361、编码检查通过。
  - 交付说明：临时 pre-push 范围钩子曾将 `bd28e25` 音频窗口修复回退；按用户明确要求，最终以恢复提交保留该修复，并在 `addendum-window-fix.md` 明确「不再回退」。

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: 无依赖，立即开始
- **Foundational (Phase 2)**: 依赖 Setup；T002-T004 阻塞全部用户故事
- **User Stories (Phase 3-10)**: 依赖 Foundational；按 P1→P2→P3 顺序推进（US1→US2→US3→US4→US5→US6→US7→US8）
- **Polish (Phase 11)**: 依赖全部用户故事
- **Verification (Phase 12)**: 依赖 Polish；严格串行 T040→T041→T042

### 📊 Dependency Graph

```mermaid
graph TD
  T001 --> T002
  T001 --> T003
  T001 --> T004
  T002 --> T005
  T003 --> T005
  T003 --> T006
  T004 --> T005
  T005 --> T007
  T006 --> T007
  T003 --> T008
  T008 --> T009
  T009 --> T010
  T008 --> T011
  T010 --> T012
  T011 --> T012
  T003 --> T013
  T013 --> T014
  T014 --> T015
  T015 --> T018
  T016 --> T018
  T017 --> T018
  T003 --> T019
  T019 --> T020
  T020 --> T021
  T003 --> T022
  T022 --> T023
  T022 --> T024
  T023 --> T025
  T024 --> T025
  T003 --> T026
  T003 --> T027
  T003 --> T028
  T003 --> T029
  T026 --> T030
  T027 --> T030
  T028 --> T030
  T029 --> T030
  T003 --> T031
  T031 --> T032
  T032 --> T033
  T003 --> T034
  T034 --> T035
  T035 --> T036
  T007 --> T037
  T012 --> T037
  T018 --> T037
  T021 --> T037
  T025 --> T037
  T030 --> T037
  T033 --> T037
  T036 --> T037
  T037 --> T038
  T037 --> T039
  T039 --> T040
  T040 --> T041
  T041 --> T042
```

### ⚡ Parallel Execution Guide

| Phase | Tasks | Required Files | Execution Notes |
|---|---|---|---|
| Setup | T001 | 全仓库（只读检查） | 单人执行，记录基线，不改源码 |
| Foundational | T002, T003, T004 | `app_theme.dart`、`webdav_ui.dart`、`main.dart` | 三个不同文件，可并行；T003 体量最大，建议先落令牌再改组件 |
| US1 | T005→T006→T007 | `webdav_tab_shell.dart`、`webdav_ui.dart`、两个测试文件 | T005/T006 不同文件可并行；T007 依赖两者 |
| US2 | T008→T009→T010→T012；T011 可并行 | `webdav_library_page.dart`、`webdav_shelf_sections.dart`、`webdav_shelf_filter_sheet.dart`、`webdav_folder_browse_page.dart`、测试 | 书架三任务共享 `webdav_library_page.dart`，必须串行；T011 不同文件可穿插 |
| US3 | T013→T014→T015→T018；T016/T017 可并行 | `player.dart`、`player_*_section.dart`、`player_*_sheet.dart`、`webdav_sleep_sheet.dart`、测试 | 播放页三任务按控件区串行；面板三文件可并行 |
| US4 | T019→T020→T021 | `webdav_book_detail_page.dart`、测试 | 同文件串行 |
| US5 | T022→T023/T024→T025 | 设置根页、四个子页、配置页、测试 | 根页先定行样式；T023/T024 不同文件可并行 |
| US6 | T026/T027/T028/T029→T030 | 历史/统计/缓存/重复页、测试 | 四个页面文件互不相同，可并行；测试最后 |
| US7 | T031→T032→T033 | `webdav_ui.dart`、`dialog_utils.dart`、`toast_utils.dart`、三个面板、测试 | T031 基座先行；T032 三文件可并行 |
| US8 | T034→T035→T036 | 全页面、测试 | 走查类任务串行；修复按页面分组 |
| Polish | T037, T038, T039 | 全仓库、README | T038 可与 T037 并行；T039 最后 |
| Verification | T040→T041→T042 | 全仓库、CI | 严格串行 |

## Parallel Example: Foundational + US1

```text
# 第一轮（不同文件）：
Task T002: app_theme.dart 深/浅色 ThemeData 与令牌
Task T003: webdav_ui.dart AppUi 令牌 + 共享组件
Task T004: main.dart 系统栏与主题装配

# 第二轮（不同文件）：
Task T005: webdav_tab_shell.dart 五 Tab 胶囊底栏
Task T006: webdav_ui.dart 迷你播放条贴底样式

# 第三轮：
Task T007: 更新主框架与迷你条测试并运行
```

## Implementation Strategy

### MVP First（US1 主框架）

1. 完成 Phase 1 Setup（T001）
2. 完成 Phase 2 Foundational（T002-T004）
3. 完成 US1（T005-T007）
4. **STOP and VALIDATE**：五 Tab + 迷你播放条测试全绿，作为可独立演示的主框架 MVP
5. 继续 US2/US3（P1）→ US4-US6（P2）→ US7-US8（P3）

### Incremental Delivery

1. Setup + Foundational → 令牌与组件基座
2. US1 主框架 → 独立验证
3. US2 书架 + US3 播放页 → P1 核心体验闭环
4. US4 详情 + US5 设置 + US6 数据页 → P2 全应用覆盖
5. US7 弹层 + US8 双主题/可访问性 → P3 收尾
6. Polish（T037-T039）→ 全量回归
7. Verification（T040-T042）→ 本地 APK + CI 全绿产物

### Sequential Execution Strategy（单人/单代理）

1. 严格按 T001 → T042 编号顺序执行（编号已拓扑排序）
2. 遇 [P] 标记可在同一轮批量编辑不同文件
3. 每个 Checkpoint 做一次相关测试再前进
4. 共享文件（`webdav_library_page.dart`、`webdav_ui.dart`、`webdav_book_detail_page.dart`）上的任务必须串行，避免互相覆盖

## Notes

- **总任务数**: 42（T001-T042）；分布：Setup 1 · Foundational 3 · US1 3 · US2 5 · US3 6 · US4 3 · US5 4 · US6 5 · US7 3 · US8 3 · Polish 3 · Verification 3
- **只改视觉**: 不改播放、缓存、统计、凭据、WebDAV 协议与数据模型；不新增/迁移 prefs 键
- **调用约定**: 播放相关调用必须走 `PlayerUtils` 包装（项目既有约定）；异步结果需保留既有 generation/mounted 守卫
- **格式化约束**: 禁止对整文件执行 `dart format`（仓库既有约定），只格式化改动片段
- **测试**: 现有 283 用例是硬底线；新增测试目标总数 ≥290；测试中的布局断言随新尺寸更新，不删除有效回归
- **参考图**: `spec/app-ui-restyle/reference/` 为唯一视觉基准；只做风格对齐，不引入参考项目的发现/搜索/插件功能
- **验证范围**: build-only（本机无 Android 模拟器/真机，UI 走查以组件/布局测试与代码走查代替；CI 产出 APK 与未签名 IPA）
