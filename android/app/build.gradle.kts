import com.android.build.api.dsl.ApplicationExtension
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 发布签名：android/key.properties 存在就用它；没有就回退 debug（本地 flutter run）。
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseKey = keystorePropertiesFile.exists()
if (hasReleaseKey) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

// AGP 9 默认 android.newDsl=true：BaseAppModuleExtension 访问器已按 ERROR 级弃用，
// 按官方指引改为直接配置 ApplicationExtension。
configure<ApplicationExtension> {
    namespace = "com.echoread.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.echoread.app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Flutter 插件默认会把 target-platform 的所有 ABI 写进 defaultConfig，
        // 与 buildTypes.release.ndk.abiFilters 合并时仍会留下 x86_64 的插件 .so；
        // 在 defaultConfig 直接收敛，确保正式包只含 ARM。
        ndk {
            abiFilters.addAll(listOf("arm64-v8a", "armeabi-v7a"))
        }
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKey) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            // R8 收缩 + 资源压缩；保留规则见 proguard-rules.pro。
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // 只打 ARM：x86_64 只有模拟器用，去掉能少十几兆。
            ndk {
                abiFilters.addAll(listOf("arm64-v8a", "armeabi-v7a"))
            }
            // 少数插件把 x86_64 的 .so 直接打进 jniLibs，abiFilters 未必拦得住；
            // 打包阶段再显式排除一次，保证正式包里没有 x86_64 目录。
            packagingOptions {
                jniLibs {
                    excludes += listOf("/lib/x86_64/**")
                }
            }
        }
    }
}

// kotlinOptions DSL 已按 ERROR 级弃用（KGP 2.4），迁移到 compilerOptions。
kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

flutter {
    source = "../.."
}
