package com.echoread.app

import android.os.StatFs
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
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
