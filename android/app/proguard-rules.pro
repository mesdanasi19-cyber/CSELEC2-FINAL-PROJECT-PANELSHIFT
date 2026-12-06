# Keep Flutter embedding, MainActivity, and native JNI bindings intact
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class com.example.panelshift.** { *; }
-keep class ai.onnxruntime.** { *; }
-dontwarn **
