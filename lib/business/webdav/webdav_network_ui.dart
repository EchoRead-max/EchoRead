import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/webdav/webdav_settings_network_page.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

String networkTypeLabel(WebDavNetworkType type) => switch (type) {
      WebDavNetworkType.wifi => 'webdav.net_wifi'.tr(),
      WebDavNetworkType.cellular => 'webdav.net_cellular'.tr(),
      WebDavNetworkType.offline => 'webdav.net_offline'.tr(),
      WebDavNetworkType.other => 'webdav.net_other'.tr(),
      WebDavNetworkType.unknown => 'webdav.net_unknown'.tr(),
    };

IconData networkTypeIcon(WebDavNetworkType type) => switch (type) {
      WebDavNetworkType.wifi => Icons.wifi_rounded,
      WebDavNetworkType.cellular => Icons.signal_cellular_alt_rounded,
      WebDavNetworkType.offline => Icons.cloud_off_rounded,
      WebDavNetworkType.other => Icons.language_rounded,
      WebDavNetworkType.unknown => Icons.help_outline_rounded,
    };

/// 网络状态条（放在书架顶部）。
///
/// Wi-Fi 下不显示，不打扰。移动网络下一行灰字说明现在的流量策略，点「设置」直接
/// 改开关。没网时换成醒目的一条，说明只能听已缓存的，带「重试」。
class WebDavNetworkBanner extends StatelessWidget {
  const WebDavNetworkBanner({super.key, this.onRetry});

  /// 离线条上「重试」按下时调用（一般是重新扫描书架）。
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<WebDavNetworkType>(
      valueListenable: WebDavNetwork.status,
      builder: (context, type, _) {
        if (type != WebDavNetworkType.cellular && type != WebDavNetworkType.offline) {
          return const SizedBox.shrink();
        }
        final offline = type == WebDavNetworkType.offline;
        final accent = offline ? AppUi.danger(context) : AppUi.warning(context);
        final subtitle = offline
            ? 'webdav.net_offline_hint'.tr()
            : WebDavPrefs.wifiOnly
                ? 'webdav.net_cellular_wifi_only'.tr()
                : 'webdav.net_cellular_hint'.tr();
        return Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 8, AppUi.gutter, 10),
          child: Material(
            color: AppUi.tint(context, accent, offline ? 0.14 : 0.10),
            borderRadius: BorderRadius.circular(AppUi.radiusSmall),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
              child: Row(
                children: [
                  Icon(networkTypeIcon(type), size: 20, color: accent),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          networkTypeLabel(type),
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: accent),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          subtitle,
                          style: TextStyle(fontSize: 12, height: 1.35, color: AppUi.textPrimary(context)),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  if (offline)
                    TextButton(
                      onPressed: onRetry,
                      child: Text('webdav.net_retry'.tr()),
                    )
                  else
                    TextButton(
                      // 蜂窝横幅关心的是流量开关：直达「网络与流量」子页，
                      // 不必经过设置根页绕一圈。
                      onPressed: () => Get.to<void>(() => const WebDavSettingsNetworkPage()),
                      child: Text('webdav.net_settings'.tr()),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

Future<bool> _confirmCellular(BuildContext context, String message) async {
  final ok = await DialogUtils.showConfirmDialog(
    context: context,
    content: Text(message, style: const TextStyle(fontSize: 14.5, height: 1.5)),
    cancelText: 'webdav.cancel'.tr(),
    confirmText: 'webdav.confirm_cellular'.tr(),
    confirmColor: AppUi.warning(context),
  );
  return ok == true;
}

/// 移动网络下手动缓存之前问一句。[bytes] 是这本书的总大小，知道的话一起显示。
/// 不是流量网络、或者用户关掉了提醒，直接放行。
Future<bool> confirmCellularDownload(BuildContext context, {int? bytes}) async {
  if (!WebDavNetwork.isCellular || !WebDavPrefs.warnOnCellularDownload) return true;
  final size = bytes != null && bytes > 0 ? 'webdav.confirm_cellular_download_size'.tr(namedArgs: {'size': AppUi.formatBytes(bytes)}) : '';
  return _confirmCellular(context, '${'webdav.confirm_cellular_download'.tr()}$size');
}

/// 移动网络下播放还没缓存的书之前问一句。[uncached] 是没缓存的集数。
Future<bool> confirmCellularPlayback(BuildContext context, {required int uncached}) async {
  if (uncached <= 0 || !WebDavNetwork.isCellular || !WebDavPrefs.warnOnCellularPlayback) return true;
  return _confirmCellular(
    context,
    'webdav.confirm_cellular_playback'.tr(namedArgs: {'n': '$uncached'}),
  );
}
