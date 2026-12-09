plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

val nativeModule = evaluationDependsOn(":nyadesk_native")

android {
    namespace = "com.nyadesk.flutter"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    defaultConfig {
        applicationId = "com.nyadesk.android"
        minSdk = 26
        targetSdk = 35
        versionCode = nativeModule.extra["nyadeskVersionCode"] as Int
        versionName = nativeModule.extra["nyadeskVersionName"] as String
        ndk { abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64") }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures { buildConfig = true }

    kotlinOptions { jvmTarget = "17" }
}

flutter { source = "../.." }

dependencies {
    implementation(project(":nyadesk_native"))
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.ktx)
    implementation(libs.kotlinx.coroutines.android)
}
