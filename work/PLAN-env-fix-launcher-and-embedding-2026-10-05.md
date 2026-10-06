# 三问三答：环境判据 / 启动器图标 / 嵌入应用

日期：2026-10-05 22:10 · 设备 `C101X36101815`（TicWatch Pro 5 / `dace`）
状态：① **已修并实测通过**；② **根因已定位**（修法待你选）；③ **方案已成稿**

---

## ① "需要重新部署环境" —— 缺的是一个 **PREINIT 块设备节点**

### 判据链（全部来自 Magisk v30.7 源码，非猜测）

app 每次进入主页都会跑（`app/apk/.../ui/home/HomeViewModel.kt`）：
```kotlin
private suspend fun ensureEnv() {
    val cmd = "env_check ${Info.env.versionString} ${Info.env.versionCode}"
    val code = Shell.cmd(cmd).await().code
    if (code != 0) EnvFixDialog(this, code).show()
}
```
`EnvFixDialog` 的文案就是你看到的那句：
```xml
<string name="env_fix_title">Requires additional setup</string>
<string name="env_fix_msg">Your device needs additional setup for Magisk to work properly. …</string>
```
而当 `code == 2` 时它还会走"完整修复"分支（注释写着 *No rules block, module policy not loaded*）：
```kotlin
if (code == 2 || Info.env.versionCode != BuildConfig.APP_VERSION_CODE || …) {
    dialog.setMessage(R.string.env_full_fix_msg);  … vm.onMagiskPressed()   // 去"重新安装"
```

`env_check` 定义在 `scripts/app_functions.sh`：
```sh
env_check() {
  for file in busybox magiskboot magiskinit util_functions.sh boot_patch.sh; do
    [ -f "$MAGISKBIN/$file" ] || return 1
  done
  if [ "$2" -ge 25000 ]; then [ -f "$MAGISKBIN/magiskpolicy" ] || return 1; fi
  if [ "$2" -ge 25210 ]; then
    [ -b "$MAGISKTMP/.magisk/device/preinit" ] || [ -b "$MAGISKTMP/.magisk/block/preinit" ] || return 2
  fi
  grep -xqF "MAGISK_VER='$1'"            "$MAGISKBIN/util_functions.sh" || return 3
  grep -xqF "MAGISK_VER_CODE=$2"         "$MAGISKBIN/util_functions.sh" || return 3
  return 0
}
```

**实测逐条**：
| 检查 | 结果 |
|---|---|
| `$MAGISKBIN/{busybox,magiskboot,magiskinit,util_functions.sh,boot_patch.sh,magiskpolicy}` | 全部 `OK` |
| `util_functions.sh` 的 `MAGISK_VER` / `MAGISK_VER_CODE` | `'30.7'` / `30700` —— 与 app 完全一致 |
| `-b $MAGISKTMP/.magisk/device/preinit` | **✗ 不存在 → `return 2`** |

### 为什么它会指向 `/cache`

`native/src/core/mount.rs :: find_preinit_device()` 里，**`/data` 只在 `EncryptType::None | ::File` 时被采纳**：
```rust
let encrypt_type = if state != "encrypted" { None }
    else if crypto.type == "block"      { Block }
    else if crypto.metadata.enabled == "true" { Metadata }   // ← 本机命中这条
    else { File };
...
"/data" => Some((PartId::Data, info))
             .take_if(|_| matches!(encrypt_type, EncryptType::None | EncryptType::File)),
```
本机 `ro.crypto.state=encrypted`、`ro.crypto.type=file`、**`ro.crypto.metadata.enabled=true`** ⇒ `Metadata` ⇒ **`/data` 被排除**，
按 Data→Cache→Klogdump→Metadata→Persist 的顺序落到 **`cache`**。权威交叉验证：
```
$ magisk --preinit-device
cache
```

### 修法（magiskinit 的原话）

`native/src/init/mount.cpp :: mount_preinit_dir()`：
```cpp
auto dev = find_block(preinit_dev);          // "cache"
xmknod(PREINITDEV, S_IFBLK | 0600, dev);     // $MAGISKTMP/.magisk/device/preinit
```
`magiskd` 的 `setup_preinit_dir()` 再按 **mountinfo 的 dev_t** 找它对应的 rw 挂载，把
`$MAGISKTMP/.magisk/preinit` 软链过去。

⇒ 我们只需建这个节点，**major:minor 必须取 `/proc/self/mountinfo` 第 3 字段**
（`info.device == preinit_dev` 就是它比对的对象；`stat` 打在 by-name 软链上会得到 `0:0`，那是假设备）。

### 实测结果

```
[preinit] target partition: cache
[preinit] /dev/block/by-name/cache mountinfo major:minor = 259:2
[preinit] mknod /debug_ramdisk/.magisk/device/preinit b 259:2 rc=0
[preinit] mirror: /debug_ramdisk/.magisk/preinit -> /cache/magisk
[log]  I : * Found preinit dir: /cache/magisk        ← 之前是 "W : mount: preinit dir not found"
env_check_rc=0                                       ← app 的判据已满足
```

**落地足迹**：`/cache/magisk/`（空目录，0700 root）+ `/cache/magisk.log`。
`/cache` 正是你允许写的两个分区之一，**没有任何分区被写**。

已固化进 `work/dev-magisk-enable.sh` 与 `work/glstage.sh`（自动通道每次窗口都会建）。

---

## ② "应用列表找不到 Magisk" —— **启动器没刷新**（初判已被证伪，见下）

### 初判（**错误**，保留以示判据分类）

当时看到官方 APK 的 `aapt2 dump badging` 里没有 `android.hardware.type.watch`
（只有 `uses-feature android.hardware.faketouch`，minSdk 23 / targetSdk 36 = 手机应用），
而 GhostLockApp 声明了该 feature（注释写着 *Declared only so the launcher shows the app on Wear OS*），
于是推论"WearOS 启动器会把没有手表特性的应用隐藏"。**这个推论是错的。**

### 实测反证（Steve 重启设备后）

```
重启一次 ⇒ Magisk 直接出现在应用列表里。
且 cmd package query-activities -a MAIN -c LAUNCHER 在重启前就已经列着
com.topjohnwu.magisk/.ui.MainActivity（168 条启动器活动里的一条）。
```

⇒ **真因是 Mobvoi 的启动器 `com.mobvoi.wear.refsysui` 没有重建应用列表**：
`adb install` 之后它不刷新自己的列表，重启（或触发它的重建）后才正常。**不需要改任何 manifest。**

### 教训：判据的分类不能越界

`query-activities`（PackageManager 视角）与"启动器 UI 里能不能看到"是**两件事**。
前者为真 **不能**推出后者。我拿"PackageManager 视角 + APK manifest"去解释一个 **UI 现象**，
属于越界归因 —— 与今晚另一处（拿 `ls /data/app/*` 的 "No such file" 当"包不存在"）同类。

要验"UI 里有没有"，只能**看屏幕**，或看启动器自己的数据。

### 结论：本条不需要任何代码改动

Magisk app 本来就正常：`pm path` 有、`User 0: installed=true hidden=false stopped=false`、
`am start` 能起（实屏已验证主页渲染）。**"嵌入前门"因此从"必需修法"降级为"可选 UX 增强"**
——它仍有价值（少一次重启、能一键进 Magisk UI），但不再是阻塞项。
**仍然禁止**改官方 APK（重签会破坏 `trusted_cert` 匹配 ⇒ magiskd 判"签名不符"并卸载）。

---

## ③ "嵌入应用" 的设计草案

现状（`MagiskBundles.kt` 已经实现的部分）：运行时三源优先级
`app:<pkg>`（用户已装 manager，**首选**）→ 设备解包 → APK 内嵌；包名支持
official / debug / Alpha / Lite / Delta；`shim` 被 payload 当 root 脚本执行。

**要补齐的"嵌入"三件事**（按价值排序）：

1. **前门（方案 A）** —— 让 Magisk UI 在手表上可达。这也是"应用列表找不到"的正面解。
2. **会话 Magisk 的起飞变成 app 的一等动作** —— 今晚验证过的配方
   （tmpfs / worker tmpfs / applet 软链 / `stub.apk` / `--post-fs-data` / `preinit` 节点 / `Allow=2`）
   目前住在 `glstage.sh`（shell）。应把它做成 device 侧的一个脚本 **asset**，
   由 `ExploitService` 在拿到 root 后调用，这样"装一次 app，按一个键"即可复现整条链。
3. **状态面板** —— 把 `env_check` 的返回码、magiskd 的 `attr/current`、`su` 的 uid
   直接显示在手表上（这些正是今晚用来定位的判据），让"哪一步没到位"一眼可见。

**明确不建议做的**：把 Magisk 的 APK 塞进我们 app 的 assets 并安装 —— 那会引入一份我们无法
保证与 `stub.apk` 证书一致的副本，反而让 magiskd 判它"签名不符"并卸载。

---

## 附：本轮的判据清单（可机械复核）

```
env_check_rc=0
/debug_ramdisk/magisk ino=1099  ==  /product/bin/magisk ino=1099     (is_client 通过)
su -c id  →  uid=0(root) … context=u:r:magisk:s0                      rc=0
/debug_ramdisk/.magisk/{worker,pts} 均为独立挂载
/debug_ramdisk/.magisk/preinit -> /cache/magisk
locked=1  Enforcing  checkreqprot=0  boot/init_boot ro=1
蓝牙 state: ON  crashed 0
```
