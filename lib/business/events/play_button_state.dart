/// 播放按钮状态模型：语义上是「播放状态」而非 UI 组件私有类型，
/// 放在 events 层，消除事件层（PlayStatusEvent）对 UI 层的反向依赖。
/// 使用方直接 import 本文件（旧的 widgets/animated_play_button.dart re-export 路径已移除）。
enum PlayButtonState { none, playing, paused, loading, buffing }
