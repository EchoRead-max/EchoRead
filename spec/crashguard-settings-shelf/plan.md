# Implementation Plan: 崩溃防御加固 + 设置页拆分 + 书架 UI 参考 audiobookshelf

**Input**: Feature specification from `spec/crashguard-settings-shelf/spec.md`

## Summary

三项整改一轮完成：① 播放加载异常与索引越界的防御性加固（不依赖待定的闪退崩溃日志，立即可做）；② 设置页从 599 行单页拆成「根页 + 子页」导航结构，prefs 键零迁移；③ 书架 UI 向 audiobookshelf 客户端看齐——继续收听行（复用现有 `loadAllProgress()`）、封面进度角标（复用 `WebDavProgress.fraction`）、筛选抽屉、分类分节书架。

## Technical Context

**Language/Version**: Dart 3 / Flutter 3.50.3（本机 `C:\Users\Administrator\fl\flutter`，与 CI 一致）
**Primary Dependencies**: get（路由）、just_audio、easy_localization、easy_refresh、shared_preferences（SPUtils）
**State Management**: StatefulWidget + ValueNotifier（项目现状，沿用；不引入新状态管理框架）
**Storage**: SharedPreferences（经 SPUtils/SP 工具）；本次不新增持久化键
**Testing**: flutter test（`test/webdav/` 下现有 3 个文件 19 用例 + 本轮新增）
**Target Platform**: iOS 为主，Android 同步构建；macOS/桌面不在范围
**Project Type**: 移动应用（既有 Flutter 工程）
**Performance Goals**: 书架冷启动首屏（含继续收听行+分节）不劣于现状；滚动 60fps
**Constraints**: 现有 19 测试保持全绿；CI 通道 analyze 0 error/0 warning；中英 i18n 同步；prefs 键与默认值不变
**Scale/Scope**: 单 Flutter 工程；改动集中在 `lib/business/webdav/` 与 i18n 资源

## Project Structure

### Documentation (this feature)

```text
spec/crashguard-settings-shelf/
├── spec.md              # 已批准（7 US / FR-001~015）
├── plan.md              # 本文件
└── tasks.md             # Phase 3 生成
```

### Source Code (repository root)

```text
# 崩溃加固（改现有文件）
lib/business/webdav/webdav_playback.dart        # _load 异常兜底 + 索引 clamp
lib/business/webdav/webdav_models.dart          # resolveStart 防御（已基本到位，补测试）

# 设置页拆分
lib/business/webdav/webdav_settings_root_page.dart      # 新：设置根页（入口行 + 版本）
lib/business/webdav/webdav_settings_network_page.dart   # 新：网络与流量子页
lib/business/webdav/webdav_settings_playback_page.dart  # 新：缓存与播放子页
lib/business/webdav/webdav_settings_sleep_page.dart     # 新：睡前定时子页
lib/business/webdav/webdav_settings_appearance_page.dart# 新：外观与语言子页
lib/business/webdav/webdav_config_page.dart     # 改：瘦身为「服务器连接」子页（保留类名）
lib/business/webdav/webdav_library_page.dart    # 改：齿轮入口改指根页
lib/business/webdav/webdav_home_gate.dart       # 核对：未配置时仍直达服务器连接子页

# 书架 UI
lib/business/webdav/webdav_shelf_sections.dart  # 新：继续收听行 + 分类分节 + 封面角标
lib/business/webdav/webdav_shelf_filter_sheet.dart # 新：筛选抽屉
lib/business/webdav/webdav_library_page.dart    # 改：书架 body 重构 + 顶部筛选按钮
lib/business/webdav/webdav_ui.dart              # 改：BookCover 加可选进度角标参数

# i18n / 测试
assets/translations/zh-CN.json / en-US.json     # 新文案 key
test/webdav/webdav_playback_guard_test.dart     # 新：异常与越界防御测试
test/webdav/webdav_shelf_sections_test.dart     # 新：继续收听/分节纯逻辑测试
```

**Structure Decision**: 既有 Flutter 项目，沿用 `lib/business/webdav/` 现有平铺 + 页面级文件的组织方式（与 webdav_sleep_sheet / webdav_category_sheet 等先例一致），不引入 MVVM 迁移。新增 7 个文件均按既有「一页/一面板一文件」惯例；存储入口直达既有 `WebDavCacheManagePage`，不新建空壳子页。

## Complexity Tracking

（无 Constitution 违规，无需豁免项。）

## Research & Decisions

**D1 崩溃加固范围（US-1/US-2）**
- **Decision**: `webdav_playback.dart` `_load` 的 `setAudioSources` 段增加 `on PlayerException` 分支（当前仅有 `on TimeoutException`/`on PlayerInterruptedException`，522/525 行），返回 `WebDavPlayResult.failed` 并走既有 errorStream→`handleError` 链路给出用户提示；外层 `catch (e)`（569 行）保持不变作最后兜底。`player.play()` 已有 `catchError`（544 行）。使用 `index`/`position` 前按 `[0, items.length-1]` 与非负 clamp。
- **Rationale**: Dart 未捕获异常不杀 release 进程，但 PlayerException 直接漏出会打断加载流程并让播放器停在不可恢复状态；显式分类处理让错误可提示、可重试。
- **Alternatives considered**: 等待 .ips 日志定位根因后再修——静态分析已穷尽 Dart 层，日志无期限，防御加固可立即落地且不排斥后续根因修复。

**D2 防御点清单（US-2/FR-002/FR-003）**
- **Decision**: ① `_load` 内 `items[index]`（509 行）前 clamp；② `resolveStart`（webdav_models.dart:297）已有完整边界（索引 fallback 校验、position 负数归零），不再改动，补越界回归用例；③ 全库排查其余 `items[`/`files[` 直接下标访问点（实施时 grep 收口），逐一确认有界。
- **Rationale**: 越界异常类闪退防御必须在访问点收口，`resolveStart` 已达标，其余访问点逐一核验即可。

**D3 设置页拆分结构（US-3/FR-005~007）**
- **Decision**: 新建 `WebDavSettingsPage` 根页：入口行 = 服务器连接、网络与流量、缓存与播放、睡前定时、外观与语言、存储（直达缓存管理页）、关于（根页底部版本+构建行，不单开子页）。`WebDavConfigPage` 保留类名、瘦身为「服务器连接」子页（含断开连接，HTTP 确认、URL 拆解、测试连接全保留）。四个新子页文件如源码树所列。书架齿轮（webdav_library_page.dart:1038）改推根页；`webdav_home_gate` 未配置服务器时仍直达服务器连接子页（首屏路径不变）。
- **Rationale**: 保留 `WebDavConfigPage` 类名使 home gate 与既有测试零改动；存储/关于不值得空壳子页。
- **Alternatives considered**: 根页保留高频开关（用户已选「根页 + 全部子页」，弃）。

**D4 继续收听行（US-4/FR-008/009）**
- **Decision**: 数据源 `WebDavStore.loadAllProgress()`（webdav_store.dart:182，已有）过滤 `!isFinished`，按 `updatedAt` 降序，上限 10 张；书名/封面按 `bookPath` 匹配书架 `ShelfBook`（不在书架的进度跳过）。位置：书架视图最顶部（置顶分区之上），横向 `ListView`/`SizedBox` 卡片：封面 + 书名 + 进度百分比 + 播放圆钮。点播放钮直接复用书架现有点书播放路径（带进度续播）；点卡片主体进详情页。数据组装做成文件级纯函数便于测试。
- **Rationale**: 全部复用现有数据与播放入口，零新增持久化；audiobookshelf 亦是 continue-listening 置顶。
- **Alternatives considered**: 放在迷你播放条下——置顶仍是 audiobookshelf 惯例位，弃。

**D5 封面进度角标（US-5/FR-010）**
- **Decision**: `BookCover`（webdav_ui.dart:430）增加可选参数 `progressFraction`（null=不显示角标）；右下角小圆角角标显示整型百分比，`>= 1` 显示「完」样式；风格与现有离线角标一致。书架格、继续收听卡片共用。
- **Rationale**: 单点改动、两处复用；不引入进度环（用户已选角标方案）。

**D6 筛选抽屉（US-6/FR-011）**
- **Decision**: 新建 `WebDavShelfFilterSheet`（底部 modal）：三组选项——状态（全部/在听/听完/离线）、分类（书架 sections + 未分类，单选）、排序（最近收听/书名）。书架顶部收敛为一个「筛选」按钮：显示激活筛选摘要（如「在听 · 玄幻修仙」），无筛选时只显图标；抽屉含「重置」。抽屉内改动通过回调即时生效。`webdav_category_sheet.dart`（详情页分类编辑）不动。
- **Rationale**: 汇总现有三类零散控件，书架顶部只剩「搜索 + 筛选 + 视图切换」。
- **Alternatives considered**: 保留顶部 chips 只加抽屉——两套入口并存更乱，弃。

**D7 分类分节书架（US-7/FR-012/013）**
- **Decision**: 书架视图 body 改 `CustomScrollView`：继续收听行 → 置顶分区（如有）→ 按 `ShelfBook.section` 分节（节标题 + `SliverGrid` 书格）；筛选/搜索激活时节内过滤、空节跳过；搜索结果展示保持现状（不分节）。文件夹视图不动。
- **Rationale**: `ShelfBook.section` 现成；sliver 结构天然支持分节+懒加载。
- **Alternatives considered**: 分节与扁平网格双模式切换——用户已选分节替换，弃。

**D8 测试（FR-004/SC-002）**
- **Decision**: 新增 `webdav_playback_guard_test.dart`（`resolveStart` 越界/负数/超界 fileIndex 回归、进度损坏归一化）、`webdav_shelf_sections_test.dart`（继续收听组装：排序/上限/跳过不在架/过滤听完；分节组装：分组/空节/筛选叠加）。现有 19 用例必须保持全绿。
- **Rationale**: 防御代码无测试=未证明；书架组装逻辑抽纯函数才可测。

**D9 i18n（FR-014）**
- **Decision**: 新增 key 覆盖：设置根页入口/子页标题、继续收听行、筛选抽屉（状态/排序/重置/摘要）、角标「完」。zh-CN 与 en-US 同步补齐。
- **Rationale**: 项目惯例双语对齐，缺 key 直接显示 key 名。

**D10 验证通道（FR-015）**
- **Decision**: 沿用 `.github/workflows/ios_build.yml`（analyze + test + APK + 未签名 IPA）；推送触发、`gh` 轮询；验证范围按 Phase 3 关口选择写入 tasks.md。
- **Rationale**: 与上一批次一致，无新基础设施。

## Data Model

（无新增持久化实体；以下为视图层/派生模型）

- **WebDavProgress（现有，不改）**: `bookPath`/`fileIndex`/`fileName`/`filePath`/`positionInFile`/`fileDuration`/`fileCount`/`partialList`/`updatedAt`；派生 `fraction`（0~1）、`isFinished`。继续收听行与角标唯一数据源。
- **ShelfBook（现有，不改）**: `path`/`name`/`section`。分节与继续收听书名匹配依据。
- **ContinueListeningEntry（新，内存态）**: `progress`（WebDavProgress）+ `book`（ShelfBook）+ `fraction`。组装纯函数输出。
- **ShelfFilterState（新，内存态）**: `status`（all/listening/finished/offline）+ `category`（String?）+ `uncategorizedOnly`（bool）+ `sortByRecent`（bool）。抽屉与书架共享的单一状态。
- **设置导航结构（静态）**: 根页入口 → 目标页映射（服务器连接=WebDavConfigPage、存储=WebDavCacheManagePage、其余四个新子页、关于=根页底部）。

## Contracts & Interfaces

- **`WebDavPlayback._load` 内部契约（改）**: `setAudioSources` 失败的任何异常（含 `PlayerException`）都映射为 `WebDavPlayResult.failed`/`superseded` 之一，不外抛；`index`/`position` 使用前已 clamp。公开 API 不变。
- **`WebDavConfigPage`（改，保留类名）**: 对外仍是 `const WebDavConfigPage()`，语义变为「服务器连接」子页；`webdav_home_gate` 零改动。
- **`WebDavSettingsPage`（新）**: `const WebDavSettingsPage()`，书架齿轮的新目标；接受零参数。
- **`BookCover`（改）**: 新增可选 `progressFraction`（`double?`，null=无角标；≥1=完成态）；现有调用点不传参行为不变。
- **`WebDavShelfFilterSheet`（新）**: `showModalBottomSheet` 入口；入参为 `ShelfFilterState` 快照 + 分类列表；回调 `onChanged(ShelfFilterState)` 即时生效、`onReset()` 重置。
- **书架组装纯函数（新，文件级）**: `buildContinueListening(List<WebDavProgress>, List<ShelfBook>) → List<ContinueListeningEntry>`（排序/上限/过滤）；`groupShelfBySection(List<ShelfBook>, filter) → List<({String section, List<ShelfBook> books})>`（分节/空节剔除）。两者为测试锚点。
