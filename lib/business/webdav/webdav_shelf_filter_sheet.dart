import 'package:echoread/business/webdav/webdav_shelf_sections.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 抽屉里一个分类选项：[value] 是写进 `ShelfFilterState.category` 的值
/// （预设 key 或自定义名），[label] 是展示文本。
class ShelfCategoryOption {
  const ShelfCategoryOption({required this.value, required this.label});

  final String value;
  final String label;
}

/// 书架筛选抽屉：状态 / 分类 / 排序 三组选项 + 重置。
///
/// 改动即回调 [onChanged]，书架实时刷新；「重置」回调 [onReset] 并收起
/// 抽屉。分类选项由书架页传入（预设 + 自定义），「全部 / 未分类」固定在
/// 分类组首位，语义与旧版零散 chips 完全一致。
class WebDavShelfFilterSheet extends StatefulWidget {
  const WebDavShelfFilterSheet({
    super.key,
    required this.state,
    required this.categories,
    required this.onChanged,
    required this.onReset,
  });

  /// 打开抽屉时的筛选快照。
  final ShelfFilterState state;

  /// 可选分类（预设 + 自定义），不含「全部 / 未分类」。
  final List<ShelfCategoryOption> categories;

  /// 任一选项变动：把新状态即时回给书架。
  final ValueChanged<ShelfFilterState> onChanged;

  /// 「重置」：书架回到无筛选状态。
  final VoidCallback onReset;

  /// 弹出筛选抽屉。
  static Future<void> show(
    BuildContext context, {
    required ShelfFilterState state,
    required List<ShelfCategoryOption> categories,
    required ValueChanged<ShelfFilterState> onChanged,
    required VoidCallback onReset,
  }) {
    return showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) => WebDavShelfFilterSheet(
        state: state,
        categories: categories,
        onChanged: onChanged,
        onReset: onReset,
      ),
    );
  }

  @override
  State<WebDavShelfFilterSheet> createState() => _WebDavShelfFilterSheetState();
}

class _WebDavShelfFilterSheetState extends State<WebDavShelfFilterSheet> {
  late ShelfFilterState _state = widget.state;

  void _update(ShelfFilterState next) {
    setState(() => _state = next);
    widget.onChanged(next);
  }

  Widget _groupLabel(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
      child: Text(
        text,
        style: AppUi.sectionTitleStyle(context),
      ),
    );
  }

  Widget _chipWrap(BuildContext context, List<Widget> chips) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Wrap(spacing: 8, runSpacing: 8, children: chips),
    );
  }

  Widget _chip(BuildContext context, {required String label, required bool selected, required VoidCallback onTap}) {
    final primary = Theme.of(context).colorScheme.primary;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: selected ? primary : AppUi.textSecondary(context),
        ),
      ),
      selected: selected,
      onSelected: (_) => onTap(),
      showCheckmark: false,
      selectedColor: AppUi.primaryContainer(context),
      backgroundColor: AppUi.fillColor(context),
      side: BorderSide(color: selected ? primary.withValues(alpha: 0.5) : Colors.transparent),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        // 分类多时抽屉可滚，但不遮住大半屏。
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(top: 10),
                decoration: BoxDecoration(color: AppUi.divider(context), borderRadius: BorderRadius.circular(2)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 12, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'webdav.filter_title'.tr(),
                      style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      widget.onReset();
                      Navigator.of(context).pop();
                    },
                    child: Text(
                      'webdav.filter_reset'.tr(),
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            _groupLabel(context, 'webdav.filter_status'.tr()),
            _chipWrap(
              context,
              [
                for (final (status, label) in [
                  (ShelfFilterStatus.all, 'webdav.filter_all'.tr()),
                  (ShelfFilterStatus.listening, 'webdav.filter_listening'.tr()),
                  (ShelfFilterStatus.finished, 'webdav.filter_finished'.tr()),
                  (ShelfFilterStatus.offline, 'webdav.filter_offline'.tr()),
                ])
                  _chip(
                    context,
                    label: label,
                    selected: _state.status == status,
                    onTap: () => _update(_state.copyWith(status: status)),
                  ),
              ],
            ),
            _groupLabel(context, 'webdav.filter_category'.tr()),
            _chipWrap(
              context,
              [
                _chip(
                  context,
                  label: 'webdav.category_all'.tr(),
                  selected: !_state.uncategorizedOnly && _state.category == null,
                  onTap: () => _update(_state.copyWith(category: null, uncategorizedOnly: false)),
                ),
                _chip(
                  context,
                  label: 'webdav.category_uncategorized'.tr(),
                  selected: _state.uncategorizedOnly,
                  onTap: () => _update(_state.copyWith(category: null, uncategorizedOnly: true)),
                ),
                for (final option in widget.categories)
                  _chip(
                    context,
                    label: option.label,
                    selected: !_state.uncategorizedOnly && _state.category == option.value,
                    onTap: () => _update(_state.copyWith(category: option.value, uncategorizedOnly: false)),
                  ),
              ],
            ),
            _groupLabel(context, 'webdav.filter_sort'.tr()),
            _chipWrap(
              context,
              [
                _chip(
                  context,
                  label: 'webdav.sort_recent'.tr(),
                  selected: _state.sortByRecent,
                  onTap: () => _update(_state.copyWith(sortByRecent: true)),
                ),
                _chip(
                  context,
                  label: 'webdav.sort_name'.tr(),
                  selected: !_state.sortByRecent,
                  onTap: () => _update(_state.copyWith(sortByRecent: false)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
