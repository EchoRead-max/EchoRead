/// 播放按钮状态模型：语义上是「播放状态」而非 UI 组件私有类型，
/// 从 widgets 层上移到 events 层，消除事件层（PlayStatusEvent）对 UI 层的反向依赖。
/// widgets/animated_play_button.dart 通过 re-export 保持旧 import 路径兼容。
enum PlayButtonState { none, playing, paused, loading, buffing }
