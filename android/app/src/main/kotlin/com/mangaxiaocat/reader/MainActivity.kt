package com.mangaxiaocat.reader

import android.os.StatFs
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // 2.4.0：离线缓存前查手机剩余空间（App 资料夹所在的储存区）
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mxm/storage")
            .setMethodCallHandler { call, result ->
                if (call.method == "debug") {
                    // 只有测试版会呼叫（Dart 端 MXM_TEST）：开 WebView 除错，方便在模拟器验证
                    android.webkit.WebView.setWebContentsDebuggingEnabled(true)
                    result.success(true)
                } else if (call.method == "free") {
                    try {
                        result.success(StatFs(filesDir.path).availableBytes)
                    } catch (e: Exception) {
                        result.success(null)
                    }
                } else {
                    result.notImplemented()
                }
            }
    }
}
