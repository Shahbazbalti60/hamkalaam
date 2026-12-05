plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.hamkalaam"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "30.0.14904198"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.hamkalaam"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // MediaPipe Tasks needs 24 (flutter.minSdkVersion is 24 today; this keeps it so).
        minSdk = maxOf(24, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    // The MediaPipe model files are memory-mapped, so they must not be compressed.
    androidResources {
        noCompress += "task"
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Native hand + face detector (same version as the WebView's tasks-vision 0.10.20).
    implementation("com.google.mediapipe:tasks-vision:0.10.20")
    // Same CameraX version as the camera plugin (camera_android_camerax 0.6.30).
    implementation("androidx.camera:camera-core:1.5.3")
    implementation("androidx.camera:camera-camera2:1.5.3")
    implementation("androidx.camera:camera-lifecycle:1.5.3")
    implementation("androidx.camera:camera-view:1.5.3")

    // JVM tests (SegmenterTest). org.json: the real one, Android's is only a stub on the PC.
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
