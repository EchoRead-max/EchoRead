package com.echoread.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.PowerManager
import android.os.StatFs
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// 必须继承 AudioServiceActivity（just_audio_background 的后台播放入口），
// 不能直接用 FlutterActivity：清单里的启动 Activity 就是它。
class MainActivity : AudioServiceActivity() {
    // 省电模式广播接收器：Activity 销毁时要注销，避免系统报 LeakedReceiver。
    private var energyReceiver: BroadcastReceiver? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
                val pm = getSystemService(POWER_SERVICE) as PowerManager
                result.success(pm.isPowerSaveMode)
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
