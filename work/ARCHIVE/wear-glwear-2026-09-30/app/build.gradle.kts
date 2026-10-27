plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.stevezmt.glwear"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.stevezmt.glwear"
        // minSdk 26 is what Compose for Wear OS requires; the watch is API 33.
        minSdk = 26
        // targetSdk 27 on purpose: this lands the process in untrusted_app_27,
        // which keeps `app_data_file:file execute`.  The exploit binary is
        // exec'd out of the app's own data dir, which is the only option: the
        // watch runs a 32-bit userspace (ro.product.cpu.abilist=armeabi-v7a)
        // so an arm64 jniLibs/nativeLibraryDir build is rejected by the
        // installer, and /data/local/tmp is shell_data_file (neither writable
        // nor executable for an app).
        targetSdk = 27
        versionCode = 2
        versionName = "0.2"
    }

    buildTypes {
        // sign release with the debug key: no Play signing, just sideloading
        getByName("release") {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true }
}

dependencies {
    val compose = "1.10.6"
    implementation("androidx.compose.runtime:runtime:$compose")
    implementation("androidx.compose.ui:ui:$compose")
    implementation("androidx.compose.foundation:foundation:$compose")
    implementation("androidx.activity:activity-compose:1.13.0")

    // Compose for Wear OS: AppScaffold + Wear Material 3.  The same pair the
    // official ComposeStarter sample is built on.
    implementation("androidx.wear.compose:compose-foundation:1.6.0")
    implementation("androidx.wear.compose:compose-material3:1.6.0")
}
