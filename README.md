# GhostLock / dace

TicWatch Pro 5（Mobvoi `dace`，SW5100）上的 Magisk 提权 PoC。设备是 Android 13（SDK 33）、内核
`5.15.144-android13-8-gc8ae98590581-ab151`、用户空间只有 32 位（`armeabi-v7a,armeabi`）。

目标是在一台 BL 锁定、未 root 的手表上取得会话级 root：`su -c id` 返回
`uid=0(root) … context=u:r:magisk:s0`，`magiskd` 运行。不改系统分区，不碰 bootloader，不写 `persist`。

这是研究用 PoC，不是产品。失败的尝试可能让内核 panic 并重启设备。请只在你自己拥有的设备上运行。

## 当前状态（2026-12-21）

| 项 | 状态 |
|---|---|
| 手表上的 app | `io.github.ghostlock.dace`，versionCode 1，versionName 1.0 |
| 手表 root | 未取得（`enforce=Enforcing`，`magiskd` 未运行，无 `su`） |
| 手表上的 Magisk 管理器 | `com.topjohnwu.magisk` 31.1 |
| shell 域（Shizuku 路线） | 已通，`su -c id` → `u:r:magisk:s0`（2026-11-06 复验） |
| App 域（DirtyFrag 路线） | 已通，干净重启 3/3、软重启 2/2（2026-11-06） |
| App 域（进程内 rt_mutex 路线） | 从未成功，已从界面撤下 |

两条可用路线共用同一份交接脚本（`MagiskHandoff.buildCommand()`），差别只在谁来执行它：

| 路线 | 入口 | 执行者 | 前提 |
|---|---|---|---|
| shell 域（CVE-2026-43499） | 主按钮「一键越狱」 | 32 位 JNI 起的 64 位 runner，经 Shizuku 以 uid 2000 运行 | 设备上装有 Shizuku 管理器，且已用 adb 起好它的 server |
| App 域（DirtyFrag，CVE-2026-43284） | 「App 域（DirtyFrag）」 | 它自己完成写内核模块、`insmod`，再由 `init` 的子进程执行 | 不需要 Shizuku；每次开机只有一次机会 |

拿到 root 后，首屏状态变为「已越狱」，主按钮变为「打开 Magisk」；「App 域（DirtyFrag）」入口会自动隐藏。

## 工作原理

### 共用的交接

`MagiskHandoff.buildCommand()` 生成一条 shell 命令串，依次完成：

1. 从设备上已安装的 Magisk 管理器 APK 解出运行时到 `/data/adb/magisk`（每次运行都比较版本，
   与已解出的运行时不一致时重新解包）。
2. 用 `magiskpolicy --magisk --live` 创建 `u:r:magisk:s0` 域。
3. `magisk-enable.sh` 起 tmpfs、`magisk --post-fs-data` / `--service` / `--boot-complete`，并写入 su 策略行。
4. 打印判据：`magiskd` 数量、`su -c id`。
5. 成功后 `setprop ctl.restart zygote`（软重启），让新的 magic mount 对所有进程生效。

### 两条路线的差别

- shell 域路线用 CVE-2026-43499 把 `selinux_state.enforcing` 写成 0，然后通过 Shizuku 的命令通道执行上面的交接。
- DirtyFrag 路线不改 SELinux 的 enforcing，而是走进 `vendor_modprobe`：用 IpSec ESP 往一个
  `vendor_file` 的页缓存里写内核模块，经 `crash_dump` 桥读回校验，在 `init` 上挂 `insmod` 的钩子，
  模块加载后把 `selinux_state.enforcing` 写成 0，然后执行上面同一份交接。它用完会把两个被打过补丁的文件还原，
  所以之后发生的崩溃仍然有 tombstone。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `work/GhostLockApp/` | Android app（Kotlin + Compose + AIDL + CMake） |
| `work/GL226-PROVENANCE/` | 重建出来的 payload 基线（只读，`SHA256SUMS.txt` 逐文件校验） |
| `work/PATCHES/` | 在基线之上按序应用的补丁 |
| `work/build_payload.sh` | 从基线 + 补丁构建 64 位 runner 的唯一入口 |
| `work/recipe/` | 运行时配方；`sync.sh` 把 `dace-5.15.144.env` 写成 app 的 `assets/ghostlock/recipe.env` |
| `work/df32/` | DirtyFrag 的 32 位载荷（`payload32.S`、`build.sh`） |
| `work/fw/vdlkm/` | DirtyFrag 的内核模块生成器与产物 `dfr0.ko` |
| `work/ARCHIVE/` | 各轮次的 APK 与运行归档 |
| `docs/` | 研究记录、构建复现说明、以及脱敏后的项目日志（`docs/memory/`） |
| `tools/` | adb 辅助脚本，以及 `verify_repro.py` |

## 从源码构建（可复现）

需要：JDK 17 或 21、Android SDK（`compileSdk 36`）、NDK **27.0.12077973**（构建 payload）与
**28.2.13676358**（构建 app 的 JNI 库，见 `app/build.gradle.kts` 的 `ndkVersion`）、CMake 3.31.6、`git lfs`。

```bash
git clone https://github.com/SteveZMTstudios/ghostlock-dace.git
cd ghostlock-dace
git lfs pull

# 1. 运行时配方：生成 work/GhostLockApp/app/src/main/assets/ghostlock/recipe.env
bash work/recipe/sync.sh

# 2. 64 位 runner：从基线 + 补丁构建，产物 work/<tag>
(cd work && bash build_payload.sh gl36)

# 3. 把 runner 放进 app 的两个 ABI 目录
for abi in arm64-v8a armeabi-v7a; do
  mkdir -p work/GhostLockApp/app/src/main/jniLibs/$abi
  cp work/gl36 work/GhostLockApp/app/src/main/jniLibs/$abi/libghostlock64.so
done

# 4. 本机的 SDK 路径（这个文件不入库）
printf 'sdk.dir=/path/to/Android/Sdk\n' > work/GhostLockApp/local.properties

# 5. 构建 release APK
cd work/GhostLockApp
./gradlew :app:assembleRelease
```

产物是 `work/GhostLockApp/app/build/outputs/apk/release/app-release.apk`。

### 期望的哈希

| 产物 | 字节数 | SHA-256 |
|---|---|---|
| `work/gl36`（runner） | 2488288 | `7f21e9a7b5154892f5407dafb4c6e3a5cbc3ed28a5f66cdc357905bac7617ca9` |
| `assets/ghostlock/recipe.env` | 26528 | `7fd86c016f5086b4421702cfd51095f1b64cc48d60e3d561e32b3ebf391d7226` |
| APK 的 `classes.dex` | 1902820 | `00214b646bed363246e9067722ecb67766ec2d813290af6f816bebd2adf0c365` |
| APK 的 `lib/armeabi-v7a/libghostlock64.so` | 2488288 | `7f21e9a7b5154892f5407dafb4c6e3a5cbc3ed28a5f66cdc357905bac7617ca9` |
| APK 的 `lib/armeabi-v7a/libghostlock.so` | 12360 | `4342c95f0cb7721b7bd2b8c2032e93bb542ed50547aca7ae879148e4154073d8` |
| APK 的 `lib/armeabi-v7a/libmagica.so` | 254400 | `e95d440e92ac17c12964abd7ce4bc7b7786517ea3acae9c44338387f58715c77` |
| APK 的 `assets/dexopt/baseline.prof` | 3520 | `2f70edf6b8b0073048262022d8af3527bcfef8f66068007588886dd75e69d6d4` |

全部 132 个条目的哈希在 `docs/apk-manifest.sha256`。

### 签名块不参与比对

release APK 用 v2 方案签名，签名块里有一个随机的 salt，所以同一份源码两次构建的整包 SHA-256 不同。
F-Droid 的可复现构建也按同样方式处理：只比对 ZIP 条目，忽略 APK Signing Block 以及 `META-INF` 里的签名文件。
本仓库自带一个按这个规则比对的脚本：

```bash
python tools/verify_repro.py <构建出的 app-release.apk> <从手表拉下来的 base.apk>
```

除了签名块之外，以下两点也影响可复现性：

- 两个原生库通过 `-Wl,--build-id=none` 链接。NDK 默认的 `--build-id=sha1` 会把检出路径算进去，
  不同路径的克隆会差 20 字节。
- 必须是干净构建。增量构建状态可能产出内容等价但字节不同的 `classes.dex`；从全新克隆或
  `./gradlew clean` 之后的构建才会得到上表的哈希。

## 安装与运行

```bash
adb install -r work/GhostLockApp/app/build/outputs/apk/release/app-release.apk
```

shell 域路线需要先用 adb 起 Shizuku 的 server（app 自己起不了，它是普通应用）：

```bash
bash tools/shizuku-start.sh
```

然后在手表上点「一键越狱」，或者在 App 域路线点「App 域（DirtyFrag）」（约 2 分钟，手表需保持解锁）。

**验证只用两个判据：**

```bash
adb shell 'su -c id'                 # uid=0(root) … context=u:r:magisk:s0
adb shell 'ps -A | grep -c magiskd'  # ≥ 1
```

## 已知限制

1. 进程内的 rt_mutex 路线（app 域）从未成功过，已从界面移除；它的失败签名记录在 `docs/APP-DOMAIN-STATUS.md`。
2. shell 域路线的成功率不是 100%，reclaim 阶段的页选择有随机性。
3. DirtyFrag 路线每次开机只能跑一次（`/dev/df` 是 `O_CREAT|O_EXCL` 的互斥文件），重试需要重启。
4. DirtyFrag 路线跑完后不要 `rmmod dfr0`；该模块的 `cleanup_module` 会走到未注册过的 stm 协议。
5. 跑 DirtyFrag 路线期间，`libc++.so` 和 `crash_dump32` 会短暂处于被修改状态，跑完会还原。

## 文档

- `docs/README.md`：文档索引和各份记录的内容
- `work/DF-ROUTE-2026-11-04.md`：DirtyFrag 路线的完整推进记录（判据、读数、失败签名）
- `docs/APP-DOMAIN-STATUS.md`：进程内 rt_mutex 路线的现状与失败分析
- `docs/DIAGNOSIS.md`：`selinux_state.initialized` 置零故障的根因分析
- `docs/memory/`：按日期记录的项目日志（设备串号、PIN、MAC 已脱敏）
