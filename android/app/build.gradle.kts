plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

val signingSecret = providers.environmentVariable("MOSTIK_SIGNING_PASSWORD").orElse(
    providers.fileContents(layout.projectDirectory.file(System.getProperty("user.home") + "/.config/mostik/signing.password")).asText.map { it.trim() }
)

android {
    namespace = "dev.mostik"
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }
    defaultConfig {
        applicationId = "dev.mostik"
        minSdk = 26
        targetSdk = 35
        versionCode = 12
        versionName = "0.12.0"
        ndk { abiFilters += "arm64-v8a" }
    }
    signingConfigs {
        create("local") {
            storeFile = file(System.getProperty("user.home") + "/.config/mostik/apk-sign.p12")
            storePassword = signingSecret.orNull
            keyAlias = "mostik"
            keyPassword = signingSecret.orNull
            storeType = "PKCS12"
        }
    }
    buildTypes {
        debug { ndk { abiFilters += "x86_64" } }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            if (signingSecret.isPresent) signingConfig = signingConfigs.getByName("local")
        }
    }
    buildFeatures { compose = true }
    packaging { jniLibs { useLegacyPackaging = false } }
}


dependencies {
    implementation("androidx.core:core-ktx:1.19.0")
    implementation("net.java.dev.jna:jna:5.19.1@aar")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.12.2")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.10.0")
}
