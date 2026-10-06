# round103 — 把「从已安装的 Magisk app 组装运行时」接进 app 流程（真机演习通过）

2026-10-03 12:4x–13:0x。承接 round102（组装规则与工具），本轮解决的是**接线**：
让这条链在**不改动 runner 二进制**的前提下，从 app 一路走到 root。

---

## 1. 为什么不改 payload

`work/build_runner.sh` 的默认模式是 **PROVEN**：直接把已验证的二进制 `gl_dace44`
拷进 jniLibs，只有显式 `--rebuild` 才从源码编译。脚本里写明了原因——从源码重建曾
"静默产出比验证版小 80 KB 的 runner"。也就是说：

- 改 `src/core/main.c` ⇒ 必须 `--rebuild` ⇒ 得到一个**未经真机验证**的新二进制；
- 而 app 的端到端验证需要一次受控 root 窗口（用户在场），本轮不做。

所以本轮**一行 payload 源码都没改**，改用 payload 自己已经写明的接缝。

## 2. 找到的接缝（读 main.c 得到，不是猜的）

root 后脚本（`write_root_script()`，约 1000–1213 行）在 `do_handoff()` 里解析
Magisk 二进制，顺序是：

```sh
MAGISK_BIN="$HOME_DIR/magisk"                     # ← ① 我们放 shim 的地方
[ -x "$MAGISK_BIN" ] || MAGISK_BIN=$(find /data/adb/magisk /data/local/tmp -maxdepth 1 -name magisk -type f | head -1)
```

而 `HOME_DIR` 由环境变量 `GHOSTLOCK_HOME` 决定（`init_runtime_paths()`，824 行）。
两者合起来就是完整接缝：**把 shim 放到 `$GHOSTLOCK_HOME/magisk`，payload 会以
uid 0、在 permissive 策略下执行它**，时机正好在它自己的 `load_policy` 修复**之后**、
`enforce=1` 恢复**之前**——这是 `magiskpolicy --magisk --live` 唯一能生效的窗口。

另一个接缝（本轮没用上）：`child_root_payload()` 会执行 `/data/local/tmp/glroot.hook.sh`
或 `/data/adb/glroot.hook.sh` 或 `$HOME_DIR/glroot.hook.sh`。但它在
`child_main()` 里只在"子进程进来时已经是 root"（`gl_is_privileged()`，2793 行）时才走，
正常 W1/W2 流程走的是 `'G'` → fork → `execl(sh, g_root_script_path)`（2949 行）。
所以 hook 覆盖不到主流程，**root 脚本才是主路径**。

`GHOSTLOCK_HOME` 指向 app 的 device-protected filesDir 是 payload 注释里本来就写明的
意图（1600、1846 行："GHOSTLOCK_HOME is then the app's filesDir"）。

## 3. 改了什么（全部在 app 侧）

| 文件 | 改动 |
|---|---|
| `assets/ghostlock/from_app.sh` | 组装器，从 `work/tools/magisk_from_app.sh` 拷入；末尾补 `magisk_ver=<ver>` 供 UI 回读 |
| `assets/ghostlock/magisk.sh` | **新**：放在 `$HOME_DIR/magisk` 的 shim，组装完再转发真身 |
| `MagiskBundles.kt` | 新增 `app:<pkg>` 来源并**优先**它；`installedMagisk()`（`getPackageInfo`）；`ensureTools()` 把两个脚本从 assets 解到设备保护目录 |
| `Jailbreak.kt` | 新增 `protectBoot` 偏好（默认 **ON**） |
| `ExploitService.kt` | `prepareEnv()` 设 `GHOSTLOCK_HOME`、`GHOSTLOCK_HANDOFF=magisk`、`GHOSTLOCK_MAGISK_FROM_APP/ASSEMBLER/APPLY_POLICY/PROTECT_BOOT`；新增 `runAsRoot()` |
| `MainActivity.kt` | 来源循环改成 `MagiskBundles.sources()`；加「保护boot」与「验证 root」 |
| `AndroidManifest.xml` | 加 `<queries>`（API 30+ 包可见性，否则查询永远返回"未安装"） |

两个刻意的设计：

* **shim 而不是改 payload**：shim 是幂等的——`/data/adb/magisk/magisk -c` 能答就直接
  `exec` 转发；payload 后面还要轮询 `magisk -V` 最多 5 s，那些调用全部走快路径。
* **保护 boot 默认开**：这是唯一能"劫持"签名 APK 的安装/卸载、又不改 APK 的办法——
  `blockdev --setro boot/init_boot/vbmeta/dtbo`，内核级，与 Magisk 版本/UI/命令形式无关，
  保留 root 可随时解除。用户"不要让 Magisk app 把表刷死"的诉求，落在这里。

## 4. 真机演习（不需要 root，因此可以现在就做）

设备：TicWatch Pro 5 / Android 13 / `armeabi-v7a`，`com.topjohnwu.magisk` **已安装**。

```
$ cd /data/local/tmp/ghostlock
$ GHOSTLOCK_MAGISK_HOME=/data/local/tmp/mgstest2 \
  GHOSTLOCK_MAGISK_ASSEMBLER=/data/local/tmp/ghostlock/from_app.sh \
  GHOSTLOCK_MAGISK_FROM_APP=com.topjohnwu.magisk \
  MAGISK_DEPLOY_LOG=/data/local/tmp/mgstest2.log \
  GHOSTLOCK_STATUS_FILE=/data/local/tmp/mgstest2.status \
  ./magisk -c
30.7:MAGISK:R (30700)        ← 组装 + 转发都成功
```

status 文件（app 读的就是这一份）：

```
stage=assembling / result=from installed app com.topjohnwu.magisk
stage=deploying
stage=files-ok    / result=magisk 30.7 (armeabi-v7a)
magisk_ver=30.7 (armeabi-v7a)
stage=ready       / result=magisk 30.7 (armeabi-v7a)
```

deploy log 关键行：

```
apk=/data/app/~~7fnDWLal5jzk8ayVGwWFjA==/com.topjohnwu.magisk-cQrfBk4lWEVnrDuZD0uxDg==/base.apk (11613864 bytes)
apk version: 30.7 (30700)      ← 版本从 APK 自己读，不硬编码
abi=armeabi-v7a
env_check: missing=[] util_ver=MAGISK_VER='30.7' util_code=MAGISK_VER_CODE=30700
policy patch SKIPPED / daemon start SKIPPED / boot stages SKIPPED     ← 演习不碰系统
```

产物目录与 Magisk 自己的命名规则一致：
`magisk magiskboot magiskinit magiskpolicy busybox init-ld util_functions.sh boot_patch.sh
addon.d.sh stub.apk module_installer.sh uninstaller.sh app_functions.sh bootctl chromeos/`

第二次调用 = 快路径，直接 `exec` 转发，不再组装。

**Magisk APK 全程只读**：`base.apk` 11,613,864 bytes，mtime 12:44（早于演习 12:56）。

## 5. 顺带发现的两个问题（**都先不动**）

1. **APK 里打包的 runner ≠ build_runner.sh 声称的已验证二进制。**
   `jniLibs/arm64-v8a/libghostlock64.so` = 2,280,072 B，sha256 `75e182bc…`；
   而 PROVEN 常量指向的 `gl_dace44` = 2,353,912 B，sha256 `6fda9675…`。
   差 73,840 B（≈72 KB），与脚本警告的"重建小 80 KB"同量级 ⇒ 很可能是某次
   `--rebuild` 之后忘了回退。**未验证**这枚差的二进制几何是否正确，需要一次
   app 域 root 运行才能判。
2. **Gradle 会 strip 这个 `.so`**：2,280,072 → APK 内 512,808 B。
   实测把 APK 里那份解出来推到设备上跑 `--help`，**能正常执行并打印全部开关**
   ⇒ strip 只去符号，不伤功能，暂不算缺陷；但 `build_runner.sh` 的"字节一致"保证
   在打包这一步就失效了，值得记着。

## 6. 还没做的（下一轮：需要用户在场的受控 root 窗口）

1. **端到端实跑**：装 `app-debug.apk` → 武装 → 重启 → BFU 越狱，看
   `magisk --daemon` 是否起来、`enforce` 是否回到 1。这一步会首次执行
   `magiskpolicy --magisk --live`、`blockdev --setro` 和 zygote 相关动作。
2. **app 侧 root 通道可用性**：payload 的 socket/文件通道在
   `child_root_payload()` 里才启动，而主流程只跑 root 脚本 ⇒ 「验证 root」按钮
   大概率会报 "no live root channel"。若要在 app 内自检，需要另一条路
   （例如让 MagiskSU 的 magiskd 说话），不是本轮范围。
3. **来源解析在 BFU 的可见性**：`getPackageInfo` 在 BFU 是否照常回答，需要实跑确认。
4. Zygisk ART hook（原计划第 4 项）。

## 7. 设备收尾状态（第一次受控点火之后）

第一次受控点火（13:11，bootid `4bb24ca1…` → `b98f0e21…`）执行了，但**在 app 域里早夭**，
根因见 §8。设备状态：`enforce=1`、`checkreqprot=0`、无 root payload 残留、**没有 panic**、
**没有被留在 permissive** —— 即"安全失败"。

**已知遗留（非本轮引入）**：`/data/local/tmp/glroot.sock` 仍在，是 10-01/10-02 那次
运行留下的 **unlabeled** 文件，enforcing 下 shell 既读不到也删不掉（`Permission denied`）。
它属于旧的 shell 流程（HOME=/data/local/tmp）；本轮 app 流程的 HOME 是 app 私有目录，
不受它影响。要清掉它需要在一次 permissive 窗口里 `rm`。

---

## 8. ★★★★★ 第一次受控点火（13:11）：app 域被 Android 12+ 的**幽灵进程限制器**杀掉

这是本轮最重要的发现，它**解释了"为什么 shell 流程行、app 流程不行"**。

**现象**（logcat + ActivityManager）：

```
GhostLock: runner exited rc=-2009 (raw status 9)      ← WTERMSIG 9 = SIGKILL，一行输出都没有
ActivityManager: Killing PhantomProcessRecord {pid:2623:libghostlock64.so/u0a89}:
                 Trimming phantom processes       × 212 次（本次开机）
```

**根因**：Android 12 起，app 不得保有超过 `max_phantom_processes`（默认 **32**）个
"幽灵进程"（没有 binder 连接的子进程），超了由 AMS 主动 trim 掉整组。
本 exploit 的多子进程设计（owner pool / W2 多任务）一秒内就冲过 32。
**`adb shell` 起的进程不受这个限制** —— 所以之前 shell 流程能跑通、app 流程不能。
（设备是 TicWatch Pro 5 / 2 GB RAM / Android 13；两个设置键原本都是 `null`＝走默认。）

**两个开关**（adb 一次即可，本机已设）：

```sh
settings put global settings_enable_monitor_phantom_procs false   # 读回 false
device_config put activity_manager max_phantom_processes 2147483647   # 读回 2147483647
```

app 自己也能写，但需要 `WRITE_SECURE_SETTINGS`（signature|privileged）：一次
`adb shell pm grant io.github.ghostlock.dace android.permission.WRITE_SECURE_SETTINGS`，
之后 `canWriteSecure=true`。已加进 manifest，并由 `PhantomProcs` 在自检与服务启动时
检查/尝试关闭，**关不掉就明说"会被 SIGKILL"**，而不是看起来像崩溃。

**这次点火顺带修掉的两个真 bug**：

1. **`done_this_boot` 跨开机不失效**（`BootReceiver`）。它只用来把
   `LOCKED_BOOT_COMPLETED` 与 `BOOT_COMPLETED` 两次广播折成一次，但原来只在
   `!armed` 分支里复位 ⇒ **越狱失败（armed 仍为 true）后，下一次开机会直接
   "already handled this boot" 跳过，永不重试**。改成按内核 `boot_id`
   （`/proc/sys/kernel/random/boot_id`）判定新开机。
2. **BFU 下 app 日志看不见**：`MainActivity.log()` 只写 UI 列表，不进 logcat；
   而未解锁时 `run-as` 读不到 app 私有目录（`couldn't stat /data/user/0/...`），
   于是**越狱当场的日志正好全丢**。已让 `log()`、`ExploitService.waitForStatus()`
   的 stage 变化都进 logcat（tag `GhostLock`）。

**其它确认到的**：payload 第一次点火**一行输出都没有**（被 SIGKILL 得太早，stdout 来不及 flush），
所以"有没有跑到 W1"这次无法判定 —— 第二次点火才是有信息量的那次。

## 9. runner 二进制：改用当前源码重建版（gl167）

用 `build_runner.sh` 的**原参数**（NDK 28.2、`-O2 -flto … -static`）从当前源码重建，
产物 `scout/gl_scout` = **2,370,688 B**，与 `gl_dace44`(2,353,912)、jniLibs(2,280,072)
同量级 ⇒ 编译参数是对的。三方 `--dry-run`（只读 `/proc/slabinfo` 与 cpu possible，
零写内核）结果**几何识别完全一致**：

```
offsets matched: 5.15.144-android13-8-gc8ae98590581-ab151
soc: qcom/other; kernel_phys_load=0x40000000
init_cred image=ffffffc00ab7cab8 alias=ffffff8002b7cab8
mm slab order=2 source=offsets entry slab=16384 bytes
```

差别只在 CPU 对偏好（新源码 `main=0 consumer=3`，`gl_dace44` 是 `consumer=2`）。

**但决定性的证据是符号**（`strings`）：

| 二进制 | size | `GHOSTLOCK_INIT_PARITY` | `relabel` |
|---|---|---|---|
| 当前源码重建 `gl_scout`→`gl167` | 2,370,688 | **1** | **4** |
| APK 里原打包的 jniLibs | 2,280,072 | 0 | 0 |
| `build_runner.sh` 的 PROVEN `gl_dace44` | 2,353,912 | 0 | 0 |

⇒ **两个候选都早于 gl154（`initialized` 奇偶守卫）和 gl166（artefact relabel）**。
按它们跑，正好会踩 10-02 蓝牙那个坑、以及 10-03 的 root 通道死锁。
所以已把 jniLibs 与 `cpp/runner` 换成 `gl167`（sha `c97a69b5…`）并重编 APK
（33,919,792 B）。`build_runner.sh` 的 PROVEN 常量**已过期且危险**，建议改成
"必须以 `strings | grep GHOSTLOCK_INIT_PARITY` 为门"。

## 10. 第二次点火前的状态（未被触发就绪）

设备：`enforce=1`、`checkreqprot=0`、bootid `b98f0e21…`、无 root 残留、
`phantom=false`（monitor 已关）、`max_phantom_processes=2147483647`；
app 已装、`WRITE_SECURE_SETTINGS` 已授、自检全绿、`armed=true`、
来源 `app:com.topjohnwu.magisk`、shim 与组装器已就位。


---

## 11. 第二次点火（13:23–13:31）：走到 **W1 落地**，死在 app 域的两处；修掉其一

**日志全文**：`work/run2-20261003/{full.log,boot2.log}`（bootid `991bd592…`；恢复后 `832d6857…`）。

**这次真的跑起来了**（第一次被幽灵进程限制器秒杀，什么都看不到）：

```
[*] prepare_kernel_page ok attempt=1 +3565ms
[*] [T+31243ms]   heap spray done
[*] main requeue ret=-1 errno=35 (EDEADLK as upstream expects)
[+]   [ckpt] enforce=0 -- write LANDED before the join        ← ★ W1 落地
[*] mcast route won seq=1 / done=1 calls=1 success=1 step=0   ← PI 路由命中
[*] waited 11700ms for the cred pair (cred/real_cred now match)  ← ★ W2 的 cred 对上了
[*] file channel: fds ready (req=4 out=5 state=6 live=7) in /data/user_de/0/io.github.ghostlock.dace/files
       ↑ ★ 我们的 GHOSTLOCK_HOME 接线确实生效（payload 的通道落在 app 私有目录）
```

**然后死在两处**：

```
[!] SIGSYS: syscall 159 blocked by the seccomp filter; skipping it   ← setgroups
[!] SIGSYS: syscall 149 blocked by the seccomp filter; skipping it   ← setresgid
[-] payload could not normalise creds: uid=0 gid=978702224           ← uid=0 到了，gid 是垃圾
[-]   self uid=10089 euid=10089 (post-route)
[!] FAULT sig=11 addr=0x0 pc=0 lr=28203c                             ← ★ runner 段错误
gl: no live root channel in /data/local/tmp -- the payload listener is not running
[-] SELinux restore through root FAILED (enforce=0 checkreqprot=1) -- REBOOT NOW
```

### 11.1 阻塞 A：app 域的 seccomp 挡掉凭据归一化（**结构性，未修**）
`SIGSYS: syscall 149/159` = arm64 的 `setresgid`(149) / `setgroups`(159) 被 `SECCOMP_RET_TRAP` 拦下。
runner 有 SIGSYS 容错（"skipping it"），跳过就意味着这次 syscall 从未发生 ⇒ `uid=0` 但 `gid` 是垃圾值
⇒ 之后 `FAULT sig=11 addr=0x0 pc=0`（跳/解引用 0）。
注意这与 round25/round68 的旧结论**不矛盾但需修正**：那次探的是 `setresuid`(147)，本次实测挡的是 149/159。
**这不是接线问题，是 app 形态本身的代价**（上游用 app 形态，但它的工序与 seccomp 假设未必与本机一致）。

### 11.2 阻塞 B：`su --connect` 忽略 `GHOSTLOCK_HOME`（**已修，gl168**）
`main()` 在 `--connect` 分派处**提前 return**，而 `init_runtime_paths()` 在 `run_exploit()` 里（`main.c:3592`）
⇒ `su --connect` 全程用编译期默认的 `g_home_dir = "/data/local/tmp"`。于是：
- `restore_selinux_through_root()` 拼的是 `<g_home_dir>/su`，在 app 流程里指向**不存在的** `/data/local/tmp/su`
  ⇒ **payload 自带的 SELinux 恢复永远救不回来** ⇒ 设备停 permissive、必须重启；
- app 侧任何 root 通道调用也一律找错目录。

修法（`gl168`，两处源码改动）：
1. 新增 `resolve_home_dir_only()`：只解析 `g_home_dir` 与各 `g_*` 路径，**不做 purge**
   （purge 会 unlink `.gllive/.glpid/glroot.sock`，正是连接时要用的东西）；
2. `main()` 在 `--pagectl/--connect` 分派**之前**调用它。

**真机验证（不需要 root）**：同一个 `GHOSTLOCK_HOME=/data/user_de/0/x/files`，
`gl167` 答 `no live root channel in /data/local/tmp`，`gl168` 答 `no live root channel in /data/user_de/0/x/files`；
`gl168 --dry-run` 几何识别不变。`gl168` = 2,371,008 B，sha `ea7108a5…`，奇偶符号 ×1。已装进 jniLibs 并重编 APK。

### 11.3 顺带修：一次"武装"绝不能变成每次开机自动重试（**已修**）
第一次点火失败后 `armed` 仍为 true，加上我 11:xx 做的 boot_id 重试修复，**下一次开机它又自动点了一次火**
（16:26 那次重启后仍 `enforce=0` 就是它干的）。这违反了项目"绝不无人看管批量点火"的铁律。
已改成：`ExploitService` 在**每次尝试结束（成功或失败）都解除武装**，失败要重试必须由用户重新、显式地武装一次。

### 11.4 补救过程与最终状态（安全）
permissive 期间做的检查：`ls -laZ /data/local/tmp` 无 unlabeled；新建文件标签为
`u:object_r:shell_data_file:s0`（**正确**）⇒ **gl154 的 `initialized` 奇偶守卫守住了**（这次选 gl167/gl168 而非
旧 PROVEN 二进制是对的）。随后按 payload 的判决 `adb reboot` 恢复。

最终：bootid `832d6857…`、`enforce=1`、`checkreqprot=0`、system_server/zygote 各 1、
`payload=0 magiskd=0`、探测文件已清、app 已装且自检全绿（来源 `app:com.topjohnwu.magisk`）。

### 11.5 还剩什么
1. **阻塞 A（seccomp 149/159）** —— 这是 app 形态能否成功的核心未知数。可选方向：
   让 W1 之后不再依赖 setresgid/setgroups（或用别的 syscall 路径归一化 gid）、
   或评估"uid=0 + 垃圾 gid"是否已足以完成 W2/W3（本次是在其后 segv，需看崩在哪一行）。
2. **app 侧 `su` 不能用**：payload 把 artefact 标成 `shell_data_file`（`gl_relabel_own_artifacts`），
   app 域 exec 它报 `error=13 Permission denied` ⇒ app 内自检 root 需要另一条路（或让它标 `app_data_file`）。
3. `max_phantom_processes` 的 `device_config` 键**重启会丢**（`settings_enable_monitor_phantom_procs=false` 会保留），
   所以 `PhantomProcs` 每次运行都应重设。

---

## 12. 支持三个厂商变体（官方 / Alpha / Lite）——真机演习全部通过

用户给了另外两个变体：**Alpha** `app-release (8).apk`、**Lite** `app-release (4).apk`。
取证（`aapt2 dump packagename` + zip 列表）后发现它们**不遵守同一套命名规则**：

| APK | 包名 | 版本 | `lib/armeabi-v7a` 里的 magisk | 装出来叫 |
|---|---|---|---|---|
| 官方 30.7 | `com.topjohnwu.magisk` | `30.7` (30700) | `libmagisk.so` | `magisk` |
| **Alpha** | `io.github.vvb2060.magisk` | `96221b69-alpha` (31000) | `libmagisk.so` | `magisk` |
| **Lite** | `io.github.vvb2060.magisk.lite` | `ed37ddd5-lite` (25205) | **`libmagisk32.so`**（无 `libmagisk.so`） | **`magisk32`** |

三条被这个差异打破的假设（都已修）：

1. **二进制清单不能硬编码**。原来是 `for e in libmagisk.so libmagiskinit.so …`。改成**照抄 Magisk 自己的
   安装器**：`unzip -l | grep -oE "lib/$ABI/lib[A-Za-z0-9_.-]+\.so"`，逐条 `libX.so → X`。
2. **ABI 探测写死了 `libmagisk.so`** ⇒ Lite 直接 `[!] the apk has no known ABI under lib/`。改成探测
   任意 `lib*.so`。（这是 Lite 第一次跑失败的唯一原因，日志留证：`mg_lite` `libmagisk.so=0` / `lib*.so=5`。）
3. **运行时要解析，不能假定叫 `magisk`**。组装器现在：
   - 依次找 `magisk → magisk32 → magisk64`，把答案写进 `$MAGISKBIN/.ghostlock_bin`；
   - 若是旧布局（只有 magisk32/64），按 ABI 建符号链接 `magisk → magisk32`（Magisk 按 argv[0] 分派 applet，
     `magisk` 正是主命令名），并记日志说明；
   - shim 侧 `resolve_real()` 先信 marker、再退回候选名，**都不信任**（marker 指向不存在的文件会自动穿透）。

另外把 `env_check` 拆成两档：**必需**（`busybox magiskpolicy util_functions.sh` + 一个可执行的 magisk*）
与**仅开机修补才需要**（`magiskboot magiskinit boot_patch.sh addon.d.sh`）。理由是我们**从不碰 boot 分区**
（防变砖规则），而 Lite 合理地缺其中若干 —— 原来一缺就 `die`，等于把精简版直接判死。

**真机演习（非 root，`--apk` + 可写 MAGISKBIN；再走一遍完整 shim 路径）**：

```
off    -> 30.7:MAGISK:R (30700)            env_check missing=[] boot-only-missing=[]
alpha  -> 96221b69-alpha:MAGISK:R (31000)  boot-only-missing=[addon.d.sh]
lite   -> ed37ddd5-lite:MAGISK:R (25205)   runtime: magisk32 only (old layout) -- symlinked magisk -> magisk32
       落盘：busybox magisk->magisk32 magisk32(112124B) magiskboot magiskinit magiskpolicy
       shim 解析：real=/data/local/tmp/mg3/magisk32
```

app 侧：`MAGISK_PKGS` 补 `io.github.vvb2060.magisk.lite`（Alpha 的 `io.github.vvb2060.magisk` 本来就在），
`<queries>` 同步补；新增 `FRIENDLY` 映射让 466px 圆屏显示 `已装 Magisk / Alpha / Lite` 而不是整串包名。
自检实测：`sources=已装 Magisk, 30.7 armeabi v7a`。

**未做**：Alpha/Lite 的**按包名**路径没有真机跑过（那两个 app 没装在设备上，装了才会被 `installedMagisk` 选中）；
代码路径与官方完全一致，且组装器已用它们自己的 APK 验证过。要真跑我可以装一个再卸，但那是改设备状态，等你发话。
