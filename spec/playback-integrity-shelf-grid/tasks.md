# Tasks: 播放完整性、多书库隔离与书架 3 列改造

> **归档说明（2026-12-19）**：原 `tasks.md` 在生成过程中经历了多重编码损坏，
> 中文正文已不可逆丢失（英文代码路径仍可辨认）。本文件按 `plan.md`、`spec.md`、
> `TASK-SPLIT.md`、`self-check-log.md` 重新整理为可读归档，勾选状态与原文件一致：
> **全部任务已完成**。功能口径与验收细节以同目录 `plan.md` / `spec.md` /
> `self-check-log.md` / `verification-result.md` 为准。

**Input**: Design documents from `spec/playback-integrity-shelf-grid/`
**Prerequisites**: `spec.md`（US1-US12 / FR-001~023）、`plan.md`（D1-D15）
**项目根**: `app_src`
**回归红线**: 既有测试不得删除且必须全绿；不新增/迁移 prefs 键；保留 HTTP、Android、英文、五 Tab、继续收听、置顶、分类/标签、筛选/搜索、缓存、统计、书签、睡眠、跳过片头片尾、快捷指令。
**最终状态**: 全部完成；全量测试、analyze、i18n、encoding 全绿；CI run `50307028258` 成功。

## Phase 1: Setup

- [x] T001 基线确认：核对审计包 SHA-256 与当前源码；跑 `flutter analyze --no-fatal-infos`、`flutter test`、`dart run tool/check_i18n.dart`、`dart run tool/check_encoding.dart`，记录基线（309 测试、0 error/0 warning、i18n 361/361），确认工作区干净。

## Phase 2: Foundational（阻塞全部故事）

- [x] T002 身份基座：`webdav_models.dart` / `webdav_playback.dart` 新增 `BookIdentity`（scopeKey + bookPath，`==`/hashCode）与 `WebDavNowPlaying` / `WebDavPlayPoint` / `WebDavSleepStop` 的 scope 字段；`nowPlaying()` / `currentPoint()` 返回 scope；新增 `isPlaying(BookIdentity)`；旧数据 scope 为空时按当前配置兼容。
- [x] T003 音频源协议基座：`webdav_audio_source.dart` 新增 `WebDavSourceExceptionType`（invalidRange/lengthMismatch/incomplete/versionChanged/seekUnsupported）、`WebDavSourceException`、`AudioSourceVersion` / `AudioWindow` 校验骨架；保留现有 8MB 窗口与公开构造签名。
- [x] T004 缓存完整性基座：`webdav_cache_manager.dart` + `webdav_resume.dart` 新增纯函数 `evaluateCacheCompleteness(expected,total,present)` 与 `CacheCompletenessReason`；`planLaunch` 改用它；不改变现有调用方返回语义。
- [x] T005 播放启停语义：`player_utils.dart` 新增 `startPlayback()`（非阻塞、异常记日志/走 errorStream）与 `pauseWithResult()`（返回真实暂停结果）；`play()` 保持签名但改为非阻塞启动；`pause()` 保持兼容。
- [x] T006 封面 scope 基座：`webdav_ui.dart` + `webdav_cache_manager.dart` + `webdav_store.dart` 为 `BookCover` / `cachedCoverFile` / `saveCoverBytes` / 失败集合 / 在途任务增加可选 `scopeKey`（默认当前 scope）；现有调用方不传行为不变。
- [x] T007 播放页封面统一：`player_cover_info_section.dart` / `player.dart` 用 `BookCover`（extras 的 bookPath/scope + config/meta/label/radius）替换 `MediaItem.artUri` 直连；占位与书架一致；呼吸/暂停缩放保留。
- [x] T008 封面失败隔离：`webdav_ui.dart` 的 `_failed` / `_inflight` / `_file` / `_customRev` / `didUpdateWidget` 按 `scope|bookPath` 隔离；切书/切服务器旧结果作废；封面缓存按 scope 分目录并迁移旧布局。

## Phase 3: 音频窗口与版本

- [x] T010 206 窗口校验：`webdav_audio_source.dart` 校验 start/end/total/Content-Length/实际字节；`invalidRange` / `lengthMismatch` / `incomplete` 分类；`_slice` 的 skip/take/remaining 严格核对；8MB 窗口保留。
- [x] T011 200 大偏移：服务器忽略 Range 回 200 时，小偏移裁剪窗口；超过上限报 `seekUnsupported`；请求带 `Accept-Encoding: identity`。
- [x] T012 版本锁定：首次响应锁定强 ETag > Last-Modified > weak > none；弱 ETag 不参与强匹配、不作 If-Range；后续窗口比较 total/content-type/强验证器；变化抛 `versionChanged`。
- [x] T013 音频源回归：`webdav_audio_source_window_test.dart` / `webdav_audio_source_version_test.dart` 覆盖范围、短读、200 裁剪、ETag 变化、弱 ETag、无验证器、总长变化。

## Phase 4: 播放状态机

- [x] T014 切书闸门：`webdav_playback.dart` 的 `_load` 用 `_generation` + `_gate` + `_loading`；旧加载 `_interruptLoad`（stop 5s 超时）；空清单/早退统一走 finally；`setAudioSources` 失败清半装队列。
- [x] T015 播放启动非阻塞：详情页/播放页/书架/文件夹/队列/快捷指令/中断恢复全部改走 `PlayerUtils.startPlayback()`；`replayFromStart()` 处理 completed。
- [x] T016 切书回归：`webdav_playback_switch_test.dart` 覆盖 A→B、快速 A→B→C、加载中切书、失败重试、切书后暂停/seek/切集。
- [x] T035 睡眠恢复保护：`restartFromSleepStop` 用 `BookIdentity` + scope 过滤；seek 成功后再用 `isPlaying(target)` 复核；任一步失败返回 false 并保留停止记录。
- [x] T037 详情页快速选集：`seekTo` 返回 false 时提示 `webdav.play_failed` 并返回 false，不再静默停在原地。

## Phase 5: 书架 3 列

- [x] T017 书架网格：`webdav_library_page.dart` 的 `_BookGridTile` 改 3:4 封面 + 书名 + 作者/状态；所有 SliverGrid（置顶/未置顶/分节/搜索）共用 `_gridDelegate`（crossAxisCount=3，mainAxisExtent 随 textScaler）。
- [x] T018 移除书格播放键：删除 `book_play_` 键与播放按钮；继续收听行卡片播放键保留；星标/播放中/缓存角标叠封面。
- [x] T019 书架回归：`webdav_shelf_row_test.dart` / `webdav_mini_player_layout_test.dart` / `webdav_shelf_sections_test.dart` 覆盖 3 列、无播放键、1.3 倍字号不溢出。
- [x] T054 字号与 i18n：补 1.3 倍字号自动化用例；补 `webdav.cache_needs_online` 中英文案。

## Phase 6: 缓存完整性、离线与续传

- [x] T020 Manifest v3 与对账：`webdav_cache_manager.dart` / `webdav_resume.dart` 写 `expected` 路径集合、原子写、`_reconcile` 双向对账、`cacheSnapshot` / `cachedManifestCountOf` / `listCachedBooks` 统一完整性口径。
- [x] T021 离线整本守卫：详情页 `_cacheWholeBook` 在离线/截断时阻止整本缓存；`downloadBook(authoritativeList)` 双层防护。
- [x] T022 缓存完整性回归：`webdav_cache_completeness_test.dart` / `webdav_cache_safety_test.dart` 覆盖 0/100、expected 收小、空缓存、清系统缓存不误删音频。
- [x] T023 缓存版本四态：`CacheFileVersionState` 的 VALID/STALE/UNKNOWN/INVALID；同大小不证明同内容；弱 ETag 不升强；跨启动无验证器为 unknown。
- [x] T024 续传验证器：`.part.meta` 记 session/etag/lm/size；恢复按 size + 版本状态机；206/416/残片超长/长度已满转正全部覆盖。
- [x] T025 进度与任务合并：done 只统计 valid；stale/unknown 重下成功后 +1；`_mergeInto` 权威清单替换、非权威并集；任务合并只增不减。
- [x] T046-T049 缓存/续传审计回归：completeness、manifest 变短、续传版本、四态进度逐一补测并通过。

## Phase 7: 多服务器身份隔离

- [x] T026 页面身份接线：详情页、书架、文件夹、缓存管理、播放、统计、封面、最近播放全部改用 `BookIdentity` / scope 查询。
- [x] T027 下载任务隔离：缓存任务 key 为 `scope|bookPath`；删除/取消/进行中查询都带 scope；A 服务器任务不被 B 的删除误停。
- [x] T028 身份回归：`webdav_book_identity_test.dart` 覆盖同路径不同书库的播放、进度、封面、统计、删除、旧数据兼容。
- [x] T050 全仓 identity grep：清理 `nowPlaying()?.bookPath`、`now.bookPath ==`、残留阻塞播放调用。

## Phase 8: 升级、睡眠与配置事务

- [x] T029 部分列表升级：`decidePartialUpgrade` 按路径集合；`markComplete` / `reload` / `none` 三态；当前集不存在则放弃升级；保留 autoPlay。
- [x] T030 升级竞态回归：`webdav_upgrade_partial_test.dart` 覆盖最新清单、切书作废、暂停保持、切集保留、ETag 更新。
- [x] T031 配置校验：`loadConfig()` 用与表单相同的 `WebDavConfig.fromInput` 复核/规范化；非法配置当作未配置。
- [x] T032 凭据事务：先写安全存储再写配置；失败回滚凭据/会话密码；旧凭据删不掉时拒绝危险保存；`clearConfig` 如实返回。
- [x] T033 配置事务回归：`webdav_config_transaction_test.dart` 覆盖写失败/删失败/跨账号/记住密码回滚。
- [x] T034 睡眠边界：`webdav_sleep_timer.dart` 切集前快照、`pauseWithResult` 成功才写停止记录、记录带 scope、失败保持武装重试。
- [x] T036 睡眠边界回归：`webdav_sleep_boundary_test.dart` 覆盖章节结束记录上一集、暂停失败不写、scope 隔离。

## Phase 9: 自检与收敛（T039-T060）

- [x] T039-T059 20 轮深度自检：逐轮检查音频 206/版本、切书 generation、睡眠恢复、封面四来源、缓存完整性、manifest 原子写、续传验证器、四态进度、多服务器身份、升级竞态、睡眠边界、配置事务、书架 3 列/字号、全量测试双跑、analyze/i18n/encoding；修复 8 项并补回归（详见 `self-check-log.md`）。
- [x] T060 最终回归：`flutter analyze --no-fatal-infos` 0 error / 0 warning；`flutter test` 375/375；i18n 364/364；encoding 4702 文件 OK。
- [x] T061 提交推送：代码提交 + spec 勾选；CI run `50307028258` Android + macOS 全绿，APK/IPA artifact 生成。
- [x] T062 交付记录：版本保持 `1.2.4+20`；不建 Release/tag；产物与 run 记录见 `verification-result.md`。

## Verification

- [x] `flutter analyze --no-fatal-infos`：0 error / 0 warning（67 info）。
- [x] `flutter test`：375/375 通过，连续两轮无 flake。
- [x] `dart run tool/check_i18n.dart`：zh 364 / en 364 / code refs 305，OK。
- [x] `dart run tool/check_encoding.dart`：4702 文件 OK。
- [x] CI：Android 与 macOS 均成功；产物 `echoread-apk` / `echoread-ipa`。

## 后续审计补记（2026-12-19）

> 以下不改变本 feature 的原任务状态，记录本轮「再次深度自检」新增的修复与回归。

- [x] 音频版本比较显式区分 `VALID / UNKNOWN / CHANGED`，UNKNOWN 不再与 VALID 共用 null 语义；补验证器降级/缺失、Last-Modified 变化、If-Range 被忽略仍回 206 的测试。
- [x] 封面认证头不再交给 `MediaItem.artHeaders` / `Image.network`：自定义 > 本地安全缓存 > 公开刮削图；通知栏/迷你播放条/旋转播放按钮支持本地文件封面，消除跨域重定向泄露 Basic Auth 的残留风险。
- [x] 封面自定义优先级修正：选了本地封面后，刮削地址不再盖住它。
- [x] `listCachedBooks` 不再把 `webdav_covers` 当书；音频缓存统计不包含封面。
- [x] 分类/标签旧数据（无 scope 前缀）首次读到时迁入当前书库；清除/覆盖时连旧键一起删，避免跨服务器共用和「清不掉」。
- [x] 书架/详情/缓存管理异步统计加 generation 守卫，旧结果不覆盖新结果。
- [x] 文件夹页快速播放检查 `seekTo` 结果，失败回退到完整载入。
- [x] 封面解码宽度按位置可配：播放页 900、书架/继续收听 360、详情 360、历史 150、重复检查 120。
- [x] 设置页版本号从 1.1.0 修正为 1.2.4。
