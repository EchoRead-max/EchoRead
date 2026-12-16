# EchoRead Flutter 项目只读深度审计报告

- **日期**: 2026-12-15
- **项目根**: `C:\Users\Administrator\Downloads\ipa_analysis\webdav_work\app_src`
- **方式**: 纯静态审计（read/grep/glob/只读命令），未运行任何 flutter 命令，未修改项目内任何文件
- **并行约束**: `lib/business/webdav/` 正被实施代理并行修改（crashguard-settings-shelf / shelf-categories-shortcuts-fix 两份 spec 在途），该目录发现全部标注「待实施完成后复核」；本次重点为 webdav 之外模块
- **已修复项（未重复报告）**: BUG-01 play fire-and-forget、BUG-03 partialList 传播、BUG-04 浅层音频识别、BUG-09 clearProgress 闭环、BUG-11 明文密码双迁移、BUG-12 scopeKey；同名书身份隔离已验证无问题
- **存量清单交叉核对**: `spec/` 目录仅含两份功能 spec（crashguard-settings-shelf、shelf-categories-shortcuts-fix）及 feature.json，**未找到此前审计的 ~30 BUG / 18 OPT 清单文档**，存量清单未找到，以本次扫描为准。从 tasks.md 可见当前在途工作：T005-T008（webdav 崩溃防御）已勾选完成，T009+（设置页拆分、书架 UI）未完成——即 webdav 目录确实处于改造中间态。

---

## P0 — 崩溃/数据丢失风险（必修）

### [P0] [utils/home] 缓存 JSON 无防御解析，损坏即启动崩溃
- **锚点**: `lib/business/utils/cahce_utils.dart:14-25`（getMediasCache）、`:27-41`（getLibraiesCache）、`:45-59`（getMyLibraiesCache）；`lib/business/utils/sp_utils.dart:77-91`（getSelectedLibrary，jsonDecode 无 try/catch）
- **问题**: 四处 `jsonDecode` 均无 try/catch。SharedPreferences 在进程被杀时可能留下半截 JSON（写入非原子）；一旦损坏，`home_main.dart:44-46 restoreCache()`（initState 同步调用）或 `home.dart:57 initHistoryCache()` 会同步抛 FormatException，App 启动即崩且无法自愈（只能清数据重装）。同类代码 `SPUtils.getLastAllLibraries/getUserAuthInfo` 已有 try/catch 防御（sp_utils.dart:101-112/166-178），这四处是漏网。
- **证据**: `var bean = jsonDecode(json); ... return LibraryItemsBean.fromJson(bean);` 无任何异常防护；对照 sp_utils.dart:108 的 `catch (_)` 防御写法。
- **建议修法**: 四处补齐与 `getLastAllLibraries` 相同的 try/catch + 损坏即 `remove` 返回 null 模式。
- **工作量**: 小

---

## P1 — 功能 BUG（必修）

### [P1] [home] WebDAV 启动续播与 ABS 预载互斥存在 check-then-act 竞态
- **锚点**: `lib/business/home/home/home.dart:69-87`；`lib/main.dart:188`
- **问题**: main() 里 `unawaited(Future.microtask(_prepareWebDavOnLaunch))` 异步恢复 WebDAV 续播队列；Home.initState 里 `_preloadPausedQueueFromFirstLibraryItem` 用「当前队列 tag 是否为 WebDAV 源」判断是否跳过（home.dart:71-74），但这是启动时的一次性快照检查——若检查发生在 WebDAV 队列尚未 set 进 player 之前（两个异步任务交错），ABS 预载会继续执行 `player.setAudioSource`（player_utils.dart:161），把随后/先前的 WebDAV 续播队列覆盖掉，表现为「冷启动后点悬浮播放键放的是 ABS 的书而非上次 WebDAV 在听的书」。
- **证据**: 两处均为 unawaited 异步，无共享 generation/版本号或互斥锁；守卫条件只看瞬时 `player.sequenceState`。
- **建议修法**: 引入启动序互斥（如 `WebDavPlayback.resumeInFlight` 标志：Home 预载前 await 该标志结束再检查，或统一由 main 启动序串行调度两条恢复路径）。
- **工作量**: 中

### [P1] [media_detail] 双 eventBus 监听泄漏，`__playStatusSubscription` 从未赋值
- **锚点**: `lib/business/media_detail/media_detail.dart:74-88`（两个未保存的 listen）、`:96`（dispose 只 cancel 了从未赋值的 `__playStatusSubscription`）
- **问题**: `eventBus.on<PlayStatusEvent>().listen(...)` 与 `eventBus.on<PlayPositionEvent>().listen(...)` 的订阅均未存入变量、dispose 时无法取消；`__playStatusSubscription?.cancel()` 取消的是永远为 null 的变量。每次进出 MediaDetail 泄漏两个永久监听者，PlayPositionEvent 每秒触发泄漏对象里的 setState 守卫判断（mounted 后为 false 但闭包和对象常驻），反复进出详情页持续累积。
- **证据**: `StreamSubscription? __playStatusSubscription;`（line 43）全文件仅在 dispose 引用，无赋值点；两个 listen 返回值被丢弃。
- **建议修法**: 仿照 player.dart:53-72 的 `_errorSub` 模式，两个订阅存字段、dispose 统一 cancel。
- **工作量**: 小

### [P1] [home_floating_button_view] eventBus 监听泄漏（订阅未保存、dispose 未取消）
- **锚点**: `lib/business/home/home/home_floating_button_view.dart:30-36`（listen 返回值丢弃）、`:54-58`（dispose 未取消任何订阅）
- **问题**: `eventBus.on<PlayStatusEvent>().listen(...)` 未保存订阅，dispose() 只移除了 WidgetsBindingObserver。Home 每次重建该 FAB 都新增一个永久监听者（事件每次播放状态变化都驱动已卸载 widget 的 mounted 判断与闭包链），长会话下持续累积。
- **证据**: 对比同目录 home_user.dart 等均有 `StreamSubscription` 字段 + dispose cancel；此文件唯一遗漏点。
- **建议修法**: 存入 `StreamSubscription` 字段，dispose 时 cancel。
- **工作量**: 小

---

## P2 — 性能/体验问题（建议修）

### [P2] [audiobook_api] syncLibraryItemPlayDuration 的 timeListened 恒为 0
- **锚点**: `lib/business/audiobook_api/AudiobookshelfApi.dart:339`（`var timeListened = 0;` 注释自认「可以根据实际情况计算」）
- **问题**: ABS 服务端 `/session/:id/sync` 的 timeListened 永远上报 0，服务端收听时长统计、阅读报告全部失真（用户在 App 内听 1 小时，服务端记 0）。
- **证据**: 该值从未累加；currentTime 有值而 timeListened 写死 0。
- **建议修法**: 用「本次同步间隔 × 播放状态」增量累加（配合 lastSyncSecond 已有节流字段）。
- **工作量**: 小

### [P2] [audiobook_api] API 层零 try/catch，网络异常直接外抛
- **锚点**: `AudiobookshelfApi.dart` 全文件（37-394 无一处 try/catch）；无防护调用方示例 `home.dart:59`、`home_main.dart:153/173`、`home_user.dart:91`
- **问题**: GetConnect 在连接失败/超时等场景抛异常，`myLibraryItems()`、`allLibrary()`、`userCollectionsList()` 等被 initState 里的 unawaited async 调用（如 home.dart:29 `initHistoryCache()`），异常变成未处理的 zone 错误，下拉刷新的 `_refreshController.finishRefresh()` 可能永远不执行（home_main.dart:157/177 仅处理 null 返回，不处理 throw），刷新指示器卡住。
- **证据**: home_main.dart:86-93 onRefresh 无 try/catch 包裹 netLoadLibraries；AudiobookshelfApi 各方法均未捕获传输层异常。
- **建议修法**: GetConnect 基类统一 try/catch 返回 null + 日志，或在关键调用方补 catch 并保证 finishRefresh/finishLoad 必达。
- **工作量**: 中

### [P2] [login] 登录成功未清除登录页，返回键可回退到登录页
- **锚点**: `lib/business/login/login.dart:59`（`Get.to(Home());`）
- **问题**: 登录成功后 Login 仍在路由栈底，Home 页侧滑返回会退回登录页（且此时 `SPUtils.userAuthInfoBean != null` 会再触发 `_autoAuthorizeIfNeeded` 的自动授权流程，来回横跳）。对照 `_autoAuthorizeIfNeeded` 用的是 `Get.off(() => Home())`（line 110）。
- **证据**: 两处跳转方式不一致；Home 页返回手势在 iOS 默认开启。
- **建议修法**: 改为 `Get.off(() => Home())`。
- **工作量**: 小

### [P2] [home] initHistoryCache await 后 setState 无 mounted 检查
- **锚点**: `lib/business/home/home/home.dart:56-66`（line 63 `setState(() {})` 在 `await myLibraryItems()` 之后、无 mounted 判断）
- **问题**: 用户在请求返回前切走（Home 被销毁）时触发 `setState() called after dispose()` 断言（debug 崩、release 报错刷屏）。对照同文件 `_preloadPausedQueueFromFirstLibraryItem` 与 home_user.dart 均有 `if (!mounted) return;` 防护。
- **证据**: line 59 await 之后直接 line 63 setState。
- **建议修法**: await 后补 `if (!mounted) return;`。
- **工作量**: 小

### [P2] [home] 底部 Tab 切换销毁重建两个子页，状态/滚动位置丢失
- **锚点**: `lib/business/home/home/home.dart:36`（`(_bottomNavIndex == 0) ? HomeMain() : HomeUser()`）
- **问题**: 三元表达式切换导致每次切 Tab 都销毁重建 HomeMain/HomeUser（State 全丢）：书单滚动位置归零、`_loadCollections` 重新请求、EasyRefreshController 重建，Tab 往返明显卡顿与重复网络请求。
- **证据**: 无 IndexedStack/Offstage 保活；HomeUser initState 每次都跑 `_loadCollections`。
- **建议修法**: 用 `IndexedStack` 保活两个子页（配合各自的 AppLifecycle resumed 刷新已有逻辑）。
- **工作量**: 小

### [P2] [UI/深色模式] 非 webdav 模块大面积硬编码浅色，深色模式下观感破碎
- **锚点**: `home_main.dart:60`（`Color(0xFFF6F7FB)` 页底）与 `:111`（白卡）、`home_user.dart:124`（渐变终点 `Colors.white`）、`media_detail.dart:105-110`（0xFFF6F7FB + 白 AppBar）、`about.dart:29/61/69`（白卡 + 0xFFF8F8F8 底）、`loading_center_dialog.dart:23`（`color: Colors.white`）、`home_main_media_item_view.dart:22`（白卡）、`home_user_history_item_view.dart:38`、`home_user_collections_view.dart:33` 等
- **问题**: AppTheme 已实现全局深色切换（app_theme.dart:75-89），但 ABS 侧页面（home_main/home_user/media_detail/login 子组件/about/loading dialog）几乎全部硬编码白底/浅色，切深色后这些页面仍是白底刺眼、文字对比度错误（如 about.dart:41/57 用 black54/black45 文字叠在硬编码白底上倒是「能用」，但页面之间深浅跳变割裂）。
- **证据**: 上述行均为字面量颜色而非 `Theme.of(context).colorScheme.*` / `AppUi.*`（webdav 侧已有完整的 AppUi.textPrimary/fillColor 深色适配体系可复用）。
- **建议修法**: 统一改用 colorScheme.surface/onSurface 与 AppUi 工具（webdav_ui.dart 提供且已适配深色）。
- **工作量**: 中

### [P2] [home_user] 收藏集请求使用硬编码外部服务器 libraryId 兜底
- **锚点**: `lib/business/home/home_user/home_user.dart:31`（`_fallbackLibraryId = "26f127a9-c46e-499f-8bca-949c36baa607"`）、`:90`、`:147`
- **问题**: `_userAuthInfo?.userDefaultLibraryId` 为空时（token 内无默认库、或 userAuthorize 数据缺失）请求一个写死的服务器专属 UUID——换任何 ABS 服务器都会 404，收藏集永远空且 `showError: false` 静默失败，用户无从排查。
- **证据**: UUID 字面量；失败路径不提示（initState 调用 `showError: false`）。
- **建议修法**: 无默认库时改为取 `allLibrary()` 首个库或直接显示空态提示，删除硬编码 UUID。
- **工作量**: 小

### [P2] [media_detail] 章节定位按「章节序号=文件序号」求和，与既定口径冲突
- **锚点**: `lib/business/media_detail/media_detail.dart:262-266`（对前 chapterIndex 个 audioFiles 求和当作章节起点）vs `lib/business/utils/player_utils.dart:59-62` 注释明确「must not use Media.chapters start times, which can differ from file boundaries」
- **问题**: 选择章节播放时假设第 N 章对应第 N 个文件，一旦服务器侧章节划分与文件边界不一致（合并文件多章节、或一章跨多文件的常见情况），跳章节会落到错误位置；且未使用 `media.chapters[i].start` 这个服务器权威值。
- **证据**: `_playChapter` 求和循环用 `files?.elementAt(i).duration`，而 chapter bean 自带 start 字段未被使用。
- **建议修法**: 优先用 `chapter.start` 换算（start → 所在文件 index + 文件内偏移），文件求和仅作兜底。
- **工作量**: 中

### [P2] [audiobook_api] getMediaFileURL 把访问令牌放进 URL 查询串
- **锚点**: `AudiobookshelfApi.dart:386`（`...?token=${SPUtils.getAbsToken()}`）
- **问题**: 令牌随 URL 进入服务器 access log、代理日志、系统播放器缓存元数据，属于凭据暴露面（ABS 官方对 /api/items/*/file 支持 token query，但更安全的做法是 Authorization header 或短期 token）。
- **证据**: 全部音频流 URL 均拼接长效用户 token。
- **建议修法**: 评估改用请求头注入的本地代理（如已缓存路径）或服务端短期 token；至少避免记入日志。
- **工作量**: 大

### [P2] [home_main] ValueNotifier 未 dispose
- **锚点**: `lib/business/home/home_main/home_main.dart:26`（`final valueListenable = ValueNotifier<String?>(null);`），`dispose()`（:188-193）只处理 observer 与 refreshController
- **问题**: ValueNotifier 泄漏；HomeMain 被销毁重建（切 Tab）时旧 notifier 连同 HomeMainLibraryFilterView 的监听链一起滞留。
- **证据**: dispose 列表无 valueListenable。
- **建议修法**: dispose 补 `valueListenable.dispose()`（若采纳 IndexedStack 保活则顺带解决）。
- **工作量**: 小

---

## P3 — 清理/优化（可选）

### [P3] [pubspec] 未使用依赖：socket_io_client、google_fonts、url_launcher、mime、http_parser
- **锚点**: `pubspec.yaml:44-48,59,64-65`（socket_io_client ^3.1.4、google_fonts ^8.0.2、url_launcher ^6.3.2、mime ^2.0.0、http_parser ^4.1.2）
- **证据**: lib/ 内全文 grep 引用数为 0（simple_html_css/xml/marquee/dropdown 等其余依赖均有引用）。
- **建议修法**: 确认非传递必需后从 dependencies 移除，缩小包体与攻击面。
- **工作量**: 小

### [P3] [utils] cahce_utils.dart 文件名与 prefs 键拼写错误
- **锚点**: `lib/business/utils/cahce_utils.dart`（文件名 cahce→cache）；prefs 键 `"cache_libraies"`/`"cache_my_libraies"`（libraies→libraries，cahce_utils.dart:28/46）
- **问题**: 拼写错误但内部自洽，改名需带数据迁移，属卫生问题。
- **建议修法**: 低优先级统一改名 + 读旧键迁移；或保持现状仅记录。
- **工作量**: 小（含迁移则中）

### [P3] [home_main] onRefresh else 分支连续两次 finishRefresh()
- **锚点**: `home_main.dart:90-93`（else 分支 `finishRefresh(); finishRefresh();` 重复两行）
- **证据**: 明显的复制粘贴残留。
- **建议修法**: 删一行。
- **工作量**: 小

### [P3] [media_detail] build 中给成员变量赋值；buttonloading 死状态
- **锚点**: `media_detail.dart:102-103`（`media = ...; meta = ...` 在 build 内）、`:38`+`:252/258`（buttonloading 置位后从不复位、build 从不读取）
- **建议修法**: media/meta 改 getter；删除 buttonloading 或接入 UI。
- **工作量**: 小

### [P3] [home_user_history_item_view] getProgressWidth 死代码且公式无意义
- **锚点**: `home_user_history_item_view.dart:70-75`（duration ÷ size × 宽度，秒除以字节；无任何调用方）
- **建议修法**: 删除。
- **工作量**: 小

### [P3] [player_bookmark_sheet] 书签 label 硬编码中文「集/分/秒」
- **锚点**: `player_bookmark_sheet.dart:48`（`'${now.fileIndex + 1}集 ${minutes}分${seconds}秒'`）
- **问题**: 英文界面下书签名仍是中文格式；i18n 体系其余部分完整。
- **建议修法**: 拆成带 namedArgs 的 i18n key（zh/en 双语补齐）。
- **工作量**: 小

### [P3] [main] SharedPreferences 实例重复获取
- **锚点**: `main.dart:94-95`（`SPUtils.prefs = await SharedPreferences.getInstance(); CacheUtils.prefs = await SharedPreferences.getInstance();`）
- **建议修法**: 第二处直接 `CacheUtils.prefs = SPUtils.prefs;`（getInstance 有缓存但仍省一次调用与两行噪音）。
- **工作量**: 小

### [P3] [audiobook_api] libraryDetail() 无状态校验且无调用方（死代码）
- **锚点**: `AudiobookshelfApi.dart:63-67`（不判 code、不判 body null，`LibraryDetail.fromJson(resp.body)` 失败响应直接崩；全仓库无调用点）
- **建议修法**: 删除或补齐与 libraryItemDetail 相同的判空。
- **工作量**: 小

### [P3] [login] dispose() 中持久化输入的副作用
- **锚点**: `login.dart:158-166`（dispose 里 saveServerScheme/saveServerAddress/saveUserName）；`login.dart:38-41`（netlogin 失败路径也已把半截配置写盘）
- **问题**: 表单草稿在页面销毁时落盘（可视为特性），但 netlogin 在登录失败时也持久化了 server/username——用户取消/失败的操作污染了已存配置。
- **建议修法**: 失败路径回滚或仅在成功后持久化。
- **工作量**: 小

### [P3] [string_utils] htmlToPlainText 不解码 HTML 实体
- **锚点**: `string_utils.dart:2-9`（仅去标签与空白，`&amp;` `&#39;` 等原样输出）
- **建议修法**: 补实体解码或换用已引入的 simple_html_css 渲染路径。
- **工作量**: 小

### [P3] [events] PlayStatusEvent 反向依赖 widgets 层枚举
- **锚点**: `play_status_event.dart:2`（`import '../widgets/animated_play_button.dart';` 取 PlayButtonState）
- **问题**: 事件层依赖 UI 层，PlayButtonState 语义上是播放状态模型。
- **建议修法**: 枚举上移到 events 或独立模型文件。
- **工作量**: 小

### [P3] [home_user_profile_card] 首字母截断可能劈开代理对
- **锚点**: `home_user_profile_card.dart:40`（`username.substring(0, 1)`）
- **问题**: 用户名为 emoji 或增补平面字符时截出半个码元，渲染豆腐块。
- **建议修法**: 用 `characters` 包按字素截取。
- **工作量**: 小

### [P3] [toast] showInfo 用 onSecondary 当背景色
- **锚点**: `toast_utils.dart:41-49`（语义错位：onSecondary 常为深色容器色，白色文字可能对比度不足）
- **建议修法**: 改用 `secondaryContainer/onSecondaryContainer` 或 surface 变体。
- **工作量**: 小

### [P3] [loading_center_dialog] 硬编码白色 + 根导航栈顶 pop 的脆弱性
- **锚点**: `loading_center_dialog.dart:23`（Colors.white）、`:59-63`（run 结束 pop rootNavigator 栈顶——若 future 期间又有别的根路由入栈，会误弹后入者）
- **建议修法**: Dialog Material 色改 colorScheme.surface；pop 改为持有 dialog route 引用精确 pop。
- **工作量**: 小

### [P3] [CI/构建] 确认项（已知警告未再现）
- **锚点**: `.github/workflows/ios_build.yml:17/45/56/92`（actions/checkout@v4、upload-artifact@v4）、`:19` setup-java@v4、`:24/58` subosito/flutter-action@v2
- **结论**: **未发现已弃用的 action 版本**（均为当前主版本），此前记录的「actions 版本弃用警告」按当前文件状态确认已消除；`dependency_overrides: dio 5.9.2`（pubspec.yaml:75-76）有注释说明是 flutter_awesome_logger 4.1.0 的临时锁——升级该库后需解除，作为 P3 跟踪项。`analysis_options.yaml` 已 exclude build/android/ios，正常。
- **工作量**: 小（跟踪项）

### [P3] [i18n] 疑似未使用 key（低置信度）
- **说明**: 双语文件 469 key 全对齐、无空值；代码字面量引用 417 个 key 全部存在；差额 ~52 个 key 中部分被动态 `.tr()` 引用（如 `AppTheme.presets` 的 `settings.theme_*` 经 `option.key.tr()` 引用、app_appearance_sheets.dart:134），实际未使用量更小。无需处理，仅记录。
- **工作量**: —

---

## i18n 检查脚本实际结果（脚本：C:\Users\Administrator\AppData\Local\Temp\deveco\i18n_check.ps1，只读检查，未改动项目）

```
zh keys: 469  en keys: 469
--- only in zh-CN (0) ---
--- only in en-US (0) ---
--- empty values in zh-CN (0) ---
--- empty values in en-US (0) ---
```

代码引用复核（本次新增执行）：lib/ 内 `.tr()` 字面量共 **417** 个 key，**全部存在于 zh-CN.json**，缺失 0。i18n 层面无问题。

---

## 总览统计表

| 级别 | main | player | home(含 home_main/home_user) | media_detail | audiobook_api | utils | widgets | login | pubspec/CI | i18n | 合计 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| P0 | 0 | 0 | 1* | 0 | 0 | 1 | 0 | 0 | 0 | 0 | **2 项条目（P0 实为 1 个问题，跨 utils/home 计 1）** |
| P1 | 0 | 0 | 2 | 1 | 0 | 0 | 0 | 0 | 0 | 0 | **3** |
| P2 | 0 | 0 | 3 | 2 | 3 | 0 | 0 | 1 | 0 | 0 | **9** |
| P3 | 1 | 1 | 2 | 1 | 1 | 2 | 2 | 1 | 1 | 1（记录项） | **13** |

> 注：P0 计 1 个问题（缓存 JSON 防御缺失，锚点跨 cahce_utils 与 sp_utils/home 调用链）。合计：P0=1、P1=3、P2=9、P3=13，**共 26 项**。

## Top-10 建议修复顺序

1. **P0 缓存 JSON 无防御解析**（cahce_utils.dart 三处 + sp_utils.getSelectedLibrary）— 启动崩溃风险，小工作量，最先修
2. **P1 WebDAV 续播 vs ABS 预载竞态**（home.dart:69-87）— 核心续播体验，与 webdav 实施代理的恢复链路改造协调后修
3. **P1 media_detail 双 eventBus 监听泄漏**（media_detail.dart:74-88/96）— 小工作量高频泄漏
4. **P1 home_floating_button_view 监听泄漏**（home_floating_button_view.dart:30）— 同上，顺手修
5. **P2 API 层零 try/catch + 刷新指示器卡死**（AudiobookshelfApi.dart 全文件、home_main.dart onRefresh）— 网络异常体验兜底
6. **P2 登录成功 Get.to 未清栈**（login.dart:59）— 一行改动
7. **P2 timeListened 恒 0**（AudiobookshelfApi.dart:339）— 服务端统计失真
8. **P2 章节定位口径冲突**（media_detail.dart:262-266）— 用 chapter.start 替代文件序号求和
9. **P2 底部 Tab 销毁重建 + ValueNotifier 泄漏**（home.dart:36、home_main.dart:26）— IndexedStack 一并解决
10. **P2 深色模式硬编码浅色成片**（home_main/home_user/media_detail/about 等）— 复用 AppUi 体系批量替换

## webdav 待复核清单（该目录正被实施代理并行修改，以下为本次顺带观察，均需实施完成后复核）

- `webdav_playback.dart` — T005-T008 崩溃防御已完成勾选（PlayerException 分支、索引 clamp）；resume 链路与 Home ABS 预载的互斥（P1-1）涉及此文件，需协同复核
- `webdav_config_page.dart` — 6 个 TextEditingController dispose 已确认完整（:49-55）；T009 起将拆分为根页+子页（webdav_settings_*_page.dart 新文件），拆分后需复测 prefs 键不变（FR-007）
- `webdav_library_page.dart` — `_playingTicker` Timer.periodic 创建/取消/dispose 三点齐全（:99/145-148/158-161）；T015-T021 书架改造（继续收听行/角标/筛选抽屉/分节）涉及大改，改完重扫
- `webdav_ui.dart` — 迷你播放条 eventBus 双订阅（:813-814）、AnimationController（:739）生命周期需在改造后复核
- `webdav_book_detail_page.dart` / `webdav_folder_browse_page.dart` / `webdav_cache_manage_page.dart` — 订阅均存字段，待复核 dispose 完整性
- `webdav_sleep_timer.dart` — `_ticker`/`_indexSub` 取消链完整（:50/86-88/111），待复核
- `webdav_home_gate.dart` / `webdav_store.dart` / `webdav_cache_manager.dart` — 属实施代理主战场（书架/设置页/播放防御），本轮不展开，实施完成后专项复扫
- `webdav_history_page.dart:56`、`webdav_match_sheet.dart:106`、`webdav_store.dart:121-355` 多处 `catch (_)` — 部分有注释说明、部分无日志，待复核时统一评估

## 测试盲区清单（test/ 覆盖缺口）

已覆盖：`test/webdav/` 16 文件（store/parse/skip/resume/cache/sort/sleep 等）+ `test/utils/sp_utils_secure_test.dart`（SPUtils+SecureStore）+ `test/widget_test.dart`（webdav AppUi 冒烟）。

**盲区（无任何测试）**：
1. `lib/business/player/` 全部 9 文件 — 倍速 sheet、循环切换、书签增删跳转、队列点击/定位、skip sheet 的 clamp 边界（player_skip_sheet.dart:71 `_minSeconds/_maxSeconds` 纯逻辑可单测）
2. `lib/business/home/` 全部 12 文件 — Home Tab 切换、HomeUser 刷新/登出、HomeMain 缓存恢复（P0 修复后应补损坏 JSON 回归用例）
3. `lib/business/audiobook_api/AudiobookshelfApi.dart` — syncLibraryItemPlayDuration 节流逻辑（lastSyncSecond/lastFileIno 静态状态机）完全无测试，修复 timeListened 时应补
4. `lib/business/utils/player_utils.dart` — audioFileIndexForPlaybackSeconds / cumulativeDurationSecondsBeforeFileIndex 是纯函数，最易测却零覆盖（章节定位 P2 修复的回归基础）
5. `lib/business/media_detail/` 15 文件 — 章节选择、播放状态联动无测试
6. `lib/business/login/` — 自动授权、输入恢复无测试
7. `lib/business/collects/`、`lib/business/media_match/`、`lib/business/ximalaya_api/` — 零覆盖
8. `lib/main.dart` 启动序 — positionStream tick 的跳过/落盘/广播分支、_intentsChannel 处理器无测试（集成测试范畴，可后置）
9. i18n 对齐已由脚本验证（469/469、417 代码 key 全存在），建议把该检查固化为 CI 步骤防回归

## 覆盖范围声明

- **已深扫**: main.dart、player/ 全部 9 文件、home/ 全部 12 文件、utils/ 全部 13 文件、widgets/ 全部 10 文件、audiobook_api/AudiobookshelfApi.dart、events/ 3 文件、login.dart、media_detail/media_detail.dart、pubspec/analysis_options/CI workflow、spec/ 交叉核对、i18n 双语+代码引用
- **已浅扫**: media_detail/ 其余子视图（仅资源生命周期与颜色硬编码抽查）、login/ 子组件（表单卡传参式拆分，风险低）、about.dart、XimalayaApi（由 media_match 使用，GetConnect 同款无 catch 模式，归入 P2-2 一并处理）
- **未覆盖（明确标注）**: `lib/business/webdav/` 全目录（并行修改中，仅做资源生命周期抽查供待复核清单）、`lib/business/collects/` 与 `lib/business/media_match/` 的逐行审计（无 webdav 依赖但优先级低于指定重点，仅做了 grep 横切扫描：collect_manage_page nameController、media_match_detail 9 个 TextEditingController 的 dispose 模式与其它文件一致，未发现横切面异常）、audiobook_api/beans 的 freezed 生成文件（生成物不审计）、android/ios 原生工程
- 横切 grep 全量执行过：Timer/StreamSubscription/TextEditingController/AnimationController/unawaited/catch (_)/eventBus.on 全部登记入上文或待复核清单
