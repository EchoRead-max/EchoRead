#if canImport(AppIntents)
import AppIntents
import Flutter
import UIKit

/// Siri / 快捷指令的执行入口：通过 method channel 把指令转给 Dart 侧的播放器。
/// App 在后台出声时进程仍然活着，channel 可用；App 被杀后指令会把 App 冷拉起，
/// scene/keyWindow/rootViewController 可能都还没就绪——找不到就等 250ms 重试
/// （最多 8 秒），别把指令静默丢掉（用户只能再说一次）。
func echoreadInvokeFlutter(_ method: String) {
  DispatchQueue.main.async {
    echoreadTryInvoke(method, remaining: 32)
  }
}

private func echoreadTryInvoke(_ method: String, remaining: Int) {
  guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
    // 后台/锁屏被 Siri 拉起时可能还没有 isKeyWindow：退回第一个窗口，
    // 否则 8 秒重试全部空转，指令会被静默丢掉。
    let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
    let root = window.rootViewController
  else {
    if remaining > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        echoreadTryInvoke(method, remaining: remaining - 1)
      }
    }
    return
  }
  // 根控制器不一定直接是 FlutterViewController（可能有导航包装），向下找一层。
  var target: FlutterViewController? = root as? FlutterViewController
  if target == nil {
    var current: UIViewController? = root
    while let node = current, target == nil {
      target = node.children.compactMap { $0 as? FlutterViewController }.first
      current = node.children.first
    }
  }
  guard let flutter = target else {
    if remaining > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        echoreadTryInvoke(method, remaining: remaining - 1)
      }
    }
    return
  }
  let channel = FlutterMethodChannel(name: "echoread/intents", binaryMessenger: flutter.binaryMessenger)
  channel.invokeMethod(method, arguments: nil)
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
struct EchoPlayIntent: AppIntent {
  static var title: LocalizedStringResource = "播放"
  static var description = IntentDescription("开始或继续播放 EchoRead（不会暂停）")
  func perform() async throws -> some IntentResult {
    echoreadInvokeFlutter("play")
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoPauseIntent: AppIntent {
  static var title: LocalizedStringResource = "暂停"
  static var description = IntentDescription("暂停 EchoRead（不会开始播放）")
  func perform() async throws -> some IntentResult {
    echoreadInvokeFlutter("pause")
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
      intent: EchoPlayIntent(),
      phrases: [
        "用\(.applicationName)播放",
        "\(.applicationName)继续听",
      ],
      shortTitle: "播放",
      systemImageName: "play.fill"
    )
    AppShortcut(
      intent: EchoPauseIntent(),
      phrases: ["用\(.applicationName)暂停"],
      shortTitle: "暂停",
      systemImageName: "pause.fill"
    )
    AppShortcut(
      intent: EchoPlayPauseIntent(),
      phrases: ["\(.applicationName)播放暂停切换"],
      shortTitle: "播放 / 暂停",
      systemImageName: "arrow.triangle.2.circlepath"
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
