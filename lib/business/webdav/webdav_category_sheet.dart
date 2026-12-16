import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 预设分类的图标，key 同 [WebDavStore.presetCategoryKeys]。
const Map<String, IconData> _presetIcons = {
  'fantasy_cultivation': Icons.auto_awesome_rounded,
  'urban_romance': Icons.favorite_border_rounded,
  'wuxia_xianxia': Icons.sports_martial_arts_rounded,
  'mystery_detective': Icons.travel_explore_rounded,
  'history_military': Icons.history_edu_rounded,
  'scifi_future': Icons.rocket_launch_rounded,
  'horror_supernatural': Icons.dark_mode_rounded,
  'classic_literature': Icons.menu_book_rounded,
  'others': Icons.category_rounded,
};

/// 「设分类」底部面板：9 个预设分类单选 + 自定义分类（输入即创建并选用）+ 清除分类。
/// [onChanged] 在分类真正写进存储后回调（书架用它刷新分类筛选和列表）。
class WebDavCategorySheet extends StatefulWidget {
  const WebDavCategorySheet({
    super.key,
    required this.bookPath,
    required this.bookName,
    this.onChanged,
  });

  final String bookPath;
  final String bookName;
  final VoidCallback? onChanged;

  static Future<void> show(
    BuildContext context, {
    required String bookPath,
    required String bookName,
    VoidCallback? onChanged,
  }) {
    return showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => WebDavCategorySheet(bookPath: bookPath, bookName: bookName, onChanged: onChanged),
    );
  }

  @override
  State<WebDavCategorySheet> createState() => _WebDavCategorySheetState();
}

class _WebDavCategorySheetState extends State<WebDavCategorySheet> {
  final TextEditingController _customController = TextEditingController();
  late final String? _selected = WebDavStore.categoryOf(widget.bookPath);
  late final List<String> _custom = WebDavStore.loadCustomCategories();

  @override
  void dispose() {
    _customController.dispose();
    super.dispose();
  }

  /// 选中（或清除）一个分类：写存储、关面板、通知调用方刷新。
  void _apply(String? id) {
    WebDavStore.setBookCategory(widget.bookPath, id);
    Navigator.of(context).pop();
    widget.onChanged?.call();
  }

  /// 输入即创建：合法就新建自定义分类并马上选用；重名/重预设只提示，不关面板。
  void _createAndApply() {
    final name = _customController.text.trim();
    if (name.isEmpty) return;
    if (!WebDavStore.addCustomCategory(name)) {
      ToastUtils.showError(context, 'webdav.category_custom_exists'.tr());
      return;
    }
    _apply(name);
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Padding(
      // 软键盘弹起时把内容顶上去，输入框不被遮住。
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppSheetHeader('webdav.category_sheet_title'.tr(), subtitle: widget.bookName),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final key in WebDavStore.presetCategoryKeys)
                      _buildOption(
                        context,
                        id: key,
                        label: WebDavStore.categoryLabel(key, context),
                        icon: _presetIcons[key] ?? Icons.category_rounded,
                      ),
                    const SizedBox(height: 14),
                    Text(
                      'webdav.category_custom'.tr(),
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textSecondary(context)),
                    ),
                    const SizedBox(height: 6),
                    for (final name in _custom)
                      _buildOption(context, id: name, label: name, icon: Icons.label_rounded),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _customController,
                            textInputAction: TextInputAction.done,
                            onChanged: (_) => setState(() {}),
                            onSubmitted: (_) => _createAndApply(),
                            cursorColor: primary,
                            style: TextStyle(fontSize: 14, color: AppUi.textPrimary(context)),
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: 'webdav.category_custom_hint'.tr(),
                              hintStyle: TextStyle(color: AppUi.textTertiary(context)),
                              filled: true,
                              fillColor: AppUi.fillColor(context),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            foregroundColor: primary,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                          onPressed: _customController.text.trim().isEmpty ? null : _createAndApply,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text('webdav.category_custom_add'.tr()),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppUi.danger(context),
                  side: BorderSide(color: AppUi.danger(context).withValues(alpha: 0.45)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                // 还没设过分类就没有可清除的，按钮置灰。
                onPressed: _selected == null ? null : () => _apply(null),
                icon: const Icon(Icons.clear_rounded, size: 18),
                label: Text('webdav.category_clear'.tr()),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOption(
    BuildContext context, {
    required String id,
    required String label,
    required IconData icon,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    final selected = _selected == id;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => _apply(id),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        decoration: BoxDecoration(
          color: selected ? AppUi.tint(context, primary, 0.12) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(icon, size: 20, color: selected ? primary : AppUi.textTertiary(context)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? primary : AppUi.textPrimary(context),
                ),
              ),
            ),
            Icon(
              selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
              size: 20,
              color: selected ? primary : AppUi.textTertiary(context),
            ),
          ],
        ),
      ),
    );
  }
}
