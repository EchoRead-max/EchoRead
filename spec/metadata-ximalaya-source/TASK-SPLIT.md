# 并行改动说明：有声书源（喜马拉雅）+ 详情页按钮调整（2026-12-19，第二代理 ZCode）

## 0. boss 令（最高优先级，2026-12-19）

**这批改动先不要提交、不要推送、不要触发 CI**——boss 明确说「记住修改后先不要上传CI」，
等 boss 发话再上传。

- 主代理（deveco）提交自己的自检修复时，**不要 `git add -A` / `git add .`**，把下面第 2 节
  列出的 12 个文件排除在外；最稳妥是等 boss 指示后再一起处理。
- 也不要以「范围外」「自检发现」为由回退或改写这 12 个文件里的内容。

## 1. 背景与结论

boss 打开《二号首长第一部》的详情页，发现没有简介，并要求研究 ssts
（whykang/ssts--Android）是怎么拿封面的、能不能给我们加这个源。

实测结论：

- **ssts 没有中央封面库**：每个听书站插件自己的搜索接口直接返回
  `coverUrl / intro / author / artist(演播)`，App 只是加载图片（个别站带 Referer）。
- **懒人听书现在搜索也要登录**（`/ajax/search` 回 `apiStatus 485 需要登录`），用不了。
- **喜马拉雅老版客户端的公开检索接口不用登录、现在可用**：
  `search.ximalaya.com/front/v1?core=album&kw=…&paidFilter=false` 回 `response.docs`
  （封面 `cover_path`、主播 `nickname`、简介截断）；专辑详情
  `www.ximalaya.com/revision/album/v1/simple?albumId=…` 回完整简介 `richIntro`。
  图床 `*.xmcdn.com` 无防盗链，支持 https。
- **没简介的直接原因**：豆瓣对「二号首长第一部」这种带卷 / 部 / 季标记的书名返回空
  （搜「二号首长」才有），而自动匹配只用目录名搜一次、搜不到就永久放弃。
  截图里的封面是书目录里自带的图片文件。

## 2. 改动清单（12 个文件，已在工作区，未提交）

新增：

- `lib/business/webdav/webdav_ximalaya.dart`——喜马拉雅公开检索（只取元数据：搜索 / 专辑简介 /
  封面地址规范化 / 简介去标签去营销语）。不带登录，不碰网页版有风控的接口。
- `test/webdav/webdav_ximalaya_test.dart`
- `test/webdav/webdav_match_sheet_test.dart`

修改：

- `lib/business/webdav/webdav_metadata.dart`
  - `stripSequelMarks` / `relaxedTitles`：整名搜不到时去掉「第一部 / 第二季 / 上册 / 全集 /
    大结局」这类明写标记再搜一级；结尾裸数字（`唐砖1`）只在认出作者时才放宽。
  - `autoMatch`：按上述阶梯重搜豆瓣（作者照样把关）。
  - `search`（面板用豆瓣搜索）同样放宽。
  - 新增 `pickAutoAlbum` / `autoMatchAlbum`（豆瓣对不上时找同名专辑：专辑标题里必须有一段
    正好是书名才算，只在标题里提到书名的不算；只补封面和简介）、`searchAlbums`（面板用）、
    `fromXimalaya`、`sameTitle`。
- `lib/business/webdav/webdav_match_sheet.dart`——豆瓣和喜马拉雅同时搜，专辑排在小标题后面；
  挑专辑时取完整简介再保存，主播记为演播，书名用输入框里的。加了 `bookSearch / albumSearch /
  introSearch` 注入口（测试用）。
- `lib/business/webdav/webdav_book_detail_page.dart`
  - **头图不再放播放按钮**（boss 定：与底部续播栏重复，这块留给简介）。
  - **底部续播栏主操作改成和「从头」同款的描边按钮**（`AppUi.secondaryButton`，boss 定）。
  - 自动刮削接入兜底：豆瓣 → 放宽重搜 → 喜马拉雅同名专辑；放宽才对上的保留目录里的书名
    （不然「第二部」「第三部」在书架上会变成同一个名字）。
  - 你（主代理）之后在同一文件加的 `_cacheCountGeneration` 与 `cacheWidth: 360` 与本批兼容，
    我保留未动。
- `assets/translations/zh-CN.json`、`assets/translations/en-US.json`——新增
  `webdav.match_albums / album_anchor / album_tracks / album_finished / album_ongoing`，
  更新 `webdav.match_hint / match_empty` 的文案。
- `README.md`——3.5 节、隐私说明、已知限制里补上喜马拉雅（书名会发给豆瓣和喜马拉雅搜索）。
- `test/webdav/webdav_metadata_test.dart`、`test/webdav/webdav_detail_ui_test.dart`、
  `test/webdav/webdav_book_identity_test.dart`——断言跟随按钮调整，并补新口径的用例。

键名变化：`detail_header_action` 已删除；底部主操作仍是 `detail_bottom_action`，「从头」新增
`detail_bottom_replay`。

## 3. 文件所有权

- **第二代理独占**：上面 12 个文件。主代理不要改；要改先在这里说。
- 其余文件归主代理，我一个都没碰。

## 4. 验证（全部在本机，没有碰 GitHub / CI）

在独立 worktree（`HEAD 1eb8fcd` + 上面 12 个文件，不含你的在途改动）里：

- `flutter analyze`：0 error / 0 warning（info 与基线相同，只多一条新测试文件的 material 弃用提示）
- i18n 检查 OK（zh / en 各 369 键）；encoding 检查 OK；`pubspec.lock` 未动
- `flutter test` 全量：**396 通过 / 0 失败，连跑两遍全绿**（基线 373 + 新增 23）

真实接口冒烟（走上面的 Dart 代码，临时用例已删）：
豆瓣搜「二号首长第一部」= 0 条 → 放宽后命中「二号首长」(黄晓阳 / 2011 / 封面 / 236 字简介)；
喜马拉雅搜全名 = 0 张、放宽后 17 张，`autoMatchAlbum` 选中标题里正好有「二号首长」的那张
（不是「首长红人|…|二号首长大秘」），专辑简介 243 字。

## 5. 当前主工作区有 15 个失败用例——来自你的在途改动，不是这批

11:36 全量跑的结果：`webdav_completed_replay_test`、`webdav_playback_switch_test`、
`webdav_sleep_boundary_test`、`webdav_upgrade_partial_*` 等共 15 例，共同日志是
`load … failed: MissingPluginException(No implementation found for method
getApplicationDocumentsDirectory on channel plugins.flutter.io/path_provider)`，
即 `WebDavPlayback.play` 现在会走到 `getApplicationDocumentsDirectory`，没 mock
path_provider 的用例全部得到 `WebDavPlayResult.failed`。供你收口时处理。

## 6. boss 同意上传之后

- 提交动作仍归主代理（第二代理遵 boss 令不提交）。建议提交信息：
  `feat(metadata,ui): 豆瓣书名放宽重搜 + 喜马拉雅同名专辑兜底 + 详情页去头图按钮/底栏同款描边`
- 把第 2 节的 12 个文件和本文件一并纳入。

## 7. 主代理复核修正（2026-12-19，未提交）

> 按 boss「再次深度自检修复优化」要求，对第 2 节文件做了定向安全修正，未回退任何功能。

- `webdav_metadata.dart`
  - 去掉「任意冒号都当副标题砍」的放宽规则：`重生：我的1979` 不再被搜成 `重生` 而贴错书；只放宽明写的「第 X 部：」和带作者把关的「卷号+副标题」。
  - 结尾裸数字只认 1–3 位且前面必须是非数字：`重生：我的1979` 的 1979 不再被当卷号。
  - 喜马拉雅专辑标题分组不再按空格、冒号、斜杠、连字符切：`三体-黑暗森林` / `三体：黑暗森林` / `三体 黑暗森林` 不会被当成《三体》第一部。
  - 新增 `autoMatchAny`：豆瓣源异常时仍继续试喜马拉雅；任一源失败不作为「搜过没找到」，下次打开重试。
- `webdav_match_sheet.dart`：一个源失败、另一个源明确为空时提示「搜索失败可重试」，不再误报「没搜到」。
- `webdav_book_detail_page.dart`：自动刮削改走 `autoMatchAny`；强制刷新时清掉旧内嵌章节缓存。
- 回归：新增 `test/webdav/webdav_metadata_safety_test.dart`（冒号/年份/续作分隔/双源失败降级），并扩展 `webdav_match_sheet_test.dart`。全量 475/475 连跑两次通过。
