import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The release key: from android/key.properties on a computer (never committed),
// or from environment variables in GitHub Actions. Without either, release
// builds are signed with the debug key, which is fine for trying them out.
val release = Properties().apply {
    rootProject.file("key.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) }
}
fun key(name: String, env: String): String? = release.getProperty(name) ?: System.getenv(env)

android {
    namespace = "app.skibo.messenger"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Override with -PskiboAppId=... (or ORG_GRADLE_PROJECT_skiboAppId) to install
        // a second copy side by side, e.g. to test two "phones" on one device.
        applicationId = (project.findProperty("skiboAppId") as String?) ?: "app.skibo.messenger"
        manifestPlaceholders["skiboLabel"] = if (applicationId == "app.skibo.messenger") "Skibo" else "Skibo Test"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Native libraries compressed inside the APK: about half the download.
    // Android unpacks them once when installing.
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }

    signingConfigs {
        val store = key("storeFile", "SKIBO_KEYSTORE")
        if (store != null) {
            create("release") {
                storeFile = file(store)
                storePassword = key("storePassword", "SKIBO_KEYSTORE_PASSWORD")
                keyAlias = key("keyAlias", "SKIBO_KEY_ALIAS")
                keyPassword = key("keyPassword", "SKIBO_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // NotificationCompat: message, call and ongoing-call notifications.
    implementation("androidx.core:core:1.16.0")
    // Android's gallery picker, for sending photos and videos (Platform.kt).
    implementation("androidx.activity:activity:1.13.0")
    // Google's own sign-in, for the mailbox in the user's Google Drive (Drive.kt).
    implementation("com.google.android.gms:play-services-auth:22.0.0")
    // Reads QR codes, all on the phone (CodeScanner.kt).
    implementation("com.google.zxing:core:3.5.4")
    // The camera pictures it reads. flutter_webrtc brings the library itself: keep its version.
    compileOnly("io.github.webrtc-sdk:android:150.7871.10")
}
