import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// 持有通道：方法回调挂在 binary messenger 上，但通道对象本身也要留个引用。
  private var storageChannel: FlutterMethodChannel?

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
  }
}
