# GhostLock PoC -- R8 rules.
#
# This file did not exist until 2026-10-25, which is a useful fact in itself: the
# release build had never been attempted (build.gradle.kts already pointed at
# this path), so every APK so far was the unminified debug one -- 26.5 MB of dex
# against a 32.6 MB APK.
#
# The rules below are deliberately conservative.  The shrinking win comes from
# Compose and the AndroidX graph; what must NOT be touched is the cross-process
# Binder surface, because both sides of it are reached reflectively by the
# framework, not by direct calls.

# --- Shizuku -----------------------------------------------------------------
# The API, the provider and the UserService handshake all cross a Binder boundary.
# R8 cannot see those uses, and a renamed/removed class here shows up as a
# "Unable to find method" at run time, i.e. the jailbreak button silently doing
# nothing -- exactly the failure mode we just spent the night removing.
-keep class rikka.shizuku.** { *; }
-keep class moe.shizuku.** { *; }
-keep class dev.rikka.shizuku.** { *; }
-keep class dev.rikka.shizuku.provider.** { *; }

# --- AIDL --------------------------------------------------------------------
# Aidl is enabled in buildFeatures, so these Stubs are generated per build.
-keep class io.github.ghostlock.dace.**.IShizuku* { *; }
-keep interface io.github.ghostlock.dace.**.IShizuku* { *; }
-keepclassmembers class * implements android.os.IInterface { *; }
-keepclassmembers class * implements android.os.Parcelable {
    public static final android.os.Parcelable$Creator *;
}

# --- Compose / lifecycle -----------------------------------------------------
# Compose itself ships consumer rules; keep the tooling-only classes out of the
# way so the preview functions do not drag the UI tooling runtime in.
-dontwarn androidx.compose.ui.tooling.**

# --- Diagnostics -------------------------------------------------------------
# Keep readable stack traces: the payload log and logcat are the only evidence
# this project has after a kernel panic.
-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile
