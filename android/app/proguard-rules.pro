# Picked up automatically by the Flutter Gradle plugin (FlutterPlugin.kt).

# tasks-vision 0.10.20 ships the AutoValue code generator as a runtime
# dependency. It refers to javax compiler classes that Android does not have.
# That code never runs in the app.
-dontwarn javax.annotation.processing.**
-dontwarn javax.lang.model.**
-dontwarn autovalue.shaded.**
-dontwarn com.google.auto.value.**

# MediaPipe native code calls back into Java classes by name, and protobuf-lite
# finds message fields by name. Neither library ships complete keep rules, so
# keep them whole (larger APK, no change to results).
-keep class com.google.mediapipe.** { *; }
-keep class com.google.protobuf.** { *; }

# Flogger (used by MediaPipe's Graph) finds its backend class by name
# (com.google.common.flogger.backend.system.DefaultPlatform).
-keep class com.google.common.flogger.** { *; }

# MediaPipe's own jars refer to these two classes but do not ship them.
# The methods that use them (graph profiler, graph templates) are not used here.
-dontwarn com.google.mediapipe.proto.CalculatorProfileProto$CalculatorProfile
-dontwarn com.google.mediapipe.proto.GraphTemplateProto$CalculatorGraphTemplate
