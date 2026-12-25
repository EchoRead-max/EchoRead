package com.echoread.app

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.StatFs
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// 必须继承 AudioServiceActivity（audio_service 的后台播放入口），
// 不能直接用 FlutterActivity：清单里的启动 Activity 就是它。
class MainActivity : AudioServiceActivity() {
    // 省电模式广播接收器：Activity 销毁时要注销，避免系统报 LeakedReceiver。
    private var energyReceiver: BroadcastReceiver? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Android 13+ 通知运行时权限：音频插件不会代声明也不会代申请。
        // 首次真正开播时调用，系统弹一次权限框；立即回执当前授权态，不阻塞播放。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "echoread/notifications")
            .setMethodCallHandler { call, result ->
                if (call.method == "requestPermission") {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                        ) {
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 9103)
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                } else {
                    result.notImplemented()
                }
            }
        // 剩余磁盘空间：给下载前的空间预检用（Dart 标准库没有这个能力）。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "echoread/storage")
            .setMethodCallHandler { call, result ->
                if (call.method == "freeBytes") {
                    try {
                        val stat = StatFs(cacheDir.path)
                        result.success(stat.availableBytes)
                    } catch (e: Exception) {
                        result.error("STORAGE", e.message, null)
                    }
                } else {
                    result.notImplemented()
                }
            }

        // 低电量模式（省电模式）：Dart 侧据此暂停后台批量网络活动。系统广播是
        // 受保护的系统广播，用两参注册即可；注册失败不影响启动。
        val energy = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "echoread/energy")
        energy.setMethodCallHandler { call, result ->
            if (call.method == "isLowPowerMode") {
                try {
                    val pm = getSystemService(POWER_SERVICE) as PowerManager
                    result.success(pm.isPowerSaveMode)
                } catch (e: Exception) {
                    // 个别定制 ROM 取 PowerManager 会抛异常：按「不在省电」处理，
                    // 别让节能探测把整个调用毒死。
                    result.success(false)
                }
            } else if (call.method == "getPowerStatus") {
                // 电量 / 是否充电 / 热状态：智能节能用（60 秒问一次，不是轮询）。
                try {
                    val pm = getSystemService(POWER_SERVICE) as PowerManager
                    val battery = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                    val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
                    val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
                    val percent = if (level >= 0 && scale > 0) level * 100 / scale else -1
                    val status = battery?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
                    val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                        status == BatteryManager.BATTERY_STATUS_FULL
                    var thermal = 0
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        thermal = when (pm.currentThermalStatus) {
                            PowerManager.THERMAL_STATUS_MODERATE -> 1
                            PowerManager.THERMAL_STATUS_SEVERE -> 2
                            PowerManager.THERMAL_STATUS_CRITICAL,
                            PowerManager.THERMAL_STATUS_EMERGENCY,
                            PowerManager.THERMAL_STATUS_SHUTDOWN -> 3
                            else -> 0
                        }
                    }
                    result.success(
                        mapOf(
                            "level" to percent,
                            "charging" to charging,
                            "thermal" to thermal,
                        )
                    )
                } catch (e: Exception) {
                    result.success(mapOf("level" to -1, "charging" to true, "thermal" to 0))
                }
            } else {
                result.notImplemented()
            }
        }
        try {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) {
                    val pm = context.getSystemService(POWER_SERVICE) as PowerManager
                    energy.invokeMethod("onLowPowerModeChanged", pm.isPowerSaveMode)
                }
            }
            energyReceiver?.let { old ->
                try {
                    unregisterReceiver(old)
                } catch (_: Exception) {
                }
            }
            energyReceiver = receiver
            registerReceiver(receiver, IntentFilter("android.os.action.POWER_SAVE_MODE_CHANGED"))
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        energyReceiver?.let { receiver ->
            try {
                unregisterReceiver(receiver)
            } catch (_: Exception) {
            }
        }
        energyReceiver = null
        super.onDestroy()
    }
}
