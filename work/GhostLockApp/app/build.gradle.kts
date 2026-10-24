plugins {
  alias(libs.plugins.android.application)
  alias(libs.plugins.compose.compiler)
}

android {
    namespace = "io.github.ghostlock.dace"
    compileSdk = 36
    ndkVersion = "28.2.13676358"

    defaultConfig {
        applicationId = "io.github.ghostlock.dace"
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"

        // Both ABIs: the app's own JNI shim is 32-bit-safe, and the 64-bit
        // runner is packaged under BOTH abi dirs so it is always extracted.
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.31.6"
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures {
      compose = true
      // AIDL is OFF by default since AGP 8; without this the generated
      // IShizukuUserService/IShizukuCallback/IShizukuStatusCallback Stubs never
      // exist and every Kotlin reference to them fails to resolve.
      aidl = true
    }

    packaging {
      // Must be uncompressed + extracted: libghostlock64.so is an executable we
      // exec(), not a library we dlopen().
      jniLibs {
        useLegacyPackaging = true
        // The payload is a PREBUILT STATIC aarch64 EXECUTABLE, not a library.
        // AGP's stripDebugSymbols silently strips it (2,396,992 -> 598,768 bytes,
        // .symtab and .strtab gone).  That breaks two things we depend on:
        //   1. artifact identity -- every "same build" comparison is anchored on
        //      this file's sha256 (0a7f8245708e2283...);
        //   2. diagnostics -- crash PCs are mapped back to function names through
        //      its .symtab (that is how perf_find_task+0x210 was found).
        // Measured 2026-10-05: without this line the APK carried a different file.
        keepDebugSymbols += "**/libghostlock64.so"
      }
      resources {
        excludes += "/META-INF/{AL2.0,LGPL2.1}"
      }
    }
}

kotlin {
    jvmToolchain(17)
}

dependencies {
  val composeBom = platform(libs.androidx.compose.bom)
  implementation(composeBom)

  implementation(libs.androidx.core.ktx)
  implementation(libs.androidx.lifecycle.runtime.ktx)
  implementation(libs.androidx.activity.compose)
  implementation(libs.androidx.lifecycle.runtime.compose)

  implementation(libs.androidx.compose.ui)
  implementation(libs.androidx.compose.ui.tooling.preview)
  implementation(libs.androidx.compose.material3)
  implementation("androidx.compose.material:material-icons-core")
  implementation("androidx.compose.material:material-icons-extended")
  debugImplementation(libs.androidx.compose.ui.tooling)

  // Wear OS Compose
  implementation(libs.androidx.wear.compose.material)
  implementation(libs.androidx.wear.compose.material3)
  implementation(libs.androidx.wear.compose.foundation)

  // Magica's capability trick: permissive -> uid 0, in memory only.
  implementation(project(":libmagica"))

  // Shizuku: the payload is now executed by a Shizuku UserService, i.e. as
  // uid 2000 in the SHELL domain.  That domain has Seccomp=0 on this device
  // (measured), so the seccomp-lifting write W3 -- 0/59, the only blocker the
  // app-domain route had -- is not needed at all.  It also removes the phantom
  // process limiter, the INTERNET requirement for the mcast route, and the
  // whole BFU/background-activity adaptation.
  implementation(libs.shizuku.api)
  implementation(libs.shizuku.provider)
}
