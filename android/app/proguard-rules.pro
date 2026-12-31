# audio_service / just_audio 的后台服务与媒体按钮由框架通过反射和清单引用，
# 打开 R8 后必须保留，否则锁屏播放/通知栏控制会在 release 包里失效。
-keep class com.ryanheise.audioservice.** { *; }
-keep class com.ryanheise.just_audio.** { *; }

# image_picker 的 Android 插件由 Flutter 注册表直接引用，保留以稳妥。
-keep class io.flutter.plugins.imagepicker.** { *; }

-dontwarn com.google.android.play.core.**
