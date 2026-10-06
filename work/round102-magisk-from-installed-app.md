# Round 102 — 用"用户已安装的 Magisk"组装运行环境（已在真机实习通过）

用户模型（2026-10-03 04:1x）：
> 用户直接在设备上安装 magisk，但此时什么都做不了（环境未激活），
> 然后我们的 PoC **从已安装应用获取包来组装环境**就可以了。
> 另外：要**劫持**它的安装/卸载功能，**不要修改 magisk.apk**。

---

## 一、组装规则：直接从 Magisk 源码抄，不猜

Magisk 自己的安装器就是这么干的（`app/core/src/main/java/com/topjohnwu/magisk/core/tasks/MagiskInstaller.kt`，
类 `MagiskInstallImpl.extractFiles()`）：

```kotlin
val libs = File(info.nativeLibraryDir).listFiles { _, name ->
    name.startsWith("lib") && name.endsWith(".so") } ?: emptyArray()
for (lib in libs) {
    val name = lib.name.substring(3, lib.name.length - 3)   // libX.so -> X
    Os.symlink(lib.path, "$installDir/$name")
}
for (script in listOf("util_functions.sh", "boot_patch.sh", "addon.d.sh", "stub.apk"))
    context.assets.open(script).writeTo(File(installDir, script))
for (file in listOf("futility", "kernel_data_key.vbprivk", "kernel.keyblock"))
    context.assets.open("chromeos/$file")...
```

⇒ **命名规则 `libX.so → X`**（不是 `magisk32`）。脚本、assets、chromeos 工具照抄同一份清单。

**设备实测补充（这条源码里看不到）**：现代 APK 是 `extractNativeLibs=false`，
所以 `<apk目录>/lib/arm/` **是空的**（gms/maps 实测都空），二进制压在 `base.apk` 里 ⇒
必须用 `/system/bin/unzip` 从 APK 里解（本机有 `unzip`，没有 busybox）。

## 二、真机实习结果（不需要 root，`--apk` + `MAGISKBIN` 指向可写目录）

```
[*] apk=/data/local/tmp/magisk-test.apk (11613864 bytes)
[*] apk version: 30.7 (30700)          ← 版本从 APK 自己读出来，不硬编码
[*] abi=armeabi-v7a
[*] magisk -c = 30.7:MAGISK:R (30700)  ← ★ 32 位 Magisk 二进制在本机能跑
[*] env_check: missing=[] util_ver=MAGISK_VER='30.7' util_code=MAGISK_VER_CODE=30700  ← 通过 Magisk 自己的校验
```
产物与 Magisk 官方布局一致：`magisk magiskinit magiskpolicy magiskboot busybox init-ld`
+ `util_functions.sh boot_patch.sh addon.d.sh stub.apk module_installer.sh uninstaller.sh app_companion… chromeos/`。

**同时实测确认的五件事**：
1. `base.apk` 对 shell **可读**（96 MB 的 gms 也读得到）⇒ 组装不需要 root，只有写 `/data/adb` 需要；
2. `/system/bin/unzip` 存在；`busybox` **不在**系统里（只能用 `$MAGISKBIN/busybox`，鸡生蛋 → 用 unzip）；
3. `/system/bin/linker` 在、**`linker64` 不在** ⇒ 确认 32 位用户空间，且 32 位 Magisk 正好适配；
4. **`magiskpolicy --magisk --live` 存在**（`--magisk` = 应用内置 Magisk 规则，`--live` = 立即载入内核，
   且不给 `--load/--load-split` 时**默认读当前 live policy**）⇒ 这正是 magiskinit 开机做的事，可在运行时代打；
5. `magiskboot` 可执行。

⇒ **整条路已去风险**：取包 → 组装 → 策略补丁 → magiskd，每一环都在真机上验过可行性。

## 三、"劫持安装/卸载"：源码给了确切的卡点，也否掉了两种幼稚做法

**所有危险操作的唯一汇聚点**（`ui/flash/FlashViewModel.kt` → `core/tasks/MagiskInstaller.kt`）：

```kotlin
Const.Value.UNINSTALL           -> MagiskInstaller.Uninstall(...).exec()   // uninstall()
Const.Value.FLASH_MAGISK        -> MagiskInstaller.Direct(...).exec()      // direct()
Const.Value.FLASH_INACTIVE_SLOT -> MagiskInstaller.SecondSlot(...).exec()
Const.Value.PATCH_FILE/DOWNLOAD -> MagiskInstaller.Patch/Download(...).exec()
```
而真正动 boot 分区的只有这四个私有方法：
`patchBoot()`（`sh boot_patch.sh $srcBoot`）、`flashBoot()`（`direct_install …`）、
`restore()`（`restore_imgs …`）、`uninstall()`（`run_uninstaller $AppApkPath`），
**全部通过 libsu 的 `Shell.newJob()...exec()` 执行**。

**两个否定结论（重要）**：
- ❌ **execve/posix_spawn 级 hook 抓不到**：libsu 是**常驻 root shell**，单条命令是写进那个
  shell 的 stdin 的，进程只 spawn 过一次 `su`；在 app 进程里 hook execve 只能看到那一次。
- ❌ **从我们的目录删文件没用**：Magisk app 的安装/卸载是**从它自己的 APK assets** 解到临时目录再执行。

**⇒ 有效的方案（两层）**：
1. **硬闸门（推荐主力）：把 boot 分区设成只读** ——
   `blockdev --setro /dev/block/by-name/{boot,init_boot,vbmeta,dtbo}`（root）。
   砖的唯一成因就是有人写这几个分区；BLKROSET 是内核级标志，**与 Magisk 版本、UI 路径、命令形式全部无关**，
   连 `dd`/`magiskboot flash` 一起挡住；我们保留 root，随时可以解除。
   已做进 `magisk_from_app.sh --protect-boot`。
2. **软闸门（UX，让用户看到"被 GhostLock 拦下"而不是莫名其妙的失败）**：
   Zygisk 模块在 Magisk app 进程内对 ART 方法挂钩 `MagiskInstallImpl.exec()` / `MagiskInstaller.*.operations()`，
   直接返回失败并弹提示。这需要 **Zygisk 真的可用**（= 必须走完"策略补丁 + 重启 zygote"），
   **尚未实现、也尚未验证**，所以只作为第二步，不作为安全依赖。

## 四、当前状态

| 项 | 状态 |
|---|---|
| app 侧（`GhostLockApp`） | **编译通过**（`assembleDebug` BUILD SUCCESSFUL）：`Jailbreak` 状态机、`BootReceiver`(directBootAware)、`MagiskBundles`、新 UI、`jni_bridge` 的全链路模式 |
| 组装器 | `work/tools/magisk_from_app.sh` —— **真机实习通过**（取包→组装→自检），支持 `--apk/--pkg/--inspect/--protect-boot/--apply-policy/--daemon/--stages/--zygote` |
| 策略补丁 | 命令已确证（`magiskpolicy --magisk --live`），**尚未在 root 窗口里实跑** |
| magiskd / 阶段 / zygote | 代码就位，**未实跑** |
| payload 侧接线（拿到 root 后自动跑组装器 + 写 status） | **未做**（下一个动作） |
| 劫持：block 只读 | 代码就位，未实跑 |
| 劫持：Zygisk ART hook | 未做 |
| `MagiskBundles` 改为优先用"已安装的 app" | **未改**（现在仍优先内置 assets，需要改） |
