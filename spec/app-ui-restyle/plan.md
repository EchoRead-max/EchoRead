# Implementation Plan: 全应用 UI 参考 ssts 风格改造

> **SUPERSEDED（2026-12-19）**：书架纵向书行部分已由
> `spec/playback-integrity-shelf-grid/`（书架 3 列网格 + 移除书格播放键）取代。
> 本文件仅作历史记录；其余全局视觉规范继续有效。
（深色珊瑚）

**Input**: Feature specification from `spec/app-ui-restyle/spec.md`

## Summary

在现有 Flutter 工程内做一次纯 UI/布局层改造：以参考项目「随身听书（ssts--Android）」的 4 张官方截图为风格基准，建立统一的深色珊瑚设计令牌与共享组件，然后把五 Tab 主壳、书架、播放页、详情页、设置、历史、统计、缓存、重复检查、文件夹浏览、配置页与全部弹层统一到同一视觉语言。改造保留全部现有功能、五 Tab 信息架构、播放/缓存/统计/凭据行为与持久化键；当前未提交的 WIP（五 Tab、列表书架、迷你播放条、默认深色/珊瑚）作为基础继续完善，不推倒重来。完成后执行本地全量验证、提交推送 `origin/main` 并监控 GitHub Actions 出包（不创建 Release）。

## Technical Context

**Language/Version**: Dart 3.14 / Flutter 3.50.3（本地 SDK `C:\Users\Administrator\fl\flutter`）  
**Primary Dependencies**: just_audio、audio_service、easy_localization、get、shared_preferences、flutter_secure_storage、flutter_slidable、fl_chart（既有）；本次不新增依赖  
**State Management**: 沿用现有模式：`ValueNotifier` + `StreamBuilder` + `eventBus` + `GetX` 路由；不引入新状态框架  
**Storage**: SharedPreferences / SecureStore / 本地缓存文件；本次零新增、零迁移持久化键  
**Testing**: `flutter analyze --no-fatal-infos`、`flutter test`、`dart run tool/check_i18n.dart`、`dart run tool/check_encoding.dart`；CI 为 GitHub Actions `.github/workflows/ios_build.yml`  
**Target Platform**: iOS 13+、Android（Flutter 默认 minSdk）  
**Project Type**: 移动应用（单 Flutter 工程）  
**Performance Goals**: 列表滚动与 Tab 切换 60fps；大书架（≥300 本）无明显掉帧；无新增网络请求  
**Constraints**: 播放页保持沉浸式深色；浅色模式完整可用；系统字号放大/窄屏/横屏/安全区不溢出；触控目标 ≥44pt 等效；既有 283 测试全绿  
**Scale/Scope**: 约 30 个可达页面/弹层，涉及 `lib/business/webdav/` 22 文件、`lib/business/player/` 8 文件、`lib/business/utils/` 5 文件、`lib/business/widgets/` 1 文件、测试与翻译资源

## Project Structure

### Documentation (this feature)

```text
spec/app-ui-restyle/
├── spec.md              # 需求规格（已完成）
└── plan.md              # 本文件（/spec-plan 输出）
```

### Source Code (repository root)

```text
app_src/
├── lib/
│   ├── main.dart                         # 应用入口、主题装配、系统栏样式
│   └── business/
│       ├── webdav/
│       │   ├── webdav_ui.dart            # AppUi 设计令牌 + 共享组件（图标块/行/卡片/封面板/迷你播放条/进度条/弹层头）
│       │   ├── webdav_tab_shell.dart     # 五 Tab 主壳与底栏
│       │   ├── webdav_library_page.dart  # 书架（列表书行/继续收听/分节/筛选/搜索）
│       │   ├── webdav_shelf_sections.dart# 继续收听行与分节视图模型/组件
│       │   ├── webdav_shelf_filter_sheet.dart
│       │   ├── webdav_category_sheet.dart
│       │   ├── webdav_book_detail_page.dart
│       │   ├── webdav_folder_browse_page.dart
│       │   ├── webdav_history_page.dart
│       │   ├── webdav_stats_page.dart
│       │   ├── webdav_cache_manage_page.dart
│       │   ├── webdav_duplicates_page.dart
│       │   ├── webdav_settings_root_page.dart
│       │   ├── webdav_settings_network_page.dart
│       │   ├── webdav_settings_playback_page.dart
│       │   ├── webdav_settings_sleep_page.dart
│       │   ├── webdav_settings_appearance_page.dart
│       │   ├── webdav_config_page.dart
│       │   ├── webdav_sleep_sheet.dart
│       │   └── webdav_match_sheet.dart
│       ├── player/
│       │   ├── player.dart
│       │   ├── player_cover_info_section.dart
│       │   ├── player_progress_section.dart
│       │   ├── player_controls_section.dart
│       │   ├── player_queue_sheet.dart
│       │   ├── player_bookmark_sheet.dart
│       │   └── player_skip_sheet.dart
│       ├── utils/
│       │   ├── app_theme.dart            # 深/浅色 ThemeData 与主色预设
│       │   ├── dialog_utils.dart         # 确认对话框
│       │   └── toast_utils.dart          # Toast
│       └── widgets/
│           └── animated_play_button.dart # 通用播放键（如仍被使用则统一配色）
├── assets/translations/                  # zh-CN.json / en-US.json（仅必要新增）
├── test/webdav/                          # 既有回归 + 新增组件/布局测试
└── .github/workflows/ios_build.yml       # 既有 CI（不修改流程）
```

**Structure Decision**: 沿用现有单工程、按业务域平铺的架构，不引入 MVVM、不重构目录、不新增状态管理。UI 令牌与共享组件继续集中在 `lib/business/webdav/webdav_ui.dart`，避免为纯视觉改造制造新的抽象层；五 Tab 主壳保留在 `webdav_tab_shell.dart`；播放页继续由 `player/` 下的分节组件拼装。仅当共享组件数量或职责明显超出 `webdav_ui.dart` 可维护范围时，才允许在同目录拆分新文件，且不改变既有 import 语义。

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| 单文件 UI 套件继续扩张（`webdav_ui.dart` 已 1261 行） | 本次为纯视觉改造，新增共享组件若分散到多处会造成令牌双源与 import 抖动 | 新建完整 design-system 包会引入目录重构与大面积 import 变更，超出「仅 UI 格式」范围 |

## Research & Decisions

### D1. 设计令牌单一来源
- **Decision**: 以 `AppUi`（颜色/圆角/间距/文字）与 `AppTheme`（ThemeData/主色）为唯一令牌来源；页面与组件禁止新增硬编码颜色（播放页沉浸色除外，也集中定义）。
- **Rationale**: 现有页面已大量使用 `AppUi.*`，集中改令牌可一次性覆盖全应用，降低漏改与双源风险。
- **Alternatives considered**: 每页单独改色（易漏、难维护）；引入第三方 design system（增加依赖与迁移成本）。

### D2. 参考色板与浅色推导
- **Decision**: 深色基准取参考截图实测值：背景 `#101115`、表面 `#17181C`、主色 `#FF7A5B`、主色容器 `#4B2824`、主文字 `#E8E9ED`、次文字 `#8F8F97`、三级文字 `#5F6067`、进度轨道 `#492A27`、底栏未选中 `#9EA0AC`。浅色模式沿用现有浅色骨架，按同一层级关系推导（背景 `#F5F6F8`、表面 `#FFFFFF`、主色不变、文字 `#17181E`/`#6B707A`）。
- **Rationale**: 参考项目仅提供深色截图；浅色必须保留且不能破坏可读性，按层级映射比机械反色更稳。
- **Alternatives considered**: 只做深色（违反既有外观设置）；照搬 Material 默认浅色（与参考风格脱节）。

### D3. 深色默认与主色
- **Decision**: 深色为默认（`SPUtils.getDarkMode()` 缺省 true），默认主色珊瑚 `#FF6B57` 保留；深色主题主色直接使用 `#FF7A5B`，不再额外提亮；`onPrimary` 对图标型主按钮使用白色，对填充文字按钮使用深墨色以保证对比度。
- **Rationale**: 与参考截图一致；同时满足正文/按钮文字可读性。
- **Alternatives considered**: 全部 `onPrimary` 白色（文字对比度不足）；全部深墨（图标不像参考）。

### D4. 五 Tab 主壳
- **Decision**: 保留书架/历史/统计/缓存/设置五个 Tab；底栏采用参考的「珊瑚胶囊选中底 + 珊瑚图标/文字 + 灰色未选中」样式；继续使用 `IndexedStack` 保活，懒构建非首屏 Tab；非书架 Tab 按返回键先回书架。
- **Rationale**: 用户明确保留现有功能；参考的胶囊选中态是辨识度最高的元素。
- **Alternatives considered**: 改为参考的发现/搜索/插件 Tab（EchoRead 无对应能力）；三 Tab 合并（改变信息架构）。

### D5. 迷你播放条
- **Decision**: 贴底栏上方、扁平无圆角、顶部 2px 进度线；44pt 封面、两行文字、下一集与圆形播放键；无内容不占位；点击主体进播放页。非主壳场景（独立页底部）保留圆角卡片形态。
- **Rationale**: 参考截图的核心结构；同时兼容当前独立页面路径。
- **Alternatives considered**: 全局只保留一种圆角卡片（与参考不符）；悬浮条（遮挡内容）。

### D6. 书架书行
- **Decision**: 纵向列表，3:4 圆角封面（约 62×82pt，圆角 10）、书名 17pt/600 最多两行、作者/来源 13pt 次文字、状态行 13pt 珊瑚色、右侧 36-40pt 圆形主色播放键；行高约 104pt；保留置顶星标、播放中指示、进度角标、离线角标。继续收听行改为同风格的横向卡片。
- **Rationale**: 参考截图的布局与比例；3:4 封面比当前 1:1 更贴近有声书封面。
- **Alternatives considered**: 保持 3 列网格（与参考差异大）；1:1 封面（裁切书封）。

### D7. 页面标题与视图切换
- **Decision**: 统一「超大标题」组件：28-30pt / w800，左对齐，右侧小图标操作；书架标题旁提供「书架 / 文件夹」文字切换（选中珊瑚色），替代当前的大 segmented 卡片。
- **Rationale**: 参考截图的标题区结构；保留现有视图切换功能。
- **Alternatives considered**: 保留 segmented 卡片（视觉重量与参考不符）；隐藏视图切换（功能回退）。

### D8. 播放页
- **Decision**: 保持沉浸式深色。3:4 大封面（最大约 280pt 宽，圆角 24）、集名 24pt/700、书名/作者 13.5pt 次文字、粗圆角进度条（高 8-10pt，已播珊瑚、轨道深棕、白色圆钮）、92-96pt 实心珊瑚播放键、两侧上一集/下一集与 ±15 秒、底部倍速/定时/循环/跳片头尾/队列/书签入口。保留横屏紧凑布局与小屏收缩规则。
- **Rationale**: 参考播放页的核心比例与控件层级；现有功能全部保留。
- **Alternatives considered**: 保留当前方形封面与白渐变播放键（与参考差距大）；极简到只剩播放键（丢失既有功能）。

### D8A. 详情页
- **Decision**: 详情页顶部改为「3:4 封面 + 书名/作者/分类/标签」的紧凑头图区，主操作为珊瑚色大按钮（继续收听/开始播放）；章节列表为统一行式（集号、标题、时长、收听/缓存状态），当前集用珊瑚色高亮；缓存范围、匹配元数据、编辑等入口保留；底部续播栏与迷你播放条同风格。
- **Rationale**: 详情页是选章与缓存中心，必须与书架/播放页形成同一视觉链路；不改变任何章节与缓存逻辑。
- **Alternatives considered**: 只换配色不改布局（与参考的书行/封面语言不一致）；重做信息架构（超出纯 UI 范围）。

### D9. 设置与列表组件
- **Decision**: 统一 `AppIconBox` 为 44pt / 圆角 14 / 主色容器底 + 主色图标；`AppNavRow` 标题 16pt/600、副标题 13pt；`AppSwitchRow` 使用珊瑚开关；分组标题改为 13.5pt/700 珊瑚色；页面标题统一 28-30pt。
- **Rationale**: 参考设置/插件页的列表形态；集中组件可覆盖全部设置子页。
- **Alternatives considered**: 每页单独写行组件（重复且易漂移）。

### D9A. 历史、统计、缓存、重复检查、文件夹与配置页
- **Decision**: 全部沿用同一套页面标题/分组标题/行组件/卡片/空态；历史为按天分组行 + 圆形播放键；统计为珊瑚色区间胶囊 + 汇总卡 + 柱状图/热力图重着色；缓存为汇总卡 + 下载/已缓存行 + 珊瑚进度与开关；重复检查为分组行；文件夹浏览为面包屑 + 行式目录/音频；配置页为分组表单 + 珊瑚主按钮。所有数据口径、排序、筛选、操作行为不变。
- **Rationale**: 这些页面共享列表/卡片/图表语义，集中套用令牌即可完成统一，避免逐页发明新样式。
- **Alternatives considered**: 只改主框架与书架（用户要求全应用统一）；逐页定制（成本高且易漂移）。

### D10. 弹层、对话框与反馈
- **Decision**: `showAppSheet` 表面色 `#17181C`、顶部圆角 24；`AppSheetHeader` 19pt/700；选项选中态珊瑚色；确认对话框表面同色、圆角 16、主按钮珊瑚；Toast 圆角 12、成功/错误/信息配色统一。
- **Rationale**: 消除「页面新、弹层旧」的割裂。
- **Alternatives considered**: 保留系统默认弹层（风格不一致）。

### D11. 浅色模式与可访问性
- **Decision**: 所有令牌提供浅色值；播放页保持深色沉浸；正文对比度≥4.5:1、次要文字≥3:1；触控目标≥44pt；文字缩放 1.3 倍不截断关键信息；系统栏图标随主题切换。
- **Rationale**: 既有外观设置必须继续可用；参考项目也支持浅色/深色。
- **Alternatives considered**: 浅色模式仅做最小适配（会残留不可读页面）。

### D12. 测试与 CI
- **Decision**: 以现有 283 测试为回归底线；更新受布局变化影响的迷你播放条/主壳/导航测试；新增书架书行、播放页、设置行、Tab 壳的关键结构测试（总数≥290）；本地执行 analyze/test/i18n/encoding 四项检查后，提交推送 `origin/main`，监控 CI 全绿并产出 APK/IPA。不创建 tag/Release。
- **Rationale**: 用户确认「完成当前 UI 改版并发布」但「暂不涉及发布」；CI 是唯一接近真机的验证通道。
- **Alternatives considered**: 仅本地验证（无安装包）；创建 Release（用户明确暂不发布）。

### D13. WIP 保留与提交策略
- **Decision**: 保留当前工作区 16 个修改 + 2 个新文件；在其上继续改造。提交按逻辑分组（设计令牌/主壳与书架/播放与详情/设置与列表/弹层/测试），便于 CI 失败定位。
- **Rationale**: WIP 已完成五 Tab、列表书架、迷你播放条等基础，推倒重来会浪费且增加风险。
- **Alternatives considered**: 重置 WIP 重新实现（无收益）。

### D14. 参考素材与依赖
- **Decision**: 仅使用参考仓库的 4 张官方截图作为视觉基准；不引入新字体、图标包、图片资源或第三方 UI 依赖；继续使用 Material 图标与现有字体。
- **Rationale**: 避免授权与包体风险；风格可通过颜色/比例/间距复现。
- **Alternatives considered**: 引入参考项目资源（仓库未提供源码/字体授权）。

## Data Model

本次不新增持久化数据，仅新增/调整展示层模型与令牌：

- **AppPalette**: `background`、`surface`、`surfaceAlt`、`primary`、`primaryContainer`、`onPrimary`、`textPrimary`、`textSecondary`、`textTertiary`、`divider`、`track`、`navUnselected`；深/浅两套。
- **AppTypography**: `pageTitle`（28-30/800）、`sectionTitle`（13.5/700，主色）、`rowTitle`（16-17/600）、`rowSubtitle`（13/400）、`status`（13/600，主色或状态色）、`navLabel`（10.5-11/500-700）、`playerTitle`（24/700）。
- **AppShape**: `cardRadius=18`、`rowCoverRadius=10`、`sheetRadius=24`、`buttonRadius=14`、`navPillRadius=14`、`gutter=16`、`rowGap=10`。
- **TabSpec**: `icon`、`labelKey`、`index`；固定五项，顺序不变。
- **BookRowView**: `cover`、`title`、`authorSourceLine`、`statusLine`、`progressFraction`、`playing`、`favorite`、`offline`、`onTap`、`onPlay`。
- **PlayerDisplayState**: `cover`、`trackTitle`、`albumLine`、`position`、`duration`、`buffered`、`playing`、`loading`、`speed`、`loopMode`、`sleepActive`。
- **SheetTheme**: `surface`、`radius`、`headerStyle`、`selectedColor`、`actionColor`。
- **不变式**: 所有展示模型由现有业务数据（`WebDavProgress`、`WebDavBook`、`MediaItem`、`WebDavPlaylist` 等）派生，不改变字段语义与数据来源；不新增 prefs 键。

## Contracts & Interfaces

### 1. 主题令牌契约

- 所有页面/组件取色必须通过 `AppUi.*(context)` 或 `Theme.of(context).colorScheme`；禁止页面内新增字面量颜色（播放页沉浸色与封面角标遮罩除外，集中定义）。
- `AppUi` 必须提供上述 `AppPalette` 全部访问器；深/浅色返回对应值；`AppTheme` 必须提供匹配的 `ThemeData`（含 `scaffoldBackgroundColor`、`appBarTheme`、`bottomSheetTheme`、`switchTheme`、`snackBarTheme`、`dividerTheme`）。
- 主色预设保持现有 6 项；默认珊瑚；深色主色 `#FF7A5B`，浅色主色保持 `#FF6B57` 附近的可读变体。

### 2. 共享组件契约（UI 语义）

- **AppPageHeader**: `title`、可选 `actions`、可选 `secondaryLabel`/`onSecondaryTap`（书架视图切换）；渲染 28-30pt 标题；不承担业务逻辑。
- **AppIconBox**: `icon`、`color`、`size=44`、圆角 `size*0.32`；用于设置/列表行首。
- **AppNavRow / AppSwitchRow**: 保持现有入参语义；仅调整尺寸、字号、图标块、开关配色；点击行为不变。
- **BookRow**: 入参为 `BookRowView`；点击主体与播放键分别回调；播放键图标随 `playing` 切换；封面 3:4；行高随文字缩放自适应。
- **SstsTabBar**: 入参 `currentIndex`、`onChanged`、五项固定 `TabSpec`；选中项胶囊底 + 主色图标/文字；高度约 62pt + 安全区。
- **SstsMiniPlayer**: 入参 `attachedToNav`；有内容才渲染；进度线、播放/暂停、下一集、点击进播放页；订阅生命周期与现状一致（dispose 取消）。
- **AppSeekBar**: 保持拖动松手才 seek 的语义；新增/调整 `trackHeight`、`thumb` 形态；播放页使用珊瑚轨道。
- **Sheet/Dialog**: `showAppSheet`、`AppSheetHeader`、`showAppActionSheet`、`DialogUtils.showConfirmDialog` 的调用签名不变，仅视觉调整。
- **空态/错误态**: `AppStateView` 保留入参与行为，调整图标容器、文字与按钮样式。

### 3. 页面契约

- 每个页面根 `Scaffold` 背景必须为 `AppUi.pageBackground`；`AppBar` 透明/同背景、无阴影、标题统一 `AppPageHeader` 样式；嵌入 Tab 时不显示返回箭头。
- 列表页面必须使用 `ListView/SliverList` 虚拟化；大列表不得一次性构建全部行。
- 所有可点击行/按钮必须有 ≥44pt 命中区域；禁用态、按下态、选中态必须有明确视觉反馈。
- 播放页之外不得使用整页硬编码深色；播放页内部颜色集中定义，浅色模式下仍保持深色沉浸。
- 页面必须处理空态、加载态、错误态与离线态，且全部使用统一组件。

### 4. 导航与状态契约

- 五 Tab 顺序固定：书架 → 历史 → 统计 → 缓存 → 设置；`IndexedStack` 保活；切换 Tab 不得重建已访问页面；非书架 Tab 返回键先回书架。
- 进入播放页/详情页再返回，来源 Tab 与滚动位置保持；迷你播放条全局可见（有内容时）。
- 设置修改主题/语言后，主壳与所有已构建页面即时刷新，不重建整个 `GetMaterialApp`。

### 5. 测试与验收契约

- 基线：`flutter analyze --no-fatal-infos` 0 error/0 warning；`flutter test` 现有 283 用例全绿；`check_i18n`、`check_encoding` 通过。
- 新增：书架书行结构（封面比例/标题/状态/播放键）、五 Tab 壳（选中态/保活）、迷你播放条（贴底/进度线/无内容不占位）、播放页（3:4 封面/播放键/进度条）、设置行（图标块/开关）至少 5 个测试点；总数≥290。
- 视觉走查：逐页检查深/浅色、字号放大、窄屏、横屏、安全区；记录未覆盖项。
- CI：推送 `origin/main` 后 GitHub Actions 全绿，APK 与未签名 IPA 产物上传；失败按日志修复重推。
