plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

val nativeModule = evaluationDependsOn(":nyadesk_native")
val nyadeskVersionCode = nativeModule.extra["nyadeskVersionCode"] as Int

android {
    namespace = "com.nyadesk.flutter"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    defaultConfig {
        applicationId = "com.nyadesk.android"
        minSdk = 26
        targetSdk = 35
        versionCode = nyadeskVersionCode
        versionName = nativeModule.extra["nyadeskVersionName"] as String
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            // AppContainer factories and JNI callbacks are resolved by name at runtime.
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    // Keep the same version code across standalone APKs so sideloaded variants can be upgraded.
    @Suppress("DEPRECATION")
    applicationVariants.configureEach {
        outputs.filterIsInstance<com.android.build.gradle.api.ApkVariantOutput>().forEach {
            it.versionCodeOverride = nyadeskVersionCode
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures { buildConfig = true }

    kotlinOptions { jvmTarget = "17" }
}

androidComponents.onVariants(androidComponents.selector().withBuildType("release")) { variant ->
    // Android extracts the compressed libraries during installation.
    variant.packaging.jniLibs.useLegacyPackaging.set(true)
}

flutter { source = "../.." }

dependencies {
    implementation(project(":nyadesk_native"))
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.ktx)
    implementation(libs.kotlinx.coroutines.android)
    testImplementation(libs.junit)
}
