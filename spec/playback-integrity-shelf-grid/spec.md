# Feature Specification: 播放完整性、多书库隔离与书架 3 列改造

**Created**: 2026-12-18  
**Status**: Draft  
**Input**: 用户反馈的 4 个体验问题（播放页封面、自动下一集无声、切书后无法播放、书架 3 列且移除书格播放键）+ 只读审计的 P1 项（1-13）+ 20 轮深度自检要求。审计包 SHA-256 `fdd1da2e…ab9d90` 已与当前源码核对。

## Overview

本轮集中修复**播放正确性、缓存完整性、多书库隔离、配置事务与睡眠边界**，并把书架从纵向书行改回 **3 列书格**、移除每本书后的播放按钮。所有修改必须保留 HTTP、Android、英文、五 Tab、继续收听、置顶、分类分节、筛选、缓存、统计、书签、睡眠定时等既有功能；不新增或迁移持久化键；完成后做最多 20 轮深度自检，收敛后推送 `origin/main` 并由 CI 生成 APK 与未签名 IPA（不创建 Release）。

## User Scenarios & Testing *(mandatory)*

### User Story 1 - 播放页显示当前书的封面 (Priority: P1)

用户打开播放页时，应看到与书架一致的当前书封面（自定义封面 → 刮削封面 → 书目录封面 → 占位封面），而不是空白占位或上一本书的封面；切书、自动切集、重启恢复后封面都应正确更新。

**Why this priority**: 封面是播放页最主要的视觉信息，错图/无图会让用户误以为播放了错书。

**Independent Test**: 分别用有自定义封面、刮削封面、目录封面、无封面的书进入播放页，确认封面与书架一致；切书后确认封面立即更新；离线时使用本地已缓存封面。

**Acceptance Scenarios**:

1. **Given** 书架显示某书封面，**When** 用户进入播放页，**Then** 播放页显示同一张封面。
2. **Given** 播放 A 书时切换到 B 书，**When** 播放页刷新，**Then** 封面变为 B 书，不残留 A 书封面。
3. **Given** 封面已缓存在本地，**When** 离线打开播放页，**Then** 仍显示本地封面。
4. **Given** 书没有任何封面，**When** 打开播放页，**Then** 显示与书架一致的占位封面，不显示空白。

---

### User Story 2 - 自动播放下一集必须可靠出声 (Priority: P1)

当前集播完自动进入下一集时，进度条继续走但可能没有声音；用户手动拖回进度条后声音恢复。修复后自动切集应像手动选集一样可靠出声，不出现“假播放”。

**Why this priority**: 自动连播是有声书的核心场景，无声的“假播放”会让用户整段漏听。

**Independent Test**: 播放多集音频，等待自动切到下一集，确认有新声音、进度与集号正确；对服务器返回异常 Range/长度/版本变化时，应用应明确失败并可重试，而不是静默无声。

**Acceptance Scenarios**:

1. **Given** 当前集播放到结尾，**When** 自动切到下一集，**Then** 下一集正常出声，进度从 0 开始。
2. **Given** 服务器返回的 206 范围/长度与实际数据不一致，**When** 播放器请求该窗口，**Then** 立即中止并报播放源错误，不把错误数据当音频。
3. **Given** 服务器文件在播放期间被替换，**When** 下一窗口请求返回新版本，**Then** 中止旧音频源并重新加载，不拼接两个版本。
4. **Given** 服务器不支持 Range 且用户从很大偏移开始，**When** 无法高效定位，**Then** 明确提示并避免无上限从文件头下载。

---

### User Story 3 - 播放中切换书籍必须可靠 (Priority: P1)

用户在一本书播放中直接选择另一本书播放时，新书必须能正常开始，不需要完全退出 App。旧的加载、旧队列和旧音频源必须被彻底停止/取代。

**Why this priority**: 切书失败会让整个播放功能不可用，是最严重的可用性问题。

**Independent Test**: 播放 A 书后立即点 B 书、再点 C 书，确认每次都能播放最后选择的书；快速连续切书不出现永久“加载中”；切书后暂停/播放/切集正常。

**Acceptance Scenarios**:

1. **Given** A 书正在播放，**When** 用户点 B 书播放，**Then** B 书开始播放，A 书停止。
2. **Given** A 书正在加载中，**When** 用户点 B 书，**Then** A 的加载被取消/作废，B 正常加载。
3. **Given** 用户连续快速切 A→B→C，**When** 加载完成，**Then** 最终播放 C，B/A 的迟到结果不得覆盖。
4. **Given** 切书后播放启动失败，**When** 用户再次点播放，**Then** 可重试，不要求重启 App。

---

### User Story 4 - 书架 3 列书格且移除书格播放键 (Priority: P1)

书架改为每行 3 本书的 3:4 封面书格，书名与作者/状态显示在封面下方；每本书后不再有单独播放按钮。顶部「继续收听」卡片保留快速续播圆钮。置顶、分类分节、筛选、搜索、缓存角标、播放中标识、长按菜单全部保留。

**Why this priority**: 用户明确要求的书架信息密度与操作方式；同时减少误触和重复入口。

**Independent Test**: 书架显示 3 列书格，无书格播放键；点封面进详情；长按菜单、置顶、分节、筛选、搜索、继续收听播放均正常。

**Acceptance Scenarios**:

1. **Given** 书架有多本书，**When** 浏览书架，**Then** 每行 3 本，封面 3:4，书名/作者/状态在下方。
2. **Given** 书格，**When** 查看，**Then** 书格上没有播放按钮；点书格进入详情。
3. **Given** 继续收听行，**When** 点卡片上的播放圆钮，**Then** 仍可直接续播。
4. **Given** 置顶/分类/筛选/搜索，**When** 使用，**Then** 行为与改造前一致。
5. **Given** 1.3 倍系统字号/窄屏，**When** 浏览书架，**Then** 书格不溢出、不遮挡。

---

### User Story 5 - 缓存完整性不可被部分列表冒充 (Priority: P1)

离线详情页只能看到部分缓存时必须禁止提交“整本缓存”；Manifest 的完整状态必须同时满足：期望路径非空、无重复、期望数量等于总数、所有路径存在、所有文件非零长度。启动恢复、缓存管理、离线列表使用同一套完整性判断。

**Why this priority**: 错把部分缓存当整本会导致离线“缺集”、听完判定错误和自动清理误删。

**Independent Test**: 构造 100 集只缓存 10 集、expected=10/total=100、重复路径、0 字节文件等场景，确认全部判为不完整；离线详情页点整本缓存被阻止并提示联网。

**Acceptance Scenarios**:

1. **Given** 100 集只缓存 10 集，**When** 判断完整性，**Then** 不完整。
2. **Given** expected=10、total=100，**When** 判断完整性，**Then** 不完整。
3. **Given** 100 集全部存在且非零，**When** 判断完整性，**Then** 完整。
4. **Given** expected 有重复路径，**When** 判断完整性，**Then** 不完整。
5. **Given** 某集文件 0 字节，**When** 判断完整性，**Then** 不完整。
6. **Given** 离线详情页只有部分缓存，**When** 点整本缓存，**Then** 不提交任务，提示需要联网获取完整目录。

---

### User Story 6 - 音频范围与版本严格校验 (Priority: P1)

每个音频窗口请求都必须校验 Range 起点/终点/总长/Content-Length/实际字节数；每个音频源必须锁定首次响应的 ETag/Last-Modified，后续窗口版本不一致时立即中止，不得拼接不同版本。

**Why this priority**: 直接决定自动下一集是否出声、文件是否错乱、大文件是否可播。

**Independent Test**: 模拟 206 起点错误、终点超出窗口、长度不一致、实际字节不足、ETag 从 v1 变 v2、弱 ETag、服务器忽略 Range 等场景，确认全部安全失败。

**Acceptance Scenarios**:

1. **Given** 请求 `bytes=0-8388607`，**When** 服务器返回 `0-16777215/…`，**Then** 拒绝该响应。
2. **Given** Content-Range 声明长度 N，**When** 实际只收到少于 N 字节，**Then** 报数据不完整。
3. **Given** 首次响应 ETag=v1，**When** 后续响应 ETag=v2，**Then** 中止旧音频源并触发重新加载。
4. **Given** 服务器只返回弱 ETag 或没有验证器，**When** 跨窗口读取，**Then** 不声称已保证版本一致，并按安全策略处理。
5. **Given** 服务器忽略 Range 且起始偏移极大，**When** 无法在合理时间内跳过，**Then** 明确失败/提示，不无限下载。

---

### User Story 7 - 多服务器身份隔离 (Priority: P1)

所有“当前播放/当前书”的判断必须同时比较 `scopeKey` 与 `bookPath`；两台服务器存在相同路径、相同集数时不得串队列、串进度、串封面、串统计或串睡眠记录。

**Why this priority**: 多服务器是产品保留能力，路径碰撞会导致播放错书和数据污染。

**Independent Test**: 服务器 A 与 B 配置相同路径/集数，先播 A 再切 B，确认详情页、书架、文件夹、睡眠恢复、统计、封面都使用 B 的数据。

**Acceptance Scenarios**:

1. **Given** A、B 同路径同集数，**When** 打开 B 的详情页，**Then** 不认为 A 的队列是当前队列。
2. **Given** A 播放中切到 B，**When** 点 B 的章节，**Then** 播放 B 的音频，不 seek A。
3. **Given** 重置 B 的进度，**When** A 正在播放，**Then** 不重置 A。
4. **Given** 收听统计，**When** 切换服务器，**Then** 统计不跨 scope 串数据。
5. **Given** 封面缓存，**When** 两服务器同路径，**Then** 各自使用自己的封面。

---

### User Story 8 - 播放启动不阻塞、部分列表升级不竞态 (Priority: P1)

播放/恢复/详情页快速选集不得 `await player.play()` 到播放结束；应发起播放并在播放器进入播放态后立即返回。部分播放列表升级为完整列表时，必须在保存后重新检查 generation，并使用最新文件元数据。

**Why this priority**: 当前 await 会让页面卡到暂停/播放结束；升级竞态会覆盖用户新选择或带旧元数据。

**Independent Test**: 点播放后页面立即进入播放页；睡眠恢复在播放启动后返回；flush 期间切书不覆盖新书；升级后使用新 ETag/大小。

**Acceptance Scenarios**:

1. **Given** 详情页当前队列已加载，**When** 点某集播放，**Then** 页面立即响应，不等到播放结束。
2. **Given** 睡眠停止恢复，**When** 播放启动成功，**Then** 返回 true 并清除停止记录；失败返回 false 并保留记录。
3. **Given** 部分列表升级 flush 中用户切书，**When** flush 完成，**Then** 不重新加载旧书。
4. **Given** 升级为完整列表，**When** 重新加载，**Then** 使用最新 `playlist.files` 的 ETag/Last-Modified/大小。

---

### User Story 9 - 续传与缓存版本状态明确 (Priority: P1)

断点续传必须按“当前验证器 vs 残片验证器”的状态机处理：相同可续传、不同重下、当前有而残片无则重下、双方都无仅同进程可续传。缓存文件版本必须区分 VALID/STALE/UNKNOWN/INVALID；未知不能当有效在线缓存。

**Why this priority**: 避免把不同版本字节拼接、把旧缓存当最新、进度提前 100%。

**Independent Test**: 构造 ETag 从无到有、ETag 变化、双方无验证器同进程/跨进程、同大小但内容变化等场景，确认处理正确。

**Acceptance Scenarios**:

1. **Given** 残片无 ETag、当前服务器有 ETag，**When** 续传，**Then** 丢弃残片重下。
2. **Given** 双方 ETag 不同，**When** 续传，**Then** 丢弃残片重下。
3. **Given** 双方都无验证器且同进程，**When** 续传，**Then** 可按同进程策略继续。
4. **Given** 双方都无验证器且跨进程，**When** 续传，**Then** 不允许直接续传。
5. **Given** 同大小但 ETag 变化，**When** 判定缓存，**Then** 标记 STALE，不提前计入完成。

---

### User Story 10 - 配置与密码事务一致 (Priority: P1)

保存新服务器配置时，密码与配置必须作为一个事务：配置写入失败时，安全存储与内存密码回滚到旧值；断开配置失败时不能提前清空旧密码。不得把 B 服务器密码发给 A 服务器。

**Why this priority**: 直接关系账号安全与配置一致性。

**Independent Test**: 模拟配置写入失败/删除失败，确认旧配置、旧密码、旧会话状态保持可用。

**Acceptance Scenarios**:

1. **Given** 旧配置 A，**When** 保存 B 且配置写入失败，**Then** A 的配置与密码仍可用，B 的密码不残留。
2. **Given** 旧配置 A，**When** 断开且配置删除失败，**Then** 不显示已断开，旧会话密码不被提前清空。
3. **Given** 保存成功，**When** 重新加载配置，**Then** 使用新配置与新密码。

---

### User Story 11 - 睡眠定时章节边界与恢复正确 (Priority: P1)

章节结束睡眠定时必须在切集前捕获上一集的位置并暂停；暂停失败不得写入“已停止”；睡眠恢复必须比较 scope、检查 generation、失败返回 false 并保留停止记录。

**Why this priority**: 错记集数会让第二天“回到定时开始处”跳到错误位置；失败返回 true 会丢记录。

**Independent Test**: 章节自然结束触发定时，确认记录的是上一集；模拟暂停失败/恢复失败，确认记录不被误写/清除。

**Acceptance Scenarios**:

1. **Given** 定时在章节结束触发，**When** 切到下一集，**Then** 停止记录指向上一集与当时位置。
2. **Given** 暂停失败，**When** 定时触发，**Then** 不写停止记录。
3. **Given** 睡眠恢复加载失败，**When** 返回，**Then** 返回 false，停止记录保留。
4. **Given** 不同 scope 同路径，**When** 恢复睡眠，**Then** 不错误复用旧队列。

---

### User Story 12 - 20 轮深度自检与 CI 出包 (Priority: P1)

完成上述修改后，以 20 轮为上限逐轮执行 analyze/test/静态审查/修复；连续 2 轮无新问题可提前收敛。最终推送 `origin/main`，CI 生成 APK 与未签名 IPA；不创建 tag/Release。

**Why this priority**: 用户明确要求；避免修一处坏一处。

**Independent Test**: 每轮有记录；最终 analyze 0 error/0 warning、测试全绿、CI 双 job 成功、产物上传。

**Acceptance Scenarios**:

1. **Given** 每轮自检，**When** 执行 analyze/test/审查，**Then** 记录发现与修复。
2. **Given** 连续 2 轮无新问题，**When** 收敛，**Then** 进入最终回归。
3. **Given** 最终推送，**When** CI 完成，**Then** APK/IPA 产物存在且可下载。
4. **Given** 全部完成，**When** 检查仓库，**Then** 无 Release/tag、无新增 prefs 键、既有功能未删减。

### Edge Cases

- 服务器返回 200 而非 206、206 缺 Content-Range、总长为 `*`、终点越界、长度不符。
- 弱 ETag、ETag 为空、Last-Modified 为空、播放期间文件被替换。
- 大偏移（100MB/1GB/2GB）且服务器不支持 Range。
- 离线详情页部分缓存、0 字节文件、expected 重复、total 小于 expected。
- 同路径同集数的两台服务器；切换服务器时正在播放/加载/睡眠恢复。
- 1.3 倍字号、窄屏、横屏；3 列书格下的长书名/作者。
- 切书时旧加载未完成、连续快速切书、切书后立即暂停。
- 保存配置失败、删除配置失败、钥匙串写入失败。
- 睡眠定时在章节边界、暂停失败、恢复失败、跨 scope。

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: 播放页封面 MUST 使用与书架相同的解析链（自定义封面 → 刮削封面 → 书目录封面 → 占位），并在切书/切集/恢复后更新；本地已缓存封面 MUST 优先离线可用。
- **FR-002**: 自动下一集 MUST 正常出声；音频源 MUST 严格校验 206 的起点/终点/总长/Content-Length/实际字节数，任何不一致 MUST 中止并报播放源错误。
- **FR-003**: 音频源 MUST 锁定首次响应的强验证器（ETag/Last-Modified）；后续窗口版本不一致 MUST 中止旧源并触发重新加载，MUST NOT 拼接不同版本。
- **FR-004**: 服务器忽略 Range 时 MUST 对跳过距离设上限；大偏移无法高效定位时 MUST 明确失败/提示，不得无上限从文件头下载；网络活动超时与输出停滞超时 MUST 分开。
- **FR-005**: 播放中切换书籍 MUST 取消/作废旧加载、停止旧队列/旧源、保证最后选择生效；快速连续切书 MUST 由 generation 守卫；失败可重试，MUST NOT 要求重启 App。
- **FR-006**: 书架 MUST 为每行 3 本的 3:4 封面书格，书名/作者/状态在封面下方；书格上 MUST NOT 显示播放按钮；点书格进详情；继续收听卡片 MAY 保留播放圆钮。
- **FR-007**: 书架 MUST 保留置顶、分类分节、筛选、搜索、缓存角标、播放中标识、长按菜单、离线/空态；3 列布局在 1.3 倍字号/窄屏下不得溢出。
- **FR-008**: 缓存完整性 MUST 同时满足：expected 非空、无重复路径、expected 数量 == total、所有 expected 路径存在、所有文件非零长度；`cacheSnapshot`/`cachedManifestCountOf`/`listCachedBooks`/`planLaunch` MUST 使用同一套判断。
- **FR-009**: 离线详情页只有部分缓存时 MUST 禁止提交整本缓存任务，并提示需要联网获取完整目录；下载层 MUST 对“完整/部分”有显式参数，不能只依赖 UI。
- **FR-010**: Manifest 写入 MUST 返回成功/失败；只有确认写入成功才能清除 `manifestStale`；原子替换失败 MUST 保留旧文件，不得把所有 FileSystemException 当目标冲突。
- **FR-011**: 断点续传 MUST 按验证器状态机处理：相同续传、不同重下、当前有/残片无重下、双方无仅同进程续传；`.meta` MUST 记录验证器类型与版本。
- **FR-012**: 缓存版本 MUST 区分 VALID/STALE/UNKNOWN/INVALID；UNKNOWN MUST NOT 在线当作有效；同大小 MUST NOT 证明同内容；离线可使用旧缓存但 MUST 标记。
- **FR-013**: 所有当前书籍判断 MUST 使用 `BookIdentity(scopeKey, bookPath)`；覆盖详情、书架、文件夹、播放恢复、睡眠恢复、重置进度、缓存删除警告、收听统计、封面、最近播放、自动清理。
- **FR-014**: 封面缓存/失败集合/在途任务/自定义封面 revision MUST 按 `scopeKey + bookPath` 隔离；`didUpdateWidget` MUST 检查 scope 变化。
- **FR-015**: `PlayerUtils.play()` 的 await 语义 MUST 修正：播放/恢复/详情快速选集 MUST 发起非阻塞启动并在播放态返回；只有确实需要等待结束的场景才等待；失败 MUST 返回可判断的结果。
- **FR-016**: `_upgradePartial` MUST 在 flush 后再次检查 generation/partial/loading；MUST 使用最新 `playlist.files`，保留当前文件/位置/自动播放/partial 标记；用户切书后 MUST NOT 覆盖。
- **FR-017**: 睡眠定时 MUST 在切集前保存上一集 item/index/position；暂停成功后才写停止记录；暂停失败 MUST 不写。
- **FR-018**: 睡眠恢复 MUST 比较 scope、记录 generation、网络请求后复查、失败返回 false 并保留停止记录、成功才清除。
- **FR-019**: 保存配置 MUST 事务化：配置写入失败时回滚安全存储与 `_sessionPassword`；断开配置失败时不得提前清空旧密码；不得把新服务器密码用于旧配置。
- **FR-020**: 所有既有功能（HTTP、Android、英文、五 Tab、继续收听、置顶、分类、标签、筛选、搜索、缓存、统计、书签、睡眠、跳过片头尾、快捷指令）MUST 保留；不新增/迁移 prefs 键。
- **FR-021**: MUST 新增/更新回归测试覆盖审计要求的场景（音频范围/版本、缓存完整性、离线整本缓存、续传验证器、多服务器、播放启动不阻塞、睡眠边界、配置事务、书架 3 列无播放键）。
- **FR-022**: MUST 执行最多 20 轮深度自检（analyze/test/静态审查/修复），连续 2 轮无新问题可提前收敛，并记录每轮结果。
- **FR-023**: 最终 MUST 推送 `origin/main`，CI 生成 APK 与未签名 IPA；MUST NOT 创建 tag/Release；CI 失败 MUST 修复重推。

### Key Entities *(include if feature involves data)*

- **BookIdentity**: `scopeKey` + `bookPath`，所有“当前书/这本书”判断的唯一身份。
- **AudioSourceVersion**: 首次响应的强 ETag/Last-Modified、总长、内容类型、窗口范围；用于跨窗口一致性。
- **AudioWindow**: 请求起点/终点、服务器返回起点/终点/总长、Content-Length、实际字节数。
- **CacheManifestState**: expected 路径集合、total、files（路径/大小/ETag/Last-Modified/时间）、完整性、验证器类型。
- **CacheFileVersionState**: VALID / STALE / UNKNOWN / INVALID。
- **PlaybackSession**: generation、BookIdentity、源列表、当前 index/position、autoPlay、partial、loading。
- **CoverResolution**: custom / scraped / dav / local cache / placeholder，按 scope+path 隔离。
- **SleepBoundary**: 触发前的 item/index/position、暂停是否成功、scope、停止记录。
- **ConfigTransaction**: 旧配置/旧凭据、新配置/新凭据、写入结果、回滚状态。

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: 4 个用户问题全部有自动化或可复现验证：播放页封面与书架一致、自动下一集出声、播放中切书无需重启、书架 3 列无书格播放键。
- **SC-002**: 审计 P1 的 13 项均有对应实现与回归测试；以下场景全部安全失败而非错误播放：206 范围/长度不符、ETag 变化、弱/缺失验证器、大偏移无 Range、部分缓存冒充完整。
- **SC-003**: 现有测试基线（309）不被删除；新增测试全部通过；`flutter analyze` 0 error/0 warning。
- **SC-004**: 20 轮自检有完整记录；连续 2 轮无新问题后收敛；每轮无未修复的 P1 回归。
- **SC-005**: 最终 CI 双 job 全绿，APK 与未签名 IPA 产物上传；无 tag/Release；无新增/迁移 prefs 键。
- **SC-006**: 书架在 1.3 倍字号、窄屏、横屏下不溢出；HTTP、Android、英文、五 Tab 与既有功能全部保留。

## Assumptions

- 书架「3 本一列」按手机宽度固定 3 列实现；更宽屏幕可保持 3 列或按最小列宽扩展，但手机必须 3 列。
- 继续收听卡片的播放圆钮保留；只移除书架书格上的播放按钮。
- 播放页封面使用与书架相同的解析结果；无封面时显示同款占位，不显示空白。
- 音频窗口仍为 8MB；不改变已确认的大文件窗口方案，只补齐范围/版本/字节校验。
- 本机无移动设备与 Android SDK，最终 UI 以组件/布局测试与静态走查验证；APK/IPA 由 CI 生成。
- 20 轮为上限，连续 2 轮无新问题可提前收敛。
- 本轮不包含审计 P2（14-21）与原生/发布项（22-26）；如后续需要再单独立项。
- 不创建 tag/Release；保留 HTTP、Android、英文与全部现有功能。

## Open Questions

无（范围、书架形态、播放按钮范围、交付方式均已确认）。
