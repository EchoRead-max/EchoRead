import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart';

/// 界面用的颜色、字号、圆角、文案格式。浅色/深色两套，页面只从这里取色，不自己写死。
///
/// 深色基准来自参考项目截图：近黑背景 `#101115`、表面 `#17181C`、
/// 珊瑚主色 `#FF7A5B`、主色容器 `#4B2824`、深棕轨道 `#492A27`。
class AppUi {
  AppUi._();

  // 形状令牌
  static const double radius = 18; // 卡片
  static const double radiusSmall = 12;
  static const double rowCoverRadius = 10; // 书行 3:4 封面
  static const double sheetRadius = 24; // 底部面板
  static const double buttonRadius = 14;
  static const double navPillRadius = 14; // 底栏选中胶囊
  static const double gutter = 16;

  // 字号令牌
  static const double pageTitleSize = 28;
  static const double playerTitleSize = 24;
  static const double sectionTitleSize = 13.5;
  static const double rowTitleSize = 16;
  static const double rowSubtitleSize = 13;
  static const double statusSize = 13;

  static bool isDark(BuildContext context) => Theme.of(context).brightness == Brightness.dark;

  static Color primary(BuildContext context) => Theme.of(context).colorScheme.primary;

  static Color pageBackground(BuildContext context) =>
      isDark(context) ? AppTheme.darkBackground : AppTheme.lightBackground;

  static Color cardColor(BuildContext context) =>
      isDark(context) ? AppTheme.darkSurface : AppTheme.lightSurface;

  /// 比卡片再深/浅一层：输入框、进度条轨道、底栏未选中胶囊。
  static Color fillColor(BuildContext context) =>
      isDark(context) ? AppTheme.darkSurfaceAlt : const Color(0xFFF0F1F5);

  /// 主色容器：设置/入口行的珊瑚圆角图标块底色。
  static Color primaryContainer(BuildContext context) =>
      Theme.of(context).colorScheme.primaryContainer;

  static Color textPrimary(BuildContext context) =>
      isDark(context) ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;

  static Color textSecondary(BuildContext context) =>
      isDark(context) ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;

  static Color textTertiary(BuildContext context) =>
      isDark(context) ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;

  static Color divider(BuildContext context) =>
      isDark(context) ? AppTheme.darkDivider : AppTheme.lightDivider;

  /// 播放进度轨道底色。
  static Color seekTrack(BuildContext context) =>
      isDark(context) ? AppTheme.darkTrack : Theme.of(context).colorScheme.primary.withValues(alpha: 0.18);

  /// 底栏未选中图标/文字。
  static Color navUnselected(BuildContext context) =>
      isDark(context) ? AppTheme.darkNavUnselected : AppTheme.lightTextSecondary;

  /// 文件夹/目录图标的暖黄色（浅色下加深保证对比度）。
  static Color folderAccent(BuildContext context) =>
      isDark(context) ? const Color(0xFFE0A030) : const Color(0xFFB8791A);

  /// 置顶星标的金色。
  static Color star(BuildContext context) =>
      isDark(context) ? const Color(0xFFFFC53D) : const Color(0xFFE8A33D);

  // 文字样式令牌
  static TextStyle pageTitleStyle(BuildContext context, {double size = pageTitleSize}) => TextStyle(
    fontSize: size,
    fontWeight: FontWeight.w800,
    color: textPrimary(context),
    height: 1.15,
    letterSpacing: -0.2,
  );

  static TextStyle sectionTitleStyle(BuildContext context) => TextStyle(
    fontSize: sectionTitleSize,
    fontWeight: FontWeight.w700,
    color: primary(context),
  );

  static TextStyle rowTitleStyle(BuildContext context) => TextStyle(
    fontSize: rowTitleSize,
    fontWeight: FontWeight.w600,
    color: textPrimary(context),
  );

  static TextStyle rowSubtitleStyle(BuildContext context) =>
      TextStyle(fontSize: rowSubtitleSize, color: textSecondary(context));

  static TextStyle statusStyle(BuildContext context) => TextStyle(
    fontSize: statusSize,
    fontWeight: FontWeight.w500,
    color: primary(context),
  );

  static Color success(BuildContext context) =>
      isDark(context) ? const Color(0xFF5EE39A) : const Color(0xFF18A957);

  static Color warning(BuildContext context) =>
      isDark(context) ? const Color(0xFFFBC94A) : const Color(0xFFDD8500);

  static Color danger(BuildContext context) =>
      isDark(context) ? const Color(0xFFFF7B72) : const Color(0xFFE5484D);

  /// 某个颜色的半透明底（标签、选中态）。深色下要多给一点，否则在深底上看不出来。
  static Color tint(BuildContext context, Color color, [double alpha = 0.12]) {
    final resolved = isDark(context) ? (alpha * 1.8).clamp(0.0, 1.0) : alpha;
    return color.withValues(alpha: resolved);
  }

  static BoxShadow softShadow([Color color = const Color(0xFF2A2F3A)]) =>
      BoxShadow(color: color.withValues(alpha: 0.07), blurRadius: 16, offset: const Offset(0, 6));

  static BoxDecoration cardDecoration(BuildContext context, {Color? color, double radius = AppUi.radius}) {
    return BoxDecoration(
      color: color ?? cardColor(context),
      borderRadius: BorderRadius.circular(radius),
      boxShadow: isDark(context) ? null : [softShadow()],
    );
  }

  static LinearGradient primaryGradient(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [primary, AppTheme.tint(primary, -0.05)],
    );
  }

  // -------------------------------------------------------------- 文案格式

  /// 不足 1 小时 `mm:ss`，否则 `h:mm:ss`。
  static String formatDuration(Duration duration) {
    final total = math.max(0, duration.inSeconds);
    final hours = total ~/ 3600;
    final minutes = ((total % 3600) ~/ 60).toString().padLeft(2, '0');
    final seconds = (total % 60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }

  static String formatSeconds(double seconds) =>
      formatDuration(Duration(milliseconds: (seconds * 1000).round()));

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    final mb = bytes / (1024 * 1024);
    if (mb < 1) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
    return '${(mb / 1024).toStringAsFixed(2)} GB';
  }

  /// `2×` / `1.5×`
  static String formatSpeed(double speed) => speed == speed.roundToDouble() ? '${speed.toInt()}×' : '$speed×';

  // ---------------------------------------------------------------- 按钮

  static ButtonStyle secondaryButton(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return OutlinedButton.styleFrom(
      foregroundColor: primary,
      side: BorderSide(color: primary.withValues(alpha: 0.45)),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    );
  }

  static InputDecoration inputDecoration(
    BuildContext context, {
    required String label,
    String? hint,
    Widget? prefixIcon,
    Widget? suffixIcon,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: scheme.outlineVariant),
    );
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: prefixIcon,
      suffixIcon: suffixIcon,
      isDense: true,
      filled: true,
      fillColor: fillColor(context),
      labelStyle: TextStyle(color: textSecondary(context)),
      floatingLabelStyle: TextStyle(color: scheme.primary, fontWeight: FontWeight.w600),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      enabledBorder: border,
      border: border,
      focusedBorder: border.copyWith(borderSide: BorderSide(color: scheme.primary, width: 1.6)),
    );
  }
}

/// 超大页面标题：28pt/w800，左对齐；右侧可放操作图标。
///
/// [secondaryLabel] + [onSecondaryTap] 用于书架「书架 / 文件夹」这类文字切换，
/// 选中态用珊瑚色，替代旧的大 segmented 卡片。
class AppPageHeader extends StatelessWidget {
  const AppPageHeader({
    super.key,
    required this.title,
    this.actions,
    this.secondaryLabel,
    this.onSecondaryTap,
    this.padding,
  });

  final String title;
  final List<Widget>? actions;
  final String? secondaryLabel;
  final VoidCallback? onSecondaryTap;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final secondary = secondaryLabel;
    return Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(20, 12, 8, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppUi.pageTitleStyle(context),
            ),
          ),
          if (secondary != null)
            Semantics(
              button: true,
              label: secondary,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onSecondaryTap,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  alignment: Alignment.center,
                  child: Text(
                    secondary,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                      color: AppUi.textSecondary(context),
                    ),
                  ),
                ),
              ),
            ),
          const Spacer(),
          ...?actions,
        ],
      ),
    );
  }
}

/// 卡片容器。[onTap] 不为空时带水波纹。
class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.onTap,
    this.color,
    this.radius = AppUi.radius,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final VoidCallback? onTap;
  final Color? color;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    final resolvedColor = color ?? AppUi.cardColor(context);
    return Padding(
      padding: margin ?? EdgeInsets.zero,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
        ),
        child: Material(
          color: resolvedColor,
          borderRadius: borderRadius,
          clipBehavior: Clip.antiAlias,
          child: onTap == null
              ? Padding(padding: padding ?? const EdgeInsets.all(16), child: child)
              : InkWell(
                  onTap: onTap,
                  child: Padding(padding: padding ?? const EdgeInsets.all(16), child: child),
                ),
        ),
      ),
    );
  }
}

/// 分组标题：珊瑚色小标题 + 右侧灰色数量。
class AppSectionTitle extends StatelessWidget {
  const AppSectionTitle(this.title, {super.key, this.trailing, this.action});

  final String title;
  final String? trailing;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppUi.sectionTitleStyle(context),
            ),
          ),
          if (trailing != null)
            Text(trailing!, style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context))),
          ?action,
        ],
      ),
    );
  }
}

/// 小标签：彩色字 + 同色浅底。
class AppChip extends StatelessWidget {
  const AppChip(this.text, {super.key, required this.color, this.icon});

  final String text;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final icon = this.icon;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: AppUi.tint(context, color), borderRadius: BorderRadius.circular(20)),
      // 图标和字写成一段富文本，而不是「图标 + 文字」横排：字太长时自己换行，
      // 不会把外面的布局撑破。
      child: Text.rich(
        TextSpan(
          children: [
            if (icon != null)
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(padding: const EdgeInsets.only(right: 4), child: Icon(icon, size: 13, color: color)),
              ),
            TextSpan(text: text),
          ],
        ),
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color),
      ),
    );
  }
}

/// 行首的圆角方块图标：参考设置/插件页的珊瑚容器图标块（44pt / 圆角 14）。
class AppIconBox extends StatelessWidget {
  const AppIconBox({super.key, required this.icon, required this.color, this.size = 44});

  final IconData icon;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final primary = AppUi.primary(context);
    final isPrimary = color == primary;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: isPrimary ? AppUi.primaryContainer(context) : AppUi.tint(context, color, 0.18),
        borderRadius: BorderRadius.circular(size * 0.32),
      ),
      child: Icon(icon, size: size * 0.48, color: isPrimary ? primary : color),
    );
  }
}

/// 居中的空状态/错误状态：图标 + 一句话 + 可选按钮。
class AppStateView extends StatelessWidget {
  const AppStateView({
    super.key,
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final action = onAction;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                color: AppUi.primaryContainer(context),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Icon(icon, size: 34, color: primary),
            ),
            const SizedBox(height: 18),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, height: 1.5, color: AppUi.textSecondary(context)),
            ),
            if (action != null && actionLabel != null) ...[
              const SizedBox(height: 20),
              OutlinedButton(style: AppUi.secondaryButton(context), onPressed: action, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 统一加载指示器：尺寸与线宽走同一套 token，避免各页 14/16/18/26 规格乱跳。
class AppLoadingIndicator extends StatelessWidget {
  const AppLoadingIndicator({super.key, this.size = 24, this.strokeWidth = 2.4, this.color});

  final double size;
  final double strokeWidth;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CircularProgressIndicator(strokeWidth: strokeWidth, color: color),
    );
  }
}

/// 没有封面时的占位：主色渐变 + 书名首字。
class CoverPlaceholder extends StatelessWidget {
  const CoverPlaceholder({super.key, this.label = '', this.iconSize = 32});

  final String label;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final runes = label.trim().runes;
    final initial = runes.isEmpty ? '' : String.fromCharCode(runes.first);
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [AppUi.tint(context, primary, 0.34), AppUi.tint(context, primary, 0.1)],
        ),
      ),
      alignment: Alignment.center,
      child: initial.isEmpty
          ? Icon(Icons.headphones, size: iconSize, color: primary.withValues(alpha: 0.5))
          : Text(
              initial,
              style: TextStyle(
                fontSize: iconSize * 1.2,
                fontWeight: FontWeight.w700,
                color: primary.withValues(alpha: 0.6),
              ),
            ),
    );
  }
}

class _CoverQueue {
  _CoverQueue._();

  /// 同时最多 2 个：书架一屏十几本书，不限流的话会同时对服务器发起十几个请求。
  static const int _limit = 2;
  static final List<Future<void> Function()> _pending = [];
  static int _running = 0;

  static void run(Future<void> Function() task) {
    _pending.add(task);
    _drain();
  }

  static void _drain() {
    while (_running < _limit && _pending.isNotEmpty) {
      final task = _pending.removeAt(0);
      _running++;
      // 任务异常不能漏成未处理异步错误（会把整个队列卡住甚至冒到 Zone），
      // 记日志后让位给下一个。
      unawaited(task().catchError((Object e, StackTrace stack) {
        LogUtils.loge('WEBDAV', 'cover task failed: $e');
      }).whenComplete(() {
        _running--;
        _drain();
      }));
    }
  }
}

/// 书封面，按优先级取：刮削到的网络封面 → 书目录里的图片（本地留一份）→ 占位。
///
/// 每本书的封面在哪个文件，第一次用到时查一次目录并记住（[WebDavStore.saveCoverHref]），
/// 之后的封面字节存到本地磁盘，再打开书架不用重新下载，离线也有图。
class BookCover extends StatefulWidget {
  const BookCover({
    super.key,
    required this.bookPath,
    this.config,
    this.metaCoverUrl = '',
    this.label = '',
    this.scopeKey = '',
    this.radius = AppUi.radiusSmall,
    this.iconSize = 32,
    this.cacheWidth = 480,
    this.progressFraction,
  });

  final String bookPath;
  final WebDavConfig? config;
  final String metaCoverUrl;
  final String label;

  /// 这本书所属书库。不传时按 [config] 推导，再退回当前配置。
  final String scopeKey;
  final double radius;
  final double iconSize;

  /// 解码宽度：按显示尺寸给（dp × 2.5–3）。列表缩略图不要按大图解码。
  final int cacheWidth;

  /// 整本收听比例 0~1 的进度角标：null 或 <=0 不显示；>=1 显示「完」完成态；
  /// 否则右下角显示整型百分比。风格与现有离线角标一致，未听的书不传即可。
  final double? progressFraction;

  /// 书架重新扫描成功后调用：上次因为断网失败的书再试一次。
  /// 给了 [scopeKey] 只清这个书库的；不传清全部。
  /// [clearNoCover] 为 true（用户主动下拉刷新）时，顺带清掉该库已记住的
  /// 「目录里没有封面」负缓存标记，重新列一次书目录找封面。
  static void resetFailures({String? scopeKey, bool clearNoCover = false}) {
    _BookCoverState._failed
        .removeWhere((key) => scopeKey == null || key.startsWith('$scopeKey|'));
    if (clearNoCover) WebDavStore.clearNoCoverMarks(scopeKey: scopeKey);
  }

  /// 本地可见的封面文件：自定义 → 已解析的目录封面（本地缓存）→ null。
  ///
  /// 拆成静态方法便于纯逻辑测试（widget 测试里真实磁盘 IO 不可靠）。
  @visibleForTesting
  static Future<File?> resolveLocalCover(String bookPath, String scopeKey) async {
    final custom = await WebDavStore.loadCustomCover(bookPath, scopeKey: scopeKey);
    final isAuto = custom != null &&
        WebDavStore.isAutoCustomCover(bookPath, scopeKey: scopeKey);
    if (custom != null && !isAuto) return File(custom);
    final href = WebDavStore.loadCoverHref(bookPath, scopeKey: scopeKey);
    if (href != null && href != WebDavStore.noCover) {
      final cached = await WebDavCacheManager.cachedCoverFile(href, scopeKey: scopeKey);
      if (cached != null) return cached;
    }
    // 目录封面本地没缓存时，自动矢量图才作为最后的本地兜底。
    return custom != null ? File(custom) : null;
  }

  /// 测试用：某个书库的某本书是否被记成「封面取不到」。
  @visibleForTesting
  static bool isCoverFailed(String scopeKey, String bookPath) =>
      _BookCoverState._failed.contains('$scopeKey|$bookPath');

  /// 测试用：直接写入失败集合（widget 测试里真实网络/磁盘 IO 不可靠）。
  @visibleForTesting
  static void markCoverFailed(String scopeKey, String bookPath) =>
      _BookCoverState._failed.add('$scopeKey|$bookPath');

  @override
  State<BookCover> createState() => _BookCoverState();
}

class _BookCoverState extends State<BookCover> {
  /// 本次运行期里取不到封面的书（按 `scope|bookPath` 隔离）。不记的话，列表每次
  /// 滚到这本书都会重新发一次失败的请求；不隔离的话，A 服务器失败会让 B 也不显示。
  static final Set<String> _failed = {};

  /// 正在下载的封面，同一路径共用一个任务（按 `scope|href` 隔离）。
  static final Map<String, Future<File?>> _inflight = {};

  File? _file;

  /// 自动生成的矢量书封（当真实封面找不到时的临时美化占位，不享有用户封面优先级）。
  File? _autoFallback;

  /// 上次开始加载时的 coverHref：详情页解析出封面或改回目录封面后，回到保活的书架
  /// 页（widget 复用、bookPath 不变）也能感知并重载。
  String? _loadedHref;

  /// 当前 [_file] 是不是用户亲手选的封面：自定义封面优先级最高，必须压过刮削图。
  bool _custom = false;

  /// 上次加载时用户自定义封面的版本号：变了（刚选了新封面）就强制重载。
  int _customRev = -1;
  bool _started = false;

  /// 加载代次：同一行复用到另一本书时，旧书还在 await 的加载结果必须作废，
  /// 否则晚到的旧封面会盖到新书上。
  int _generation = 0;

  String get _scopeKey => _scopeOf(widget.scopeKey, widget.config);

  static String _scopeOf(String scopeKey, WebDavConfig? config) => scopeKey.isNotEmpty
      ? scopeKey
      : (config == null ? WebDavStore.currentScopeKey : WebDavApi(config).scopeKey);

  String get _coverKey => '$_scopeKey|${widget.bookPath}';

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(covariant BookCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    final customRev = WebDavStore.customCoverVersionOf(widget.bookPath, scopeKey: _scopeKey);
    final hrefNow = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
    final scopeChanged = _scopeKey != _scopeOf(oldWidget.scopeKey, oldWidget.config);
    if (oldWidget.bookPath != widget.bookPath ||
        scopeChanged ||
        customRev != _customRev ||
        hrefNow != _loadedHref) {
      // coverHref 变了（比如详情页刚解析出真封面）说明上次失败已过时，允许重试。
      if (hrefNow != _loadedHref) _failed.remove(_coverKey);
      _file = null;
      _autoFallback = null;
      _custom = false;
      _started = false;
      // 旧书/旧书库还在飞的加载结果直接作废。
      _generation++;
      _start();
    }
  }

  void _start() {
    if (_started) return;
    _started = true;
    final generation = ++_generation;
    _customRev = WebDavStore.customCoverVersionOf(widget.bookPath, scopeKey: _scopeKey);
    _loadedHref = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
    unawaited(_loadLocal(generation));
  }

  bool _isCurrent(int generation) => mounted && generation == _generation;

  void _showAutoFallback(int generation) {
    final fb = _autoFallback;
    if (!_isCurrent(generation) || fb == null || _file != null) return;
    setState(() {
      _file = fb;
      // 不标成用户自定义封面：这样后续刮削到网络封面（metaCoverUrl）时仍能正常显示。
      _custom = false;
    });
  }

  Future<void> _loadLocal(int generation) async {
    // 用户亲手选的封面优先级最高（自定义封面是用户数据，不依赖服务器和刮削）。
    // 版本号为 0 表示没设过：不用去碰 Documents 目录（测试环境也没有平台通道）。
    final customPath = _customRev > 0
        ? await WebDavStore.loadCustomCover(widget.bookPath, scopeKey: _scopeKey)
        : null;
    if (!_isCurrent(generation)) return;
    final isAutoVector = customPath != null &&
        WebDavStore.isAutoCustomCover(widget.bookPath, scopeKey: _scopeKey);
    if (customPath != null && !isAutoVector) {
      setState(() {
        _file = File(customPath);
        _custom = true;
      });
      return;
    }
    if (isAutoVector) {
      // 自动生成的矢量书封只当兜底占位：先继续找服务器目录封面，找到了盖过它。
      _autoFallback = File(customPath);
    }

    final saved = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
    if (saved == null || (saved == WebDavStore.noCover && WebDavStore.isNoCoverStale(widget.bookPath, scopeKey: _scopeKey))) {
      // 还不知道这本书的目录里有没有图（或上次的「无封面」负缓存已过期）：限流后台查一次。
      _CoverQueue.run(() async {
        if (!_isCurrent(generation)) return;
        final href = await _resolveHref(generation);
        if (href != null && _isCurrent(generation)) {
          await _loadHref(href, generation);
          if (!_isCurrent(generation)) return;
        }
        _showAutoFallback(generation);
      });
      return;
    }
    await _loadHref(saved, generation);
    if (!_isCurrent(generation)) return;
    _showAutoFallback(generation);
  }

  Future<void> _loadHref(String href, int generation) async {
    if (href == WebDavStore.noCover || _failed.contains(_coverKey)) return;
    final file = await WebDavCacheManager.cachedCoverFile(href, scopeKey: _scopeKey);
    if (!_isCurrent(generation)) return;
    if (file != null) {
      _failed.remove(_coverKey);
      setState(() {
        _file = file;
        _custom = false;
      });
      return;
    }
    // 内嵌封面不是 WebDAV 上的图片文件，不能直接按图片 URL 去下载；但本地封面缓存
    // 可能被「清系统缓存」删过——去音频标签里把内嵌封面重新读出来（优先读章节磁盘缓存）。
    if (href.startsWith(WebDavChapters.embeddedCoverPrefix)) {
      final restored = await _restoreEmbeddedCover(href, generation);
      if (!_isCurrent(generation)) return;
      if (restored != null) {
        _failed.remove(_coverKey);
        setState(() {
          _file = restored;
          _custom = false;
        });
      } else {
        _failed.add(_coverKey);
      }
      return;
    }
    final coverKey = _coverKey;
    final config = widget.config;
    _CoverQueue.run(() async {
      if (!_isCurrent(generation)) return;
      final saved = await _fetchCover(config, href, _scopeKey);
      if (!_isCurrent(generation)) return;
      if (saved == null) {
        _failed.add(coverKey);
        return;
      }
      _failed.remove(coverKey);
      setState(() {
        _file = saved;
        _custom = false;
      });
    });
  }

  /// 本地封面缓存被清后，重新从对应音频文件的内嵌标签恢复封面（同一 href 去重并发）。
  Future<File?> _restoreEmbeddedCover(String href, int generation) async {
    final config = widget.config;
    if (config == null || WebDavApi(config).scopeKey != _scopeKey) return null;
    final key = 'embedded-restore|$_scopeKey|$href';
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = () async {
      try {
        final entries = await WebDavDirCache.list(WebDavApi(config), widget.bookPath);
        if (!_isCurrent(generation)) return null;
        for (final entry in entries) {
          if (!WebDavPlayback.isAudioEntry(entry)) continue;
          if (WebDavChapters.embeddedCoverHref(_scopeKey, entry.hrefPath) != href) continue;
          return await WebDavChapters.adoptEmbeddedCover(
            config: config,
            bookPath: widget.bookPath,
            entry: entry,
          );
        }
        return null;
      } catch (e) {
        LogUtils.loge('WEBDAV', 'restore embedded cover failed: $e');
        return null;
      } finally {
        _inflight.remove(key);
      }
    }();
    _inflight[key] = future;
    return future;
  }

  /// 取封面字节并落盘；失败返回 null。
  static Future<File?> _fetchCover(WebDavConfig? config, String href, String scopeKey) {
    // 同一相对路径在两家服务器上是两张不同的图：在途任务按书库隔离。
    final resolvedScope = scopeKey.isNotEmpty
        ? scopeKey
        : (config == null ? WebDavStore.currentScopeKey : WebDavApi(config).scopeKey);
    final key = '$resolvedScope|$href';
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = () async {
      try {
        if (config == null) return null;
        final bytes = await WebDavApi(config).downloadBytes(href, maxBytes: 6 * 1024 * 1024);
        if (bytes == null) return null;
        return await WebDavCacheManager.saveCoverBytes(href, bytes, scopeKey: resolvedScope);
      } finally {
        _inflight.remove(key);
      }
    }();
    _inflight[key] = future;
    return future;
  }

  /// 列一次书目录，找出封面文件并把结果（包括「没有封面」）记住。
  Future<String?> _resolveHref(int generation) async {
    final config = widget.config;
    final bookPath = widget.bookPath;
    if (config == null) return null;
    try {
      final entries = await WebDavDirCache.list(WebDavApi(config), bookPath);
      final cover = WebDavPlayback.pickCoverEntry(entries);
      WebDavStore.saveCoverHref(bookPath, cover?.hrefPath ?? WebDavStore.noCover, scopeKey: _scopeKey);
      if (_isCurrent(generation)) _loadedHref = cover?.hrefPath ?? WebDavStore.noCover;
      return cover?.hrefPath;
    } catch (e) {
      if (_isCurrent(generation)) _failed.add(_coverKey);
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(widget.radius);
    final scraped = widget.metaCoverUrl.trim();
    final davCover = ClipRRect(borderRadius: borderRadius, child: _davCover());
    // 用户自定义封面最高优先级：即使这本书刮削过封面，选了本地图也要显示本地图。
    final cover = scraped.isEmpty || _custom
        ? davCover
        : ClipRRect(
            borderRadius: borderRadius,
            child: Image.network(
              scraped,
              // 豆瓣这类图床有防盗链，要带 Referer。
              headers: WebDavMetadata.coverHeaders(scraped),
              // 按调用方的显示尺寸解码，别把大图整张读进内存。
              cacheWidth: widget.cacheWidth,
              fit: BoxFit.cover,
              // 网络刮削图加载途中（或慢到快超时还没报错）先显示本地/目录封面，
              // 不让卡片空着一块——这也是「明明有封面却看着像没加载」的来源之一。
              frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                if (wasSynchronouslyLoaded || frame != null) return child;
                return davCover;
              },
              errorBuilder: (_, _, _) => davCover,
            ),
          );
    // 未听（null/0/NaN）不占角标；听完显示「完」；在听显示整型百分比。
    final fraction = widget.progressFraction;
    if (fraction == null || fraction.isNaN || fraction <= 0) return cover;
    final finished = fraction >= 1;
    return ClipRRect(
      borderRadius: borderRadius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          cover,
          Positioned(
            right: 6,
            bottom: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                finished ? 'webdav.cover_finished'.tr() : '${(fraction * 100).round()}%',
                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _davCover() {
    final file = _file;
    if (file == null) return CoverPlaceholder(label: widget.label, iconSize: widget.iconSize);
    return Image.file(
      file,
      fit: BoxFit.cover,
      // 按调用方的显示尺寸解码，别把 3000px 的扫描图整张读进内存。
      cacheWidth: widget.cacheWidth,
      errorBuilder: (_, _, _) => CoverPlaceholder(label: widget.label, iconSize: widget.iconSize),
    );
  }
}

/// 进度条/拖动条。拖动时只改显示，松手才 seek：边拖边 seek 会让流媒体不停重新缓冲。
class AppSeekBar extends StatefulWidget {
  const AppSeekBar({
    super.key,
    required this.duration,
    required this.position,
    required this.buffered,
    required this.onSeek,
    this.dragTarget,
    this.activeColor,
    this.trackColor,
    this.height = 34,
    this.trackHeight = 9,
  });

  final Duration duration;
  final Duration position;

  /// 已经缓冲到的位置。
  final Duration buffered;
  final ValueChanged<Duration> onSeek;

  /// 拖动落点往外报：按下/移动时报落点时长，松手/取消时报 null。
  /// 播放页用它把下方「已播/剩余」标签临时换成落点时间；不传就维持老行为。
  final ValueNotifier<Duration?>? dragTarget;
  final Color? activeColor;
  final Color? trackColor;
  final double height;

  /// 轨道粗细。播放页用 8-10 的粗圆角轨道。
  final double trackHeight;

  @override
  State<AppSeekBar> createState() => _AppSeekBarState();
}

class _AppSeekBarState extends State<AppSeekBar> {
  /// 拖动中的目标位置（毫秒）；不为 null 时进度条显示它而不是真实播放位置。
  double? _dragMs;

  double get _maxMs => math.max(1.0, widget.duration.inMilliseconds.toDouble());

  double _msAt(Offset local, double width) => (local.dx / math.max(1.0, width)).clamp(0.0, 1.0) * _maxMs;

  @override
  Widget build(BuildContext context) {
    final active = widget.activeColor ?? Theme.of(context).colorScheme.primary;
    final track = widget.trackColor ?? AppUi.seekTrack(context);
    final shownMs = math.min(_dragMs ?? widget.position.inMilliseconds.toDouble(), _maxMs);
    final shownFactor = (shownMs / _maxMs).clamp(0.0, 1.0);
    final bufferedFactor = (widget.buffered.inMilliseconds / _maxMs).clamp(0.0, 1.0);
    final dragging = _dragMs != null;
    final trackRadius = BorderRadius.circular(widget.trackHeight / 2);

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            final target = _msAt(event.localPosition, width);
            setState(() => _dragMs = target);
            widget.dragTarget?.value = Duration(milliseconds: target.round());
          },
          onPointerMove: (event) {
            final target = _msAt(event.localPosition, width);
            setState(() => _dragMs = target);
            widget.dragTarget?.value = Duration(milliseconds: target.round());
          },
          onPointerUp: (event) {
            // 用拖动过程中最后算出的目标点（松手触点常有轻微抖动/偏移），
            // 并且先把状态清干净再回调：回调里若触发父层移除本组件，也不会再 setState。
            final target = _dragMs ?? _msAt(event.localPosition, width);
            setState(() => _dragMs = null);
            widget.dragTarget?.value = null;
            widget.onSeek(Duration(milliseconds: target.round()));
          },
          onPointerCancel: (_) {
            setState(() => _dragMs = null);
            widget.dragTarget?.value = null;
          },
          child: SizedBox(
            height: widget.height,
            child: Center(
              child: SizedBox(
                height: widget.trackHeight,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      decoration: BoxDecoration(color: track, borderRadius: trackRadius),
                    ),
                    FractionallySizedBox(
                      widthFactor: bufferedFactor,
                      child: Container(
                        decoration: BoxDecoration(
                          color: active.withValues(alpha: 0.35),
                          borderRadius: trackRadius,
                        ),
                      ),
                    ),
                    FractionallySizedBox(
                      widthFactor: shownFactor,
                      child: Container(
                        decoration: BoxDecoration(color: active, borderRadius: trackRadius),
                      ),
                    ),
                    // 圆钮跟着进度走；拖动时放大。
                    FractionallySizedBox(
                      widthFactor: shownFactor,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 140),
                          width: dragging ? 20 : 14,
                          height: dragging ? 20 : 14,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.25),
                                blurRadius: dragging ? 10 : 5,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 播放中的三根跳条；暂停时静止。
class PlayingIndicator extends StatefulWidget {
  const PlayingIndicator({super.key, required this.playing, this.color});

  final bool playing;
  final Color? color;

  @override
  State<PlayingIndicator> createState() => _PlayingIndicatorState();
}

class _PlayingIndicatorState extends State<PlayingIndicator> with SingleTickerProviderStateMixin {
  late final AnimationController _controller =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(covariant PlayingIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (widget.playing && !_reduceMotion) {
      if (!_controller.isAnimating) _controller.repeat();
    } else {
      _controller.stop();
      _controller.value = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? Theme.of(context).colorScheme.primary;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final phase = _controller.value * 2 * math.pi;
        return Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const SizedBox(width: 2),
              Container(
                width: 3,
                height: 4 + 10 * (0.5 + 0.5 * math.sin(phase + i * 1.3)),
                decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(2)),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// 底部迷你播放条：有内容载入播放器时显示，点一下回到播放页。
class WebDavMiniPlayer extends StatefulWidget {
  const WebDavMiniPlayer({super.key, this.attachedToNav = false});

  /// 贴在五 Tab 底栏上方：去掉外边距/圆角，改为整条扁平样式。
  final bool attachedToNav;

  @override
  State<WebDavMiniPlayer> createState() => _WebDavMiniPlayerState();
}

class _WebDavMiniPlayerState extends State<WebDavMiniPlayer> {
  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<PlayPositionEvent>? _positionSub;
  MediaItem? _item;
  String _positionText = '';
  double _fraction = 0;

  @override
  void initState() {
    super.initState();
    _item = PlayerUtils.getCurrentMediaItem();
    _positionText = AppUi.formatDuration(player.position);
    _updateFraction(player.position, player.duration);
    _statusSub = eventBus.on<PlayStatusEvent>().listen((_) => _refreshItem());
    _positionSub = eventBus.on<PlayPositionEvent>().listen((event) {
      // 播放进度一秒变一次就够了，别跟着进度流每帧重建。
      final text = AppUi.formatSeconds(event.currentSyncDuration ?? 0);
      final nextFraction = _fractionOf(player.position, player.duration);
      if ((text == _positionText && nextFraction == _fraction) || !mounted) return;
      setState(() {
        _positionText = text;
        _fraction = nextFraction;
      });
    });
  }

  static double _fractionOf(Duration position, Duration? duration) {
    final total = duration?.inMilliseconds ?? 0;
    if (total <= 0) return 0;
    return (position.inMilliseconds / total).clamp(0.0, 1.0);
  }

  void _updateFraction(Duration position, Duration? duration) {
    _fraction = _fractionOf(position, duration);
  }

  void _refreshItem() {
    if (!mounted) return;
    setState(() {
      _item = PlayerUtils.getCurrentMediaItem();
      _positionText = AppUi.formatDuration(player.position);
      _fraction = _fractionOf(player.position, player.duration);
    });
  }

  void _togglePlay() {
    // 播完后 playing 仍是 true、play() 不重启：回卷到开头重播。
    if (player.processingState == ProcessingState.completed) {
      WebDavPlayback.noteUserPlay();
      unawaited(WebDavPlayback.replayFromStart());
      return;
    }
    if (player.playing) {
      WebDavPlayback.noteUserPause();
      unawaited(PlayerUtils.pause());
      return;
    }
    WebDavPlayback.noteUserPlay();
    PlayerUtils.startPlayback();
  }

  /// 能不能切下一集。
  ///
  /// ❗不能只看 player.hasNext：completed（刚播完一集，正是最想点「下一集」的时候）
  /// 和出错边界上平台经常误报 false，按钮会变灰；而 WebDAV 的队列下标 / 部分队列
  /// 补缓存明明还有下一集。与 WebDavPlayback._advanceAfterCompleted 同口径。
  bool _canGoNext() {
    if (player.hasNext) return true;
    final seq = player.sequenceState;
    final idx = seq.currentIndex ?? player.currentIndex;
    if (idx != null && idx + 1 < seq.sequence.length) return true;
    final now = WebDavPlayback.nowPlaying();
    if (now == null) return false;
    if (now.fileCount > 0 && now.fileIndex >= 0 && now.fileIndex + 1 < now.fileCount) return true;
    // 部分队列播到末尾：next() 还能从磁盘把后续缓存集补进队列。
    return now.partial;
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _positionSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = _item;
    if (item == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final coverUri = item.artUri;
    final privacy = item.extras?['webdavPrivacy'] == true;
    final album = privacy ? 'webdav.now_playing'.tr() : (item.album?.trim() ?? '');
    final playing = player.playing && player.processingState != ProcessingState.completed;
    final radius = BorderRadius.circular(20);

    final attached = widget.attachedToNav;
    final content = Semantics(
      container: true,
      button: true,
      label: 'player.open_player'.tr(),
      child: GestureDetector(
        onTap: () => Get.to<void>(() => const Player()),
        child: Container(
        // 只给下限：系统字号调大时两行字会变高，写死高度会被裁掉。
        constraints: BoxConstraints(minHeight: attached ? 58 : 62),
        padding: EdgeInsets.fromLTRB(12, attached ? 6 : 8, 6, attached ? 6 : 8),
        decoration: BoxDecoration(
          // 贴底栏时与页面同为近黑；独立页面保留圆角卡片形态。
          color: attached && AppUi.isDark(context) ? AppUi.pageBackground(context) : AppUi.cardColor(context),
          borderRadius: attached ? BorderRadius.zero : radius,
          border: attached
              ? Border(top: BorderSide(color: AppUi.divider(context)))
              : Border.all(color: AppUi.divider(context)),
          boxShadow: attached || AppUi.isDark(context) ? null : [AppUi.softShadow()],
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(attached ? 10 : 12),
              child: SizedBox(
                width: 44,
                height: 44,
                child: coverUri == null
                    ? const CoverPlaceholder(iconSize: 20)
                    : coverUri.scheme == 'file'
                        ? Image.file(
                            File.fromUri(coverUri),
                            cacheWidth: 176,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => const CoverPlaceholder(iconSize: 20),
                          )
                        : Image.network(
                            coverUri.toString(),
                            headers: item.artHeaders,
                            cacheWidth: 176,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => const CoverPlaceholder(iconSize: 20),
                          ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              // 必须 min：bottomNavigationBar 槽位给的高度上限是整屏那么高，
              // 默认 max 会有多少占多少，播放条就被撑成整屏幕布、盖住整个书架
              // （真机表现：回首页看到「白页 + 悬在屏幕正中的播放条」）。
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    album.isNotEmpty ? album : item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${item.title} · $_positionText',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'player.next'.tr(),
              style: IconButton.styleFrom(
                disabledForegroundColor: AppUi.textTertiary(context),
              ),
              onPressed: _canGoNext()
                  ? () {
                      WebDavSleepTimer.noteInteraction();
                      unawaited(WebDavPlayback.next());
                    }
                  : null,
              icon: const Icon(Icons.skip_next_rounded),
            ),
            const SizedBox(width: 2),
            Tooltip(
              message: playing ? 'player.pause'.tr() : 'player.play'.tr(),
              child: Semantics(
                button: true,
                label: playing ? 'player.pause'.tr() : 'player.play'.tr(),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _togglePlay,
                  child: SizedBox(
                    width: 44,
                    height: 44,
                    child: Center(
                      child: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
                        child: Icon(
                          playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          color: scheme.onPrimary,
                          size: 24,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      ),
    );

    if (!attached) {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(10, 6, 10, 8),
        child: content,
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 顶部 2px 细进度线：与播放进度同步（参考的贴底迷你条结构）。
        ClipRect(
          child: LinearProgressIndicator(
            value: _fraction,
            minHeight: 2,
            color: scheme.primary,
            backgroundColor: AppUi.seekTrack(context),
          ),
        ),
        content,
      ],
    );
  }
}

// ------------------------------------------------------------------ 弹层

/// 统一风格的底部弹层：表面色 + 顶部 24 圆角，浅/深色共用 theme 表面。
Future<T?> showAppSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool isScrollControlled = false,
}) {
  final surface = Theme.of(context).bottomSheetTheme.backgroundColor ?? AppUi.cardColor(context);
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    useSafeArea: true,
    backgroundColor: surface,
    elevation: 0,
    barrierColor: Colors.black.withValues(alpha: 0.55),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    clipBehavior: Clip.antiAlias,
    builder: builder,
  );
}

/// 手动缓存范围：接下来 50 / 100 集，或到最后一集。
///
/// 返回 50 / 100 / 0（到最后一集）；null 表示取消。实际起点由调用方按
/// 「当前/上次听到的集」计算，已经缓存和已经听过的集不会被重新下载。
Future<int?> showCacheRangeSheet(BuildContext context) {
  return showAppSheet<int>(
    context,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetHeader('webdav.cache_range_title'.tr(), subtitle: 'webdav.cache_range_sub'.tr()),
          for (final (value, key) in const [
            (50, 'webdav.cache_next_50'),
            (100, 'webdav.cache_next_100'),
            (0, 'webdav.cache_to_end'),
          ])
            ListTile(
              title: Text(
                key.tr(),
                style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(sheetContext)),
              ),
              onTap: () => Navigator.of(sheetContext).pop(value),
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

class AppSheetHeader extends StatelessWidget {
  const AppSheetHeader(this.title, {super.key, this.subtitle});

  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final subtitle = this.subtitle;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context))),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(subtitle, style: TextStyle(fontSize: 12.5, height: 1.5, color: AppUi.textSecondary(context))),
          ],
        ],
      ),
    );
  }
}

class AppSheetAction {
  const AppSheetAction({required this.icon, required this.label, required this.onTap, this.color});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  /// 不传就是主题色。
  final Color? color;
}

/// 操作菜单（长按书、文件夹时弹）。
Future<void> showAppActionSheet(BuildContext context, {String? title, required List<AppSheetAction> actions}) {
  return showAppSheet<void>(
    context,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (title != null) AppSheetHeader(title),
            for (final action in actions)
              ListTile(
                leading: Icon(action.icon, color: action.color),
                title: Text(
                  action.label,
                  style: TextStyle(fontSize: 15, color: action.color ?? AppUi.textPrimary(sheetContext)),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  action.onTap();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    ),
  );
}

/// 主色渐变按钮。
class AppGradientButton extends StatelessWidget {
  const AppGradientButton({super.key, required this.label, required this.onTap, this.icon, this.expand = true});

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;

  /// 占满一行；false 时按内容宽度。
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final onPrimary = scheme.onPrimary;
    const radius = AppUi.buttonRadius;
    final enabled = onTap != null;
    final button = Material(
      // 禁用态也要看得出来（比如配置页保存/测试中按钮不可点），不然颜色照旧亮着。
      color: enabled ? scheme.primary : scheme.primary.withValues(alpha: 0.4),
      borderRadius: BorderRadius.circular(radius),
      child: InkWell(
        borderRadius: BorderRadius.circular(radius),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 50),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
            child: Row(
              mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[Icon(icon, size: 20, color: onPrimary), const SizedBox(width: 8)],
                Text(
                  label,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: onPrimary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return expand ? SizedBox(width: double.infinity, child: button) : button;
  }
}

/// 设置行：图标 + 标题/副标题 + 开关。点整行也能切换。
class AppSwitchRow extends StatelessWidget {
  const AppSwitchRow({
    super.key,
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.iconColor,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  /// 不传就是主题色。
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => onChanged(!value),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              _leading(context, icon, iconColor ?? Theme.of(context).colorScheme.primary),
              const SizedBox(width: 12),
              Expanded(child: _titleBlock(context, title, subtitle)),
              Switch(value: value, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}

/// 设置行：图标 + 标题/副标题 + 箭头（或右侧文字）。
class AppNavRow extends StatelessWidget {
  const AppNavRow({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.trailingText,
    this.iconColor,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final String? trailingText;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final text = trailingText;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          child: Row(
            children: [
              _leading(context, icon, iconColor ?? Theme.of(context).colorScheme.primary),
              const SizedBox(width: 12),
              Expanded(child: _titleBlock(context, title, subtitle)),
              const SizedBox(width: 8),
              if (text != null)
                Text(text, style: TextStyle(fontSize: 14, color: AppUi.textSecondary(context))),
              Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _titleBlock(BuildContext context, String title, String? subtitle) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
      ),
      if (subtitle != null) ...[
        const SizedBox(height: 2),
        Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 13, height: 1.35, color: AppUi.textSecondary(context)),
        ),
      ],
    ],
  );
}

Widget _leading(BuildContext context, IconData icon, Color color) =>
    AppIconBox(icon: icon, color: color, size: 44);
