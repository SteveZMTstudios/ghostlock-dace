/*
 * Magica's capability trick, vendored as a module.
 *
 * Mechanism (see libmagica/src/main/jni/magica.cpp):
 *   1. This app declares android:zygotePreloadName, so Android forks a
 *      per-app zygote for it. AppZygote.doPreload() loads libmagica.so there.
 *   2. JNI_OnLoad PLT-hooks capset() in libandroid_runtime.so to a no-op,
 *      so when zygote forks the isolated service it can no longer drop
 *      capabilities.
 *   3. MagicaRoot.root() raises CAP_SETUID/SETGID/SETPCAP and calls
 *      setresuid(0,0,0) -> uid 0.
 * Everything is in memory: no system partition, no persist, no bootloader.
 * Precondition: SELinux must be permissive (that is what W1 delivers).
 */
plugins {
    alias(libs.plugins.android.library)
}

android {
    ndkVersion = "28.2.13676358"
    compileSdk = 35
    namespace = "io.github.vvb2060.magica.lib"

    defaultConfig {
        minSdk = 29
        // Both: the target runs a 32-bit userspace, and lsplt's elf_util.cc has
        // __arm__ paths, so the PLT hook works there too.
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/jni/CMakeLists.txt")
            version = "3.31.6"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
