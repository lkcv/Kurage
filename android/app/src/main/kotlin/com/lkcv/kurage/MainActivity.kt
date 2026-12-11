package com.lkcv.kurage

import android.content.Intent
import android.os.Build
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    @Suppress("DEPRECATION")
    private fun applyImmersiveMode() {
        if (Build.VERSION.SDK_INT >= 28) {
            val attributes = window.attributes
            val mode = if (Build.VERSION.SDK_INT >= 30)
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            else WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES

            if (attributes.layoutInDisplayCutoutMode != mode) {
                attributes.layoutInDisplayCutoutMode = mode
                window.attributes = attributes
            }
        }

        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE

                // Keep navigation logically visible so Android accepts
                // back gestures without first revealing the system bars.
                controller.show(WindowInsets.Type.navigationBars())
                controller.hide(WindowInsets.Type.statusBars())
            }
        } else {
            val decor = window.decorView
            decor.systemUiVisibility = decor.systemUiVisibility or
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_FULLSCREEN or
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
        }
    }

    override fun onPostResume() {
        super.onPostResume()
        applyImmersiveMode()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) applyImmersiveMode()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "kurage/window_insets")
            .setMethodCallHandler { call, result ->
                if (call.method != "cutoutTop") {
                    result.notImplemented()
                } else {
                    val insets = window.decorView.rootWindowInsets
                    val top = if (insets == null) null
                        else if (Build.VERSION.SDK_INT >= 30)
                            insets.getInsetsIgnoringVisibility(android.view.WindowInsets.Type.displayCutout()).top
                        else if (Build.VERSION.SDK_INT >= 28)
                            insets.displayCutout?.safeInsetTop ?: 0
                        else 0
                    result.success(top)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "kurage/download_background")
            .setMethodCallHandler { call, result ->
                val intent = Intent(applicationContext, DownloadForegroundService::class.java)
                try {
                    when (call.method) {
                        "start" -> {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                applicationContext.startForegroundService(intent)
                            } else {
                                applicationContext.startService(intent)
                            }
                            result.success(true)
                        }
                        "stop" -> {
                            applicationContext.stopService(intent)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("FOREGROUND_SERVICE", error.message, null)
                }
            }
    }
}
