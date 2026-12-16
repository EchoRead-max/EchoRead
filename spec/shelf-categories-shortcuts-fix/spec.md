# Feature Specification: 书架分类体系 + 快捷指令修复 + 批量编辑移除 + 播放核心 Top-6 修复（EchoRead 整改批次）

**Created**: 2026-12-15  
**Status**: Draft（v2，纳入第二轮审计 Top-6 修复）  
**Input**: User description: "昨天的项目请仔细再次检查下所有代码。另外批量编辑功能没有实现，请直接删除不要这个功能了，另外播放界面有2个播放列表的选项，请去掉上面的一个，还有就是无法实现快捷指令。书架需要增加分类。可以创建自定义分类：玄幻修仙/都市言情/武侠仙侠/悬疑推理/历史军事/科幻未来/恐怖灵异/经典文学/其他分类。支持自定义标签和分类。" + 第二轮全项目深度审计报告（Top-6 优先修复项经代码逐行核实属实）

## Overview

对 EchoRead（Flutter WebDAV 有声书播放器，iOS/Android 双端）执行一轮整改，范围分两部分：

**A. 原批 6 项**：删除书架批量编辑功能、去掉播放页顶栏重复的播放列表入口、修复从未编译生效的 iOS 快捷指令（pbxproj 注册缺失）、为书架引入分类体系（9 预设分类 + 输入即创建的自定义分类 + 单本设分类 + 分类筛选）、详情页自定义标签、全量代码复检。

**B. 审计 Top-6 修复**（均已逐行核实属实）：① `await player.play()` 阻塞整个播放加载生命周期（P0）；② 截断的播放列表被当成完整书（自动缓存/听完判定不受保护）；③ 清理系统缓存可能误删已下载音频；④ 播放进度重置与播放器状态/异步持久化之间存在竞态；⑤ 旧密码迁移失败可能丢失原始密码；⑥ 下载任务与缓存目录缺少书库（服务器）身份隔离。

验证方式：本机无 Flutter SDK，代码修改完成后推送 GitHub 触发 CI（flutter analyze + flutter test + APK/IPA 构建）。

## User Scenarios & Testing *(mandatory)*

### User Story 1 - 删除书架批量编辑功能 (Priority: P1)

书架顶栏「批量编辑」按钮、选择模式（主色描边+对勾）、底栏 5 个批量操作（收藏/取消收藏/改作者/设分类/设封面）、`applyBatchEdit` 元数据方法、11 个 `batch_*` i18n 键全部移除。书架恢复纯浏览形态：点书格直接进详情页，长按弹单本操作菜单。

**Why this priority**: 用户明确表示该功能不要了；先清理才能给分类功能腾出交互位置。

**Independent Test**: 打开书架页：顶栏无批量编辑按钮、点书格直接进详情页；全局检索 `applyBatchEdit` / `batch_*` 无残留。

**Acceptance Scenarios**:

1. **Given** 书架页, **When** 查看顶栏, **Then** 只有 搜索/排序/历史/统计/设置，无批量编辑按钮
2. **Given** 任意书格, **When** 点击, **Then** 直接打开详情页
3. **Given** 全局代码, **When** 检索批量编辑标识, **Then** 零残留

---

### User Story 2 - 播放页移除顶栏播放列表入口 (Priority: P1)

播放页两个播放列表入口中删除顶栏那个（AppBar 右上角队列图标），保留底部控件排入口。

**Why this priority**: 用户直接指出的冗余 UI，改动小且独立。

**Independent Test**: 播放页顶栏仅剩 回首页/书签 两按钮；底部控件排队列按钮功能不变。

**Acceptance Scenarios**:

1. **Given** 播放页, **When** 查看顶栏, **Then** 无队列图标
2. **Given** 播放页, **When** 点底部控件排播放列表按钮, **Then** 播放列表面板正常弹出

---

### User Story 3 - 修复 iOS 快捷指令（pbxproj 注册） (Priority: P1)

根因：`ios/Runner/AppIntents.swift` 从未注册进 `project.pbxproj`（缺 PBXBuildFile / PBXFileReference / 分组子项 / Sources 编译阶段四处引用），从未编译进 App。将其正确注册后，Siri 与快捷指令 App 的 播放/暂停、下一集、上一集 三个指令生效。

**Why this priority**: 用户指出"无法实现快捷指令"，根因是构建配置缺失；审计报告（BUG-34）未发现此根因，只发现了 channel 层面问题——本项是快捷指令生效的必要条件。

**Independent Test**: pbxproj 中存在 AppIntents.swift 四处注册；构建出的 IPA 中快捷指令 App 可见三个指令。

**Acceptance Scenarios**:

1. **Given** project.pbxproj, **When** 检索 AppIntents, **Then** 四处引用齐备、UUID 全局唯一
2. **Given** 安装新构建的 iOS App, **When** 打开快捷指令 App, **Then** 三个播放控制指令可见可用

---

### User Story 4 - 书架分类筛选与单本设分类 (Priority: P2)

- **预设分类 9 个**：玄幻修仙、都市言情、武侠仙侠、悬疑推理、历史军事、科幻未来、恐怖灵异、经典文学、其他分类（中英双语）
- **自定义分类**：设分类时输入新名称即创建，无需管理页
- **单本设分类**：长按书籍菜单「设分类」，每本书一个分类（单选），支持清除
- **书架分类筛选**：全部/未分类/各分类，实时反映分类变更

**Why this priority**: 唯一的新功能，依赖批量编辑先删除。

**Independent Test**: 长按书 → 设分类 → 选预设或输入自定义名 → 书架筛选该分类立即见到此书。

**Acceptance Scenarios**:

1. **Given** 书架任意书, **When** 长按, **Then** 菜单含「设分类」
2. **Given** 设分类面板, **When** 查看选项, **Then** 9 个预设分类（本地化名）+ 当前选中态
3. **Given** 设分类面板, **When** 输入「武侠短篇」确认, **Then** 该书分类变更且新分类出现在筛选列表
4. **Given** 已设分类的书, **When** 书架筛选该分类, **Then** 仅显示该分类的书
5. **Given** 未分类书, **When** 筛选「未分类」, **Then** 该书出现
6. **Given** 已设分类书, **When** 清除分类, **Then** 回到未分类
7. **Given** 分类筛选无结果, **When** 查看书架, **Then** 友好空态
8. **Given** 中/英系统语言, **When** 打开分类相关 UI, **Then** 均有对应译文

---

### User Story 5 - 自定义标签（详情页展示） (Priority: P3)

给书打多个自定义标签（长按菜单「设标签」，逗号分隔输入）；标签仅详情页展示，不参与书架筛选；无标签不显示标签区。

**Why this priority**: 用户要求"支持自定义标签和分类"，已确认标签仅展示。

**Independent Test**: 添加两个标签后详情页可见；清空后标签区消失。

**Acceptance Scenarios**:

1. **Given** 详情页, **When** 书有标签, **Then** 标签以可读形式展示
2. **Given** 详情页, **When** 书无标签, **Then** 无标签区
3. **Given** 长按菜单, **When** 点「设标签」输入逗号分隔多值, **Then** 解析为多个标签保存

---

### User Story 6 - 修复播放启动阻塞加载生命周期（审计 BUG-01, P0） (Priority: P0)

现状（已核实）：`webdav_playback.dart:535-541` 在 `_load()` 内 `await player.play()`。just_audio 0.10.5 的 `play()` Future 在暂停/停止/完成时才完成，导致：`_load()` 播放期间不返回、`_loading` 长期为 true、`saveLastPlaying`/自动缓存/清理被推迟到暂停或整本播完、串行加载队列被占用。

**Why this priority**: 播放核心缺陷，影响最近播放记录、自动缓存、进度保存守卫、错误恢复全部下游链路；审计列为 P0 第一位。

**Independent Test**: 播放启动后立即检查「最近在听」已记录、自动缓存已排队、`_loading` 已释放、播放中可切换书籍。

**Acceptance Scenarios**:

1. **Given** 自动播放启动的书, **When** 播放开始后数秒内, **Then** 最近在听已保存、自动缓存任务已入队
2. **Given** 正在播放, **When** 选另一本书, **Then** 立即切换不被阻塞
3. **Given** 播放启动, **When** 检查加载状态, **Then** `_loading` 不随播放持续
4. **Given** 启动播放抛错, **When** 检查结果, **Then** 错误被记录且不阻塞后续流程

---

### User Story 7 - 播放列表完整性保护（审计 BUG-03） (Priority: P1)

现状（已核实）：`listBookPlaylist`（webdav_playback.dart:196-211）只检查 `failedFolders`，未检查 `truncated`；`_load` 自动缓存整本（545 行）不受截断保护。后果：部分章节列表被当成完整书播放/缓存，听完判定与整本缓存状态失真。

**Why this priority**: 章节丢失风险直接影响核心数据正确性（进度/缓存状态）。

**Independent Test**: 构造超过扫描上限的书（>200 子目录或 >4 层）：播放提示列表不完整；自动缓存不启动整本缓存；手动缓存已有 `truncated` 拦截（保持）。

**Acceptance Scenarios**:

1. **Given** 截断的书（超 200 子目录/4 层）, **When** 播放, **Then** 界面明确提示列表不完整（沿用 `folders_truncated` 类文案），可继续播放但标记为部分列表
2. **Given** 截断的书在播, **When** 检查自动缓存, **Then** 不执行整本自动缓存
3. **Given** 完整的书, **When** 播放/缓存, **Then** 行为不变

---

### User Story 8 - 清理系统缓存不误删音频（审计 BUG-04） (Priority: P1)

现状（已核实）：`deleteSystemCache`（webdav_cache_manager.dart:713-734）把无 `manifest.json` 的目录当残留直接递归删除。下载早期异常退出、manifest 写入失败的书的音频缓存会被误删，与 `_reconcile()` 支持无 manifest 恢复的能力冲突。

**Why this priority**: 潜在用户数据丢失（已下载音频）。

**Independent Test**: 删除某书缓存目录内的 manifest.json（保留音频文件）→ 执行清理系统缓存 → 音频文件完整保留。

**Acceptance Scenarios**:

1. **Given** 有音频文件但无 manifest 的书缓存目录, **When** 清理系统缓存, **Then** 该目录音频不被删除
2. **Given** 封面目录与根下散文件, **When** 清理系统缓存, **Then** 照常清理
3. **Given** 正常带 manifest 的书目录, **When** 清理系统缓存, **Then** 一概不动（行为不变）

---

### User Story 9 - 进度重置一致性（审计 BUG-09） (Priority: P1)

现状（已核实）：`_resetProgress()`（webdav_book_detail_page.dart:341-352）直接 `clearProgress`：① 未处理正在播放的书（播放器仍停在原位置，进度流继续保存，5 秒内进度"复活"）；② `clearProgress` 不走 `_progressWrites` 串行队列，与排队中的写入竞争。

**Why this priority**: 用户可见的功能失效（重置看似成功随即被覆盖）+ 数据竞争。

**Independent Test**: 正在播放时重置进度 → 播放器跳到第 1 集开头（或明确提示需先停止）→ 进度不再复活。

**Acceptance Scenarios**:

1. **Given** 该书正在播放, **When** 重置进度, **Then** 播放器位置归零且后续保存反映重置后状态（进度不复活）
2. **Given** 该书未在播放, **When** 重置进度, **Then** 进度清除且无排队写入复活
3. **Given** 有排队中的进度写入, **When** 重置, **Then** 清除操作在队列中保序执行

---

### User Story 10 - 密码迁移不丢失原始密码（审计 BUG-11） (Priority: P1)

现状（已核实）：`migrateLegacyPassword()`（webdav_store.dart:61-77）第 70 行 `await SecureStore.write(...)` 未检查返回值，随后无条件清空配置 JSON 里的明文密码——钥匙串写入失败时密码从唯一存在处被抹掉。昨天 `3b3934d` 只修了 `saveConfig` 路径，迁移路径遗漏。`sp_utils.dart` 的旧迁移路径同样核实处理。

**Why this priority**: 凭据丢失直接导致用户无法登录服务器。

**Independent Test**: 模拟钥匙串写入失败执行迁移 → 明文密码保留在原处（下次启动重试），不丢失。

**Acceptance Scenarios**:

1. **Given** 旧版配置含明文密码, **When** 钥匙串写入成功, **Then** 密码进钥匙串、配置 JSON 清空（正常路径不变）
2. **Given** 旧版配置含明文密码, **When** 钥匙串写入失败, **Then** 配置 JSON 里的明文密码原样保留，下次启动重试迁移
3. **Given** 任意迁移结果, **When** 检查日志, **Then** 失败有明确日志记录

---

### User Story 11 - 下载任务与缓存的书库身份隔离（审计 BUG-12） (Priority: P1)

现状（已核实）：下载队列去重 `job.bookPath == bookPath`（webdav_cache_manager.dart:762）、缓存目录 `djb2Hex(bookPath)` 均无服务器/书库身份。两台服务器同路径 `/小说/凡人修仙传` 切换时：旧任务被误判重复、缓存混用、进度映射互相覆盖。

**Why this priority**: 多服务器用户的数据隔离缺陷；审计 Top-4。

**Independent Test**: 两台服务器各配同路径书：切换后各自独立缓存与下载任务，互不串扰。

**Acceptance Scenarios**:

1. **Given** 服务器 A 正在下载某书, **When** 切换到服务器 B 同路径书, **Then** B 的下载任务不被 A 的任务去重掉
2. **Given** 服务器 A 已缓存某书, **When** 切到 B 查看同路径书, **Then** 不误用 A 的缓存文件
3. **Given** 单服务器用户, **When** 升级到本版本, **Then** 既有缓存仍可识别与播放（兼容迁移）

---

### User Story 12 - 全量代码复检与 CI 验证 (Priority: P1)

本批次全部改动完成后推送 GitHub 触发 CI：`flutter analyze`（--no-fatal-infos）零 error/warning、`flutter test` 全部通过、APK 与未签名 IPA 构建成功。

**Why this priority**: 本机无 Flutter SDK，CI 是唯一自动化验证通道；也是用户的原始要求（"仔细再次检查所有代码"）。

**Independent Test**: CI 工作流全绿。

**Acceptance Scenarios**:

1. **Given** 全部改动推送, **When** CI 运行, **Then** analyze 零 issue、测试 100% 通过、构建产物产出

---

### Edge Cases

- 分类/标签数据在 WebDAV 重扫后保留（键为书路径 hash）；换服务器后旧数据失效不报错
- 自定义分类名去空白、非空、不重名；标签解析按 `[,，、]` 分割丢弃空段
- BUG-01 修复后：播放启动失败不得让 `_load` 误报成功（保存最近在听前确认加载成功，播放失败只记日志不回滚加载）
- BUG-12 修复涉及缓存目录路径变更：必须提供单服务器用户的既有缓存兼容（迁移或识别旧目录），不静默丢弃已有下载
- 快捷指令冷启动丢弃指令的既有行为保留（BUG-34 的指令队列方案超出本批范围）
- 截断书允许播放但明确标记部分列表（不静默冒充完整）

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: 系统 MUST 完全移除书架批量编辑功能（入口/选择模式/底栏/`applyBatchEdit`/i18n 键），零残留
- **FR-002**: 播放页顶栏 MUST NOT 含播放列表入口；底部控件排入口保留且功能不变
- **FR-003**: `AppIntents.swift` MUST 注册进 `project.pbxproj` 四处（PBXBuildFile/PBXFileReference/分组/Sources），UUID 全局唯一
- **FR-004**: 系统 MUST 提供 9 个预设分类（中英双语）：玄幻修仙、都市言情、武侠仙侠、悬疑推理、历史军事、科幻未来、恐怖灵异、经典文学、其他分类
- **FR-005**: 用户 MUST 能通过长按菜单「设分类」为单本书设置唯一分类（单选），并支持清除
- **FR-006**: 设分类面板 MUST 支持输入新名称即时创建自定义分类（去空白/非空/不重名）
- **FR-007**: 书架 MUST 提供分类筛选（全部/未分类/各分类），与搜索、排序、状态筛选叠加（AND）
- **FR-008**: 分类与标签 MUST 持久化于本地（按书路径关联），重扫书架不丢失
- **FR-009**: 用户 MUST 能为书设置多个自定义标签（长按菜单「设标签」，逗号分隔）；标签仅详情页展示
- **FR-010**: 详情页 MUST 展示已设标签，无标签时不显示标签区
- **FR-011**: `_load()` MUST NOT 等待播放 Future 完成才返回：音频源加载完成后即释放加载状态、保存最近在听、启动自动缓存；播放启动独立执行且错误不阻塞加载结果（BUG-01）
- **FR-012**: 播放列表完整性 MUST 分级处理：截断列表可播放但明确标记为部分列表，且 MUST NOT 触发整本自动缓存（BUG-03）
- **FR-013**: 清理系统缓存 MUST NOT 删除含音频文件的书籍缓存目录（即使其 manifest 缺失/损坏）；封面与散文件照常清理（BUG-04）
- **FR-014**: 重置进度 MUST 与播放器状态一致：正在播放时同步归零播放器位置并重置内部保存状态；清除操作 MUST 纳入进度串行写入队列（BUG-09）
- **FR-015**: 旧密码迁移 MUST 在钥匙串写入成功后才清除明文密码；写入失败时保留原数据待重试并记日志（BUG-11，含 `sp_utils.dart` 与 `webdav_store.dart` 两处迁移路径）
- **FR-016**: 下载任务与缓存目录 MUST 以书库身份（服务器/根路径/账号 scope）+ 书路径联合标识；单服务器既有缓存 MUST 兼容识别（BUG-12）
- **FR-017**: 全部改动推送后 CI MUST 通过：analyze 零 error/warning、test 全过、APK/IPA 构建成功

### Key Entities

- **书籍分类 (Book Category)**: 一本书的唯一分类；取值为预设 key、自定义分类名或空（未分类）；持久化按书路径关联
- **书籍标签 (Book Tag)**: 零或多个自由文本标记，独立于分类，仅详情页展示
- **预设分类清单**: 9 个内置分类（稳定 key + 中英显示名）
- **自定义分类清单**: 用户输入创建的分类集合，持久化
- **书库身份 (Library Scope)**: 服务器配置派生的标识（已有 `WebDavApi.scopeKey` 概念可复用），用于下载任务与缓存目录隔离
- **播放列表完整性状态**: 完整 / 截断（部分列表）两级；截断必须显式传递到播放与缓存决策

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: 批量编辑与顶栏播放列表入口零残留；快捷指令构建后 3 个指令可用
- **SC-002**: 播放启动后数秒内最近在听已保存、自动缓存已入队（不再等暂停）
- **SC-003**: 截断书不再被自动整本缓存；无 manifest 的音频目录不再被系统缓存清理误删
- **SC-004**: 正在播放时重置进度立即生效且不复活；钥匙串写入失败时旧密码保留
- **SC-005**: 双服务器同路径书的下载任务与缓存互不串扰；单服务器既有缓存升级后仍可用
- **SC-006**: 分类设置 3 步内完成（长按→设分类→选中/输入）；分类/标签中英文齐全
- **SC-007**: CI 全绿：analyze 零 issue、测试通过率 100%、构建成功

## Assumptions

- 分类/标签沿用 SharedPreferences（按书路径 hash），不引入新存储依赖
- 9 个预设分类英文名由实现给出合理直译
- 分类筛选 UI 复用现有筛选片交互风格
- BUG-12 的缓存目录隔离采用「scope 感知」方案并做单服务器兼容迁移，不引入数据库
- 审计报告中 Top-6 之外的问题（BUG-02/05-10/13+、OPT-*）本批不处理，留待后续批次
- 快捷指令冷启动丢弃指令行为保留；BUG-34 指令队列超出本批范围
- CI 通道可用（GitHub Actions ios_build.yml），推送 master 触发

## Open Questions

- BUG-12 缓存目录兼容迁移的具体策略（迁移重命名 vs 旧目录识别回退）在 Phase 2 依 `WebDavCacheManager` 目录结构现状确定
