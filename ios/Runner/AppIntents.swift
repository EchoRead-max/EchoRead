#if canImport(AppIntents)
import AppIntents
import Flutter
import UIKit

/// Siri / 快捷指令的执行入口：通过 method channel 把指令转给 Dart 侧的播放器。
/// App 在后台出声时进程仍然活着，channel 可用；App 被杀后指令会把 App 拉起，
/// Dart 侧的 handler 尚未注册的极小窗口内指令会被丢弃（再叫一次即可）。
func echoreadInvokeFlutter(_ method: String) {
  DispatchQueue.main.async {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
      let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
    else { return }
    // 根控制器不一定直接是 FlutterViewController（可能有导航包装），向下找一层。
    var target: FlutterViewController? = root as? FlutterViewController
    if target == nil {
      var current: UIViewController? = root
      while let node = current, target == nil {
        target = node.children.compactMap { $0 as? FlutterViewController }.first
        current = node.children.first
      }
    }
    guard let flutter = target else { return }
    let channel = FlutterMethodChannel(name: "echoread/intents", binaryMessenger: flutter.binaryMessenger)
    channel.invokeMethod(method, arguments: nil)
  }
}

@available(iOS 16.0, *)
struct EchoPlayPauseIntent: AppIntent {
  static var title: LocalizedStringResource = "播放 / 暂停"
  static var description = IntentDescription("切换 EchoRead 的播放和暂停")
  func perform() async throws -> some IntentResult {
    echoreadInvokeFlutter("playpause")
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoNextIntent: AppIntent {
  static var title: LocalizedStringResource = "下一集"
  static var description = IntentDescription("跳到 EchoRead 的下一集")
  func perform() async throws -> some IntentResult {
    echoreadInvokeFlutter("next")
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoPreviousIntent: AppIntent {
  static var title: LocalizedStringResource = "上一集"
  static var description = IntentDescription("回到 EchoRead 的上一集")
  func perform() async throws -> some IntentResult {
    echoreadInvokeFlutter("prev")
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoShortcutsProvider: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: EchoPlayPauseIntent(),
      phrases: [
        "用\(.applicationName)播放",
        "用\(.applicationName)暂停",
        "\(.applicationName)继续听",
      ],
      shortTitle: "播放 / 暂停",
      systemImageName: "play.fill"
    )
    AppShortcut(
      intent: EchoNextIntent(),
      phrases: ["用\(.applicationName)下一集"],
      shortTitle: "下一集",
      systemImageName: "forward.fill"
    )
    AppShortcut(
      intent: EchoPreviousIntent(),
      phrases: ["用\(.applicationName)上一集"],
      shortTitle: "上一集",
      systemImageName: "backward.fill"
    )
  }
}
#endif
