/// Which hand + face detector the phone app uses.
///
/// true (default): the native Android detector (MediaPipe Tasks for Android +
///   CameraX, android/app/src/main/kotlin/.../NativeDetector.kt). If it cannot
///   load or cannot start the camera, the app falls back to the WebView by
///   itself for the rest of that run.
/// false: the WebView detector (MediaPipe JavaScript), as before.
///
/// Use the WebView WITHOUT editing this file:
///   flutter run --dart-define=HK_NATIVE_DETECTOR=false
/// (or change defaultValue below to false).
const bool kUseNativeDetector =
    bool.fromEnvironment('HK_NATIVE_DETECTOR', defaultValue: true);
