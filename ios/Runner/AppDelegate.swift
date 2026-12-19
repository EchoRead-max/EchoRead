import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// 持有通道：方法回调挂在 binary messenger 上，但通道对象本身也要留个引用。
  private var storageChannel: FlutterMethodChannel?

  /// 低电量模式通道 + 系统通知的观察者（解除时要用它）。
  private var energyChannel: FlutterMethodChannel?
  private var powerStateObserver: NSObjectProtocol?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // 剩余磁盘空间：给下载前的空间预检用（Dart 标准库没有这个能力）。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "StorageSpacePlugin") {
      let channel = FlutterMethodChannel(
        name: "echoread/storage",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "freeBytes" else {
          result(FlutterMethodNotImplemented)
          return
        }
        do {
          let attrs = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
          if let free = attrs[.systemFreeSize] as? NSNumber {
            result(free.int64Value)
          } else {
            result(nil)
          }
        } catch {
          result(FlutterError(code: "STORAGE", message: error.localizedDescription, details: nil))
        }
      }
      storageChannel = channel
    }

    // 低电量模式：Dart 侧据此暂停后台批量网络活动（自动缓存/更新检查/体检）。
    // 问一次 + 系统通知推送变化（NSProcessInfoPowerStateDidChange 可能带在任意线程，
    // 推送要回主线程）。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "EnergyModePlugin") {
      let channel = FlutterMethodChannel(
        name: "echoread/energy",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "isLowPowerMode" else {
          result(FlutterMethodNotImplemented)
          return
        }
        result(NSProcessInfo.processInfo.isLowPowerModeEnabled)
      }
      powerStateObserver = NotificationCenter.default.addObserver(
        forName: .NSProcessInfoPowerStateDidChange,
        object: nil,
        queue: .main
      ) { [weak channel] _ in
        channel?.invokeMethod("onLowPowerModeChanged", arguments: NSProcessInfo.processInfo.isLowPowerModeEnabled)
      }
      energyChannel = channel
    }
  }

  deinit {
    if let observer = powerStateObserver {
      NotificationCenter.default.removeObserver(observer)
    }
  }
}
