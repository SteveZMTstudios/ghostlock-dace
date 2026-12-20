# GhostLock for dace

GhostLock 在 TicWatch Pro 5（Mobvoi `dace`）上取得会话级 root。设备运行 Android 13（SDK 33），内核 `5.15.144-android13-8-gc8ae98590581-ab151`，用户空间为 32 位（`armeabi-v7a,armeabi`）。

两条提权路线共用一份 Magisk 交接命令：

- **一键越狱**：shell 域路线（CVE-2026-43499），经 Shizuku 以 uid 2000 执行。
- **App 域（DirtyFrag）**：CVE-2026-43284，不依赖 Shizuku，每次开机只能运行一次。

成功判据是 `su -c id` 返回 `uid=0(root) … context=u:r:magisk:s0`，且 `magiskd` 在运行。系统分区、bootloader 和 `persist` 属性均不改动。

**警告**：失败的尝试可能触发内核 panic 并重启手表。只在自己拥有的设备上运行。

## 设备现状

2026-12-21 实测：

| 项 | 值 |
|---|---|
| 系统 | Android 13，SDK 33，`armeabi-v7a,armeabi`，`zygote32` |
| root 状态 | 未取得；`getenforce` 为 `Enforcing`，`magiskd` 未运行，`su` 不存在 |
| 已装 app | `io.github.ghostlock.dace` 1.0（versionCode 1） |
| 已装 Magisk 管理器 | `com.topjohnwu.magisk` 31.1 |
| shell 域路线 | 2026-11-06 复验通过 |
| App 域路线 | 干净重启 3/3、软重启 2/2（2026-11-06） |
| 进程内 rt_mutex 路线 | 从未成功，已从界面撤下 |

## 工作原理

### 共用交接

`MagiskHandoff.buildCommand()` 生成一条 shell 命令，依次完成以下操作：

1. 从设备上已安装的 Magisk 管理器 APK 解出运行时到 `/data/adb/magisk`；每次运行都比对版本，不一致时重新解包。
2. 用 `magiskpolicy --magisk --live` 创建 `u:r:magisk:s0` 域。
3. 运行 `magisk-enable.sh`，启动 tmpfs，执行 `magisk --post-fs-data` / `--service` / `--boot-complete`，并写入 su 策略行。
4. 打印 `magiskd` 数量和 `su -c id` 作为判据。
5. 成功后执行 `setprop ctl.restart zygote`，让 magic mount 对所有进程生效。

### 两条路线的差别

- shell 域路线用 CVE-2026-43499 把 `selinux_state.enforcing` 写成 0，再经 Shizuku 的命令通道执行交接。
- DirtyFrag 路线不改写 `enforcing`，而是走进 `vendor_modprobe`：用 IpSec ESP 往一个 `vendor_file` 的页缓存写内核模块，经 `crash_dump` 桥读回校验，在 `init` 上挂 `insmod` 钩子。模块加载后把 `selinux_state.enforcing` 写成 0，再执行同一份交接。它用完会还原两个被打过补丁的文件，因此之后的崩溃仍有 tombstone。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `work/GhostLockApp/` | Android app（Kotlin、Compose、AIDL、CMake） |
| `work/GL226-PROVENANCE/` | 重建的 payload 基线（只读，`SHA256SUMS.txt` 逐文件校验） |
| `work/PATCHES/` | 在基线之上按序应用的补丁 |
| `work/build_payload.sh` | 从基线加补丁构建 64 位 runner |
| `work/recipe/` | 运行时配方；`sync.sh` 生成 app 的 `assets/ghostlock/recipe.env` |
| `work/df32/` | DirtyFrag 的 32 位载荷（`payload32.S`、`build.sh`） |
| `work/fw/vdlkm/` | DirtyFrag 内核模块生成器与产物 `dfr0.ko` |
| `work/ARCHIVE/` | 各轮次的 APK 与运行归档 |
| `docs/` | 研究记录、构建复现说明、脱敏后的项目日志 |
| `tools/` | adb 辅助脚本与 `verify_repro.py` |

## 从源码构建

需要 JDK 17 或 21、Android SDK（`compileSdk 36`）、NDK 27.0.12077973（构建 payload）、NDK 28.2.13676358（构建 app 的 JNI 库）、CMake 3.31.6 和 `git lfs`。

```bash
git clone https://github.com/SteveZMTstudios/ghostlock-dace.git
cd ghostlock-dace
git lfs pull

# 1. 生成 recipe.env
bash work/recipe/sync.sh

# 2. 构建 64 位 runner
(cd work && bash build_payload.sh gl36)

# 3. 把 runner 放进两个 ABI 目录
for abi in arm64-v8a armeabi-v7a; do
  mkdir -p work/GhostLockApp/app/src/main/jniLibs/$abi
  cp work/gl36 work/GhostLockApp/app/src/main/jniLibs/$abi/libghostlock64.so
done

# 4. 配置本机 SDK 路径（此文件不入库）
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

全部 132 个条目的哈希见 `docs/apk-manifest.sha256`。

### 比较 APK 时忽略签名块

release APK 用 v2 方案签名，签名块含随机 salt，所以同一份源码两次构建的整包 SHA-256 不同。按 F-Droid 可复现构建的做法，只比对 ZIP 条目，忽略 APK Signing Block 和 `META-INF` 的签名文件：

```bash
python tools/verify_repro.py <构建出的 app-release.apk> <从手表拉下来的 base.apk>
```

另外两点会影响可复现性：

- 两个原生库用 `-Wl,--build-id=none` 链接。NDK 默认的 `--build-id=sha1` 会把检出路径算进去，不同路径的克隆会差 20 字节。
- 必须干净构建。增量构建可能产出内容等价但字节不同的 `classes.dex`；从全新克隆或 `./gradlew clean` 之后构建可得到上表的哈希。

## 安装与运行

```bash
adb install -r work/GhostLockApp/app/build/outputs/apk/release/app-release.apk
```

shell 域路线需要先用 adb 启动 Shizuku 的 server（普通应用无法自行启动）：

```bash
bash tools/shizuku-start.sh
```

然后在手表上点 **一键越狱** 或 **App 域（DirtyFrag）**。后者约需 2 分钟，期间手表需保持解锁。

验证只用两个判据：

```bash
adb shell 'su -c id'                 # uid=0(root) … context=u:r:magisk:s0
adb shell 'ps -A | grep -c magiskd'  # ≥ 1
```

成功后首屏状态变为 **已越狱**，主按钮变为 **打开 Magisk**，**App 域（DirtyFrag）** 入口自动隐藏。

## 已知限制

1. 进程内 rt_mutex 路线从未成功，已从界面移除；失败签名见 `docs/APP-DOMAIN-STATUS.md`。
2. shell 域路线的成功率不是 100%，reclaim 阶段的页选择有随机性。
3. DirtyFrag 路线每次开机只能运行一次（`/dev/df` 是 `O_CREAT|O_EXCL` 的互斥文件），重试需要重启。
4. 跑完 DirtyFrag 路线后不要 `rmmod dfr0`；模块的 `cleanup_module` 会走到未注册过的 stm 协议。
5. DirtyFrag 路线运行期间 `libc++.so` 和 `crash_dump32` 短暂处于被修改状态，跑完会还原。

## 文档

- `docs/README.md`：文档索引
- `work/DF-ROUTE-2026-11-04.md`：DirtyFrag 路线完整记录（判据、读数、失败签名）
- `docs/APP-DOMAIN-STATUS.md`：进程内 rt_mutex 路线的现状与分析
- `docs/DIAGNOSIS.md`：`selinux_state.initialized` 置零故障的根因
- `docs/memory/`：按日期记录的项目日志（串号、PIN、MAC 已脱敏）
