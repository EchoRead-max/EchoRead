import AVFoundation
import CoreMedia
import CoreMotion
import Flutter
import UIKit

/// 音频扫描取消令牌（后台扫描线程与主线程共享，读写加锁）。
final class AudioScanToken {
  private let lock = NSLock()
  private var cancelled = false

  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// 持有通道：方法回调挂在 binary messenger 上，但通道对象本身也要留个引用。
  private var storageChannel: FlutterMethodChannel?

  /// 低电量模式通道 + 系统通知的观察者（解除时要用它）。
  private var energyChannel: FlutterMethodChannel?
  private var powerStateObserver: NSObjectProtocol?

  /// 音频扫描通道（结果回调要在主线程，持有引用防释放）。
  private var audioScanChannel: FlutterMethodChannel?

  /// 当前在跑的音频扫描令牌：新请求进来或 Dart 主动取消时置 cancelled，
  /// 后台扫描线程在每个缓冲块之间检查并尽快停手（退出页面后不再长期占 CPU）。
  private var activeScanToken: AudioScanToken?

  /// 语音增强模式通道 + 前台通知观察者。
  private var audioModeChannel: FlutterMethodChannel?

  /// 加速度计流 handler（强引用持有，保证 FlutterEventChannel 回调期间不释放）。
  private var accelerometerStreamHandler: AccelerometerStreamHandler?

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
        if call.method == "excludeFromBackup", let path = call.arguments as? String, !path.isEmpty {
          // 持久缓存（Application Support）默认会进 iCloud 备份：几十 GB 音频不能备份。
          var url = URL(fileURLWithPath: path)
          var values = URLResourceValues()
          values.isExcludedFromBackup = true
          do {
            try url.setResourceValues(values)
            result(nil)
          } catch {
            result(FlutterError(code: "STORAGE", message: error.localizedDescription, details: nil))
          }
          return
        }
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

    // 加速度计流（睡眠定时摇一摇用）：只在 Dart 订阅时开启 CoreMotion 更新。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AccelerometerStreamHandler") {
      let handler = AccelerometerStreamHandler()
      let channel = FlutterEventChannel(
        name: "echoread/accelerometer",
        binaryMessenger: registrar.messenger()
      )
      channel.setStreamHandler(handler)
      accelerometerStreamHandler = handler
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
        if call.method == "isLowPowerMode" {
          result(ProcessInfo.processInfo.isLowPowerModeEnabled)
          return
        }
        if call.method == "getPowerStatus" {
          // 电量 / 是否充电 / 热状态：智能节能用（60 秒问一次，不是轮询）。
          let device = UIDevice.current
          if !device.isBatteryMonitoringEnabled {
            device.isBatteryMonitoringEnabled = true
          }
          let level = device.batteryLevel < 0 ? -1 : Int((device.batteryLevel * 100).rounded())
          let charging = device.batteryState == .charging || device.batteryState == .full
          let thermal: Int
          switch ProcessInfo.processInfo.thermalState {
          case .nominal: thermal = 0
          case .fair: thermal = 1
          case .serious: thermal = 2
          case .critical: thermal = 3
          @unknown default: thermal = 0
          }
          result(["level": level, "charging": charging, "thermal": thermal])
          return
        }
        result(FlutterMethodNotImplemented)
      }
      powerStateObserver = NotificationCenter.default.addObserver(
        forName: .NSProcessInfoPowerStateDidChange,
        object: nil,
        queue: .main
      ) { [weak channel] _ in
        channel?.invokeMethod("onLowPowerModeChanged", arguments: ProcessInfo.processInfo.isLowPowerModeEnabled)
      }
      energyChannel = channel
    }

    // 音频扫描：静音段表 + 整册响度。只扫本地缓存文件；Android 不支持就不管。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AudioScanPlugin") {
      let channel = FlutterMethodChannel(
        name: "echoread/audio_scan",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { [weak self] call, result in
        if call.method == "cancelScan" {
          self?.activeScanToken?.cancel()
          self?.activeScanToken = nil
          result(nil)
          return
        }
        guard call.method == "scanSilence", let path = call.arguments as? String, !path.isEmpty else {
          result(FlutterMethodNotImplemented)
          return
        }
        // 同一时间只保留一路扫描：新请求取消旧扫描（用户切书/切集后，旧的大
        // 文件扫描不能继续长期占用 CPU）。
        self?.activeScanToken?.cancel()
        let token = AudioScanToken()
        self?.activeScanToken = token
        DispatchQueue.global(qos: .utility).async { [weak self] in
          let payload = AppDelegate.scanSilence(path: path, token: token)
          DispatchQueue.main.async {
            if self?.activeScanToken === token {
              self?.activeScanToken = nil
            }
            result(payload)
          }
        }
      }
      audioScanChannel = channel
    }

    // 语音增强模式：iOS 原生 spokenAudio 模式对人声频段做优化处理。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AudioModePlugin") {
      let channel = FlutterMethodChannel(
        name: "echoread/audio_mode",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "setMode", let mode = call.arguments as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        DispatchQueue.global(qos: .utility).async {
          do {
            let session = AVAudioSession.sharedInstance()
            if #available(iOS 12.0, *) {
              try session.setCategory(.playback, mode: mode == "spokenAudio" ? .spokenAudio : .default)
              // 只在真正要增强播放时激活会话：切回 default（冷启动第一拍/
              // 暂停态换书）也 setActive 会把别的 App 正在放的声音抢停。
              // 后续真正出声时 just_audio 自己会激活会话。
              if mode == "spokenAudio" {
                try session.setActive(true)
              }
            }
            DispatchQueue.main.async { result(nil) }
          } catch {
            DispatchQueue.main.async { result(FlutterError(code: "AUDIO_MODE", message: error.localizedDescription, details: nil)) }
          }
        }
      }
      audioModeChannel = channel
    }
  }

  deinit {
    if let observer = powerStateObserver {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  /// 读本地音频文件：整册按 20ms 一块算 RMS，得到
  ///   * 静音段表：块 RMS 低于 -45 dBFS 连续 ≥0.8 秒记一段（毫秒）；
  ///   * 整册平均响度：可闻块（> -60 dBFS）的 RMS 线性均值转 dBFS。
  /// 解析不了（不是音频/损坏/被取消）返回 nil，Dart 侧按「没有扫描结果」处理。
  private static func scanSilence(path: String, token: AudioScanToken) -> Any? {
    if token.isCancelled { return nil }
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .audio).first else { return nil }
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
      AVNumberOfChannelsKey: 1,
    ]
    guard let reader = try? AVAssetReader(asset: asset) else { return nil }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return nil }
    reader.add(output)
    guard reader.startReading() else { return nil }

    var sampleRate: Double = 44100
    var blockSize = 4096
    var rateResolved = false
    var blockStart: Int64 = 0
    var inBlock = 0
    var sumSquares = 0.0
    var totalRmsSum = 0.0
    var totalRmsBlocks = 0
    var blocksSeen = false

    let threshold = pow(10.0, -45.0 / 20.0)
    var segments: [[Int]] = []
    var runStart: Int64? = nil
    var runEnd: Int64 = 0

    // 逐块归并静音段，不保留整本书的 20ms RMS：几小时的单文件会有上百万条，
    // 内存会随总时长线性涨。这里只留当前静音段的起点/终点。
    func consume(offset: Int64, rms: Double, blockSamples: Int64) {
      blocksSeen = true
      if rms > 0.001 { totalRmsSum += rms * rms; totalRmsBlocks += 1 }
      if rms < threshold {
        if runStart == nil { runStart = offset }
        runEnd = offset + blockSamples
      } else if let rs = runStart {
        let minSilence = Int64((sampleRate * 0.8).rounded())
        if runEnd - rs >= minSilence {
          segments.append([Int(rs * 1000 / Int64(sampleRate)), Int(runEnd * 1000 / Int64(sampleRate))])
        }
        runStart = nil
      }
    }

    while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
      // 取消要尽快生效：每读到一个 CMSampleBuffer（几百毫秒音频）检查一次。
      if token.isCancelled {
        reader.cancelReading()
        return nil
      }
      if !rateResolved, let format = CMSampleBufferGetFormatDescription(sampleBuffer),
         let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
        let asbd = asbdPtr.pointee
        if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
        blockSize = max(1, Int(sampleRate * 0.02))
        rateResolved = true
      }
      guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
      let totalLength = CMBlockBufferGetDataLength(dataBuffer)
      let copyLength = (totalLength / 2) * 2
      guard copyLength >= 2 else { continue }
      // CMBlockBufferCopyDataBytes 内部处理非连续块：比 GetDataPointer + 重绑定安全。
      var bytes = [Int16](repeating: 0, count: copyLength / 2)
      let copyResult = bytes.withUnsafeMutableBytes { raw -> OSStatus in
        guard let base = raw.baseAddress else { return OSStatus(-1) }
        return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: copyLength, destination: base)
      }
      guard copyResult == kCMBlockBufferNoErr else { continue }
      for sample in bytes {
        let linear = Double(sample) / 32768.0
        sumSquares += linear * linear
        inBlock += 1
        // 每 blockSize 个采样（约 20ms）结算一次 RMS。放在循环外的话，一个
        // CMSampleBuffer（几百毫秒）会被平均成一个值，短停顿会整段漏检。
        if inBlock >= blockSize {
          let rms = (sumSquares / Double(inBlock)).squareRoot()
          consume(offset: blockStart, rms: rms, blockSamples: Int64(inBlock))
          blockStart += Int64(inBlock)
          inBlock = 0
          sumSquares = 0.0
        }
      }
    }
    if inBlock > 0 {
      let rms = (sumSquares / Double(inBlock)).squareRoot()
      consume(offset: blockStart, rms: rms, blockSamples: Int64(inBlock))
    }
    if reader.status != .completed { return nil }
    if !blocksSeen { return nil }

    if let rs = runStart {
      let minSilence = Int64((sampleRate * 0.8).rounded())
      if runEnd - rs >= minSilence {
        segments.append([Int(rs * 1000 / Int64(sampleRate)), Int(runEnd * 1000 / Int64(sampleRate))])
      }
    }

    var result: [String: Any] = ["segments": segments]
    // 测不出有效响度时不返回 0 dBFS：Dart 侧会把 0 当成「非常响」把音量压到 16%。
    if totalRmsBlocks > 0, totalRmsSum > 0 {
      let dbfs = 20.0 * log10((totalRmsSum / Double(totalRmsBlocks)).squareRoot())
      if dbfs.isFinite { result["meanDbfs"] = dbfs }
    }
    return result
  }

}

/// 睡眠定时摇一摇用的加速度流：向 Dart 推送含重力的三轴加速度（m/s²）。
/// CoreMotion 单位是 g，乘标准重力加速度 9.80665 与 Android 传感器单位对齐。
final class AccelerometerStreamHandler: NSObject, FlutterStreamHandler {
  private let motionManager = CMMotionManager()

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    stop()
    guard motionManager.isAccelerometerAvailable else { return nil }
    motionManager.accelerometerUpdateInterval = 0.02
    motionManager.startAccelerometerUpdates(to: OperationQueue.main) { data, _ in
      guard let accel = data?.acceleration else { return }
      events([
        accel.x * 9.80665,
        accel.y * 9.80665,
        accel.z * 9.80665,
      ])
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stop()
    return nil
  }

  private func stop() {
    if motionManager.isAccelerometerActive {
      motionManager.stopAccelerometerUpdates()
    }
  }
}
