# Round 100 — 拿到 root 后"自建 Magisk 环境"：可行性判定与部署设计

用户设想（2026-10-03 03:46）：
> 拿到 root 后，为 magisk 创建一个专门的环境（就像 magisk 启动后会做的那样），
> 然后执行 magisk 要执行的那些 post-fs-data 脚本，再重启 zygote —— 理论上可以得到一个
> 几乎和安装 magisk 完全一致的环境。这可行吗？如果可行，我们应该**动态选取 magisk 安装包**
> 来部署环境，以便动态调整版本。

**判定：可行，而且比预期干净 —— 但它只能做到"会话级"（重启即失效），
除非另外刷一支打过补丁的 boot 镜像。** 依据如下（全部来自 APK 只读拆解 + 本机既有实测）。

---

## 1. APK 事实（`Magisk-v30.7.apk`，11.6 MB，已核对）

| 项 | 值 |
|---|---|
| 版本 | `MAGISK_VER='30.7'` / `MAGISK_VER_CODE=30700`（来自 `assets/util_functions.sh`） |
| **32 位支持** | ✅ 带全套 `lib/armeabi-v7a/`：`libmagisk.so`(256K)、`libmagiskpolicy.so`(256K)、`libmagiskinit.so`、`libmagiskboot.so`、`libbusybox.so`、`libinit-ld.so` |
| 可运行性 | `libmagisk.so` / `libmagiskpolicy.so` = **PIE + `interp=/system/bin/linker`（32 位）** ⇒ **本机能跑**；`magiskinit/magiskboot/busybox` 是静态 |
| 关键路径/串 | `magiskpolicy` 里含 **`/sys/fs/selinux/policy` + `/sys/fs/selinux/load`**；`magiskinit` 里含 `.magisk/device/preinit`、`/system/etc/init` |
| 阶段证据 | `** post-fs-data mode running`、`** zygote restarted`、`/data/adb/post-fs-data.d`、`boot-complete triggered`、`u:r:zygote:s0` |

⇒ **与 KernelSU 的关键差别**：KernelSU 的 `ksud` 是**动态 arm64**，在本机（无 `linker64`）跑不了；
Magisk 的 32 位组件是**动态 32 位 + 静态 32 位**，本机用户空间正好有 32 位 linker ⇒ **能跑**。

## 2. 官方"已安装"的判据（`assets/app_functions.sh`）

`env_check()` 要求 `/data/adb/magisk`（= `$MAGISKBIN`）里存在：
`busybox`、`magiskboot`、`magiskinit`、`util_functions.sh`、`boot_patch.sh`，
ver_code ≥ 25000 还要 `magiskpolicy`；且 `util_functions.sh` 里的 `MAGISK_VER/CODE` 必须匹配；
ver_code ≥ 25210 还要求 **`$MAGISKTMP/.magisk/device/preinit` 是块设备**（由 magiskinit 在启动时创建）。

`fix_env()` 的做法：`rm -rf $MAGISKBIN/*` → `mkdir -p` → `chmod 700 /data/adb` →
拷贝（解析符号链接）→ `chown -R 0:0` → `chmod -R 755`。

## 3. 启动流程 → 运行时等价物（逐条对照）

| 启动时（magiskinit + init.rc） | 运行时等价物 | 可行 |
|---|---|---|
| 落盘组件到 `/data/adb/magisk` | 从 APK 抽同名文件 + `chmod 700 /data/adb` + `chown 0:0` | ✅ 纯文件操作 |
| **打 SELinux 策略补丁**（读 `/sys/fs/selinux/policy` 补规则 → 写 `/sys/fs/selinux/load`） | **同一个二进制、同样两个路径** | ✅ **本机已验证能重载 policy**（我们的恢复流程就在做 `cat policy > load`）；具体开关用 `--help` 现场探明 |
| 起 `magiskd`（`magisk --daemon`） | 直接执行 | ⚠️ 必须在上一步**之后**（否则策略里没有 `magisk` 域） |
| init.rc 注入 `on post-fs-data → magisk --post-fs-data`、`on boot → magisk --service`、boot-complete | **手动逐个驱动**（二进制里三种模式都在） | ✅ 这正是用户说的"执行 magisk 要执行的那些 post-fs-data 脚本" |
| 模块挂载进全局 mount namespace（所有进程继承） | `setns` 进 init 的 mount ns 后挂载，**然后重启 zygote** | ⚠️ 原理成立；`** zygote restarted` + `u:r:zygote:s0` 说明 **Magisk 自己就是靠重启 zygote 落地的** |
| 把 `su` 放进 PATH（`/system/bin/su` 等） | 同法放置（挂载或 shim） | ⚠️ 细节待定 |
| **boot 持久化（打 boot.img + vbmeta）** | **不可复制** | ❌ 见 §5 |
| 管理器 app 认定"已安装" | 前两项可满足；`.magisk/device/preinit` 块设备只有 magiskinit 会建（root 可以 `mknod` 造个假的，但那只是哄 UI） | ⚠️ 只影响 app 显示 |

**⇒ 用户的设想在原理上成立**，而且"重启 zygote"这一步不是权宜之计，而是**Magisk 自己的机制**：
magiskinit 在 init 之前改命名空间，所以所有后续进程自然继承；我们在运行时做，就必须
自己 `setns` 进 init 的命名空间（或等价手段），再重启 zygote 让新进程继承。这是"事后补做"的代价。

## 4. 动态选取 APK 的部署器设计（用户想要的能力）

```
magisk_prepare.py --apk <任意版本 APK> --abi armeabi-v7a --out <bundle>
  ├─ 读 assets/util_functions.sh → MAGISK_VER / MAGISK_VER_CODE（写进 manifest + 校验串）
  ├─ 按官方映射抽取：libmagisk.so→magisk32(or magisk64)，libmagiskpolicy.so→magiskpolicy，
  │   libmagiskinit.so→magiskinit，libmagiskboot.so→magiskboot，libbusybox.so→busybox，
  │   assets/{util_functions.sh,boot_patch.sh,stub.apk,module_installer.sh,uninstaller.sh,addon.d.sh}
  ├─ 生成 install.sh（设备侧）：校验 root → 建 /data/adb/{magisk,modules,post-fs-data.d,service.d}
  │   → chmod 700 /data/adb → 落地文件(0755/0:0) → **magiskpolicy（能力探测后再调用）**
  │   → 起 magiskd → 驱动 post-fs-data / service / boot-complete 阶段 → 需要时重启 zygote
  └─ 生成 manifest.json（版本、每个文件的 sha256、ABI、抽取时间）
```

**必须"能力探测"而不是"版本硬编码"**：本次拆解就发现 CLI 开关的字符串形式和我的正则假设不一致
（`libmagiskpolicy.so` 里能拿到 `/sys/fs/selinux/{policy,load}` 却拿不到 `--live` 这类开关字面量）
⇒ 部署器应当在设备上用 `magiskpolicy --help`、`magisk -V`、探测 applet 是否存在，
再决定用哪条路径。否则换一个 Major 版本就会静默走错分支。

**回滚**：部署前保存原始 policy 副本与 `/data/adb/magisk` 的备份；失败时 `cat 原policy > load` +
删目录。**magiskd 起来后要能停**（否则又制造出"杀不掉的 root 进程"）。

## 5. 两条硬限制（必须让用户知道）

1. **不刷机就没有持久化**。Magisk 的持久化 = `install_magisk()` = `boot_patch.sh` + `flash_image`
   （官方原文）。本机 `ro.boot.verifiedbootstate=green`、非 A/B ⇒ 打补丁的 boot 镜像会破坏验证启动，
   能否刷取决于 bootloader 解锁状态。**这是破坏性操作，需用户明确决定。**
   ⇒ 我们的运行时部署 = **会话级**：重启后回到 stock，需要重新 exploit。
2. **管理器 app 的"已安装"状态** 依赖 magiskinit 的产物（`.magisk/device/preinit` 块设备）。
   功能路径（magiskd + 策略 + su）不需要它，但 app 的 UI 会显示未安装。
   另外 MagiskSU 的 su 授权通常由 app 管理 ⇒ **部署器应把 APK 也 `pm install` 上去**
   （app 通过策略允许的 socket 与 magiskd 通信），否则 su 请求可能无人批准。

## 6. 建议的推进顺序

1. 先做**离线**部分：写 `magisk_prepare.py`，把 30.7 的 bundle 生成出来并自查（不需要设备）。
2. 下一次**有 root 的窗口**里（一次运行即可）分步验证，每步留证：
   ① 落盘文件 + `magisk -V` 能跑；② `magiskpolicy --help` 探明开关；
   ③ 打策略补丁（**先备份原 policy**）→ 验证 `/sys/fs/selinux/load` 成功；
   ④ 起 magiskd → `magisk --post-fs-data` → 观察 `magiskd` 进程与日志；
   ⑤ `pm install` 管理器 APK；⑥ `su -c id` 是否 uid=0；⑦ 需要时重启 zygote 并确认系统能起来。
3. 全程**人在场、一次一个动作**；失败就回滚（原 policy + 删目录），不留半成品。
