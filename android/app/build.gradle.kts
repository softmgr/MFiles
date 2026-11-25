// android/app/build.gradle.kts
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.mfiles.transfer"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.mfiles.transfer"
        minSdk = 26
        targetSdk = 34
        versionCode = 1
        versionName = "1.0"
    }

    signingConfigs {
        create("fixedSign") {
            val ksFile = rootProject.file("fixed_signing.p12")
            if (ksFile.exists()) {
                storeFile = ksFile
                storeType = "PKCS12"
                storePassword = "mfiles_fixed_keystore_pass"
                keyAlias = "mfiles_key"
                keyPassword = "mfiles_fixed_keystore_pass"
            }
        }
    }

    buildTypes {
        getByName("debug") {
            val ksFile = rootProject.file("fixed_signing.p12")
            if (ksFile.exists()) {
                signingConfig = signingConfigs.getByName("fixedSign")
            }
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
}
