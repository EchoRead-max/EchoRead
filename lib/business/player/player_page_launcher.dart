import 'package:get/get.dart';

import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/utils/page_jump_throttle.dart';

/// 统一打开全屏播放页：600ms 内重复触发只 push 一次。
///
/// 返回的 Future 在播放页 pop 后完成（未跳转被节流时立即完成），
/// 与原先直接 `await Get.to<void>(() => const Player())` 的调用方兼容。
Future<void> openPlayerPage() async {
  if (!PageJumpThrottle.shared.allow('player_page')) return;
  await Get.to<void>(() => const Player());
}
