# EchoRead — WebDAV 有声书播放器

独立的 WebDAV 有声书播放器（Flutter）。**WebDAV 单源 + 手机端听书**（iOS / Android），首屏即书架。

## 功能

- **书架 / 文件夹双视图**：自动发现两级书、按分类分组；文件夹树逐级浏览；中英文自然排序（第2回在 第10回 前，中文数字按数值）
- **多碟 / 上下册连播**：子文件夹自动连成一张播放列表，离线重建的顺序和在线一致
- **整本离线缓存**：仅 Wi-Fi 自动缓存、流量下缓存/播放前确认、断点续传、等 Wi-Fi 排队自动恢复、听完自动清理、手动缓存管理
- **播放记忆**：启动续播、进度 5 秒落盘 + 退后台补存、出错自动重载恢复、断网等网络回来续播
- **睡眠定时**：30/60/90/120 分钟（结尾 30 秒渐弱）、章节播完暂停、记住上次时长、记录定时停止位置并可"回到定时开始处"
- **跳过片头片尾**：每本书独立设置（秒数 + 开关），开播自动跳片头，片尾自动切下一集
- **元数据**：豆瓣读书刮削（标题/作者/简介/封面）、文件夹名识别（`书名_作者_演播` 格式免联网）、封面本地缓存
- **通用**：倍速（1×–3×）、深色模式、主题色、中英双语、凭据存 iOS 钥匙串 / Android Keystore（不落明文）

## 构建

```bash
flutter pub get          # CI 上用 --enforce-lockfile
flutter analyze
flutter test
flutter build ipa --no-codesign   # iOS（未签名 IPA）
flutter build apk --release       # Android
```

CI：推送到 GitHub 自动构建（`.github/workflows/ios_build.yml`），IPA / APK 在 Actions 的 artifacts 里下载。

## 说明

- 本仓库只提供软件，不提供任何媒体资源
- 代码仅作个人使用
