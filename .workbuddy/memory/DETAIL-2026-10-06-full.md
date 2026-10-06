# 安全审计工作区 — 长期事实（2026-10-06 精简）

> 目标：TicWatch Pro 5（Mobvoi `dace` / SW5100）**锁定 bootloader** 下取 root 并铺会话级 root 通道。
> 载体：`work/GhostLockApp`（WearOS app，32 位 JNI shim → `posix_spawn` 64 位静态 payload → W1/W2/W3；
> 之后 Magisk 接管 → 会话级 root，纯内存）。exploit：CVE-2026-43499（futex PI UAF），上游 `YuKongA/ghostlock-app`。

## 硬约束（Steve，反复确认）
- bootloader **保持锁定**；解锁**仅应急**。不写 `persist`。设备必须仍可用。
- 审查/研究：只出意见与判据，不擅自改代码/提交；先问"该不该做"，再问"怎么做"。
- 单发结果不可用于归因（上游门禁：同构建 + 冷机 + 复跑记率）。
- git 只为**本地快照/回滚**，不是流程要求。

## ★★★★★ 设备存活纪律（最高优先级）
1. **设备必须时刻可用**；每轮失败/重启后先 `cmd bluetooth_manager enable` + `ls -laZ /data/misc/bluetooth` 确认硬件正常再继续。
2. **BL 锁定时，改动除 `/cache` `/data` 以外任何分区 ⇒ 永久变砖**（确定性、不可恢复）。
3. `blockdev --setro` 只是软闸门（有 root 即可 `--setrw` 解掉）。真闸门是**代码里根本不存在写 boot/init_boot/vbmeta/dtbo 的路径**。

## 设备
- 构建 `TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 `user`/release-keys。
- **32 位用户空间 + arm64 内核**：无 `linker64` ⇒ payload 必须 `-static`。
- 内存 ~1.8 GB；`mm_struct` SLUB order=2（4 CPU）；`kernel_phys_load = 0x40000000`。

## 卡刷包（工作区根目录，已取证）
| 包 | 构建 | 内核 | 定位 |
|---|---|---|---|
| `93218ef3…zip` | `RMDB.221009.001` A11 | ARM32 zImage | **userdebug+dev-keys 工厂包**；应急解锁道（`adb root`），平时不可用（签名+E3003 版本门） |
| `1fb29e34…zip` | `TMDB.240809.001` A13 | `…-ab150` | 与 ab151 在 exploit 路径上**语义相同**（仅重定位差异） |
| `2269bd24…zip` | `TMDB.240925.002` A13 | `…-ab151` | **= 设备构建**；`boot.img` sha256 `251412139ac6…ecac` = `work/fw/boot.img` |
- 三包 `vbmeta rollback_index=0`、`flags=0`（verification 未禁用）。内核 raw arm64 Image 46,959,104 B；**file offset = VA − 0xffffffc008000000**（`_text`）。

## 写入原语（`rb_erase` @ `0xffffffc008a45748`，逐指令核实）
| 形状 | 字段 | 结果 |
|---|---|---|
| **A** | `{pc=V, right=0, left=T}` | `*(T)=V` 且 `*(V+8 或 +0x10)=T` ⇒ **V 必须是可写内核地址** |
| **A'** | `V=0x100000000` | 连带写在 `0x100000010` **fault**（gl182 实测） |
| **B** | `{pc=T-8, right=0, left=0}` | `*(T)=0`，**无连带写**；分支条件 `*(T+8)==node` 实际不命中 ⇒ 确定性 |
- ⚠️ 配方 §2d「写 0 与存活互斥」**只对形状 A 成立**；形状 B 可干净写 0。
- **`rb_leftmost` 硬伤**：`rt_mutex_dequeue(_pi)` 内联 `if (rb_leftmost==node) rb_leftmost = rb_next(node)`，我们的形状下 `rb_next(node)` = **`pc & ~3`**。
- 崩点：`rt_mutex_adjust_prio_chain+0x4b8` = `ldr x8,[x0,#0x38]`（`x0`=`rb_leftmost` 被当 waiter 读 `->lock`）；`+0x1b0` = `ldar w8,[x27]`（`x27`=`waiter->lock`）。

## 关键偏移（与真码交叉一致）
`task.pi_waiters`=0x898（rb_root）/`rb_leftmost`=0x8a0 · `pi_lock`=0x884 · `pi_top_task`=0x8a8 · `pi_blocked_on`=0x8b0 · `cred`=0x798 · `real_cred`=0x790 · `comm`=0x7a8 · `seccomp`=0x860 · `mcast_waiter_off`=0x60 · `mcast_buffer_size`=264。

## ★★★★★ 运行域：shell vs app（离线硬证据）
- **W3（摘 seccomp）不是 exploit 要求，是 `untrusted_app` 域要求。** shell 域跑，payload 自走 `no app seccomp filter (adb/shell flow); skipping W3`。
- **镜像级证据**（A13b `system.new.dat` 展开 ext4）：`/system/etc/seccomp_policy/` 只有 `crash_dump.*`/`code_coverage.*`/`mediacodec`/`mediaextractor`；`init.usb.rc` 的 `service adbd` **无 `seccomp_policy`**；三镜像均无 `adbd/shell/untrusted_app.policy` ⇒ **adbd/shell 结构性无过滤器**；app 域 `Seccomp=2` 来自 zygote（编译进库，不落盘）。
- 附着：A13 包的 `system/system_ext/vendor.new.dat` **就是裸 ext4**（magic 在 0x438）⇒ 直接改名 `.img` 给 7-Zip 读。

## ★★★★★ 静默回退地雷（均实测）
1. `work/build_runner.sh` 默认 `PROVEN` 模式 ⇒ 发 2026-09-28 的 `gl_dace44` 旧二进制 ⇒ **必须 `bash build_runner.sh --rebuild`**。
2. `GHOSTLOCK_PAIRS`：规范源是 `work/recipe/dace-5.15.144.env`，由 `core/util.c:96 reclaim_pair_count()` 读（**不在 main.c**）。asset 只运输、不许手改，漂移用 `bash recipe/sync.sh` 重建。
   定量：`pairs=8 ⇒ queued_frag_pages=208`；`pairs=48 ⇒ 1248`；而 `presteal_pool(0)` 的 burst 释放 **~1040** 个 order-2 块 ⇒ **8 对只能撞运气，48 对才穷尽**。两发 `doors open` 都是 `pairs=48/1248`；漂移版两发都是 `8/208` 且 W1 零落地。`shizuku-run.sh` 的 `recipe_gate` 会打印漂移。
3. `hunt.sh` 配方推送曾静默失败：`export MSYS_NO_PATHCONV=1` 关掉 Git Bash 的 unix 路径转换 ⇒ 暂存写宿主 `/tmp/…` ⇒ push 失败被 `>/dev/null` 吃掉 ⇒ 覆盖键从未生效。已改暂存 `$ROOT/.hunt.recipe` + push 后强校验（行数 + 每键 grep 命中，否则 `REFUSING`）。
   **通则：宿主→设备→设备读的东西必须有端到端判据，不能只信 push 退出码。**

## ★★★★★ `perf_find_task+0x210` userspace SIGSEGV（首发实测）
- shell 域全链首跑在 `[settle] firing` 后立即 SIGSEGV：`sig=11 addr=0x18 pc=0x27d3a4`，无 `[spray]`、无 W1。
- 定位 `main.c:1776 perf_find_task`+`0x210`；`f9400d29` = `ldr x9,[x9,#0x18]`，`x9==0`。`perf_event_paranoid=-1` ⇒ 该路径在 shell 域**会**执行。非重建引入（gl206 与重建二进制该处字节相同）。

## ★★★★★ 窗口结构：唯一能做事的时机（实测钉死）
- **唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）。enforce 一恢复，payload 的 root 子进程（`u:r:kernel:s0`）连 `tr` 都 exec 不了 ⇒ 文件通道变哑 ⇒ payload 判 `NO root channel reachable` 并收回 `su`。**一切需要 root 的动作都挂在这条 `su -c` 上**；已挂 stage-2 钩子 `HOME_DIR=… timeout 75 /system/bin/sh /data/local/tmp/glstage.sh`。
- `GHOSTLOCK_KEEP_PERMISSIVE=1` 有效；注意 hunt 的覆盖。
- **mount 传播已证**：zygote 根挂载 `master:1`（init `shared:1`）⇒ init ns 挂载会进 zygote ns ⇒ "杀 zygote 让模块全局化"成立（`init.zygote32.rc` 的 `onrestart` 只重启服务、不写分区 ⇒ 软重启不变砖）。
- 最后一公里真阻塞是**域**：magiskd 必须落 `u:r:magisk:s0`。`magiskpolicy --magisk --live` 后 `chcon u:object_r:magisk_exec:s0 <magisk>` rc=0；域用 `runcon u:r:magisk:s0 <magisk> --daemon`。

## ★★★★★ 会话级 Magisk root：**已达成**（2026-10-05 21:47，Enforcing 下存活）
里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`；实现 `work/dev-magisk-enable.sh` + `work/glstage.sh` + `work/magisk-up.sh`。**结论出处：Magisk v30.7 源码克隆 `/tmp/magisk-src`。**
```sh
mount -t tmpfs -o mode=755 tmpfs /debug_ramdisk                      # ① = MAGISKTMP 本身
mkdir -p /debug_ramdisk/.magisk/{device,busybox,worker,rootdir}
cp -f /data/adb/magisk/{magisk,stub.apk,init-ld,magiskpolicy,busybox,magiskinit,util_functions.sh} /debug_ramdisk/
cp -f /data/adb/magisk/busybox /debug_ramdisk/.magisk/busybox/busybox
MAGISKTMP=/debug_ramdisk runcon u:r:magisk:s0 /debug_ramdisk/magisk --post-fs-data   # ③
/data/adb/magisk/magisk --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (2000,2,0,1,1);"  # ④
```
**四条判据（缺一必失败，各有可观测物）**：① `stub.apk` 放 `$MAGISKTMP/stub.apk`（非 `.magisk/` 下，`rootdir.cpp::extract_files` 要）；② daemon 必须 `--post-fs-data` 起（`bootstages.rs:113` 是 `preserve_stub_apk` 的**唯一**调用点），**判据：起完后 `stub.apk` 消失**（用 `--daemon` ⇒ stub 仍在 ⇒ 必失败）；③ 策略 `policy=2`（v30.7 `SuPolicy{Query=0,Deny=1,Allow=2,Restrict=3}`）、`until=0` 永不过期；④ manager APK 在位（`pm path com.topjohnwu.magisk`），签名由 stub.apk 的 `trusted_cert` 背书。
**验收（全实测）**：`boot_locked=1` / `Enforcing` / `checkreqprot=0` / `su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0 rc=0` / manager 在位 / `magiskd u:r:magisk:s0` / 蓝牙 `state: ON` `crashed 0`。enforcing 之后仍可用 = "会话级"。

### `su` 必须真在 PATH 上 —— 还差一句 `setup_tmp()`
`native/src/init/mount.cpp::setup_tmp()` 少做的是 worker 步：`xmkdir(WORKERDIR,0)` + `xsymlink("./magisk","su")` + `xmount("magisk",WORKERDIR,"tmpfs",0,"mode=755")`（★）。
- `$MAGISKTMP/.magisk/worker` 必须是**真挂载**，否则 `set_mount_private` EINVAL ⇒ magic mount 从 bind 退化成复制 ⇒ inode 变 ⇒ `daemon.rs::is_client()` 比对 exe dev/ino 回 `ACCESS_DENIED`（客户端打印 `Accessed denied`）。
- 判据：`stat -c %i /debug_ramdisk/magisk` == `stat -c %i /product/bin/magisk`。补上 worker tmpfs 后 `1099==1099`，裸 `su -c id` 直接 uid=0。
- `/product/bin/su` 是 Mobvoi 自带桩（指 `./magisk`，`Accessed denied`+SIGILL/132）；`/product/bin` 是 magisk tmpfs 叠加层，**真分区 dm-8 始终 ro、从未被写**——绝不用"手写文件进 `/product`"修（BL 锁定下=永久变砖）。

### 安全模式会关掉模块与 Zygisk
`bootstages.rs:134-148`：`boot_cnt>=2 || persist.sys.safemode==1 || ro.sys.safemode==1 || check_key_combo()` ⇒ `disable_modules(); ZygiskConfig=0`。**反复起停 daemon 会把计数顶到 ≥2 ⇒ 安全模式 ⇒ magic mount 不应用。** 配方：启动前 `bootloop=0`、`zygisk=1`，`--post-fs-data` 后**必须**跟 `--boot-complete`。

### app 报「需要重新部署环境」= 缺 PREINIT 块设备节点（定案）
`env_check`（`app_functions.sh` 第 2 步）：`[ -b "$MAGISKTMP/.magisk/device/preinit" ] || [ -b "$MAGISKTMP/.magisk/block/preinit" ] || return 2` ⇒ `EnvFixDialog`。`find_preinit_device()` 按 Data→Cache→…，`/data` 仅 `EncryptType::None|File` 采纳；本机 `ro.crypto.type=file` 但 `ro.crypto.metadata.enabled=true` ⇒ **`cache`**（`magisk --preinit-device` 输出 `cache`）。**major:minor 必须取 `/proc/self/mountinfo` 第 3 字段**（by-name 软链会得 `0:0` 假设备）。实测 `mknod … b 259:2` ⇒ `env_check_rc=0`。足迹 `/cache/magisk/`（0700 空目录）+ `/cache/magisk.log`，**`/cache` 允许写，无分区被写。**

### app「自己消失」= magiskd 主动 `pm uninstall`（抓现行）
logcat `E/Magisk: pkg: APK signature mismatch` → `I/Magisk: pm_uninstall: com.topjohnwu.magisk`。**根因**：可信证书是运行时从 `$MAGISKTMP/stub.apk` 读（`preserve_stub_apk()`），**非硬编码**；`check_orig()` 里 `cert.is_empty() || cert != trusted_cert` → `uninstall_pkg(APP_PACKAGE_NAME)`。我们**从未往 tmpfs 放 `stub.apk`** ⇒ `trusted_cert` 空 ⇒ 官方 APK 被判"不符" ⇒ 被卸载。**正解：让验签通过，而不是反复重装**（每装一次触发一次卸载）。**二进制出处已钉死**：APK 的 `lib/armeabi-v7a/libmagisk.so`（256,808 B，sha256 `750da5f48869be0d…`）与装配/push 的 `magisk` 逐字节相同 ⇒ magiskd 即官方 Magisk 30.7 (30700)。

## ★★★★★ 四个"不许再用"的坏判据（都犯过）
1. `ls /data/app/*/<pkg>*` 报 No such file **毫无信息量**（`/data/app` 是 `drwx--x--x system:system`，shell 无权列）。**只有 `pm path <pkg>` 算数。**
2. 经 root 通道（`u:r:kernel:s0`）跑 `pm path` 是**假阴性**——kernel 域连不上 servicemanager。
3. "root 调用者的 `magisk su` 成功"证明不了 su 门通——`get_su_info()` 对 uid 0 直接 hardcode allow。必须用 **uid 2000** 测。
4. "把 app 私有日志 chmod `o+r` 让 `adb shell` 直读"是死路：实测报 `mode=644` 仍 `Permission denied` ⇒ 挡的是 **SELinux**（enforcing 下 `shell` 无权读 `app_data_file`），不是权限位。app 侧取证只走**宿主侧 tag 过滤的 `adb logcat`**（量小、不冲缓冲、不引入 churn）。
   （同类错误：把**自己这一侧的条件**当成**对方那一侧的能力**。）

## ★★★★★ Magisk 运行时：**必须用用户已安装的那份**（Steve）
- 来源 = 设备上已安装的 Magisk APK；认三种变体：官方 `com.topjohnwu.magisk`、Alpha `io.github.vvb2060.magisk`、Lite `io.github.vvb2060.magisk.lite`（只有 `libmagisk32.so → magisk32`，无 `magisk`）⇒ 二进制名从 APK 动态枚举，ABI 不写死。
- 现成工具 `work/tools/magisk_from_app.sh`（`--apply-policy/--daemon/--stages/--zygote/--protect-boot`；无 root 自动降级试装）。顺序 `files → sepolicy(magiskpolicy --live) → magiskd → boot stages → zygote`；**没有 `magiskpolicy --live` 就没有 `magisk` 域**。
- **`glstage.sh` 只是薄编排层**（驱动它 + 校验 + 做它没做的域/tmpfs 实验），不要重写部署逻辑。动手前先 `grep work/tools/`。

## ★★★★★ 分区写保护（实现于 `work/glstage.sh` §1）
- 只能做在 `su -c` 窗口里（`blockdev` 需 uid 0）⇒ 每次成功自动上锁。
- 保护集：`/dev/block/by-name/*` 逐个 `blockdev --setro`，**排除** `userdata`（/data 在 `dm-12`）、`misc`（init 写 `bootloader_message`，应急解锁靠它）、`frp/secdata/storsec/ssd/uefivarstore/swap/rawdump`、`mmcblk0`、及所有已挂载分区。
- 先做**作用域探针**（`dip` 试 ro 后读 `userdata --getro`；为 1 ⇒ gendisk 作用域 ⇒ 放弃）。
- 能力边界：① 软闸门（`--setrw` 可解）；② 只挡直接块设备写，已挂载 fs 写路径不查该标志 ⇒ 对 `persist`（rw 挂载）无效 ⇒ persist 只能靠删代码；③ 易失、重启清零 ⇒ 不阻断 BL 层应急；④ 不覆盖 dm-N 与 `super`。

## ★★★★★ BFU / AFU 是一等变量（实测）
- panic 重启后停在锁屏 = **BFU**；CE 部分不可用，可能让 PM 读不到 APK 签名块 ⇒ "读不到"与"验签失败"长得一样。**不记录这个变量的测量不可归因。**
- 判据（唯一可信）：`getprop sys.user.0.ce_available`=`true` 或 `dumpsys user` 里 `State: RUNNING_UNLOCKED`。脚本 `work/unlock-state.sh`（0=AFU，3=BFU）。
- 需要解锁 → 用 AskUserQuestion 出选项卡片（Steve：要他动手的事别用正文打断）。

## ★★★★★ AGP 会**静默 strip payload**（毁掉可归因性）
`useLegacyPackaging = true` **挡不住** strip：`stripDebugSymbols` 把 `libghostlock64.so` 从 2,396,992 B 剥到 598,768 B，`.symtab`/`.strtab` 全没。
- **判据**：`7z l app-debug.apk | grep libghostlock`，APK 内大小必须 = jniLibs 源大小；或 sha256 = `0a7f8245708e2283…`。
- **修法**：`packaging { jniLibs { useLegacyPackaging = true; keepDebugSymbols += "**/libghostlock64.so" } }`。**构建后一律比 sha256。**

## ★★★★★ Shizuku 改造（Steve 决定走 shell 域）
方案 `work/PLAN-shizuku-rewrite-2026-10-05.md`。**为什么**：shell 域 `Seccomp=0` ⇒ W3 不需要；幽灵进程限制器 / mcast 的 `INTERNET` 依赖 / BFU 后台 Activity 约束 / `WRITE_SECURE_SETTINGS` 死结 / AppZygote+Magica 拿 uid0 一并消失。
已落地：`shizuku = "13.1.5"`；`buildFeatures { aidl = true }`（AGP 8+ 默认关）；manifest 含 `API_V23`/`queries`/`ShizukuProvider`/`ShizukuUserService`；`aidl/.../shizuku/` 三接口；`shizuku/ShizukuUserService.kt`（uid 2000）+ `ShizukuRunner.kt` + `ShizukuJailbreak.kt`。
**两条硬规则（上游）**：① 子进程输出绝不接管道（PI race 窗口读管道 ⇒ 背压 ⇒ panic），写文件、单独线程 tail；② assets 由 UserService 自己解（uid 2000 才能写 `/data/local/tmp`）。

### ★★★ Shizuku 可**全程由 adb 起 + 授权**，不必碰手表（实测）
- 启动：Shizuku 13.x 用 `lib/arm/libshizuku.so`（原生 ELF，10928 B）替代旧 `start.sh`；`adb shell <该路径>` 即起，进程为 **`shizuku_server` (user=shell)**。路径现算：`dir=$(dirname "$(pm path moe.shizuku.privileged.api | sed 's/^package://')")`，再 `$dir/lib/arm/libshizuku.so`。
- 授权：`moe.shizuku.manager.permission.API_V23` 是 **`prot=dangerous`** ⇒ `adb shell pm grant <我们的包> …` 直接可授。服务端 `ShizukuService.checkCallerPermission()` 只认该运行时权限；`ShizukuConfigManager` 启动时按"是否已授"重建 `/data/user_de/0/com.android.shell/shizuku.json` ⇒ **`pm grant` 与用户点"允许"等价**。`flags=2=FLAG_ALLOWED` ⇒ **先授权、再启动服务端**，否则写进去是 0。
- **`DEFAULT_WORKDIR` 必须 `/data/local/tmp`**（payload 硬编码 `/data/local/tmp/glstage.sh`，magisk 从 `/data/adb/magisk` 或 `/data/local/tmp` 找）；UserService 把 `assets/ghostlock/*` 解到该目录（`.sh` 自动 chmod 755）。
- 接线：`ShizukuJailbreak.kt` 写进与 app 域**同一套** `statusFile`/`payloadLogFile`；`RunActivity`/`MainActivity` 支持 `--es route shizuku|app|auto`。
- 试验台：`work/shizuku-run.sh [--dry]`（设备断言 + 自动起 Shizuku + 授权 + 前后健康门 + panic 取证 + `recipe_gate` + `ROUTE=`/`TRIM=` + `shizuku-bench.csv`）。
- **坑**：`pkill -f shizuku_server` 会匹配到**自己这条 `sh -c`** ⇒ 自杀。按 pid 杀：`ps -A -o PID,NAME | grep -E '^ *[0-9]+ shizuku_serv'`。

### ★★★ binder 是**服务端推**的，必须"等"而不是"查一次"
- 客户端静态 `binder` 只有一条写入路径：服务端调我们 provider `content://<包>.shizuku` 的 `sendBinder`。`METHOD_GET_BINDER` 只读已设静态；`requestBinderForNonProviderProcess` 在 provider 进程内是空操作。
- 推送时机（`BinderSender.java`）：`ProcessObserver.onForegroundActivitiesChanged/onProcessStateChanged`、`UidObserver.onUidActive` ⇒ **我们的进程"变前台"那一刻才收到**。
- 两条硬要求：① **app 必须轮询等**（`BINDER_WAIT_MS=20s`；实测 2 s 查会早于前台跃迁而误判 NOT_RUNNING）；② **推送时 provider 必须已就绪** ⇒ 顺序 `pm grant → 重启服务端 → am force-stop app → am start`（产生一次前台跃迁）。
- 另：panic 重启后自己冒出来的 `shizuku_server` **不可复用**（provider 报 null、app ping=false、uid=-1），必须杀掉从 starter 重起。

## ★★★★★ W1 命中率：**与 launcher 无关，与设备内存状态强相关**（2026-10-06 定案）
- **同构建判据**：adb 路与 Shizuku 路的 `build config` 行**完全一致** —— `label=ghostlock_dace slide=pselect main=pselect route=multicast mcast_off=96`；`startup context` 均 `uid=2000 attr=u:r:shell:s0 enforce=1`、`Seccomp=0`。⇒ **两路跑的是同一个 elf、同一个域，唯一差别是"谁 fork 它"**（adbd shell vs Shizuku UserService）。
- **决定性对照表（均取自归档）**：
  | 运行 | 路 | boot_ms | memfree | zone_free | alloc_pages/s | 结果 |
  |---|---|---|---|---|---|---|
  | shell3 | **adb** | 91,820 | 237 MB | 59,338 | 0 | **doors open** |
  | stage5 | **adb** | 97,984 | 240 MB | 60,149 | 17 | **doors open** |
  | shell2 | **adb** | 59,688,941 | 22 MB | 5,636 | 0 | W1 miss（walk 到 #6，无 doors） |
  | shizuku1 | shizuku | 4,112,528 | 25 MB | 6,333 | 19 | W1 miss（+pairs=8 漂移） |
  | shizuku2 | shizuku | 1,253,938 | 19 MB | 4,675 | 389 | W1 miss（pairs 已修回 48） |
  ⇒ **两发 doors open 都在开机后 ~90–100 s、memfree ~240 MB**；四处 miss 都在 uptime ≥21 min、memfree ≤25 MB。**adb 路的 shell2 在低内存时同样 miss** ⇒ **失败跟着设备状态走，不跟着 launcher 走。**
- 失败形态：日志停在 `mcast route seq=1 walk#1 … success=0` 之后（成功例下一行就是 `mcast route won`）⇒ 死在 W1 walk 内、尾部因无 fsync 被 panic 截断。**walker 本身会自走到 walk#6，所以"multicast 强制 w1_attempts=1"解释不了这几次 miss。**
- ⚠️ 修正既有假设：**`route=multicast` 在成功的 shell3/stage5 里也是 multicast** ⇒ 它**不是**这几次 0/3 的原因；它仍只是 **67%(42/63) vs 上游 ~95%** 那个总体差距的候选（见下）。

## ★★★★★ 67% vs 95% 的候选机制：multicast 路不允许重试 W1（未验证）
上游 `cve_2026_43499_backend.cpp` 的 `w1()`：
```cpp
uint32_t w1_attempts = g_exploit_session.profile.w1_attempts();
if constexpr (M::multicast) { /* non-resident multicast write cannot safely retry a missed W1 */ w1_attempts = 1; }
```
上游三条 middleware：`SelectPolicy`(allows_fallback=false)、**`TcpPolicy`(allows_fallback=true)**、`MulticastPolicy`(multicast=true) ⇒ 高可靠来自 **resident 的 TCP/select 路**。
我们的移植三条路都实现了（`do_multicast/tcp/pselect_fake_lock_route`，`TCP_ROUTE_ATTEMPTS 128`），由 `GHOSTLOCK_ROUTE`/`GHOSTLOCK_TCP_ROUTE` 选；`multicast_route_selected()`（`core/util.c:381`）因 dace offsets 带 `mcast_waiter_off=0x60` ⇒ **默认 multicast**，而规范配方里**没有 `GHOSTLOCK_ROUTE` 这一行**。
⇒ 改一行即可测：`GHOSTLOCK_ROUTE=tcp`（运行时可传，无需重建）。判据：`build config … route=` 必须变 `tcp`。**尚缺的就是这一发**（`ROUTE=tcp` 那次被中断，`shizuku-bench.csv` 仍空）。

## 与上游结构差异（对照 `upstream/repo/ghostlock-app-main`）
| | 上游 | 我们 |
|---|---|---|
| 形态 | C++ 分层 `core/{attack,kernel,memory,profile,race,route,session,support,tests}` | C 单体 `main.c` ~5910 行 |
| 偏移 | profile 驱动（64 个 `kernel_profiles/*.conf`；dace 不在） | 编译期 `target.h` / `kernels/offsets.h` |
| 路由 | 三条 + `allows_fallback` + `fallback_route()` | 三条都实现了，由 `GHOSTLOCK_ROUTE` 选；**缺 fallback 编排** |
| 运行域 | app + **Shizuku** ⇒ payload 以 shell uid 跑 | 已接 Shizuku（2026-10-05） |
| app 模块 | `com.ghostlock.app`，含 `data/ota/` + `OffsetMatching` | `io.github.ghostlock.dace`（WearOS），无 OTA/偏移匹配 |
⇒ 上游被反复撞的坑（幽灵进程限制、app 域 `Seccomp=2`、`/proc/kpageflags` 无权限、`INTERNET` 否则 `setsockopt` EPERM、BFU 后台 Activity 起不来）**大部分源自"把运行域从 shell 换成 untrusted_app"**。

## 版本控制现状
- `work/tools/ghostlock-app` = 真上游克隆（`origin=YuKongA/ghostlock-app`，branch `main`，HEAD `10001ae`），**189 个未提交改动**（我们的 kernel/offsets/recipe 混在里面）。
- `work/upstream/repo/ghostlock-app-main` **不是 git 仓库**（解压快照）。
- `work/GhostLockApp` 有 git，只有 1 个 `init` commit、27 文件未提交。
- Steve：git 只为本地快照/回滚。

## 工具链
- NDK `30.0.16138531`；`mingw32-make`；构建必须 `LDFLAGS="-static -pthread -fPIE -pie"`。
- 7-Zip Zstandard：`/c/Program Files/7-Zip-Zstandard/7z`。
- Python：`C:\Users\stevezmt\.workbuddy\binaries\python\versions\3.13.12\python.exe`。
- 离线脚本 `work/fwota/*.py`（boot 解析 / 差分 / 指令类别判据 / 写入形状模型）。
- `permissive` 窗口按"分钟"计：长时间 enforce=0 ⇒ audit 洪水 ⇒ system_server watchdog 每 2–12 分钟重启。调试完立刻 `echo 1 > /sys/fs/selinux/enforce`（`echo` 是内建，enforce 恢复后仍能写）。

---

# 附：2026-10-06 21:0x MEMORY.md 压缩时移出的段落（原文留档）

## 卡刷包（工作区根目录，已取证）
- `93218ef3…zip` = `RMDB.221009.001` A11 / ARM32 zImage = **userdebug+dev-keys 工厂包**（应急解锁道 `adb root`；平时不可用：签名 + E3003 版本门）。
- `1fb29e34…zip` = `TMDB.240809.001` A13 / `…-ab150`：与 ab151 在 exploit 路径上**语义相同**（仅重定位差异）。
- `2269bd24…zip` = `TMDB.240925.002` A13 / `…-ab151` = **设备构建**；`boot.img` sha256 `251412139ac6…ecac`。
- 三包 `vbmeta rollback_index=0`、`flags=0`。内核 raw arm64 Image 46,959,104 B；**file offset = VA − 0xffffffc008000000**。

## 分区写保护（`work/glstage.sh` §1）
- 只能做在 `su -c` 窗口里（`blockdev` 需 uid 0）；保护集 `/dev/block/by-name/*` 逐个 `--setro`，**排除** `userdata`（/data 在 `dm-12`）、`misc`（init 写 `bootloader_message`，应急解锁靠它）、`frp/secdata/storsec/ssd/uefivarstore/swap/rawdump`、`mmcblk0`、及已挂载分区。
- 边界：① 软闸门；② 只挡直接块设备写，已挂载 fs 写路径不查该标志 ⇒ **对 `persist` 无效**；③ 重启清零；④ 不覆盖 dm-N 与 `super`。

## 67% vs 95% 的候选机制（已被 tcp 实测否证）
上游 `cve_2026_43499_backend.cpp`：`if constexpr (M::multicast) w1_attempts = 1;`（"non-resident multicast write cannot safely retry a missed W1"）。三条 middleware 中只有 **`TcpPolicy` `allows_fallback=true`**。
我们的移植三条路都实现了（`do_multicast/tcp/pselect_fake_lock_route`，`TCP_ROUTE_ATTEMPTS 128`），由 `GHOSTLOCK_ROUTE` 选；`multicast_route_selected()`（`core/util.c:381`）因 dace offsets 带 `mcast_waiter_off=0x60` ⇒ **默认 multicast**。
⇒ 改一行即可测：`GHOSTLOCK_ROUTE=tcp`。**⚠️ 实测 3 发 `route won`=0，否证。**

## 旧的"回收 miss 是概率/不可救"定论（已被根因取代）
判据仍然有效（用户 VA + `+0x4b8` ⇒ 页不是我们的），但"不可救"是错的：真机制是 `prepare_kernel_page` 漏了 `cleanup_page_prepare_state()`。

## 修正记录
- 本节上方（原始 DETAIL 尾部）曾写"`permissive` 窗口按分钟计 ⇒ audit 洪水 ⇒ system_server watchdog 每 2–12 分钟重启" —— **该说法错误，勿用**。permissive 是 Android 受支持的正常状态；真正危险的是 `selinux_state.initialized` bit0=0（与 permissive 无关），已有 parity 闸门挡住。
