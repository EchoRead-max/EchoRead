# Implementation Plan: 播放完整性、多书库隔离与书架 3 列改造

**Input**: Feature specification from `spec/playback-integrity-shelf-grid/spec.md`

## Summary

本轮在现有 Flutter 工程内集中修复四类问题：① 播放页封面与书架不一致；② 自动下一集“进度走但无声”；③ 播放中切书后无法播放；④ 书架改回 3 列并移除书格播放键。同时落实只读审计 P1（1-13）：缓存完整性、音频 206 范围/字节/版本校验、大偏移无 Range 保护、断点续传验证器状态机、缓存版本状态、多服务器 `scopeKey` 隔离、封面缓存隔离、`await player.play()` 阻塞、部分列表升级竞态、睡眠定时章节边界、睡眠恢复保护、配置/密码事务。完成后执行最多 20 轮深度自检，收敛后推送 `origin/main` 由 CI 生成 APK/IPA（不建 Release）。

## Technical Context

**Language/Version**: Dart 3.14 / Flutter 3.50.3（本地 SDK `C:\Users\Administrator\fl\flutter`）  
**Primary Dependencies**: just_audio、audio_service、easy_localization、get、shared_preferences、flutter_secure_storage、http（既有）；本轮不新增依赖  
**State Management**: 沿用现有 `ValueNotifier` + `StreamBuilder` + `eventBus` + GetX 路由；不引入新框架  
**Storage**: SharedPreferences / SecureStore / 本地缓存文件；不新增/迁移 prefs 键；`.meta` 只扩展字段  
**Testing**: `flutter analyze --no-fatal-infos`、`flutter test`、`dart run tool/check_i18n.dart`、`dart run tool/check_encoding.dart`；CI `.github/workflows/ios_build.yml`  
**Target Platform**: iOS 13+、Android（Flutter 默认 minSdk）；保留 HTTP/HTTPS 与英文  
**Project Type**: 移动应用（单 Flutter 工程）  
**Performance Goals**: 大文件播放内存受窗口限制；切书/切集不长时间卡加载；书架 3 列滚动 60fps  
**Constraints**: 既有 309 测试不删除；不新增 prefs 键；不删 HTTP/Android/英文/五 Tab/继续收听/置顶/分类/筛选/搜索/缓存/统计/书签/睡眠/快捷指令；无移动设备，UI 以组件/布局测试与静态走查  
**Scale/Scope**: 约 20 个源码文件 + 10 个测试文件 + spec 自检记录

## Project Structure

### Documentation (this feature)

```text
spec/playback-integrity-shelf-grid/
├── spec.md                  # 需求规格
├── plan.md                  # 本文件
├── tasks.md                 # 任务拆解
└── self-check-log.md        # 20 轮自检记录（Phase 5 生成）
```

### Source Code (repository root)

```text
app_src/
├── lib/
│   ├── main.dart
│   └── business/
│       ├── utils/
│       │   └── player_utils.dart          # 播放启动/暂停语义
│       ├── webdav/
│       │   ├── webdav_audio_source.dart   # Range/字节/版本校验
│       │   ├── webdav_models.dart         # BookIdentity / 睡眠停止模型
│       │   ├── webdav_playback.dart       # 加载/切书/升级/恢复/错误恢复
│       │   ├── webdav_cache_manager.dart  # Manifest/续传/版本/进度/合并
│       │   ├── webdav_resume.dart         # planLaunch 完整性
│       │   ├── webdav_store.dart          # 配置事务/进度/记录串行
│       │   ├── webdav_book_detail_page.dart
│       │   ├── webdav_library_page.dart   # 3 列书格
│       │   ├── webdav_folder_browse_page.dart
│       │   ├── webdav_cache_manage_page.dart
│       │   ├── webdav_sleep_timer.dart
│       │   ├── webdav_listen_log.dart
│       │   ├── webdav_ui.dart             # BookCover/scope/播放页封面
│       │   └── ...
│       └── player/
│           └── player_cover_info_section.dart
├── test/webdav/                           # 既有 + 新增回归
└── .github/workflows/ios_build.yml
```

**Structure Decision**: 沿用现有单工程、按业务域平铺结构；不引入 MVVM/新状态框架/新目录层。核心新增为 `BookIdentity` 值对象、音频源版本/窗口校验器、缓存完整性纯函数与 `PlayerUtils` 启停语义；其余为现有文件的局部重构。书架 3 列只改 `webdav_library_page.dart` 的书格渲染与测试，不动继续收听/筛选/分节数据层。

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| 音频源协议扩展（版本/窗口/字节校验） | 自动下一集无声、跨版本拼接、大文件断流都集中在此 | 只加测试不改协议无法解决实际播放路径 |
| `BookIdentity` 贯穿多模块 | 多服务器同路径同集数是真实数据污染风险 | 逐个页面补 `scopeKey` 易漏且难维护 |
| 缓存完整性纯函数 + Manifest 状态机 | 部分缓存误判为整本会影响离线/听完/自动清理 | 只改 UI 守卫无法防下载层与启动恢复 |
| 20 轮自检记录 | 用户明确要求，且本轮改动跨播放/缓存/配置 | 只跑一次 CI 无法满足过程要求 |

## Research & Decisions

### D1. BookIdentity 统一身份
- **Decision**: 新增 `BookIdentity { scopeKey, bookPath }` 值对象与相等/hash；播放、详情、书架、文件夹、缓存、睡眠、统计、封面、最近播放、自动清理全部改为 `BookIdentity` 判断；`WebDavNowPlaying`、`WebDavSleepStop`、`WebDavListenLog` 段落携带 scope。
- **Rationale**: 现有 `scopeKey` 已存在于进度/缓存，但多处 UI 仍只比路径；统一值对象可从根上避免遗漏。
- **Alternatives considered**: 每处手写 `now.scopeKey == config.scope && now.bookPath == path`（重复、易漏）；只改详情页（其他入口仍串）。

### D2. 音频窗口与范围校验
- **Decision**: 保留 8MB 窗口；新增窗口校验器：请求起点/终点、服务器 Content-Range 起点/终点/总长、Content-Length、实际收到字节数必须一致；`end` 不得超过请求窗口；总长不得小于终点+1；任何不一致立即关闭响应并抛可识别的播放源错误。
- **Rationale**: 自动下一集无声的直接根因是播放器把错误/不完整窗口当正常音频；严格校验可让错误走既有 errorStream 恢复链路。
- **Alternatives considered**: 只校验起点（现状，无法发现越界/短读）；取消窗口（大文件内存问题回归）。

### D3. 音频版本锁定
- **Decision**: 首次响应记录强验证器（ETag；无 ETag 时 Last-Modified）、总长、内容类型；后续窗口校验响应验证器；弱 ETag（`W/`）不作为强 If-Range 验证器；版本不一致抛 `versionChanged` 并中止旧源，由错误恢复重新加载当前书/位置；缺失验证器时按“同进程弱一致”处理并在日志/状态中标记 UNKNOWN，不声称强一致。
- **Rationale**: 避免旧前 8MB + 新后续字节拼接；版本变化必须重新装队列。
- **Alternatives considered**: 只发 If-Range 不校验响应（服务器忽略 If-Range 时仍可能拼接）；完全禁用无验证器服务器（会破坏现有 HTTP 用户）。

### D4. 200 响应与大偏移
- **Decision**: 服务器忽略 Range 返回 200 时：`from == 0` 允许顺序读取；`from <= 2×窗口` 允许有限跳过；`from > 2×窗口` 抛 `seekUnsupported`，UI 明确提示“服务器不支持高效定位”；跳过/读取使用独立网络活动超时与输出停滞超时；请求加 `Accept-Encoding: identity`。
- **Rationale**: 避免为 2GB 偏移先下载 2GB；避免输出端无数据时误判网络停滞。
- **Alternatives considered**: 无上限跳过（严重卡顿/超时）；直接禁止 200（破坏不支持 Range 的服务器基础播放）。

### D5. 播放启动语义
- **Decision**: `PlayerUtils` 新增 `startPlayback()`（发起播放、立即返回，异常走日志/errorStream）与 `pauseWithResult()`（返回是否真的暂停）；`play()` 改为非阻塞启动以保持调用方兼容；只有明确需要“等待播放结束”的场景才使用单独 API（本轮无新增等待场景）。详情页快速选集、睡眠恢复、Siri/自动恢复、迷你播放条全部使用非阻塞启动。
- **Rationale**: just_audio 的 `play()` Future 到暂停/结束才完成，await 会卡页面/恢复链路。
- **Alternatives considered**: 保留 await 并加超时（仍会卡 5-10 秒）；每个调用点手写 `unawaited(player.play())`（重复且异常处理不一）。

### D6. 切书与加载互斥
- **Decision**: `_load` 在 `setAudioSources` 前显式停止/清空旧播放态（带超时）；`play()` 递增 generation、若旧加载进行中则中断；`_gate` 串行但每次任务开始/结束检查 generation；`_loading` 只在当前 generation 的 finally 清除；切书失败可重试，不要求重启。
- **Rationale**: 修复“切书后无法播放/必须退出 App”；避免旧加载迟到覆盖新书。
- **Alternatives considered**: 只依赖 `setAudioSources` 自动替换（平台行为不一致）；直接 `player.stop()` 后不等待（旧原生回调可能覆盖）。

### D7. 缓存完整性统一判定
- **Decision**: 新增纯函数 `evaluateCacheCompleteness(expected, total, presentFiles)`：expected 非空、无重复、expected.length == total、所有路径存在、所有文件长度 >0 才算完整；`cacheSnapshot`/`cachedManifestCountOf`/`listCachedBooks`/`planLaunch`/详情页共用；`downloadBook` 增加 `authoritativeList` 参数，离线部分列表只能作为部分任务。
- **Rationale**: 审计 P1-1；避免 expected=10/total=100 仍判完整。
- **Alternatives considered**: 只改 `complete` 布尔（其他入口仍错）；只改 UI 守卫（下载层/启动恢复仍错）。

### D8. Manifest 写入与原子替换
- **Decision**: `_writeManifest` 返回 `bool`；只有成功写完临时文件并完成替换才返回 true；调用方只有 true 才清 `manifestStale`/`filesSinceManifest`；原子替换失败保留旧文件，只有明确目标存在冲突才走删除重命名，其他 FileSystemException 不删除旧文件。
- **Rationale**: 审计 P2-14/15 直接影响缓存完整性；虽然列为 P2，但 P1-1 的完整性依赖可信 Manifest，故纳入本轮支撑修复。
- **Alternatives considered**: 继续吞异常（缓存状态不可信）；先删后改名（幂等性差）。

### D9. 断点续传验证器状态机
- **Decision**: `.meta` 增加 `validatorType`（etag/lm/none）与版本；`_partVersionMatches` 返回 `match/restart/unknown`：双方 ETag 相同=match；不同=restart；当前有而残片无=restart；当前无而残片有=restart；双方都无=同 session 才 match；弱 ETag 不参与强匹配。
- **Rationale**: 审计 P1-5；避免新服务器 ETag 与无 ETag 残片拼接。
- **Alternatives considered**: 只比较存在的验证器（现状漏洞）；一律重下（浪费流量）。

### D10. 缓存文件版本状态
- **Decision**: `CacheFileVersionState { valid, stale, unknown, invalid }`；`_sameAsListed` 返回状态而非 bool；同大小不能证明同内容；无验证器=unknown；在线不把 unknown 当有效，离线可使用但 UI 标记；`done` 只统计 valid 且文件存在。
- **Rationale**: 审计 P1-6 与 P2-18；避免旧缓存当最新、进度提前 100%。
- **Alternatives considered**: 继续 size-only（无法发现同大小替换）；online 直接重下 unknown（流量/离线体验差）。

### D11. 封面解析统一与 scope 隔离
- **Decision**: 播放页封面改用与书架相同的 `BookCover` 解析链（自定义 → 刮削 → 目录 → 占位）；`BookCover` 增加 scope 参数，失败集合/在途任务/本地路径/自定义 revision 均按 `scope|bookPath` 隔离；`cachedCoverFile`/`saveCoverBytes` 增加 scope 参数；`didUpdateWidget` 检查 scope 变化。播放页从 `MediaItem.extras` 取 `webdavScopeKey`/`webdavBookPath`，配置从当前 store 获取；不把认证头直接交给第三方封面路径。
- **Rationale**: 修复“播放页不是书封面”并落实 P1-8。
- **Alternatives considered**: 只在播放页用 `artUri`（依赖已解析 href，常为空）；复制封面逻辑（双源漂移）。

### D12. 部分列表升级竞态
- **Decision**: `_upgradePartial` 在 `flush()` 后再次检查 `generation != _generation || !_partial || _loading`；`markComplete` 与完整升级都使用最新 `playlist.files`，不再用旧 `_files`；保留当前播放文件路径/位置/autoPlay/partial 标记；用户切书后旧升级任务直接退出。
- **Rationale**: 审计 P1-10；避免旧任务覆盖新书、旧 ETag 进入队列。
- **Alternatives considered**: flush 前检查一次（竞态仍在）；只在 UI 层禁止切书（不可行）。

### D13. 睡眠边界与恢复
- **Decision**: 睡眠定时监听 `currentIndexStream` 时，用最近一次 position/index 快照保存“切集前”的 point；`_firePause` 使用 `pauseWithResult()`，只有成功才 `_recordStop`；`_recordStop` 使用快照而不是暂停后的 currentPoint；`restartFromSleepStop` 比较 BookIdentity、记录 generation、网络请求后复查、失败返回 false 并保留记录、成功才清除。
- **Rationale**: 审计 P1-11/12；避免记录下一集/失败返回 true。
- **Alternatives considered**: 暂停后再读 currentPoint（现状错集）；失败也清记录（丢现场）。

### D14. 配置与密码事务
- **Decision**: `saveConfig` 先读取旧配置/旧凭据；写入新凭据成功后写配置；配置写失败时恢复旧凭据与 `_sessionPassword`，返回 false；写凭据失败则不写配置；`clearConfig` 先删配置，成功后再清安全存储与 `_sessionPassword`；删除失败保留会话状态；revision 只在配置真正成功后递增。
- **Rationale**: 审计 P1-13；避免 A 服务器拿到 B 密码。
- **Alternatives considered**: 只检查返回值不滚动（密码已错配）；按服务器身份存密码（需要迁移，超出本轮）。

### D15. 书架 3 列与 20 轮自检
- **Decision**: 书架使用 `SliverGrid` 3 列；书格为 3:4 封面 + 书名 + 作者/状态，无播放按钮；继续收听卡片保留播放圆钮；置顶/分节/筛选/搜索/结果区全部用同一 3 列委托；`mainAxisExtent` 随文本缩放计算。20 轮自检每轮执行 analyze + 相关测试 + 指定静态审查主题 + 修复；连续 2 轮无新问题提前收敛，记录在 `self-check-log.md`。
- **Rationale**: 用户明确要求；20 轮覆盖播放/缓存/配置/UI 的高风险面。
- **Alternatives considered**: 保留纵向书行（与用户要求不符）；只跑 20 次 test 不换审查主题（覆盖不足）。

## Data Model

- **BookIdentity**: `scopeKey`、`bookPath`；相等与 hash 基于两者。
- **AudioSourceVersion**: `etag`、`lastModified`、`total`、`contentType`、`validatorType`（strongEtag/strongLm/weak/none）。
- **AudioWindow**: `requestedStart`、`requestedEndInclusive`、`responseStart`、`responseEndInclusive`、`total`、`declaredLength`、`receivedBytes`。
- **CacheCompleteness**: `expectedPaths`（去重后）、`total`、`presentFiles`、`complete`、`reason`。
- **CacheManifestStatus**: `version`、`expected`、`total`、`files`、`validatorType`、`complete`、`upToDate`。
- **PartVersionState**: `match` / `restart` / `unknown`；`.meta` 字段 `v`、`validatorType`、`etag`、`lm`、`size`、`session`。
- **CacheFileVersionState**: `valid` / `stale` / `unknown` / `invalid`。
- **PlaybackSession**: `generation`、`BookIdentity`、`files`、`index`、`position`、`autoPlay`、`partial`、`loading`、`wantPlaying`。
- **CoverKey**: `scopeKey|bookPath`；`CoverSource`：custom/scraped/dav/local/placeholder。
- **SleepBoundary**: `BookIdentity`、`itemIndex`、`filePath`、`position`、`paused`、`recordedAt`。
- **ConfigTransaction**: `previousConfig`、`previousCredential`、`nextConfig`、`nextCredential`、`credentialWritten`、`configWritten`、`rolledBack`。
- **SelfCheckRound**: `round`、`focus`、`analyzeResult`、`tests`、`findings`、`fixes`、`clean`。

## Contracts & Interfaces

### 1. 身份与播放契约
- `BookIdentity.of(WebDavConfig, bookPath)` 生成；所有“当前书”判断必须使用 `identity == now.identity`，禁止仅比较 `bookPath`。
- `WebDavPlayback.nowPlaying()` 返回含 `scopeKey`；新增 `isPlaying(BookIdentity)`；`currentPoint()` 返回含 `scopeKey`。
- `WebDavPlayback.play(...)` 保持现有签名；`seekTo`、`resetProgress`、`restartFromSleepStop`、`sleepStopOf` 增加/使用 `BookIdentity`。
- `PlayerUtils.startPlayback()` 非阻塞；`pauseWithResult()` 返回 `bool`；`play()` 保持兼容但语义改为非阻塞启动。

### 2. 音频源契约
- `WebDavStreamAudioSource.request(start, endEx)` 必须返回与请求窗口一致的 `StreamAudioResponse`；任何范围/长度/版本不一致抛 `WebDavSourceException(type)`。
- `WebDavSourceExceptionType`: `invalidRange`、`lengthMismatch`、`incomplete`、`versionChanged`、`seekUnsupported`。
- 版本变化/短读必须让 `player.errorStream` 收到错误，由 `WebDavPlayback.handleError` 触发 `_recoverNow` 重新加载；不得返回“成功但短”的流。
- 200 响应大偏移上限 `2 × 8MB`；超过抛 `seekUnsupported`；请求带 `Accept-Encoding: identity`。

### 3. 缓存完整性契约
- `evaluateCacheCompleteness(expected, total, present)` 为纯函数；所有 Manifest/启动/列表/详情调用它。
- `downloadBook(..., authoritativeList: bool)`：false 时不得把该列表写成完整 expected/total；详情页离线整本缓存必须被 UI+下载层双重阻止。
- `_writeManifest` 返回 bool；只有 true 才更新 `manifestStale`/`filesSinceManifest`；失败保留旧 Manifest 并允许下次重试。
- `_reconcile`/`cachedManifestCountOf`/`listCachedBooks` 的 `complete` 必须与纯函数一致。

### 4. 续传/版本契约
- `_partVersionMatches` 返回枚举；`.meta` 记录验证器类型；同大小不视为同内容。
- `CacheFileVersionState` 用于 `_sameAsListed`、`_primeProgress`、`done` 统计、缓存列表；unknown 在线不算有效。
- 缓存进度 `done` 只统计 valid 且文件存在；任务合并按路径集合与 `authoritativeList`，priority index 按路径重映射。

### 5. 封面契约
- `BookCover` 新增 `scopeKey`；`cachedCoverFile(href, {scopeKey})`、`saveCoverBytes(href, bytes, {scopeKey})`、`resetFailures({scopeKey})`。
- 播放页 `PlayerCoverInfoSection` 接收 `bookPath`/`scopeKey`/`config`/`label`，内部使用 `BookCover`，不直接 `Image.network` 认证封面；无封面显示同款占位。
- `MediaItem.artUri` 仍可作为通知/锁屏封面，但必须来自 scope 隔离的本地/安全 URL；不把 WebDAV Authorization 交给第三方加载路径。

### 6. 配置/睡眠契约
- `saveConfig` 返回 true 仅当配置与凭据都处于一致状态；失败回滚旧凭据/`_sessionPassword`；`clearConfig` 失败保留会话。
- 睡眠定时 `_recordStop` 使用切集前快照；`pauseWithResult` 失败不记录；睡眠恢复失败返回 false 且不清记录。

### 7. 书架契约
- 书架所有书格统一 3 列委托；书格无播放按钮；点书格进详情；长按菜单/角标/置顶/分节/筛选/搜索保留。
- 继续收听卡片保留播放圆钮；3 列书格在 1.3 倍字号/窄屏下不溢出。
- 现有书架测试更新为 3 列断言；不得删除有效回归。

### 8. 20 轮自检契约
- 每轮固定执行：`flutter analyze --no-fatal-infos` + 指定测试子集/全量 + 静态审查主题 + i18n/encoding（按轮次）；发现即修复并记录。
- 连续 2 轮无新问题可提前收敛；否则最多 20 轮；`self-check-log.md` 记录轮次、发现、修复、结果。
- 收敛后执行最终全量回归、推送、CI 双 job、APK/IPA 产物；无 tag/Release。
