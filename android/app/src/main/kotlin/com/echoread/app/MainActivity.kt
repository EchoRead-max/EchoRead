package com.echoread.app

import android.os.StatFs
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// 必须继承 AudioServiceActivity（just_audio_background 的后台播放入口），
// 不能直接用 FlutterActivity：清单里的启动 Activity 就是它。
class MainActivity : AudioServiceActivity() {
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
    }
}
