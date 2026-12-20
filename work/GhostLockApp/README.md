# GhostLock app (`work/GhostLockApp`)

Wear OS 前端，包名 `io.github.ghostlock.dace`（versionCode 1，versionName 1.0，minSdk 29，
targetSdk 36）。它把两条提权路线装进一个普通应用，另含一个自带的 Magica 模块。

目标设备是 TicWatch Pro 5（Mobvoi `dace`）：内核是 arm64，用户空间只有 32 位
（`ro.zygote=zygote32`，`ro.product.cpu.abilist=armeabi-v7a,armeabi`）。

## 结构

```
app/src/main/
  cpp/jni_bridge.c                 32 位 JNI 壳：posix_spawn 64 位 runner，并把 stdout 转发到 logcat
  cpp/dirtyfrag_jni.c              IpSec ESP 发送与 crash_dump 桥的 JNI 实现
  cpp/CMakeLists.txt               构建 libghostlock.so
  java/io/github/ghostlock/dace/
      MainActivity.kt              状态、按钮、设置
      RunActivity.kt               运行页与四条 route
      ExploitService.kt            持有前台服务、驱动 shell 域路线
      DirtyFrag.kt                 DirtyFrag 路线（CVE-2026-43284）
      MagiskHandoff.kt             两条路线共用的交接命令串
      RootChannel.kt               root 状态探测
      AppZygote.kt, RootService.kt Magica 模块的入口
  jniLibs/{arm64-v8a,armeabi-v7a}/libghostlock64.so   打包的 64 位 runner（构建产物，不入库）
  assets/ghostlock/                交接脚本与 recipe.env（recipe.env 由 work/recipe/sync.sh 生成）
  assets/dfr0.ko                   内核模块
  assets/splicehelper              crash_dump 桥用的静态 ELF
  assets/cues/                     提示音
libmagica/                         Magica + LSPlt（vendored）
```

## 为什么是 JNI 壳而不是把 payload 编成 32 位

`dace` 的用户空间是 `armeabi-v7a`，内核是 arm64。payload 里写死了一组 64 位内核地址
（`0xffffff80…`），并且偏移量是在 64 位系统调用入口的栈帧上量出来的。编成 32 位以后
`uintptr_t` 放不下这些地址，栈几何也会变。

所以 app 里的结构与平台无关：

```
untrusted_app (32 位)
  └── libghostlock.so       JNI 壳，32 位，负责 exec
        └── libghostlock64.so   真正的 payload，64 位静态 PIE
```

`libghostlock64.so` 同时放在 `jniLibs/arm64-v8a/` 与 `jniLibs/armeabi-v7a/` 两个目录，
`abiFilters` 只留了 `armeabi-v7a`（见 `app/build.gradle.kts` 的注释）。

`libghostlock.so` 由 CMake 用 NDK **28.2.13676358** 构建；`libghostlock64.so` 是
`work/build_payload.sh` 的产物，用 NDK **27.0.12077973** 构建，把 `work/<tag>` 拷进
`jniLibs/*/libghostlock64.so`。两条工具链不能互换。

## 权限

| 权限 | 用途 |
|---|---|
| `INTERNET` | 仅用于 `socket(AF_INET, SOCK_DGRAM)` 走 multicast；shell 域路线缺它会得到 `EPERM` |
| `FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_SPECIAL_USE` | 让 `ExploitService` 在 spray 期间不被 lmkc 杀掉 |
| `POST_NOTIFICATIONS` | 前台服务通知 |
| `RECEIVE_BOOT_COMPLETED` | 「开机自动越狱」 |
| `WAKE_LOCK`、`USE_FULL_SCREEN_INTENT` | 唤醒屏幕 / 全屏通知 |
| `VIBRATE` | 提示音与振动 |
| `moe.shizuku.privileged.api.permission.API_V23` | 通过 Shizuku 以 uid 2000 运行 |

## 运行 route

`RunActivity` 用 `--es route <name>` 选择做什么，通常与 `--ez autorun true` 一起传入：

| route | 内容 | 备注 |
|---|---|---|
| `shizuku` | shell 域路线（CVE-2026-43499），主按钮「一键越狱」 | 需要 Shizuku server 已在运行 |
| `df` | DirtyFrag 路线（CVE-2026-43284），「App 域（DirtyFrag）」 | 每次开机只能用一次 |
| `dfprobe` | 只读：再读一遍载体文件里的模块头尾 | 不改任何东西 |
| `dfscript` | 只写交接脚本，并跑 `sh -n` 检查语法 | 预检，不改任何东西 |
| `dfrestore` | 只还原 `libc++.so` 与 `crash_dump32` | 跑出半截时用来清掉补丁，不必重启 |

`maybeAutorun()` 对每个 route 在每个进程里只触发一次，同时被 `onCreate` 与 `onNewIntent` 调用时
不会重复起链。

### `df` 的收尾

交接跑完、`root probe` 判定为已 root 之后，如果设置里「越狱后自动软重启」是开的，`df` 路线会像
`shizuku` 路线一样执行 `setprop ctl.restart zygote`，让刚装好的 magic mount 对已有进程生效。

在此之前会先还原两份被改过的文件（`libc++.so` 与 `crash_dump32`），所以重启后的 zygote 不会继承钩子。
如果交接没有拿到结束标记，则不还原、也不重启，并在日志里写明原因。

## 构建

```bash
# 先按根目录 README 的「从源码构建」准备好 recipe.env 与 jniLibs/…/libghostlock64.so
printf 'sdk.dir=/path/to/Android/Sdk\n' > local.properties
./gradlew :app:assembleRelease
```

`local.properties` 中的路径用正斜杠。Java 的 `Properties` 会把反斜杠当转义，
`sdk.dir=C:\Users\…` 会被读成 `C:Users…`，AGP 会报 `SdkLocator.validateSdkPath` 错误。

构建使用 Gradle 9.1.0、AGP 9.0.1、Kotlin 2.3.20、Compose Compiler。release 默认用 debug keystore
签名（`app/build.gradle.kts` 里的 `signingConfig`）；如果本机有全局的签名初始化脚本，release 会改用
那个 key。签名不影响 APK 的条目内容，只影响签名块。

## 已知限制

1. 「App 域（DirtyFrag）」入口在已越狱、或 `/dev/df` 已存在（本次开机已经用过）时隐藏。
2. DirtyFrag 路线需要一次 70 多秒的 733 个 UDP 写；期间屏幕上只显示运行页。
3. 不要在 DirtyFrag 路线跑完后 `rmmod dfr0`。
