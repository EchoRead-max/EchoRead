# Implementation Plan: 书架分类 + 快捷指令 + 批量编辑移除 + 审计 Top-6 修复（EchoRead 整改批次 v2）

**Input**: Feature specification from `spec/shelf-categories-shortcuts-fix/spec.md` (v2)

## Summary

对 EchoRead 执行 12 个用户故事的整改：原批 6 项（删除批量编辑、播放页去重、快捷指令 pbxproj 注册、书架分类体系、自定义标签、CI 复检）+ 审计 Top-6 修复（播放启动阻塞 P0、播放列表截断保护、系统缓存清理误删音频、进度重置竞态、密码迁移丢失、下载/缓存书库身份隔离）。本机无 Flutter SDK，验证依赖推送 GitHub 触发 CI（analyze + test + APK/IPA）。

## Technical Context

**Language/Version**: Dart 3.x / Flutter（SDK `^3.11.3`），iOS 侧 Swift（AppIntents）  
**Primary Dependencies**: 零新增——`shared_preferences`、`easy_localization`、`get`、既有 `audio_service`/`just_audio` 0.10.5  
**State Management**: StatefulWidget + setState（沿用现有模式）  
**Storage**: SharedPreferences（分类/标签/迁移安全）；缓存文件系统目录布局调整（scope 嵌套）；`project.pbxproj` 文本注册  
**Testing**: `flutter_test`（既有 15 个测试文件 + 本批新增）；CI 执行  
**Target Platform**: iOS（主）+ Android  
**Performance Goals**: 分类筛选本地即时响应；BUG-01 修复后播放启动链路（最近在听/自动缓存）数秒内完成  
**Constraints**: 不引入新第三方依赖；Top-6 之外的审计问题不处理；快捷指令冷启动丢弃指令行为保留  
**Scale/Scope**: 改动约 12-15 个文件，集中在 `lib/business/webdav/`、`lib/business/player/`、iOS 工程与 i18n

## Project Structure

### Documentation (this feature)

```text
spec/shelf-categories-shortcuts-fix/
├── spec.md    # 需求规范 v2
├── plan.md    # 本文件
└── tasks.md   # 任务拆解
```

### Source Code (repository root)

```text
# [DEL]=删除 [MOD]=修改 [NEW]=新增
lib/business/webdav/
├── webdav_playback.dart          [MOD] BUG-01: _load() 不再 await player.play()；
│                                        BUG-09: 新增 resetProgress(bookPath)；播放器内部状态复位
├── webdav_book_detail_page.dart  [MOD] BUG-03: partialList 纳入 _truncated；
│                                        BUG-09: _resetProgress() 改走 WebDavPlayback.resetProgress
├── webdav_store.dart             [MOD] BUG-09: clearProgress 纳入 _progressWrites 串行队列；
│                                        BUG-11: migrateLegacyPassword 检查钥匙串写入结果；
│                                        分类/标签存储 API（预设清单/自定义分类/书分类 map/标签 map）
├── webdav_cache_manager.dart     [MOD] BUG-04: deleteSystemCache 识别含音频目录并跳过；
│                                        BUG-12: 书缓存目录嵌套 scope 层、下载任务按 scope 去重、
│                                        旧目录兼容迁移
├── webdav_metadata.dart          [MOD] 删除 applyBatchEdit
├── webdav_library_page.dart      [MOD] 删除批量编辑；新增分类筛选条、长按菜单「设分类」「设标签」
├── webdav_category_sheet.dart    [NEW] 「设分类」底部面板（预设+自定义+输入创建+清除）
├── webdav_book_detail_page.dart  [MOD] 详情页标签展示
├── webdav_resume.dart 等         [MOD] BUG-03: 恢复/续播链路传播 truncated → partialList
lib/business/player/
├── player.dart                   [MOD] 删除顶栏播放列表按钮
lib/business/utils/
├── sp_utils.dart                 [MOD] BUG-11: 旧迁移路径同样检查安全存储写入结果
ios/Runner.xcodeproj/project.pbxproj [MOD] 注册 AppIntents.swift 四处
assets/translations/zh-CN.json, en-US.json [MOD] 删 11 个 batch_* 键；增分类/标签/截断提示等键
test/webdav/
├── webdav_category_test.dart     [NEW] 分类/标签存储单测
├── webdav_cache_safety_test.dart [NEW] BUG-04/BUG-12 相关：无 manifest 音频目录清理幸存、
│                                        scope 目录命名、单 scope 迁移
├── webdav_store_queue_test.dart  [NEW] BUG-09/BUG-11：clearProgress 保序、迁移失败保留明文
```

**Structure Decision**: 沿用现有项目架构（`business/webdav/` + 静态存储类 + StatefulWidget），不迁移。新增 3 个 UI/测试文件；所有 Top-6 修复落在既有文件内，签名变化（如 `existingBookDir` 增加 scope 参数）逐调用点传播。

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| 无宪法检查违规 | — | — |

## Research & Decisions

### 原批 6 项决策（v1 已批准，保留）

- **D1 批量编辑删除范围**: 书架页全部选择逻辑/底栏/`applyBatchEdit`/11 个 i18n 键/`image_picker` import，0 残留。
- **D2 播放页去重**: 仅删 `player.dart` AppBar 队列按钮；底部控件排与 `PlayerQueueSheet` 保留。
- **D3 快捷指令 pbxproj 注册**: 参照 `SceneDelegate.swift` 模式补齐四处引用（PBXBuildFile / PBXFileReference / Runner 分组 children / Sources build phase），新 UUID 用未占用 `7884E8` 系列、写入前全局查重。Swift/Dart 两侧代码已就绪零改动。BUG-34（channel 不可靠时的指令队列）明确不在本批。
- **D4 分类存储**: 预设=9 个稳定 key+i18n（语言切换跟随）；自定义=`webdav_custom_categories` 列表；书分类=`webdav_book_category_map`（JSON，`djb2Hex(书路径)`→分类标识，缺省=未分类）；单分类；清除=移除键。不污染 `WebDavMeta.genres`。
- **D5 分类筛选交互**: 状态筛选片下方横滚分类 chip 行（全部/未分类/9 预设/自定义），复用现有 chip 风格；选中非全部时走既有"结果区"网格路径；与搜索/排序/状态筛选 AND 叠加；空结果沿用 `search_empty` 空态。
- **D6 设分类面板**: 新文件 `webdav_category_sheet.dart`，`show(context, bookPath, bookName, onChanged)` 底部 sheet：列表单选 + 输入即创建（trim/非空/不重名）+ 清除分类；书架长按菜单「设分类」打开，保存后回调刷新行缓存。
- **D7 自定义标签**: 长按菜单「设标签」AlertDialog（`[,，、]` 分割、去空白、丢弃空段，空输入=清空）；存储 `webdav_book_tag_map`（JSON，hash→List）；详情页元信息区在 genres chips 后以主题色 chips 展示，无标签不渲染。
- **D8 i18n**: 删 `webdav.batch_*` 11 键；增分类/标签相关键（含 9 个预设分类名，zh+en）。
- **D9 测试**: 新增分类存储单测；既有测试全量回归。

### Top-6 修复决策（v2 新增，均已逐行核实）

#### D10: BUG-01 — 播放启动不阻塞加载（P0）

- **Decision**: `webdav_playback.dart` `_load()` 内（535-541 行）`await player.play()` 改为 **fire-and-forget**：`player.play()` 不等待，播放异常通过 `.catchError`/`errorStream` 既有链路记录（`main.dart` 已有 `errorStream → WebDavPlayback.handleError`）。`saveLastPlaying`（544）、自动缓存（547）、清理（557）在加载成功后立即执行，不再推迟。`_wantPlaying = autoPlay` 语义保留（供中断恢复/离线升级用）。
- **Rationale**: just_audio 0.10.5 `play()` 的 Future 在暂停/停止/完成才完成——这是 `_load()` 不返回、`_loading` 长期为 true、串行队列被占用的唯一根因；fire-and-forget 后 `_load` 在源加载完成即返回。播放启动失败不回滚加载：源已可播（用户手点播放键即可重试），且 `WebDavPlayResult` 只表达"加载"结果——与 spec FR-011 "加载与播放分离"一致。
- **Alternatives considered**: 等待 `processingState == ready` 再返回——增加等待环节且 `setAudioSources` 已含超时保护，无必要；播放失败回滚加载——会让"源正常但网络抖动启动失败"的书无法手动重试，倒退体验。
- **验收锚点**: 播放启动后数秒内 `saveLastPlaying` 已写、下载任务已入队；播放中切书立即切换。

#### D11: BUG-03 — 播放列表截断保护

- **Decision**: 分层修复，不重构完整性状态机。已核实的全部调用点：
  1. **详情页播放/续播**（`webdav_book_detail_page.dart:270`）：`partialList: _offline` 改为 `partialList: _offline || _truncated`；截断时播放前用既有 `webdav.folders_truncated` 文案 toast 提示（可继续播放）。
  2. **历史页续播**（`webdav_history_page.dart:46-73 playEntry`）：`listBookPlaylist` 返回的 `.truncated` 目前被丢弃——捕获后经 `play(audioFiles: ...)` 重载以 `partialList` 传入（重载无此参数则补可选参数，默认 false 不影响其他调用方）。
  3. **书架续播**（`webdav_library_page.dart:534/548` 经 `prepareResume`，`webdav_playback.dart:350/364/387/399`）：`prepareResume` 返回 `partial` 已贯通 `plan.partial`（离线升级路径），核实其 `plan.partial` 的推导包含 `truncated`——若未包含则补上；`useCache` 分支返回的 `cached` 本身即离线子集，partial 已为 true。
  4. **`_load` 自动缓存**（545 行 `if (!partialList)`）：不需改动——上游修对后 partialList 即包含截断语义；实现时加注释固化该不变式。
  5. 手动缓存入口（书架 `_downloadBook` 582 行已有 `truncated` 拦截、详情页 372 行已有 toast、文件夹浏览 `_cacheFolder`）保持或补齐拦截。
  6. **文件夹浏览直接播放**（`webdav_folder_browse_page.dart:195-206`）：播放的是单文件夹 PROPFIND 结果（非深层遍历），实现时核实单层列表是否有截断上限——有则同样传播 partialList，无则维持现状并注释说明。
- **Rationale**: `WebDavBookPlaylist.truncated` 与 `partialList` 参数均已存在，缺的只是传播——三处调用点补传播即闭环；引入五级完整性枚举（审计建议）影响 6+ 文件，超出本批收益。
- **Alternatives considered**: 完整性状态枚举重构（COMPLETE/PARTIAL_OFFLINE/TRUNCATED_*/LOAD_FAILED）——记入后续批次；截断即拒绝播放——伤害"目录深但根层音频可听"的场景，spec 允许播放但标记。
- **验收锚点**: 超限书可播放且 toast 提示；不触发整本自动缓存；手动缓存仍拦截。

#### D12: BUG-04 — 清理系统缓存不误删音频

- **Decision**: `deleteSystemCache`（webdav_cache_manager.dart:713-734）的目录删除分支增加**音频内容识别**：对每个候选删除目录，浅层扫描（目录本身 + 一级子目录，任一文件命中音频扩展名）——命中即跳过不删（无论有无 manifest）；未命中音频的目录（真正的残留/临时目录）照常删除。封面目录与根下散文件行为不变。音频判定直接复用 `webdav_book_files.dart:13` 导出的 `audioExtensions` 集合与 `extensionOf()`（`audioExtensions.contains(extensionOf(fileName))`，含 mp3/m4a/m4b/aac/flac/wav/ogg/oga/opus/wma/ape 全集，iOS 不支持格式也属"音频内容"同样保护）。
- **Rationale**: manifest 缺失≠不是书（下载中断、写入失败、旧版本都可能出现）；以"目录内容含音频"为准符合 FR-013 "MUST NOT 删除含音频文件的书籍缓存目录"；浅层扫描限定一次 `list()` + 一层子目录 `list()`，几百个书的根目录成本可控。
- **Alternatives considered**: 依据目录名规则跳过（`djb2Hex_` 前缀）——残留目录同样符合命名规则，无法区分；扫描全深度——深层多碟书成本高，浅层已覆盖实际布局（音频文件必在书目录根层或一级子目录）。
- **验收锚点**: 删 manifest 保留音频 → 清理系统缓存 → 音频幸存；封面/散文件照常清理。

#### D13: BUG-09 — 进度重置一致性

- **Decision**: 双端修复：
  1. **存储端**（`webdav_store.dart`）：`clearProgress` 改为挂入 `_progressWrites` 串行链（与 `saveProgress` 同队列），保证清除在既有排队写入之后执行、且 `flushWrites` 可等待。
  2. **播放器端**（`webdav_playback.dart`）：新增 `static Future<void> resetProgress(String bookPath)`：若 `nowPlaying()?.bookPath == bookPath`——seek 到第 1 集 0 秒、复位 `_pausedAt/_pausedItemId/_lastSavedAt/_lastSavedKey/_dirty/_holdPersistUntil/_skipIntroDone/_skipOutroDone`、若 `WebDavStore.loadSleepStop()?.bookPath == bookPath` 则调 `WebDavStore.clearSleepStop()`（store 325 行已有，全局清除语义）；然后调 `WebDavStore.clearProgress`（排队）并立即保存一次零进度。该书未在播放时仅执行存储清除。
  3. **详情页**（`_resetProgress`）：改调 `WebDavPlayback.resetProgress(widget.bookPath)`，成功后刷新 UI。
- **Rationale**: 竞态的两个来源（播放器持续保存、存储队列竞争）必须同时闭合，单修任一端进度仍会"复活"；复位内部标记是防止回退逻辑（`_pausedAt` 回退）把位置又跳回去。
- **Alternatives considered**: 重置时强制停止播放——打断正在收听的用户，体验倒退；仅延迟清除（等下一拍）——仍存在窗口期竞争。
- **验收锚点**: 正在播放时重置 → 播放器跳第 1 集 0 秒、进度不再复活；未播放时重置 → 清除有效。

#### D14: BUG-11 — 密码迁移不丢失

- **Decision**: 两条迁移路径同步修复（均已逐行核实）：
  - `webdav_store.dart migrateLegacyPassword()`（61-77 行）：`SecureStore.write(...)` 返回 false 时——记日志、**直接 return，不清除配置 JSON 里的明文密码**，下次启动重试；`rememberPassword != true` 时明文照常清除（用户本就不要求记住，无丢失风险）。成功路径行为不变。
  - `sp_utils.dart migrateLegacyPassword()`（43-48 行，ABS 旧版路径，无 rememberPassword 开关）：`await SecureStore.write(...)`（46 行）返回 false 时记日志并 return，不执行 47 行 `prefs?.remove(_keyPassword)`；成功路径行为不变。
- **Rationale**: 昨日 `3b3934d` 已让 `SecureStore.write` 如实返回成功与否（`saveConfig` 已用），迁移路径漏改是明确的补丁缺口；失败保留原数据 + 重试是唯一不丢凭据的策略。
- **Alternatives considered**: 失败时把密码留在内存 `_sessionPassword`——重启即丢，不解决；迁移失败弹窗——迁移在 `main()` 启动期，无 UI 上下文，日志 + 重试更稳妥。
- **验收锚点**: 模拟钥匙串写失败 → 明文保留 → 下次启动重试成功后清除。

#### D15: BUG-12 — 下载任务与缓存的书库身份隔离

- **Decision**: 复用既有 `WebDavApi.scopeKey`（scheme|host|port|rootPath|username 的 djb2）：
  1. **缓存目录嵌套**: 书缓存目录从 `webdav_cache/<hash>_<name>` 改为 `webdav_cache/<scopeKey>/<hash>_<name>`。`_bookDir/existingBookDir/cacheSummaryOf/cachedFileCountOf/deleteBook/downloadBook` 等路径相关方法增加 scope 参数（从 config 派生），逐调用点传播。
  2. **下载任务去重**: `downloadBook` 队列合并判断（762 行 `job.bookPath == bookPath`）改为 `job.bookPath == bookPath && job.scopeKey == scopeKey`；`_DownloadJob` 增加 scopeKey 字段；取消/进度事件映射键统一为 `scopeKey|bookPath`。
  3. **兼容迁移**: 首次以某配置访问缓存时（CacheManager 初始化/首次 `_bookDir`），把根下的旧版书目录（非 scope 目录、非封面目录）整体移入当前配置的 `<scopeKey>/` 子目录；移动失败的旧目录保留原地不动（不丢数据），日志记录。单服务器用户既有缓存升级后自动归属当前书库。
  4. **缓存管理页 `listCachedBooks`**: 列出所有 scope 的书（磁盘视角），展示与删除不区分 scope（缓存管理是磁盘操作）；书架/播放侧的所有缓存查询始终走当前 config 的 scope。
- **Rationale**: scopeKey 概念与 `WebDavDirCache` 键前缀已存在，本决策把它扩展到磁盘布局与任务身份，方式与现有代码一致；"移动旧目录"比"双路径查找回退"简单且一次性完成，失败不删数据兜底。多服务器历史遗留目录无法归因，按单服务器假设（spec Assumptions）归入当前 scope。
- **Alternatives considered**: 双路径回退（先查新路径再查旧路径）——永久背着历史包袱，查询语义含糊；进度记录也做 scope 隔离——`webdav_progress_*` 键同样无 scope，但涉及收听统计/历史一致性，超出本批（Top-6 边界为下载任务与缓存目录），记入后续批次。
- **验收锚点**: 双服务器同路径书各自独立缓存与任务；单服务器旧缓存迁移后可正常播放/离线。

#### D16: Top-6 修复的测试策略

- **Decision**: 新增 3 个测试文件：
  - `webdav_store_queue_test.dart`: clearProgress 保序（排队写入 → 清除顺序断言）；迁移失败保留明文（mock SecureStore 失败路径）；迁移成功清除明文。
  - `webdav_cache_safety_test.dart`: 无 manifest 但含音频的目录在 `deleteSystemCache` 后幸存；无音频残留目录被清理；scope 目录命名正确；旧目录迁移到 scope 子目录。
  - `webdav_category_test.dart`: 分类/标签存储（D9 原有范围）。
  - 播放链路（BUG-01/03）依赖 just_audio 平台通道，无法在单测环境驱动真实播放器——以 CI `flutter analyze` + 全量回归 + 构建作为验证，播放行为留待真机。
- **Rationale**: 存储/缓存/命名是纯 Dart 逻辑可测；播放器平台通道 mock 成本超过本批收益（项目现有测试同样不 mock 播放器）。

#### D17: CI 验证通道

- **Decision**: 全部改动以语义化提交分批推送到 `cloud` remote（master 分支），每次推送触发 `ios_build.yml`：`flutter analyze --no-pub --no-preamble --no-fatal-infos` + `flutter test` + APK/IPA 构建。CI 失败则修复后重推，直至全绿。本机无 SDK，不运行本地 analyze/test；人工代码级自查在实现阶段内完成。
- **Rationale**: 用户已确认 CI 验证方式；工作流既有配置与最近提交的 CI 日志表明该通道可用。

## Data Model

### 分类/标签存储（SharedPreferences）

| 键 | 类型 | 内容 |
|---|---|---|
| `webdav_custom_categories` | List\<String\> | 自定义分类名（顺序保留） |
| `webdav_book_category_map` | JSON Map<String,String> | `djb2Hex(书路径)` → 分类标识（预设 key 或自定义名；缺省=未分类） |
| `webdav_book_tag_map` | JSON Map<String,List\<String\>> | `djb2Hex(书路径)` → 标签数组 |

### 预设分类（常量 + i18n）

| key | zh-CN | en-US |
|---|---|---|
| `fantasy_cultivation` | 玄幻修仙 | Fantasy & Cultivation |
| `urban_romance` | 都市言情 | Urban Romance |
| `wuxia_xianxia` | 武侠仙侠 | Wuxia & Xianxia |
| `mystery_detective` | 悬疑推理 | Mystery & Detective |
| `history_military` | 历史军事 | History & Military |
| `scifi_future` | 科幻未来 | Sci-Fi & Future |
| `horror_supernatural` | 恐怖灵异 | Horror & Supernatural |
| `classic_literature` | 经典文学 | Classic Literature |
| `others` | 其他分类 | Others |

### 缓存目录布局（BUG-12 后）

```text
<cacheRoot>/webdav_cache/
├── <scopeKey>/                    # 服务器|根路径|账号 派生的 djb2Hex
│   └── <djb2Hex(书路径)>_<书名>/  # 书缓存目录（含音频与 manifest.json）
├── covers/                        # 封面目录（系统缓存，可清理）
└── （旧版书目录 → 首次访问时迁入 <scopeKey>/）
```

### 校验规则

- 自定义分类：trim 非空、不与预设 key/既有自定义重名；标签按 `[,，、]` 分割、去空白、丢空段
- 迁移：钥匙串写失败 → 保留明文返回；`rememberPassword != true` → 明文无条件清除
- 目录清理：候选目录浅层含音频扩展名文件 → 跳过；否则删除

### 状态转移

- 书分类：`未分类 ⇄ 任一分类`（单选）；自定义清单只增不减
- `_load`：加载成功 → 立即（不等播放）保存最近在听 + 入队自动缓存 → 返回 ok；播放 fire-and-forget
- 进度重置：播放器归零复位 → 排队清除 → 立即保存零进度

## Contracts & Interfaces

### WebDavStore 变更

- `clearProgress(String bookPath)`: 挂入 `_progressWrites` 串行链（行为变更，签名不变）
- `migrateLegacyPassword()`: 钥匙串写失败保留明文（行为变更）
- 分类/标签 API：`presetCategoryKeys`、`categoryLabel(id, context)`、`loadCustomCategories()`、`addCustomCategory(name)→bool`、`categoryOf(bookPath)→String?`、`setBookCategory(bookPath, id?)`、`tagsOf(bookPath)→List<String>`、`setBookTags(bookPath, tags)`

### WebDavPlayback 变更

- `resetProgress(String bookPath)→Future<void>`: 播放中归零复位 + 存储排队清除（新）
- `_load()`: 播放启动改 fire-and-forget（行为变更，签名不变）
- `play(audioFiles: ...)` 重载: 补可选参数 `bool partialList = false`（历史页 playEntry 传播截断用，默认值不影响既有调用方）

### WebDavCacheManager 变更

- 路径/查询方法增加 scope 参数（或 config 参数内部派生）：`existingBookDir(scope, bookPath)`、`cacheSummaryOf`、`cachedFileCountOf`、`deleteBook`、`downloadBook`（内部）等——实现时保持调用点全量传播，不遗漏
- `_DownloadJob` 增加 `scopeKey` 字段；队列合并/取消/进度映射按 `scopeKey|bookPath` 复合键
- `deleteSystemCache`: 候选目录音频识别（行为变更）
- 旧目录迁移：首次 scope 访问时执行，失败不删数据

### WebDavCategorySheet（新）

- `static Future<void> show(BuildContext, {required String bookPath, required String bookName, required void Function() onChanged})`

### iOS project.pbxproj

- `AppIntents.swift` 四处注册（PBXBuildFile / PBXFileReference / Runner 分组 children / Sources files），UUID 唯一
