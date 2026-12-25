import 'package:echoread/business/webdav/webdav_cache_manage_page.dart';
import 'package:echoread/business/webdav/webdav_change_watcher.dart';
import 'package:echoread/business/webdav/webdav_history_page.dart';
import 'package:echoread/business/webdav/webdav_library_page.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_settings_root_page.dart';
import 'package:echoread/business/webdav/webdav_stats_page.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 五 Tab 主壳：书架 / 历史 / 统计 / 缓存 / 设置。
///
/// 只构建访问过的 Tab（IndexedStack 保状态）：缓存管理页首次打开会扫盘，
/// 启动时不该为它付成本。迷你播放条贴在 Tab 栏上方，播放页仍是盖在上面的全屏页。
class WebDavTabShell extends StatefulWidget {
  const WebDavTabShell({super.key, required this.config});

  final WebDavConfig config;

  @override
  State<WebDavTabShell> createState() => _WebDavTabShellState();
}

class _WebDavTabShellState extends State<WebDavTabShell> {
  int _index = 0;
  final Map<int, Widget> _pages = {};

  @override
  void initState() {
    super.initState();
    // 首屏书架立即构建；其余 Tab 首次点击时再构建。
    _pages[0] = WebDavLibraryPage(embedded: true, activeListenable: _shelfActive);
  }

  /// 书架 Tab 是否在前台：IndexedStack 会保活，不可见时书架不该继续每 5 秒
  /// 重建（省电）。书架页监听它来停/起播放节拍。
  final ValueNotifier<bool> _shelfActive = ValueNotifier<bool>(true);

  @override
  void dispose() {
    _shelfActive.dispose();
    super.dispose();
  }

  Widget _page(int index) {
    return _pages[index] ??= switch (index) {
      0 => WebDavLibraryPage(embedded: true, activeListenable: _shelfActive),
      1 => WebDavHistoryPage(config: widget.config, embedded: true),
      2 => const WebDavStatsPage(embedded: true),
      3 => const WebDavCacheManagePage(embedded: true),
      4 => const WebDavSettingsPage(embedded: true),
      _ => const SizedBox.shrink(),
    };
  }

  void _select(int index) {
    if (index == _index) return;
    _page(index);
    setState(() => _index = index);
    _shelfActive.value = index == 0;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 在非书架 Tab 按系统返回先回书架，而不是直接退出 App。
      canPop: _index == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _index != 0) {
          setState(() => _index = 0);
          _shelfActive.value = true;
        }
      },
      child: Scaffold(
        backgroundColor: AppUi.pageBackground(context),
        // 服务器上的更新（新的一集、新书）：后台查到就挂在内容上方一条横幅。
        body: WebDavChangeWatcher(
          config: widget.config,
          child: IndexedStack(
            index: _index,
            children: [
              for (var i = 0; i < 5; i++) _pages[i] ?? const SizedBox.shrink(),
            ],
          ),
        ),
        bottomNavigationBar: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const WebDavMiniPlayer(attachedToNav: true),
            _BottomNav(index: _index, onChanged: _select),
          ],
        ),
      ),
    );
  }
}

class _BottomNav extends StatelessWidget {
  const _BottomNav({required this.index, required this.onChanged});

  final int index;
  final ValueChanged<int> onChanged;

  static const _items = <({IconData icon, String key})>[
    (icon: Icons.menu_book_rounded, key: 'webdav.tab_shelf'),
    (icon: Icons.history_rounded, key: 'webdav.tab_history'),
    (icon: Icons.insights_rounded, key: 'webdav.tab_stats'),
    (icon: Icons.download_rounded, key: 'webdav.tab_cache'),
    (icon: Icons.settings_rounded, key: 'webdav.tab_settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Container(
      decoration: BoxDecoration(
        // 深色下底栏与页面同为近黑，仅用一条发丝线分隔（参考截图）。
        color: AppUi.isDark(context) ? AppUi.pageBackground(context) : AppUi.cardColor(context),
        border: Border(top: BorderSide(color: AppUi.divider(context))),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 62,
          child: Row(
            children: [
              for (var i = 0; i < _items.length; i++)
                Expanded(
                  child: _NavItem(
                    key: ValueKey<int>(i),
                    index: i,
                    icon: _items[i].icon,
                    label: _items[i].key.tr(),
                    selected: i == index,
                    primary: primary,
                    onTap: () => onChanged(i),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.index,
    required this.icon,
    required this.label,
    required this.selected,
    required this.primary,
    required this.onTap,
  });

  final int index;
  final IconData icon;
  final String label;
  final bool selected;
  final Color primary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? primary : AppUi.navUnselected(context);
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              key: ValueKey<String>('tab_pill_$index'),
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              width: 52,
              height: 28,
              decoration: BoxDecoration(
                color: selected ? AppUi.primaryContainer(context) : Colors.transparent,
                borderRadius: BorderRadius.circular(AppUi.navPillRadius),
              ),
              child: Icon(icon, size: 21, color: color),
            ),
            const SizedBox(height: 3),
            // 极大字号下标签会省略：长按显示完整名称。
            Tooltip(
              message: label,
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
