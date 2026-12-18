# Verification 结果（playback-integrity-shelf-grid）

- **最终代码 commit**: `7f90518`
- **CI run**: `50307028258` — success（Android + macOS 双 job）
- **测试**: Android 375/375、macOS 375/375 全绿
- **analyze**: 67 条 info，0 error / 0 warning（两平台一致）
- **i18n**: 364/364 键对齐，代码引用检查通过
- **encoding**: 182 文件通过
- **产物**:
  - `echoread-apk`：47,024,979 B
  - `echoread-ipa`：27,294,229 B（未签名）
- **20 轮自检**: 见 `self-check-log.md`；第 18/19 轮连续 clean，第 20 轮最终 clean pass 收敛
- **范围确认**: 保留 HTTP、Android、英文、五 Tab、继续收听、置顶、分类/标签、筛选/搜索、缓存、统计、书签、睡眠、跳过片头尾、快捷指令；8MB 音频窗口修复保留并加强
- **未做**: 真机 UI 截图验证（本机无 Android SDK/移动设备）；未创建 tag/Release；未新增/迁移 prefs 键

## 4 个用户问题
1. 播放页封面：改用与书架相同的 `BookCover` 解析链，切书/切集/离线使用当前书封面或同款占位。
2. 自动下一集无声：音频源严格校验 206 范围/长度/实际字节 + 强验证器锁定/版本变化重载；200 大偏移有上限。
3. 切书后无法播放：`_load` 先停止旧播放态，generation 守卫旧加载，播放启动非阻塞；新增 A→B、快速 A→B→C、加载中切书测试。
4. 书架：3 列 `SliverGrid`，书格无播放按钮；继续收听卡片播放钮保留；置顶/分节/筛选/搜索/长按菜单保留。

## 审计 P1 覆盖
- P1-1 缓存完整性：expected 数量==total、无重复、全存在、非零；离线整本缓存双重拦截。
- P1-2/P1-3/P1-4 音频：206 范围/字节校验、ETag/Last-Modified 版本锁、弱 ETag 不强匹配、200 大偏移 `seekUnsupported`。
- P1-5/P1-6 续传/版本：验证器状态机、VALID/STALE/UNKNOWN/INVALID、同大小不证明同内容。
- P1-7/P1-8 多服务器/封面：`BookIdentity` 全链路、封面 scope 隔离。
- P1-9/P1-10 播放启动/升级：非阻塞启动、flush 后 generation 复查、最新 `playlist.files`。
- P1-11/P1-12 睡眠：切集前快照、暂停成功才记录、恢复 scope/generation/失败保留记录。
- P1-13 配置：凭据/配置事务与失败回滚。
