#if canImport(AppIntents)
import AppIntents
import Flutter
import UIKit

/// 指令没有被 Flutter 侧成功处理：Siri / 快捷指令据此反馈失败，
/// 而不是在 Flutter 还没处理完时就谎报完成。
struct EchoIntentError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// 只允许完成一次的回调盒子：Flutter 回包与超时定时器可能同时到达，谁先到算谁。
private final class EchoIntentOnce {
  private let lock = NSLock()
  private var done = false

  func finish(_ value: Bool, _ completion: @escaping (Bool) -> Void) {
    lock.lock()
    if done {
      lock.unlock()
      return
    }
    done = true
    lock.unlock()
    completion(value)
  }
}

/// Siri / 快捷指令的执行入口：通过 method channel 把指令转给 Dart 侧的播放器，
/// 并**等待 Dart 真正处理完再返回**。
///
/// 旧版 perform() 投递后立即返回成功：Flutter 还没处理完、甚至处理失败，
/// Siri 也已经提示「完成」。现在改为等待回包并带总时限：
///   * Dart 返回 true → 成功；
///   * Dart 返回 false 或抛错 → 抛 [EchoIntentError]，Siri 反馈失败；
///   * 超时（App 仍在冷启 / 网络缓冲）→ 指令已尽力投递，按「已接收」处理，
///     不让 Siri 长时间转圈，也不诱导用户重复说一遍。
/// App 在后台出声时进程仍然活着，channel 可用；App 被杀后指令会把 App 冷拉起，
/// scene/keyWindow/rootViewController 可能都还没就绪——找不到就等 250ms 重试，
/// 别把指令静默丢掉（用户只能再说一次）。
func echoreadInvokeFlutter(_ method: String, timeout: TimeInterval = 6.0, completion: @escaping (Bool) -> Void) {
  let deadline = Date().addingTimeInterval(timeout)
  DispatchQueue.main.async {
    echoreadTryInvoke(method, deadline: deadline, completion: completion)
  }
}

private func echoreadSceneRank(_ state: UIScene.ActivationState) -> Int {
  switch state {
  case .foregroundActive: return 0
  case .foregroundInactive: return 1
  default: return 2
  }
}

private func echoreadTryInvoke(_ method: String, deadline: Date, completion: @escaping (Bool) -> Void) {
  guard Date() < deadline else {
    completion(true)
    return
  }
  // 多 Scene（后台旧 Scene / iPad 多窗 / CarPlay）下不能随便取 .first：
  // 优先前台活跃且窗口已挂好 rootViewController 的 Scene。
  let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
  let sortedScenes = windowScenes.sorted {
    echoreadSceneRank($0.activationState) < echoreadSceneRank($1.activationState)
  }
  let scene = sortedScenes.first(where: { s in
    (s.windows.first(where: { $0.isKeyWindow && $0.rootViewController != nil })
      ?? s.windows.first(where: { $0.rootViewController != nil })) != nil
  }) ?? sortedScenes.first
  guard let scene = scene,
    // 后台/锁屏被 Siri 拉起时可能还没有 isKeyWindow：退回有根控制器的窗口，
    // 否则重试全部空转，指令会被静默丢掉。
    let window = scene.windows.first(where: { $0.isKeyWindow && $0.rootViewController != nil })
      ?? scene.windows.first(where: { $0.rootViewController != nil }),
    let root = window.rootViewController
  else {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      echoreadTryInvoke(method, deadline: deadline, completion: completion)
    }
    return
  }
  // 根控制器外面可能包着 TabBar / Navigation 等多层容器，沿 children.first 单链会漏；
  // 用队列做广度优先遍历整棵视图控制器树。
  var target: FlutterViewController? = nil
  var queue: [UIViewController] = [root]
  var head = 0
  while head < queue.count && target == nil {
    let node = queue[head]
    head += 1
    if let flutter = node as? FlutterViewController {
      target = flutter
      break
    }
    queue.append(contentsOf: node.children)
  }
  guard let flutter = target else {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      echoreadTryInvoke(method, deadline: deadline, completion: completion)
    }
    return
  }
  let channel = FlutterMethodChannel(name: "echoread/intents", binaryMessenger: flutter.binaryMessenger)
  let once = EchoIntentOnce()
  channel.invokeMethod(method, arguments: nil) { result in
    if let error = result as? FlutterError {
      NSLog("EchoRead intent \(method) failed: \(error.message ?? "")")
      once.finish(false, completion)
      return
    }
    if let handled = result as? Bool {
      once.finish(handled, completion)
      return
    }
    once.finish(true, completion)
  }
  // Flutter 迟迟不回（例如卡在原生层）：到 deadline 按已接收处理，避免 Siri 长时间等待。
  let remaining = max(0, deadline.timeIntervalSinceNow)
  DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
    once.finish(true, completion)
  }
}

private func echoreadPerform(_ method: String, timeout: TimeInterval = 6.0) async -> Bool {
  await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
    echoreadInvokeFlutter(method, timeout: timeout) { ok in
      continuation.resume(returning: ok)
    }
  }
}

@available(iOS 16.0, *)
struct EchoPlayPauseIntent: AppIntent {
  static var title: LocalizedStringResource = "播放 / 暂停"
  static var description = IntentDescription("切换 EchoRead 的播放和暂停")
  func perform() async throws -> some IntentResult {
    if !(await echoreadPerform("playpause")) {
      throw EchoIntentError(message: "EchoRead 未能切换播放状态")
    }
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoPlayIntent: AppIntent {
  static var title: LocalizedStringResource = "播放"
  static var description = IntentDescription("开始或继续播放 EchoRead（不会暂停）")
  func perform() async throws -> some IntentResult {
    if !(await echoreadPerform("play")) {
      throw EchoIntentError(message: "EchoRead 未能开始播放")
    }
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoPauseIntent: AppIntent {
  static var title: LocalizedStringResource = "暂停"
  static var description = IntentDescription("暂停 EchoRead（不会开始播放）")
  func perform() async throws -> some IntentResult {
    if !(await echoreadPerform("pause")) {
      throw EchoIntentError(message: "EchoRead 未能暂停播放")
    }
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoNextIntent: AppIntent {
  static var title: LocalizedStringResource = "下一集"
  static var description = IntentDescription("跳到 EchoRead 的下一集")
  func perform() async throws -> some IntentResult {
    if !(await echoreadPerform("next")) {
      throw EchoIntentError(message: "EchoRead 未能切换到下一集")
    }
    return .result()
  }
}

@available(iOS 16.0, *)
struct EchoPreviousIntent: AppIntent {
  static var title: LocalizedStringResource = "上一集"
  static var description = IntentDescription("回到 EchoRead 的上一集")
  func perform() async throws -> some IntentResult {
    if !(await echoreadPerform("prev")) {
      throw EchoIntentError(message: "EchoRead 未能切换到上一集")
    }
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
