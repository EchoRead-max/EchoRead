# EchoRead 架构与数据契约说明

本文记录模块职责边界、并发互斥契约与持久化数据 schema（SharedPreferences / JSON / manifest）。
**核心原则：向后兼容优先——老版本写入的本地数据与远端备份，新版本必须能读；新字段必须可选且有默认值。**

## 1. 模块分层与关键边界

```
UI 页面（书架 / 详情 / 播放页 / 设置 / 历史 / 备份）
   │
   ├── 播放控制层  PlaybackController / PlayerQueueCoordinator / EchoAudioHandler
   │     ├── PlayerQueueCoordinator.runWrite：全局唯一队列写 FIFO + epoch（WebDAV 与百度共用）
   │     └── PlayerQueueCoordinator.runCommand：暂停/seek 等普通命令与队列写互斥
   ├── 音源与播放策略
   │     ├── WebDAV：webdav_playback*.dart / webdav_playback_tick.dart / webdav_playback_recovery.dart
   │     ├── 百度：  baidu_playback.dart / baidu_audio_source.dart / baidu_dlink_cache.dart
   │     └── 纯逻辑：playback_policy.dart（回退/Smart Rewind/片头片尾守卫）、OutroSkipGate
   ├── 缓存层
   │     ├── WebDavCacheManager：队列窗口、manifest 锁、断点续传、清单对账、单集删除
   │     └── BaiduCacheManager：≥8MB 大文件多连接分段（.part.segN）+ 单流断点续传 + md5 校验
   ├── 持久化与同步
   │     ├── WebDavStore / SPUtils：作用域隔离的键值存储
   │     ├── WebDavBookmarks：书签 + 书路径索引 + 删除墓碑
   │     ├── WebDavListenLog：收听历史与时长统计（当前位置内存节拍 + 结算落盘）
   │     └── WebDavProgressBackup：dump/merge 纯数据合并、backupNow/restoreFrom 主文件、
   │                              backupToDeviceFile/restoreFromDevices 多设备文件
   └── 播放页增强
         ├── CoverPalette / CoverBackgroundGradient：封面主色提取 + WCAG 对比度保护渐变
         └── SubtitleParser / SubtitleLoader / PlayerSubtitleSheet：LRC/SRT 解析、侧车加载、字幕面板
```

### 原生播放内核边界
- iOS 继续使用 **AVPlayer**（经 `just_audio` / `audio_service`），不替换为自研 `AVAudioEngine` 内核：iOS 端解码、AirPlay、锁屏后台音频会话均由系统框架保证；任何内核替换必须在 macOS + Xcode + 真机环境验证。
- Android 后台播放依赖 `com.ryanheise.audioservice.AudioService` 的 `mediaPlayback` 前台服务（`AndroidManifest.xml` 已声明 `FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_MEDIA_PLAYBACK`、`POST_NOTIFICATIONS`）。

## 2. 并发与互斥契约（不可违反）

1. `PlayerQueueCoordinator.runWrite` 是全局唯一队列写锁：换书、切集装队列、跨音源切换都走它；**禁止在 `runWrite` body 内再调用 `runWrite`**（自等死锁）。旧 body 通过比较 `epoch` 判断是否已过时。
2. `PlayerQueueCoordinator` 的「在途 stop 账本」：`stop()` Future 超时 ≠ 原生 stop 已落地；未确认前不得装新队列。
3. `WebDavProgressBackup._exclusive`：备份与恢复互斥占位复用（既有契约，不改为每次都新建锁对象）。`backupNow` 对主文件 1 次 PUT、`restoreFrom` 1 次 GET 的契约保持不动；多设备防覆盖走独立的新方法。
4. 缓存 manifest 读-改-写一律在 `_withManifestLock`（WebDAV）/ 对应 manifest 锁（百度）内完成，落盘前重新读最新快照，防止并发收尾互相覆盖。
5. 异步下载/解码/取色都必须有「代次 / epoch 守卫」：任务开始时记 epoch，完成落盘或 `setState` 前校验仍是最新一代且用户未取消/未清目录。
6. 历史段结算顺序：`onPlayerState` 开新段时**先 `_settle()` 结算旧段、再写入新段的 `_segPosition`**，避免新集起始位置覆盖旧集最后位置。

## 3. SharedPreferences 数据 Schema 与迁移规则

书库隔离前缀：`_scopedKey(prefix, itemKey, scope)`；scope 由服务器 scheme+host+port+rootPath+username 哈希得出（见 `WebDavApi.scopeKeyOf`）。

| 数据 | 存储位置 / 键形态 | 结构与兼容规则 |
| --- | --- | --- |
| WebDAV 配置 | `webdav_config` | JSON Map（scheme/host/port/rootPath/username/password/...） |
| 播放进度 | scoped `webdav_progress_<bookPath>` | `WebDavProgress` JSON；显式跨 scope 读取不读未隔离 legacy 键 |
| 书签 | scoped 列表记录（每本书或全局列表按实现键） | `WebDavBookmark`：`bookPath, filePath, fileIndex, positionSeconds, label, episodeTitle, createdAt`；无独立 id，稳定身份键 = `bookPath\0filePath\0createdAt(ms)` |
| 书签书路径索引 | `webdav_bookmark_books`（scoped record，JSON `List<String>`） | 解决主键含 djb2 哈希无法反推书路径的问题；`_save` 时维护。`loadAll(knownBookPaths: ...)` 同时并入进度书与置顶书兼容索引建立前的旧书签 |
| 书签删除墓碑 | `webdav_bookmark_tombstones`（scoped，`Map<String, int>` 稳定键→删除墙钟 ms） | 保留 180 天剪枝。`merge` 按并集合并墓碑、命中墓碑的书签不落地：既防旧备份复活本机已删书签，也把 A 设备删除同步到 B 设备。同位置新加书签因 `createdAt` 不同键不同不受影响 |
| 跳过片头片尾 | `webdav_skip_<scope>_...` | 入备份时按 scope 前缀收集（scope 为空时排除 `<8hex>` 形状的其它 scope 键）；合并口径为 **fill-only（本地没有才补）**，绝不覆盖本机偏好 |
| 备份设备 ID | `webdav_backup_device_id` | 字符集受 `^[A-Za-z0-9_-]{1,64}$` 校验，防远端文件路径穿越 |
| 百度手动缓存队列 | `baidu_cache_manual_queue_v1` | JSON `Map<folderPath, List<entryJson>>`；重启恢复未完成手动缓存 |

### SP 演进红线
- 不改已有键名，不删除旧键（跨 scope 未隔离旧键仅对当前配置只读兼容一次）。
- 新增字段写入 JSON 时用可选字段；读取时用 `is int`/`tryParse`/`?.` 防御类型与缺失。
- 删除类数据跨设备同步必须显式用**墓碑**，不能用「备份里没有 = 删除」（否则单设备全量覆盖会误删其它设备的书签）。

## 4. 远端备份 JSON Schema（版本 1）

### 4.1 主备份文件 `/echoread-backup.json`
由 `dump()` 生成、`WebDavBackupData.parse` 解析（上限 `maxBytes`）：

```json
{
  "version": 1,
  "at": "2026-12-31T12:00:00.000",
  "device": "A1b2C3",
  "progress": [ /* WebDavProgress.toJson */ ],
  "favorites": [ "书名" ],
  "books": [ {"p": "/书路径", "meta": {...}, "category": "...", "tags": ["..."]} ],
  "bookmarks": [ /* WebDavBookmark.toJson */ ],
  "bookmarkTombstones": { "key": 1767000000000 },
  "skipSettings": { "key": { /* 片头片尾秒数 */ } }
}
```

- 旧版 v1 没有 `device` / `bookmarks` / `bookmarkTombstones` / `skipSettings` 时，`parse` 给出空默认集合。
- `progress` 单条必须通过健全性过滤（`bookPath` 非空非 `/`、`fileIndex` 合法、`positionInFile` 有限且非负、时长非负、`updatedAt` 可解析）才进合并；单条脏数据不影响其它条目。
- 本地导出备份（`LocalBackup`）复用 `dump()` / `merge`（`mergeExclusive`），因此书签、墓碑与跳过设置自动随本地导出/恢复走，无需另起格式。

### 4.2 多设备防覆盖文件
- 本机设备文件：`/echoread-backup-<deviceId>.json`（`backupToDeviceFile` 上传 1 份完整 dump）。
- 设备索引：`/echoread-backup-devices.json`（字符串数组或对象列表按实现，读取时防御性提取并 `take(64)`，只维护索引不覆盖他人主文件）。
- `restoreFromDevices` 汇总主文件 + 索引内各设备文件逐份 `merge`：单文件缺失（404）或损坏跳过；所有来源都为空时返回 null 提示无可恢复数据。
- 书签本地变更触发 `scheduleBookmarkSync`（默认 3 秒防抖；仅 `WebDavPrefs.autoBackup` 开启且 `WebDavNetwork.allowsAutoDownload()` 放行时才实际上传）。这是书签增量同步的合并兜底，不承诺所有元数据毫秒级实时同步。

## 5. 播放历史真实位置与续播契约

- `WebDavListenLog` 仍遵守既有统计条目契约：**按集开条目、同集 10 分钟内合并**，不推翻历史条目计数断言。
- 播放中每个 position tick 调 `notePosition(positionSeconds)` 只更新内存当前段首条的 `positionSeconds`（不改 `at`、不新增条目）；落盘跟随 `_persistListen` 5 分钟节流与 `_settleForScope` / `flush` 强制落盘。
- 历史页点击整行 `playEntry`：优先本机该集进度 `positionInFile`（若进度对应该文件且未完成），否则回退历史条目 `positionSeconds`（校验 `isFinite && > 0`），再无效则 0 秒从头播。

## 6. 缓存 Manifest 与残片契约

### WebDAV 缓存
- `manifest.json`：`dir`（所属书路径，防哈希碰撞串目录）、`files`（键为相对路径，含 `fs_id`/大小/md5/path 等按实现字段）、`expected`（应有相对路径列表）、`total`（原始总数）。`deleteCachedEpisode` 只移除单条，保留 `total`/`expected`，删除目标文件及 `.part`/`.streampart`。
- `.part` 残片必须配 `.part.meta`（标识文件身份，如 fsId+size / ETag 类标识）才允许断点续传；身份不符直接删残片从头下。
- 206 响应必须自证 `Content-Range` 起点与请求 `offset` 一致；200 忽略 Range 时丢弃旧残片从 0 覆盖写。

### 百度网盘缓存
- 文件名：`原名-fsId` 短后缀（`cacheFileName`），缓存格式代数 `baidu_cache_schema_v`（当前 2）。目录清单 `manifest.json` 按文件名存 `fs_id, name, path, size, md5, at`，`dir` 字段防串目录。
- 大文件多连接分段（≥ `chunkedDownloadMinBytes`，默认 8MB）：
  - 固定切分 `chunkRangesFor(size, parts: 3)`，每段写入 `<name>.part.segN`。
  - 段文件长度即段内已下偏移（段文件本身就是从段起点顺序追加的字节流，重试 Range 起点 = `segStart + segFile.length`）。
  - 单段断流/429/5xx 按 `downloadRetryDelays` 退避重试；403/410 清共享 dlink 重解析（最多 2 次）；206 `Content-Range` 必须精确匹配 `[from, segEnd]`。
  - 服务器忽略 Range 回 200：删掉全部 `.segN` 并返回回退标记，主流程回退原单流下载。
  - 全部段完成后用 `FileMode.write`（截断）拼接进 `.part`，校验总大小 → 走原 md5 校验 → epoch 守卫 → `rename` → `_withManifestLock` 提交清单。成功后清理所有 `.segN`。
  - 手动取消通过 `activeClient` + `extraActiveClients` 同时关闭所有分段连接；段残片保留以便下次续传；`_cleanupOrphans` 对 `.part.seg` 同样按 24h 残片过期清理。
- 后台下载边界：未引入独立的原生 `dataSync` 前台服务或 WorkManager 调度器，避免双写 `.part`/manifest 破坏上述契约；Doze 或 iOS 后台挂起后的续传依赖回前台/网络恢复/下次启动恢复机制（见 `docs/REAL_DEVICE_CHECKLIST.md` 与 `README.md` 已知限制）。

## 7. 字幕与封面取色
- `SubtitleParser` 纯 Dart：`parse` 含 `-->` 走 SRT 否则 LRC；`indexAt(cues, positionMs, offsetMs)` 二分查找最后 `startMs <= positionMs - offsetMs` 并最多回看 20 条处理重叠区间。
- `SubtitleLoader`：顺序「本地 .lrc → 本地 .srt → 远端 .lrc → 远端 .srt」，大小上限 4MB；远端只读与当前 `scopeKey` 一致的配置服务器（防切服务器后把凭据发给另一台书库）；命中正缓存、未命中负缓存 60 秒（`forceRefresh` 强制重拉）。
- `CoverPalette`：24×24 缩略图 RGBA 32 级桶量化（跳过透明/纯黑/纯白，饱和度加权），`safeTopTint` 保证背景顶部色与白色文字对比度 ≥ 7.0（WCAG AAA）。
