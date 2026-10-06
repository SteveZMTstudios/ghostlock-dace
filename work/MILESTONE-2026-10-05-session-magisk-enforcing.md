# 里程碑：锁定 BL 下的**会话级 Magisk root**（Enforcing 下存活）

日期：2026-10-05 21:47（设备 `C101X36101815` / TicWatch Pro 5 / `dace`）
状态：**已达成**（Magisk 官方 30.7 的 `su` 从 uid 2000 可用，且 enforcing 下持续可用）

---

## 一、结论（一句话）

在**引导加载程序锁定**、**SELinux Enforcing**、**未写任何分区、未碰 persist** 的前提下，
设备上跑着一个 `u:r:magisk:s0` 的 magiskd，**任何 uid 2000（shell）进程都能用 `su` 拿到
`uid=0 / context=u:r:magisk:s0` 的 root**，且**官方 Magisk app 不再被卸载**。

```
$ boot_locked=1   vbs=green   enforce=Enforcing   checkreqprot=0
$ MAGISKTMP=/debug_ramdisk /debug_ramdisk/magisk su -c 'id'
  uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0     rc=0
$ pm path com.topjohnwu.magisk
  package:/data/app/~~hrMaovlmbk5URM8Wn5cQuQ==/com.topjohnwu.magisk-U93VIve3Nc91ZRtw06G2Zw==/base.apk
$ ps -A -o PID,USER,NAME,LABEL | grep magiskd
  12453 root magiskd u:r:magisk:s0
```

---

## 二、配方：四味料，全部有源码出处（v30.7，非猜测）

### ① tmpfs 挂到 `/debug_ramdisk`，运行时铺在**它的根**

`native/src/init/rootdir.cpp :: patch_ro_root()`
```
tmp_dir = "/debug_ramdisk";        // "/sbin" 只在老设备
setup_tmp(tmp_dir); chdir(tmp_dir);
extract_files(false);              // magisk, stub.apk, init-ld  -> tmpfs 根
```
`/debug_ramdisk` **是只读根文件系统上的空目录**（不是挂载点），所以靠**叠加挂载**建 tmpfs
（挂载只需挂载点存在，不需要底层可写）。这正是 magiskinit 开机做的事，而这台机器
**从未被 Magisk 集成进启动链**，所以它从来没被创建过。

`native/src/include/consts.rs`（这些路径**相对 MAGISKTMP**）：
```
INTERNAL_DIR ".magisk"   →  $MAGISKTMP/.magisk/{config,worker,busybox,device,rootdir}
SECURE_DIR   "/data/adb" →  /data/adb/{magisk, magisk.db, modules, modules_update}
MAIN_SOCKET  ".magisk/device/socket"      LOG_PIPE ".magisk/device/log"
```

**必须铺在根上的文件**（`extract_files()` 的清单）：`magisk`、**`stub.apk`**、`init-ld`。
再带上用户态工具 `magiskpolicy / busybox / magiskinit / util_functions.sh`（真机的
`overlay.d/sbin` 提供它们）。

### ② daemon **必须用 `--post-fs-data` 起**，不能用 `--daemon`

`native/src/core/bootstages.rs :: post_fs_data()`
```rust
fn post_fs_data(&self) -> bool {
    setup_logfile();
    info!("** post-fs-data mode running");
    self.preserve_stub_apk();          // ← 第 113 行，唯一的调用点
```
`native/src/init/rootdir.rs :: inject_magisk_rc()` —— 写进 init.rc 的就是这条：
```
on post-fs-data
    exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --post-fs-data
on property:vold.decrypt=trigger_restart_framework
    exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --service
on nonencrypted
    exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --service
on property:sys.boot_completed=1
    exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --boot-complete
```

### ③ `stub.apk` 是**每次启动都要重铺**的一次性件

`native/src/core/package.rs :: preserve_stub_apk()`
```rust
if let Ok(mut fd) = apk.open(O_RDONLY | O_CLOEXEC) {
    info.trusted_cert = read_certificate(&mut fd, MAGISK_VER_CODE);
    info.stub_apk_fd = Some(fd);
}
apk.remove().log_ok();          // ← 读完就删；注意 remove 在 if 之外
```
`trusted_cert` **只**由它赋值，默认是空。空 ⇒ `check_orig()` 的
`cert.is_empty() || cert != self.trusted_cert` 恒真 ⇒ 判**官方**管理器的 APK
「signature mismatch」，并按设计 `uninstall_pkg(APP_PACKAGE_NAME)`。

**实测判据（一票定生死）**：daemon 起来后 `$MAGISKTMP/stub.apk` 是否**消失**。
消失 = `preserve_stub_apk` 真的跑了；仍在 = 它没被调用（⇒ 换入口）。

来源：APK 内 `assets/stub.apk`（`boot_patch.sh` 里压成 `stub.xz` 打进 ramdisk）。

### ④ su 策略：v30.7 的枚举**不是**旧的 `0=deny/1=allow`

`native/src/core/lib.rs`
```rust
#[repr(i32)]
enum SuPolicy {
    Query,      // 0   ← 默认值；会去问 manager，没有 manager 就拒
    Deny,       // 1
    Allow,      // 2   ← 要写这个
    Restrict,   // 3
}
```
`/data/adb/magisk.db` 的 `policies` 表用这个 repr；`until=0` 表示永不过期。
```sql
INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification)
  VALUES (2000, 2, 0, 1, 1);      -- Allow
```

---

## 三、本轮踩掉的坑（都是"看起来对、其实错"的那类）

| # | 现象 | 真因 | 判据 |
|---|---|---|---|
| 1 | Magisk app「自己消失」 | **magiskd 主动 `pm_uninstall`** 它（日志 `I/Magisk: pm_uninstall: com.topjohnwu.magisk`，mismatch 之后 0.5 s）| logcat 抓现行；`pkg-watch.log` 夹逼证明 `boot_id` 未变 ⇒ 非 fs、非 BFU |
| 2 | 有 `stub.apk` 却仍报签名不符 | daemon 用 `--daemon` 起 ⇒ **`preserve_stub_apk` 从未被调用** | stub 起 daemon 后**仍在** = 未被消费 |
| 3 | `su: request rejected` 但 DB 里明明有行 | 写的是 `policy=1`，在 v30.7 里**就是 Deny** | 读 `core/lib.rs` 的 repr 取值 |
| 4 | `.magisk/busybox` | 应是**目录**（`$MAGISKTMP/.magisk/busybox/busybox`），旧布局留了个**同名文件**遮挡 | 日志 `open '.../.magisk/busybox/busybox': Not a directory` |
| 5 | 经自有 root 通道跑 `pm path` 得空 | root 子进程在 `u:r:kernel:s0`，**连不上 servicemanager** | 假阴性；只有 adb/shell 域的 `pm` 算数 |
| 6 | enforcing 后自有通道全哑 | 同上，`kernel` 域执行不了任何东西 | `no answer for nonce`；**但 Magisk su 照常可用** |

---

## 四、反误操作：写保护在 root 之下依然有效

`magisk_from_app.sh --protect-boot` 把 boot 链上的块设备置 `BLKROSET`，并在窗口内执行。
**以 full root + `u:r:magisk:s0` 身份**复验：

```
boot ro=1   init_boot ro=1   vbmeta ro=1   dtbo ro=1   recovery ro=1
userdata ro=0   persist ro=0   cache ro=0   metadata ro=0
$ dd if=/dev/zero of=/dev/block/by-name/boot bs=512 count=1
  dd: /dev/block/by-name/boot: write error: Operation not permitted
```

⇒ 即便误点 Magisk 的 Install/Uninstall，**boot/init_boot 也写不进去**；
而 `userdata/persist/cache/metadata` 保持可写（承载活着的数据，本就不该锁）。
标志易失、重启清零 ⇒ **不阻断任何 bootloader 层应急动作**。

---

## 五、可复跑产物

| 文件 | 作用 |
|---|---|
| `work/dev-magisk-enable.sh` | 设备侧**验证过的**配方：铺 tmpfs/运行时/stub → `--post-fs-data` 起 daemon → 写 `Allow=2` 策略 |
| `work/glstage.sh` | 自动通道（permissive 窗口内跑）：写保护 + 部署 + 起 daemon + 写策略，首部注释含全部源码出处 |
| `work/magisk-up.sh` | 主机侧两阶段：命中后装 manager（显式 `--install`）+ 调 `dev-magisk-enable.sh` + 以 uid 2000 验 su |
| `work/dev-daemon-up.sh` | 只做"铺启动链 + 起 daemon"的薄件（调试用） |
| `work/dev-bootchain-fix.sh` | 早期取证版（保留其判据行） |
| `/tmp/magisk-src` | Magisk **v30.7** 源码克隆（本轮所有结论的出处） |

---

## 六、仍然未完成（不糊过去）

1. **模块/zygisk 没有真正生效**。daemon 日志成串：
   ```
   E : bind_mount '/debug_ramdisk/magisk' '/debug_ramdisk/.magisk/worker/product/bin/magisk': No such file or directory
   E : bind_mount '/debug_ramdisk/magisk' '/system/lib/libzygisk.so': No such file or directory
   E : set_mount_private '/debug_ramdisk/.magisk/worker': Invalid argument
   ```
   ⇒ `WORKERDIR` 的**挂载命名空间/镜像树**没建起来。`su` 不受影响，但**全局模块**要它。
   下一步：读 `bootstages.rs` 里 worker/overlay 的建立顺序，把它补上。
2. **"全局功能"**（模块挂进所有 app）：Steve 的方案是杀 zygote → `post-fs-data` →
   重启 zygote → `--service`/`--boot-complete`。传播链已证（zygote 根挂载 `master:1`
   从属 init `shared:1`）。前置闸门（su）现在**已经打开**，可以进这一步。
3. **率**：仍未按上游门禁记率（同构建 + 冷机 + N 次）。单发成功不等于可复现。

---

## 七、方法学备注（会重复出现）

- **`--daemon` vs `--post-fs-data` 这类"两个入口、只有一个初始化"的分歧**，
  判据要选**有副作用的可观测物**（stub.apk 被消费），不要选日志文本。
- **枚举 repr 必须读源码**。凭旧版记忆写 `policy=1` 导致了两小时的误判；
  一次 `grep -A14 "enum SuPolicy"` 就结束了。
- 上游源码**克隆到本地再 grep**（走 7890 代理）比反复 WebFetch 快且不会拿到 master
  与发行版不一致的内容。

---

## 八、追加：把 `su` 放回 PATH（"Accessed denied / Illegal instruction" 的真因）

用户在手表的 shell 里敲 `su` 得到：

```
Accessed denied
Illegal instruction          → 退出码 132 = 128+4 = SIGILL
```

### 8.1 那个 `su` 是谁

`command -v su` → **`/product/bin/su`**（PATH 的第一项就是 `/product/bin`）。
它是指向 `./magisk` 的**软链**，而 `/product/bin/magisk` 的 sha256 = `750da5f4…` = 我们的 Magisk 二进制。

**砖风险判定（重要）**：
```
tmpfs /product/bin              ← magisk 的 magic mount 叠加层（不是分区）
tmpfs /product/bin/magisk
tmpfs /product/bin/magiskpolicy
/dev/block/dm-8 /product ext4 ro   ← 真分区仍是只读、从未被写
```
⇒ 这些都是**运行时挂载**，重启即消失。**没有写任何分区。**

### 8.2 为什么"同一二进制"会 ACCESS_DENIED

`native/src/core/daemon.rs::is_client()` 比对 `/proc/<pid>/exe` 与 daemon 自身 exe 的 `st_dev/st_ino`；
不匹配就回 `RespondCode::ACCESS_DENIED`，客户端打印 `Accessed denied`（daemon.rs:446）。

实测 inode：
```
/debug_ramdisk/magisk  ino=1077     ← daemon 的 exe（真身）
/product/bin/magisk    ino=7        ← 不是同一个文件（是【副本】）
```

**为什么变成副本**：magiskd 在 `WORKERDIR` 里搭 magic mount 树，本应用 **bind 挂载 → 同一 inode**；
但 `set_mount_private('…/.magisk/worker'): Invalid argument` 说明 **WORKERDIR 不是挂载点**，
应用器于是退化成**复制** ⇒ inode 变了 ⇒ 客户端验不过。

### 8.3 缺的那一步：`setup_tmp()` 里的 worker tmpfs

`native/src/init/mount.cpp :: MagiskInit::setup_tmp()`
```cpp
xmkdir(INTLROOT, 0711); xmkdir(DEVICEDIR, 0711); xmkdir(WORKERDIR, 0);
cp_afc(".backup/.magisk", MAIN_CONFIG);
for (applet_names) xsymlink("./magisk", name);        // su -> ./magisk（相对软链）
xsymlink("./magiskpolicy", "supolicy");
xmount("magisk", WORKERDIR, "tmpfs", 0, "mode=755");  // ★ 这一句是我们一直缺的
xmount("devpts", SHELLPTS, "devpts", MS_NOSUID|MS_NOEXEC, "newinstance");
```
常量：`INTLROOT ".magisk"` `WORKERDIR ".magisk/worker"` `SHELLPTS ".magisk/pts"`
`BBPATH ".magisk/busybox"` `MAIN_CONFIG ".magisk/config"`；`applet_names = { "su", "resetprop" }`。

补上之后 **inode 对上了，裸 `su` 直接可用**：
```
/debug_ramdisk/magisk   ino=1099
/product/bin/magisk     ino=1099      ← match
su -c id → uid=0(root) … context=u:r:magisk:s0   rc=0
```

### 8.4 顺带挖到：**Magisk 安全模式**

`native/src/core/bootstages.rs:134-148`
```rust
let boot_cnt = get_db_setting(BootloopCount);
set_db_setting(BootloopCount, boot_cnt + 1);
let safe_mode = boot_cnt >= 2 || persist.sys.safemode==1 || ro.sys.safemode==1 || check_key_combo();
if safe_mode { info!("* Safe mode triggered"); disable_modules(); set_db_setting(ZygiskConfig, 0); return true; }
// boot-complete 时归零
```
**我们反复起停 daemon 把计数顶上去了 ⇒ 安全模式 ⇒ 模块与 Zygisk 全部被禁、magic mount 不应用。**
⇒ 配方里必须：每次启动前 `bootloop=0`，且 `--post-fs-data` 后**一定**跟 `--boot-complete`。

### 8.5 分区完好性核验

之前 `/product/bin/init.qti.display.sh` 显示 `-?????????` 看着像坏了。用 root 复读：
**1086 字节、`#!/system/bin/sh` 开头，完好**。`?` 只是 SELinux 不许 `shell` 读该真实文件的标签；
被 magic mount 覆盖时它带 `magisk_file` 标签才可读。**无任何损伤。**

### 8.6 修正后的清理动作

清 stale overlay 时必须**只碰 tmpfs**，绝不碰 dm-8：
```sh
for p in $(grep -E "^tmpfs /product/bin|^tmpfs /system/bin" /proc/mounts | awk '{print $2}' | sort -r); do
  umount -l "$p"
done
```
（v1 脚本里那条 `umount -l … /product/bin` 太宽，会把合法的目录挂载也摘掉。已改窄。）

### 8.7 仍未做

`zygisk` 目前被复位为 0（安全模式的残留写入）；Zygisk 真正生效需要 **zygote 重启**，
也就是 Steve 的软重启方案 —— 即下一阶段。
