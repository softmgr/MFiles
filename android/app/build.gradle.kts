// android/app/build.gradle.kts
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

val rootVersionFile = rootProject.file("../version.txt")
val verProps = Properties().apply {
    if (rootVersionFile.exists()) {
        rootVersionFile.inputStream().use { load(it) }
    }
}
val appVersionName: String = verProps.getProperty("VERSION_NAME", "1.0.0").trim()
val appVersionCode: Int = verProps.getProperty("VERSION_CODE", "1").trim().toIntOrNull() ?: 1
val pskSecretValue: String = (project.findProperty("PSK_SECRET") as String?) ?: "ChuanSongMen-Public-Release-Key-2026"
val targetAbi: String = (project.findProperty("targetAbi") as String?)?.trim().orEmpty()

android {
    namespace = "com.mfiles.transfer"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.mfiles.transfer"
        minSdk = 26
        targetSdk = 34
        versionCode = appVersionCode
        versionName = appVersionName
        buildConfigField("String", "PSK_SECRET", "\"$pskSecretValue\"")
        if (targetAbi.isNotEmpty()) {
            ndk {
                abiFilters.clear()
                abiFilters.add(targetAbi)
            }
        }
    }

    buildFeatures {
        buildConfig = true
    }

    signingConfigs {
        getByName("debug") {
            storeFile = file("debug.keystore")
            storeType = "PKCS12"
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }

    buildTypes {
        getByName("debug") {
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("androidx.activity:activity-ktx:1.9.0")
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("com.google.zxing:core:3.5.3")
}
