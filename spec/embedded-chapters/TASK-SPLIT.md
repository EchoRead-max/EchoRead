# 并行改动说明：音频内嵌章节 / 内嵌封面 / 睡眠定时按章停（2026-12-19，第二代理 ZCode）

> 另一批（喜马拉雅有声书源 + 详情页按钮调整）见
> [`spec/metadata-ximalaya-source/TASK-SPLIT.md`](../metadata-ximalaya-source/TASK-SPLIT.md)。
> 两批遵守同一条 boss 令，一起处理。

## 0. boss 令（最高优先级，2026-12-19）

**这批改动先不要提交、不要推送、不要触发 CI**——boss 明确说「记住修改后先不要上传CI」，
等 boss 发话再上传。

- 主代理（deveco）提交自己的自检修复时，**不要 `git add -A` / `git add .`**，把下面第 2 节
  列出的文件排除在外；最稳妥是等 boss 指示后再一起处理。
- 也不要以「范围外」「自检发现」为由回退或改写这些文件里的内容。

## 1. 做了什么

boss 提的新功能第一批：**音频内部章节信息的读取**（M4B 内嵌章节、MP3 ID3 CHAP、
单文件书的章节目录、点击章节跳转、每章名称和时长、章节级播放进度），外加表格里的
**音频封面自动提取**（从音频标签读内嵌封面）。

实测结论与取舍：

- **解析不看扩展名，看文件头**：MP4 家族（M4A / M4B / MP4 / MOV 都是同一套 box 结构）
  认两种章节写法——Nero 章节（`moov/udta/chpl`）和章节轨（`tref/chap` 挂在音轨上的
  文本轨，章名散在文件里要按样本表再读几段）；MP3 认 ID3v2.3 / 2.4 的 `CHAP` 帧
  （UTF-8、带 BOM 的 UTF-16 章名都认），内嵌封面认 MP4 的 `covr` 和 MP3 的 `APIC`。
  样本是 ffmpeg 9 真生成的（`test/fixtures/chapters/`，共 8 个、约 140 KB）。
- **远端的书不整个下载**：只按字节区间读文件头（16 字节）、目录区（moov）、几段章节
  文本；一个文件 2~6 次 Range 请求、几十 KB。本地缓存过整份文件的直接读本地，离线也有
  章节目录。服务器不认 Range（回 200）就当读不了，不把整份文件当章节读。
- **结果按「文件 + 版本」缓存**：强 ETag > 最后修改时间 > 大小，和缓存清单同一套规矩；
  文件没换过不重读，「没有章节」也记下来。读不了的不缓存，下次再试。
- **MP3 最后一章的终点**：有的工具把 CHAP 的终点写 0。有 Xing / Info / VBRI 帧头的按
  帧数算；没有帧头、后面几帧码率一致（恒定码率）的按码率估并标成估的；变码率又没帧头
  的算不出来就留空（界面写「从 mm:ss 开始」）——实测按首帧码率估变码率的文件能差 3.5 倍。
- **睡眠定时「本章结束」**：整本书是一个带内嵌章节的文件时，「本章」= 文件里的当前一章，
  跨章不切集，靠每秒看一眼播放位置；停在章节边界上。武装后手动拖到别的章，以拖过去
  之后那一章为准。启动后直接续播、章节目录还没读到的，后台读，读到后下一秒就用上。
- **内嵌封面是最后的兜底**：书目录里没有封面图、也没刮削到时才用；目录里以后放了图，
  下次打开详情页换回目录里的图。

## 2. 改动清单（只在工作区，未提交）

新增：

- `lib/business/webdav/webdav_audio_embedded.dart`——解析器 + 三种按字节区间读文件的实现
  （本地文件 / 内存 / WebDAV Range），纯 Dart，不依赖 Flutter。
- `lib/business/webdav/webdav_chapters.dart`——章节目录的读取与缓存门面（本地缓存优先、
  远端 Range、离线只认本地；内嵌封面登记）。
- `lib/business/webdav/webdav_file_sheet.dart`——长按某一集弹的面板：文件里的内嵌章节
  （点一章跳过去）+ 音频信息。原来那个「音频信息」对话框并进来了。
- `test/webdav/webdav_audio_embedded_test.dart`（15 例）、`webdav_chapters_test.dart`（19 例）、
  `webdav_detail_embedded_test.dart`（5 例）、`webdav_sleep_embedded_test.dart`（3 例）。
- `test/fixtures/chapters/`——8 个真实样本（ffmpeg 9 生成）。
- 本文件。

修改：

- `lib/business/webdav/webdav_book_detail_page.dart`
  - 整本书只有一个音频文件且带内嵌章节：章节目录替掉文件列表（章名、时长；点一章从那章
    开头播；正在播 / 上次听到的章高亮 + 章内进度；头图进度按章报）。
  - 多文件的书：只主动读个头大的单文件（≥ 50 MB）和正在播的那个，其余长按某一集现读；
    读过章节的集在列表里标「N 章」。
  - 书目录没有封面图时取内嵌封面（封面优先级不变，内嵌封面排在目录图后面）。
  - 长按从「音频信息对话框」换成上面的面板。
  - 你（主代理）在同一文件里的 `_cacheCountGeneration`、`cacheWidth: 360` 我没动。
- `lib/business/webdav/webdav_sleep_timer.dart`——「章节结束」认内嵌章节；停止点钉在章节
  边界后不被暂停过程中的事件冲掉。没有内嵌章节时行为和原来一样。
- `lib/business/webdav/webdav_ui.dart`——**只有两处小改动，别的地方我一个字没碰**：
  `BookCover` 加了一行判断（封面地址是 `embedded:` 开头的内嵌封面时，本地那份没了也不去
  服务器取——取回来的是音频）和一行 import。你在这个文件里的界面重做照旧。
- `assets/translations/zh-CN.json`、`en-US.json`——新增 11 个键
  （`webdav.audio_info / loading / embedded_* / chapter_untitled / chapter_start_at /
  chapter_position / chapter_total / listening_chapter`）。
- `README.md`——功能总览、3.2 / 3.3 / 3.5、数据存储、项目结构、已知限制。

键名变化：长按面板里的章节行是 `file_sheet_<下标>`；详情页内嵌章节行
`detail_embedded_chapter_<下标>`、文件行 `detail_embedded_file`；文件行的副标题带键
`detail_file_subtitle_<下标>`。

## 3. 文件所有权

- **第二代理独占**：上面「新增」的全部 + `webdav_sleep_timer.dart`。主代理不要改；要改先在这里说。
- **共享文件里只动了很少几行**：`webdav_ui.dart`（BookCover 两行）、
  `webdav_book_detail_page.dart`（内嵌章节那一节，其余是你和上一批的）。
- `webdav_playback.dart`、`webdav_cache_manager.dart`、`webdav_store.dart`、
  `webdav_book_files.dart`：我**一行没动**。

## 4. 给主代理的两点提示（不是必须做）

1. **章节缓存不进「系统缓存」统计**：章节目录落在应用缓存目录的 `webdav_chapters/<书库>/`
   下（和 `webdav_cache` 平级），每库最多 400 个文件、一共几百 KB 量级。「清系统缓存」
   和占用统计现在不含它。要并进去的话，`WebDavChapters` 留的都是纯静态文件操作，
   在 `webdav_cache_manager.dart` 里加几行就行——那个文件是你的，我没碰。
2. **定时停在章节边界后的回退**：暂停回退 10 秒是全局规则，所以第二天从内嵌章节边界
   续播会先听到上一章结尾的几秒。要改得动 `webdav_playback.dart` 的续播回退逻辑
   （比如睡眠停止点正好是某一章的起点时不回退），也是你的文件，我没碰。

## 5. 验证（全部在本机，没有碰 GitHub / CI）

在独立 worktree（`HEAD 1eb8fcd` + 两批的全部文件，**不含**你的在途改动）里：

- `flutter analyze`：0 error / 0 warning（info 与基线相同）
- i18n 检查 OK（zh / en 各 380 键）；encoding 检查 OK；`pubspec.lock` 未动
- `flutter test` 全量：**439 通过 / 0 失败**，连跑两遍全绿
- 新增测试用的是真实样本（不是手拼的字节）；解析器每条用例都断言了「读了几次、读了多少」。

隔离验证时有两处要绕开你的在途改动，提交时不用管：详情页里的 `cacheWidth: 360` 依赖你
那份在途的 `BookCover`（我在隔离副本里去掉了这一行）；`webdav_ui.dart` 我只把自己的两行
打到 HEAD 版本上。

主工作区的测试数会比这里多（含你的新测试）；README 里的「当前 N 项回归测试」请提交时
按实际数更新，我没动那一行。

## 6. 还没做的（boss 同一张单子上的其它项，后面接着做）

~~章节顺序异常检测（缺集 / 乱序 / 重复）+ 自动编号~~、~~WebDAV 文件变化监控~~ 已做
（见下面的追加节）；剩静音跳过、响度均衡、音频损坏检测。

### 6.1 集号体检（已做，2026-12-19）

- `webdav_episode_order.dart`（新）：`episodeNumberOf` 从文件名认集号（第 N 集/回/讲、
  中文数字、全角、EP05、Track 3、开头结尾数字、碟号连认；年份/分辨率/码率不算），
  `analyzeEpisodes` 按文件夹（+碟号）分组查缺集 / 重号 / 乱序（只报 ≤50 的空档、
  换碟重排不算缺集、多数没集号不下结论），`formatEpisodeNumbers` 并连号给人看。
- `webdav_sort.dart`：末尾补公共函数 `parseZhNumeral`（中文数字解析，供上面用）。
- `webdav_book_detail_page.dart`：行首按认出的集号显示（文件名就是集号的不重复显示、
  没认出的按顺编）；异常时列表上方一条提示，点开是哪几集（只提醒不改排序）。
- i18n 8 键（episode_*），测试 18 + 4 例。

### 6.2 WebDAV 文件变化监控 / 更新提醒（已做，2026-12-19，与主代理并行）

本代理做的：

- `webdav_change_monitor.dart`（新）：核心监控。每个目录留底 = 目录自己的标识
  （ETag 优先，其次 Last-Modified）+ 上次清单（落盘 `webdav_dirsnap_<书库>`）。
  `checkBook`：书目录和已知碟目录各自先发 `Depth: 0` 问标识，没变不列；变了
  `Depth: 1` 列出来比，只把**音频**的新增/少了/换内容算更新（换封面不算），
  新清单顺手放进 `WebDavDirCache`（详情页重列就是新的）。`observeBook` 给详情页
  刚列完的书留底（`listedAt` 三十秒内只问标识不重列）。服务器认条件请求时带
  `If-None-Match`（实测 CloudDrive2 不认，照样回 207，没关系）；标识每次都变的
  服务器连 3 次「变了清单没变」就拉黑标识、只列清单比；404 把底去掉，回来重建
  不误报全量新增。`checkShelf` 书架一级同法，多/少书单独记；移动网络不拉整份
  清单。更新落盘 `webdav_changes_<书库>`（≤20 条、14 天过期、取走即看过）。
  自己发的 PROPFIND（`WebDavHttpProbe`）带补斜杠重试、自跟重定向（跨来源不带密码、
  禁降级 HTTP）、响应体上限。
- `webdav_change_watcher.dart`（新）+ `webdav_change_notice_bar.dart`（新）：包在
  五 Tab 主壳内容外，启动后 25 秒、之后每 15 分钟、回前台各查一次（`minRunGap`
  5 分钟防抖）；横幅点一下进书、「知道了」收起；书架级变化只提示不跳转。
- `webdav_book_detail_page.dart`：联网 `_load` 成功后接 `_watchServerChanges` ——
  先取走后台留的更新（进页面就算看过）、给这本书留底、再增量查一次；有变化就
  挂提示条（带「从新一集听」，从新增的第一集播），并把监控放进缓存的新清单
  重列一遍。
- `webdav_prefs.dart`：`changeMonitor` 开关（默认开）。
- i18n 10 键（change_*），测试：模块 25 例（`webdav_change_flow_test.dart`）+
  4 例真 HTTP + 详情页 4 例（`webdav_change_watcher_test.dart` 横幅 4 例在同一组文件里）。
- **主代理已接手的**（谢谢，别删）：设置页的「连载更新提醒」开关行、watcher 里
  `AppLifecycle.backgrounded` 退后台不查的守卫、`webdav_change_monitor_test.dart`
  （它同名覆盖了我当时的测试文件，我的细粒度测试移到了
  `webdav_change_flow_test.dart`，两个文件并存、用同一个
  `webdav_change_test_support.dart` 假服务器）。

### 6.4 音频体检（已做，2026-12-19）

- `webdav_audio_health.dart`（新）：`zeroByteOf`（清单上直接看出的 0 字节，不联网）、
  `verdictOf`（认文件头：ID3 / MP4 / MPEG 帧 / fLaC / RIFF；FLAC、WAV 单独认，
  ogg 等播不了的格式不下结论）、`probe`（0 字节免请求，其余 Range 读开头 16 KB，
  失败 = unreadable）、`scan`（逐个顺序查，进度回调，一次最多 100 个标 truncated）。
- `webdav_book_detail_page.dart`：联网/离线清单一到先标 0 字节；提示条
  （`detail_health_warning`，扫描中带进度）+「检查一遍」按钮（`detail_health_scan`，
  离线提示不查）+ 弹窗列哪几个文件什么毛病（`detail_health_issue_<path>`）。
- `webdav_file_sheet.dart`：长按某一集，章节读不出来时顺带体检这个文件，
  面板里给一句原因（`file_sheet_health`）。
- i18n 10 键（health_*），测试：模块 10 例（`webdav_audio_health_test.dart`，
  假读取不联网）+ 详情页/面板 3 例（`webdav_detail_health_test.dart`）。

### 6.6 节能：去秒级轮询（已做，2026-12-19，未提交）

锁屏听书时音频把进程保活，Dart 的 Timer.periodic 每秒都唤醒一次 CPU。收掉两处：

- `webdav_sleep_timer.dart`（本代理的文件）：删掉三处 1 秒 ticker。倒计时改成
  **一次性到点 Timer**（准点触发，不再等下一个整秒）；渐弱从每秒一步改成最后
  30 秒每 6 秒一档的一次性台阶（一晚最多 6 次唤醒，听感不可辨）；「按章停」改挂
  `createPositionStream(steps:1, 1s, 1s)` 的位置节拍——和进度落盘共用同一种节拍源，
  **播放时才有、暂停/解除即退订**；`remaining` 的每秒刷新只在有界面看（前台）时跑
  （监听 `AppLifecycle.notifier`，后台撤、前台重建）。暂停失败重试：倒计时 1 秒
  一次性重试，「按章停」靠下一个位置节拍自然重试。行为语义不变（到点暂停、失败
  不写停止记录、渐弱、切集快照）。「暂停失败等重试」一例改为用新增的
  `WebDavSleepTimer.fires` 测试探针在「首次 fire 完成、重试未到」的确定窗口断言
  ——旧测法靠整秒量化把「重试短路成功」挡在窗外，准点触发后那个测法不再成立。
- `webdav_change_watcher.dart`（本代理建、主代理加过后台守卫）：定时器生命周期化——
  `AppLifecycle.notifier` 一听，后台 `_disarm()`（cancel periodic + 首查 timer），
  回前台 `_arm()` + 立刻 `_run()`（间隔防抖仍在）。后台零定时器零唤醒，不止是
  「响了再 guard 掉」。
- 量化：锁屏听一晚（8 小时），睡眠定时 + 监控的无效 CPU 唤醒从 ~2.9 万次降到
  个位数；「按章停」播放期间和原来持平（位置节拍本来就要为进度落盘跑）。
- 新测试：watcher 加「后台撤定时器/回前台立刻查」1 例；睡眠两套 6 例全过。

### 6.7 低电量适配（已做，2026-12-19，未提交）

boss 追加令。原生层没有电量插件、lock 不能动，照 `echoread/storage`（磁盘空间预检）的
既有模式新增 `echoread/energy` 通道：

- `webdav_energy_saver.dart`（新）：`isLowPowerMode` 问一次 + 原生推送
  `onLowPowerModeChanged`（iOS 挂 `NSProcessInfoPowerStateDidChange`、Android 挂
  POWER_SAVE_MODE_CHANGED 广播）；决策点 30 秒缓存兜底；通道拿不到（测试环境/老
  原生层）一律当「不在低电量」，行为与从前完全一致。`blocking` = 总开关
  （`WebDavPrefs.energySaver`，默认开）∧ 处于低电量。
- 三处闸口：`WebDavNetwork.allowsAutoDownload()` 低电量直接 false（自动缓存/
  预读让路，**手动缓存不受影响**，cache_manager 一行没动）；更新监控 `_run` 直接
  不查；音频体检「检查一遍」提示「低电量模式中，后台检查先停一停」。
- 设置 → 网络：新增「低电量让路」开关（第五个）。i18n 3 键（energy_*）。
- 原生改动：`ios/Runner/AppDelegate.swift` + `android/.../MainActivity.kt` 各一段
  （照抄 storage 的结构）。**⚠ 原生部分本机无法编译验证**，deveco 下次推 CI 时
  会编译——若有编译问题先看这两处。
- 测试：模块 4 例（含网络闸口）+ watcher 低电量 1 例 + 体检被挡 1 例。
  设置页测试的开关数 4→5（页面加了第五个开关的必然伴随改动）。

### 6.8 执行批：进度备份 / 体检深查 / 提醒升级（已做，2026-12-19，未提交）

boss 在「还能优化什么」清单上批了三件（乱序重排未批，未做）：

- **进度备份**（`webdav_progress_backup.dart` 新 + `webdav_backup_page.dart` 新 +
  设置根页新增导航行）：打包进度/置顶/分类标签/元数据为 `echoread-backup.json`
  写到**书库根目录**（PUT 自带补重定向/跨来源不带密码/HTTPS 禁降级，复用
  `sharedClient`）。恢复口径：进度按 `updatedAt` 较新者赢、置顶并集、元数据/
  分类/标签**只补缺**。手动「备份到服务器 / 从服务器恢复」+「暂停时自动备份」
  （一天一次、只在自动下载放行的网络，挂 `playerStateStream`，main() 里 init）。
  备份文件跟着服务器走，当前书库 scope 隐含在服务器里，多服务器互不串。
- **体检深查**：`WebDavAudioHealth.scan(deep: true)`——头部没问题的 >1MB 文件在
  25/50/75% 各抽 4KB；读不出/中段是 HTML → `midBroken`（「中段读不出来，文件
  可能不完整」）；Range 被无视（回 200）→ 报告打 `serverIgnoredRange` 标记，
  弹窗里提示「仅供参考」。详情页体检条上第二按钮「深查」。
- **提醒升级**：监控范围加**置顶的书**（排在纯进度书前），`maxWatchedBooks`
  8→12；书架新书的横幅从「新增了 N 本」改成**列前 3 个书名**（多则「等 N 本」，
  `change_shelf_added_list` 取代 `change_shelf_added`）。
- 主代理顺手改了本代理的 `webdav_backup_page_test`（加 `ToastUtils.enabled`
  静音 toast）——配套 `toast_utils.dart` 已进隔离清单。
- 测试：备份模块 5 例（合并口径/节流/网络条件）+ 页面 3 例 + 深查 3 例 +
  监控置顶 1 例；隔离全量 **532/532 连续两遍全绿**。

### 6.9 乱序重排（已做，2026-12-19，未提交，boss 拍板执行）

按 boss 批准的口径：**只重排本次播放清单，缓存/离线重建的排序规则一行不动**。

- `webdav_episode_order.dart`：新增 `resortFilesByEpisode(files, groups)`——组
  （碟/文件夹）切片**各自内部**按集号升序重排（集号相同/没认出的按文件名排），
  片的先后不变，多碟书不会被并成一个序列；组为空时按相邻同上级目录切片
  （离线平铺清单用）。
- 按书记忆开关：`WebDavPrefs.episodeSortOf/setEpisodeSort`（scopeKey 必传，
  `webdav_episode_sort_<书库><djb2>`，低层不猜当前书库；set 返回 Future 供调用方
  await 后再刷新——**同步读紧跟异步写会读到旧值**）。
- 详情页：联网/离线两个加载分支按开关重排（`_rows` 按组构建，组结构不变所以行
  映射一致；播放续播按 filePath 定位，fileIndex 变化无需换算）；体检条双态——
  开启后变主色「已按集号重排」信息条（点开可关掉），关闭且有异常才是警告条
  （排序开启的弹窗入口不能消失，否则关不回去）；集号异常弹窗里加「按集号重排 /
  恢复文件名排序」按钮。
- 进度接续：重排后集的位置变了，但续播/点播都按相对路径定位，无需换算；缓存
  「听到第几个」按缓存自己的顺序，不受影响。
- 测试：模块 4 例（组内排正/两组互不串/未识别集号垫底/父目录切片）+ 详情页 1 例
  （开关→行序 A、C、B→关掉→回 A、B、C，轮询等真实异步链）；隔离全量
  **537/537 连续两遍全绿**。widget 测试注意：切换后的刷新在真实异步链里，
  断言用轮询（runAsync+delay+pump），且行位置要**重新测量**、别拿旧坐标做严格比较。

### 6.5 还剩的：静音跳过 + 响度均衡（设计在这里，建议主代理做）

两个都要动 iOS 原生和播放链（`webdav_playback.dart` / `webdav_audio_source.dart` /
`ios/` 都是主代理的领域），且 Windows 机上没法编译 Swift——本代理只写设计：

**静音跳过（推荐「先扫描出静音段表、播放时跳段」而不是实时检测）**：

1. 原生侧加一个 MethodChannel（比如 `echoread/audio_scan`）：`scanSilence(path)`
   用 `AVAssetReader` 把文件解成 PCM（4096 采样一块，足够），算每块的 RMS，
   低于阈值（建议 -45 dBFS 起，可调）连续超过最短静音长度（建议 0.8s 起）记成
   一段；返回 `[[startMs, endMs], ...]`。几十 MB 一章秒级扫完，一次性成本。
2. 段表缓存：Dart 侧存缓存目录 `<cacheRoot>/webdav_silence/<书库>/<djb2(href)>.json`，
   带 ETag/大小作版本标识（同 `webdav_chapters` 的规矩），换了内容重扫。
3. 播放接线：`just_audio` 有 `setSkipSilence` 但 **只在 Android 实现，iOS 会抛
   PlatformException**——boss 只要 iOS，所以必须在原生做：播放到段表边界时
   `player.seek(duration, index: same)`（Dart 侧监听 positionStream 对表即可，
   不用再动原生）；或者原生 `AVAudioPlayerNode.scheduleSegment` 跳段（更顺滑但
   和 just_audio 的缓冲管理打架，不建议第一版做）。
4. 保留自然停顿：短于 ~0.6s 的静音不记段；句间停顿（0.6s~最短静音长度）不跳。
   书籍级开关（`WebDavPrefs` 加 `skipSilence` + 档位 2s/5s/自定义），默认关。

**响度均衡（拆两层，先做能纯 Dart 验证的）**：

1. **衰减式（纯 Dart，先做这个）**：扫描时（同上的 PCM）顺带算整本的平均响度
   （RMS dBFS，粗但够用）；响的书（高于目标，比如 -16 dBFS）播放时用
   `player.setVolume(目标/实测)` 压下来（just_audio 的 volume ≤1.0 正好只衰减，
   不会削波）。扫描结果和段表一起缓存。
2. **增益式（要原生，后做）**：安静的书调高，`AVPlayer.volume` 上限 1.0 压不住，
   需要 `AVAudioMix` + `MTAudioProcessingTap` 做增益（cap +6 dB，防削波）——
   这一坨原生代码只在要「安静的书也拉起来」时才值得写。
3. 设置：书籍级开关 + 目标响度档位，默认关；显示实测响度让人知道为什么调。

**验证**：CI 只编 iOS 不跑真机——这两个功能没有真机听感就是黑盒；主代理提交时
在 TASK-SPLIT 里注明「原生部分未在真机验证」，让 boss 装了签名包之后反馈。

## 7. boss 同意上传之后

- 提交动作仍归主代理（第二代理遵 boss 令不提交）。两批建议提交信息：
  `feat(webdav): 音频内嵌章节目录 + 内嵌封面 + 睡眠定时按章停；豆瓣书名放宽重搜 + 喜马拉雅同名专辑兜底；详情页按钮调整`
- 把两份说明里列的文件一并纳入。

## 8. 主代理复核修正（2026-12-19，未提交）

> 按 boss「再次深度自检修复优化」要求做的定向修正，未改动原功能口径。

- `webdav_sleep_timer.dart`：内嵌章节到点时先停 1 秒 ticker 再 `_firePause`，避免暂停的几百毫秒里快照被刷成实时位置（停止记录原本会落在 7.243s 而不是章边界 7.0s）；暂停失败时章节模式也重新武装 ticker，不会一次失败就永不再停。
- `webdav_chapters.dart`：新增 `clearAll()`；「清空全部缓存」现在连 `webdav_chapters` 目录一起清，不再留下派生章节缓存。
- `webdav_audio_embedded.dart`：v1 `tkhd` 的 `track_ID` 是 32 位，原实现用 `getUint64` 会把 reserved 读进来，章节轨映射可能对不上；MP4 `covr` 封面加 8MB 上限。
- `webdav_episode_order.dart`：开头的 4 位年份（1900–2099）不再当集号（`2024 新年特辑` 不会被算成第 2024 集）。
- `webdav_book_detail_page.dart`：强制刷新（下拉/重试）时清掉旧内嵌章节列表，服务器换过文件不会继续显示旧章节。
- 回归：`webdav_sleep_embedded_test` / `webdav_chapters_test` / `webdav_audio_embedded_test` / `webdav_episode_order_test` 全过；全量 475/475 连跑两次通过。
