# 20 轮深度自检日志（T040-T059）

- 特性：`playback-integrity-shelf-grid`
- 验证范围：`build-only`（无真机 UI 截图验证；APK/IPA 由 CI 生成）
- 本地 Flutter：3.50.3 / Dart 3.14.3
- 基线：373 测试全绿；analyze 0 error / 0 warning / 68 info
- 收敛结果：最终 375 测试全绿；analyze 0 error / 0 warning / 67 info；i18n 364/364；encoding 4702 文件 OK
- 文件所有权：`webdav_sleep_timer.dart`、`webdav_sleep_boundary_test.dart`、`webdav_book_identity_test.dart`、`webdav_config_transaction_test.dart` 全程未修改（只读审查/运行）

## 第 1 轮（T040）：基线 analyze + 全量测试

- `flutter analyze --no-fatal-infos`：0 error / 0 warning / 68 info。
- `flutter test`：373/373 通过。
- 结论：基线绿，可作为后续逐轮对比基准。

## 第 2 轮（T041）：音频 206 范围/终点/总长/长度/实际字节

- 静态审查 `webdav_audio_source.dart`：
  - `AudioWindow.validate()` 校验 responseStart == requestedStart、responseEnd ∈ [start, requestedEnd]、total 非空且 > end、Content-Length == 窗口字节数、receivedBytes == 期望字节数。
  - `_checkedStream` 逐块核对实际字节：超长 lengthMismatch、短读/断流 incomplete，finally 关闭响应；请求失败路径 `closeBody`。
  - `_slice`（200 忽略 Range）验证 skip 完成、take 取满，否则 incomplete；8MB 窗口与 `_maxSkipBytes`（2 窗口）保留，未回退 addendum-window-fix。
- `flutter test webdav_audio_source_window_test.dart webdav_audio_source_version_test.dart webdav_audio_source_test.dart`：21/21 通过。
- 发现：正常播完窗口后 `closeBody` 对已消费单订阅流再 listen，会以 error 级打印 "Stream has already been listened to"（测试输出噪音，无功能影响）。
- 修复：`webdav_api.dart#closeBody` 捕获 `StateError` 时静默（正常读完没有残余正文），其它异常仍记 error。

## 第 3 轮（T042）：版本锁定/弱 ETag/缺失验证器/ETag 变化

- 审查 `AudioSourceVersion`：首次响应锁定强 ETag > Last-Modified > weak > none；`W/` 弱 ETag 不参与强匹配、不作 If-Range；后续窗口比较 total/content-type/强验证器，变化抛 `versionChanged`；一侧有强验证器另一侧无 → 无法证明但不误判变化；双方无 → 同进程弱一致。
- 审查 200 + If-Range 场景：服务器忽略 Range 且发送过 If-Range → versionChanged，不拼接新文件头。
- `webdav_audio_source_window_test`/`webdav_audio_source_version_test`：覆盖 ETag 无→有、变化、Last-Modified、弱 ETag、无验证器、总长/内容类型变化、200 大偏移。
- 结论：无新增问题。

## 第 4 轮（T043）：切书/加载中断/generation/_gate/_loading

- 审查 `webdav_playback.dart`：`play()` 递增 generation、旧加载 `_interruptLoad`（stop 5s 超时）、`_exclusive` 串行闸门、`_load` 各 awaits 后复查 generation、旧代 finally 不清新代 `_loading`、setAudioSources 失败清半装队列。
- **发现问题 1**：`_load` 在 `audioFiles.isEmpty` 早退时 `_loading` 未清理（`_loading=true` 在 try/finally 之外），界面可能永久加载中，恢复/重试被 `_loading` 挡住。
  - 修复：`_loading=true` 与空清单检查移入 try，统一由 finally 清理；同时把 completed 态 pause 移入 try 并加 5s 超时（原生卡住不堵闸门）。
- `flutter test webdav_playback_switch_test.dart`：A→B、快速 A→B→C、加载中切书、失败重试、切书后暂停/seek/切集 全部通过。

## 第 5 轮（T044）：播放启动非阻塞/暂停结果/详情快速选集/睡眠恢复

- 审查 `PlayerUtils`：`startPlayback()` fire-and-forget（play Future 不 await）、`play()` 保持签名改非阻塞、`pauseWithResult()` 返回真实结果、`seekWithResult()` 返回真实结果；lib 内无残留 `await PlayerUtils.play()`/`unawaited(PlayerUtils.play())`。
- 审查详情页/播放页/队列/迷你条/快捷指令/中断恢复：全部走 `startPlayback()`；睡眠定时 `_firePause` 成功才 `_recordStop`。
- **发现问题 2**：`restartFromSleepStop` 快速路径在 `seekTo` 内部因队列 idle 触发 `_reload`（generation 自增）时，会把自身重载误判为「用户切书」而返回 false（记录保留但播放入口误报失败）。
  - 修复：改为在 seek 成功后用 `isPlaying(target)` 身份判断（起播前后各一次），不再用内部 generation 自增当失败信号。
- **发现问题 3**：详情页快速选集忽略 `seekTo` 返回值，加载/seek 失败时无提示。
  - 修复：`seekTo` 返回 false 时提示 `webdav.play_failed` 并返回 false。
- 相关测试：`webdav_playback_switch_test`、`webdav_upgrade_partial_test`、`webdav_sleep_boundary_test`、`webdav_detail_ui_test` 全部通过。

## 第 6 轮（T045）：播放页封面四来源/切书更新/离线/scope 隔离

- 审查 `BookCover` 解析链：自定义 → 刮削（NetworkImage，errorBuilder 回退）→ 书目录（本地缓存）→ 占位；`_failed/_inflight/_customRev/didUpdateWidget` 按 `scope|bookPath` 隔离；封面缓存按 scope 分目录并迁移旧布局。
- 审查播放页 `player_cover_info_section.dart`：从 `MediaItem.extras` 取 `webdavBookPath/webdavScopeKey`，用 `BookCover`（config/meta/label/radius 24）替换 artUri 直连；占位与书架一致；呼吸/暂停缩放保留。
- `flutter test webdav_cover_scope_test.dart`（6 例）通过；`webdav_player_ui_test` 通过。
- 结论：无新增问题。

## 第 7 轮（T046）：缓存完整性 expected/total/重复/0 字节/离线整本缓存

- 审查 `evaluateCacheCompleteness`：expected 非空、无重复、数量==total、所有路径存在且非零；reason 枚举完整。
- 审查调用方：`_reconcile`、`cacheSnapshot`、`cacheSummaryOf`、`cachedManifestCountOf`、`listCachedBooks`、`planLaunch` 全部使用同一纯函数；`planLaunch` 不盲信 `complete=true`，再核对 total 与 cached 数量。
- 审查离线整本缓存守卫：`WebDavBookDetailPage.cacheWholeBookBlocked`（offline/truncated）+ `downloadBook(authoritativeList)` 双层。
- `flutter test webdav_cache_completeness_test.dart`：8 例（含新增 total 收小回归）通过。
- 结论：无新增问题。

## 第 8 轮（T047）：Manifest 写入/原子替换/reconcile/cachedManifestCountOf/listCachedBooks

- 审查 `_writeManifest`：返回 bool；tmp 写入 + rename；仅当目标存在才先删后改名，其它 FileSystemException 保留旧清单；只有写入成功才清 `manifestStale`；非权威列表 expected/total 为 null。
- 审查 `_reconcile`：清单/磁盘双向对账、legacy v2 迁移、0 字节不计、expected 重复 → upToDate=false 触发重写、`session` 弱一致标记。
- 审查 `cachedManifestCountOf`（轻量、可选 verifyDisk）与 `listCachedBooks`（磁盘视角、scope 目录、坏书不拖垮其它书）。
- **发现问题 4**：权威完整清单变短（服务器删集）时，`_run` 沿用旧 manifest 更大的 total（只多不少），导致 expected.length != total 永久判不完整、整本缓存永远显示未下完。
  - 修复：权威任务 total 以 `files.length` 为准；仅非权威任务保留「只多不少」。
  - 新增回归：`webdav_cache_completeness_test.dart`「权威清单变短（服务器删集）」验证 manifest total 收小、summary complete=true。
- `webdav_cache_completeness_test` + `webdav_resume_version_test`：18/18 通过。

## 第 9 轮（T048）：续传验证器状态机/.meta/弱 ETag/同进程

- 审查 `_writePartMeta`（v2，记录 validatorType/etag/lm/size/session）与 `_partVersionMatches`（match/restart/unknown）：相同强 ETag=continue；不同/一侧缺失=restart；双无验证器仅同 session 可续传；弱 ETag 不作强匹配；大小不符 restart。
- 审查 `_downloadFile`：残片超长删除、长度已满且版本 match 直接转正、版本 unknown 重下。
- `flutter test webdav_resume_version_test.dart`：7 例（残片无 ETag/一侧缺失/ETag 不同/双方无同进程与跨进程/同大小 ETag 变化/unknown 不计 done/任务合并）通过。
- 结论：无新增问题。

## 第 10 轮（T049）：缓存版本四态/进度 done/任务合并

- 审查 `_sameAsListed`：VALID/STALE/UNKNOWN/INVALID；同大小不证明同内容；弱 ETag 不进强匹配；跨启动无验证器 unknown。
- 审查 `_primeProgress` 与下载循环 `wasCounted`：done 只统计 valid；stale/unknown 重下成功后 +1；`_mergeInto` 权威清单替换旧子集（不再并集）、priority index 按路径重映射。
- `webdav_resume_version_test`：进度 0（stale）、unknown 0/1、合并后 expected 完整 全部通过。
- 结论：无新增问题；unknown 在线不参与完成度，符合 FR-012。

## 第 11 轮（T050）：多服务器 BookIdentity 全量 grep

- 全仓 grep `nowPlaying()?.bookPath`、`now.bookPath ==`、`await PlayerUtils.play()`：0 处残留。
- 审查身份接线：详情页（loading/播放中/事件/重置/删除警告）、书架（继续收听/清缓存/进度/睡眠提示/播放中）、文件夹（播放/高亮/当前集）、缓存管理（删除警告）、播放（isPlaying/cacheStartIndex/seek/sleep/reset/upgrade）、统计（segment scope + 切换结算）、封面（scope 目录/失败集合/inflight）、最近播放（按 scope 存储）。
- `flutter test webdav_book_identity_test.dart`（只读，第二代理 8 例）通过。
- 结论：无新增问题。

## 第 12 轮（T051）：`_upgradePartial` 竞态/最新文件元数据

- 审查：flush 前捕获 generation；flush 后复查 generation/partial/loading + 当前书路径；重读当前文件与位置；使用 `playlist.files`（新 ETag/大小）；当前集不存在于新清单则放弃升级；保留 autoPlay（`_wantPlaying`）。
- `flutter test webdav_upgrade_partial_test.dart`：最新清单/切书作废/暂停保持/切集保留/ETag 更新 全部通过。
- 结论：无新增问题。

## 第 13 轮（T052）：睡眠定时快照/暂停失败/恢复 generation/返回 false

- 只读审查 `webdav_sleep_timer.dart`（第二代理独占，未修改）：`_snapshot/_snapshotIndex` 切集前快照；`_firePause` 使用 `pauseWithResult`，成功才 `_recordStop`，失败保持武装重试；`_recordStop` 写 scope；`_startPoint` 身份不匹配时退回 stop。
- 只读运行 `webdav_sleep_boundary_test.dart`：章节结束记录上一集、暂停失败不写、scope 隔离 3 例通过。
- 结论：无新增问题；T035 侧 generation 误判已在第 5 轮修复。

## 第 14 轮（T053）：配置/密码事务/清除失败/回滚

- 只读审查 `webdav_store.dart`：先写凭据成功才写配置；凭据失败不写配置并恢复旧凭据；配置失败恢复旧凭据 + `_sessionPassword`，revision 不递增；跨账号且旧凭据删不掉时拒绝保存；clearConfig 先删配置成功后才清会话/安全存储，删除失败保留旧会话并返回 false。
- 只读运行 `webdav_config_transaction_test.dart`（第二代理 6 例）全部通过。
- 结论：无新增问题。

## 第 15 轮（T054）：书架 3 列/无书格播放键/1.3 倍字号/既有功能

- 审查 `_BookGridTile`：3:4 封面 + 书名（15pt/2 行）+ 作者/状态（12pt）；无 `book_play_` 键与播放按钮；星标/播放中/缓存角标叠封面；继续收听卡片播放钮保留；所有 SliverGrid（置顶/未置顶/分节/搜索）共用 `_gridDelegate`（crossAxisCount=3，mainAxisExtent 随 textScaler）。
- **发现问题 5**：T019 要求的 1.3 倍字号无自动化用例。
  - 修复：`webdav_shelf_row_test.dart` 新增「1.3 倍系统字号：书格不溢出、书名/状态仍可见」，断言无 RenderFlex 异常且第二行书格存在。
- **发现问题 6**：新增文案 `webdav.cache_needs_online` 只在代码里动态 `.tr()`，翻译文件缺失（i18n 工具只查字面量 key，未拦截）。
  - 修复：zh-CN / en-US 各补 `cache_needs_online`；i18n 364/364。
- `flutter test webdav_shelf_row_test.dart`：4/4 通过；`webdav_shelf_sections_test`、`webdav_mini_player_layout_test` 通过。
- 既有功能抽查：置顶/分节/筛选/搜索/长按菜单/空态/离线提示代码路径保留。

## 第 16 轮（T055）：全量测试连跑 2 次查 flake

- `flutter test` 第 1 次：375/375 通过。
- `flutter test` 第 2 次：375/375 通过。
- 结论：无偶发失败；第 15 轮新增 2 例后总数为 375（373 + cache total 收小 + 1.3 倍字号）。

## 第 17 轮（T056）：analyze + i18n/encoding + 清理

- `flutter analyze --no-fatal-infos`：0 error / 0 warning / 67 info（第 1 轮 68 → 清理 1 个 `unnecessary_import`）。
- `dart run tool/check_i18n.dart`：zh 364 / en 364 / code refs 305，OK。
- `dart run tool/check_encoding.dart`：4702 文件 OK。
- 硬编码颜色：新书格仅使用 `Colors.black.withValues(alpha:)`/`Colors.white` 覆盖层（与既有书行/角标一致），无新增主题硬编码；路径比较均用规范化相对路径；未用 import 已清理（第二代理独占测试文件的 1 个 `unnecessary_import` 保留不动，避免越权修改）。

## 第 18 轮（T057）：全量测试 + 关键子集 + 审计 P1-1~13 场景核对

- 关键子集（音频窗口/版本、切书、升级、封面、缓存完整性、续传版本、身份、睡眠边界、配置事务、书架 3 列/分节/迷你条）：95/95 通过。
- 审计 P1 场景逐项：
  1. 封面四来源/切书/离线/scope：`webdav_cover_scope_test` + 播放页接入 ✔
  2. 206 范围/长度/字节严格校验：`webdav_audio_source_window_test` ✔
  3. 版本锁定/ETag 变化/弱 ETag/缺失验证器：`webdav_audio_source_version_test` ✔
  4. 200 大偏移/seekUnsupported/8MB 窗口保留：window test ✔
  5. 切书/加载中断/generation/最后选择生效：`webdav_playback_switch_test` ✔
  6. 书架 3 列/无书格播放键/1.3 倍字号：`webdav_shelf_row_test` ✔
  7. 缓存完整性/非权威列表/离线整本守卫：`webdav_cache_completeness_test` ✔
  8. Manifest 原子写/失败保留/权威 total 收小：completeness + 代码审查 ✔
  9. 续传验证器状态机/同进程：`webdav_resume_version_test` ✔
  10. 版本四态/进度 valid-only/任务合并：`webdav_resume_version_test` ✔
  11. 多服务器身份隔离：`webdav_book_identity_test` + grep ✔
  12. 播放启动非阻塞/升级竞态：switch + upgrade 测试 ✔
  13. 睡眠边界/配置事务：第二代理测试（只读运行） ✔
- 结论：无新增问题；本轮与第 19 轮连续 clean。

## 第 19 轮（T058）：全量 analyze/test + 剩余风险

- `flutter analyze --no-fatal-infos`：0 error / 0 warning / 67 info（全部为既有 info：53 material deprecated、5 命名、4 字符串拼接等，无本轮新增）。
- `flutter test`：375/375 通过。
- 无新增 P1 问题。剩余风险（不阻塞交付）：
  - 本机无 Android SDK/移动设备，UI 仅组件/布局测试与静态走查；真机行为依赖 CI 产物。
  - 53 条 `deprecated_member_use` 来自 Flutter 3.50 material 迁移提示，属全仓既有基线，本轮不扩大范围。
  - 第二代理独占测试文件保留 1 个 `unnecessary_import` info（所有权约束，未修改）。
  - `cachedManifestCountOf` 默认不逐文件 stat（性能设计），系统回收文件后轻量角标可能短暂偏乐观；`cacheSnapshot`/`listCachedBooks` 走磁盘对账。
- 连续 clean：第 18、19 轮均无新问题，满足提前收敛条件；仍执行第 20 轮最终 clean pass。

## 第 20 轮（T059）：最终 clean pass

- `flutter analyze --no-fatal-infos`：0 error / 0 warning / 67 info。
- `flutter test`：375/375 通过。
- `dart run tool/check_i18n.dart`：OK（364/364）。
- `dart run tool/check_encoding.dart`：OK（4702 文件）。
- 结论：收敛。375 ≥ 309 既有基线，既有测试无删除；8MB 音频窗口修复保留；无新增 prefs 键。

---

## 修复清单汇总

| # | 文件 | 问题 | 修复 |
|---|------|------|------|
| 1 | `lib/business/webdav/webdav_api.dart` | 已消费流 closeBody 记 error 噪音 | StateError 静默 |
| 2 | `lib/business/webdav/webdav_playback.dart` | 空清单早退泄漏 `_loading`；completed pause 无超时 | loading 入 try/finally + pause 5s 超时 |
| 3 | `lib/business/webdav/webdav_playback.dart` | 睡眠恢复把内部重载当切书误报 false | 改用 `isPlaying(target)` 身份判断 |
| 4 | `lib/business/webdav/webdav_book_detail_page.dart` | 快速选集忽略 seek 失败 | 失败提示并返回 false |
| 5 | `lib/business/webdav/webdav_cache_manager.dart` | 权威清单变短后旧 total 导致永久不完整 | 权威 total 以最新清单为准 + 回归测试 |
| 6 | `test/webdav/webdav_shelf_row_test.dart` | 缺 1.3 倍字号用例 | 新增不溢出断言 |
| 7 | `assets/translations/*.json` | `webdav.cache_needs_online` 缺失 | 中英各补 1 条 |
| 8 | `test/webdav/webdav_cover_scope_test.dart` | 未用 dart:typed_data import | 删除 |

## 未修改的独占文件（遵守 TASK-SPLIT）

- `lib/business/webdav/webdav_sleep_timer.dart`（第二代理）
- `test/webdav/webdav_sleep_boundary_test.dart`（第二代理）
- `test/webdav/webdav_book_identity_test.dart`（第二代理）
- `test/webdav/webdav_config_transaction_test.dart`（第二代理）
