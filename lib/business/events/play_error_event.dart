/// 播放器报错（加载失败、格式不支持、认证失败等），界面据此给用户提示。
class PlayErrorEvent {
  final String message;

  const PlayErrorEvent(this.message);
}
