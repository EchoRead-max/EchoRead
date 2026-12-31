part of 'webdav_ui.dart';

/// 统一风格的底部弹层：表面色 + 顶部 24 圆角，浅/深色共用 theme 表面。
Future<T?> showAppSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool isScrollControlled = false,
}) {
  final surface =
      Theme.of(context).bottomSheetTheme.backgroundColor ??
      AppUi.cardColor(context);
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    useSafeArea: true,
    backgroundColor: surface,
    elevation: 0,
    barrierColor: Colors.black.withValues(alpha: 0.55),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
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
          AppSheetHeader(
            'webdav.cache_range_title'.tr(),
            subtitle: 'webdav.cache_range_sub'.tr(),
          ),
          for (final (value, key) in const [
            (50, 'webdav.cache_next_50'),
            (100, 'webdav.cache_next_100'),
            (0, 'webdav.cache_to_end'),
          ])
            ListTile(
              title: Text(
                key.tr(),
                style: TextStyle(
                  fontSize: 14.5,
                  color: AppUi.textPrimary(sheetContext),
                ),
              ),
              onTap: () => Navigator.of(sheetContext).pop(value),
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

/// 手动缓存集数输入：「从已缓存位置往后按顺序缓存多少集」。
/// [startIndex] 为从 0 开始的第一集下标（按播放清单顺序），返回用户输入的集数，
/// null 表示取消。调用方负责按顺序截取并缓存。
Future<int?> showCacheCountSheet(
  BuildContext context, {
  required int startIndex,
  required int total,
  int cachedCount = 0,
}) {
  if (total <= 0) return Future<int?>.value(null);
  final start = startIndex.clamp(0, total).toInt();
  return showAppSheet<int>(
    context,
    isScrollControlled: true,
    builder: (sheetContext) => _CacheCountSheet(
      startIndex: start,
      total: total,
      cachedCount: cachedCount,
    ),
  );
}

class _CacheCountSheet extends StatefulWidget {
  const _CacheCountSheet({
    required this.startIndex,
    required this.total,
    required this.cachedCount,
  });

  final int startIndex;
  final int total;
  final int cachedCount;

  @override
  State<_CacheCountSheet> createState() => _CacheCountSheetState();
}

class _CacheCountSheetState extends State<_CacheCountSheet> {
  late final TextEditingController _controller = TextEditingController();
  int _count = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final remaining = widget.total - widget.startIndex;
    final primary = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppSheetHeader(
                'webdav.cache_count_title'.tr(),
                subtitle: 'webdav.cache_count_sub'.tr(),
              ),
              Text(
                'webdav.cache_count_range'.tr(
                  namedArgs: {
                    'start': '${widget.startIndex + 1}',
                    'remaining': '$remaining',
                    'total': '${widget.total}',
                  },
                ),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: AppUi.textSecondary(context),
                ),
              ),
              if (widget.cachedCount > 0) ...[
                const SizedBox(height: 4),
                Text(
                  'webdav.cache_cached_progress'.tr(
                    namedArgs: {'n': '${widget.cachedCount}'},
                  ),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: AppUi.textTertiary(context),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              TextField(
                controller: _controller,
                autofocus: true,
                keyboardType: TextInputType.number,
                textInputAction: TextInputAction.done,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: AppUi.textPrimary(context),
                ),
                decoration: InputDecoration(
                  hintText: 'webdav.cache_count_hint'.tr(),
                  suffixText: 'webdav.cache_count_unit'.tr(),
                  filled: true,
                  fillColor: AppUi.fillColor(context),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (value) {
                  setState(() => _count = int.tryParse(value.trim()) ?? 0);
                },
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 14),
              FilledButton(
                onPressed: _count <= 0 ? null : _submit,
                style: FilledButton.styleFrom(backgroundColor: primary),
                child: Text('webdav.cache_count_confirm'.tr()),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _submit() {
    final value = int.tryParse(_controller.text.trim()) ?? 0;
    if (value <= 0) return;
    final remaining = widget.total - widget.startIndex;
    final capped = value > remaining ? remaining : value;
    if (capped <= 0) return;
    Navigator.of(context).pop(capped);
  }
}
