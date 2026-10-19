# round127 —— 实施 `bfu_w3_bootstrap_implementation_plan.md`：链路通了，但**墙不是 W3**

日期：2026-10-09 00:46–01:10

---

## 0. 一句话

方案的目标（**离线自举**：无 PC / 无 adb）在代码层面**已经达成**——武装 → `LOCKED_BOOT_COMPLETED` →
`ExploitService` → JNI 载荷，全链路跑起来了，**不依赖 AFU、Shizuku、PC**。
但它**在 W1 就 panic**，根因是 **app 域拿不到 owner**（`perf_event_open` 被拒），
**与方案整个 W3/seccomp 框架无关**。

---

## 1. ★ 先纠正：方案文本**对照着一批"已写好但未提交"的改动**，措辞已过时

`git status`（构建前）：5 个文件有未提交改动，mtime **00:42**（比我拿到方案早 4 分钟）。
**已安装的 APK 是 10-08 20:05** ⇒ 那批改动**已在工作区，但未构建、未安装**。

| 方案条目 | 真实状态 |
|---|---|
| 组件1：`jni_bridge.c` 去 `pipe()` | ✅ **已在工作区改好**（`posix_spawn`+`adddup2(log_fd)`+异步 tail） |
| 修复1：`ceAvailable` → `UserManager.isUserUnlocked` | ✅ 已改好 |
| 修复2：粘性 `runner_env` | ✅ 已改好（两个入口都加了 `else → setRunnerEnvOverrides(this, null)`） |
| 修复3：`RECIPE_FALLBACK` | ⚠️ **方案说反了**：工作区已把 fallback **同步成交付配置**；方案文字要求"**剔除** `realcred`/`FRESH=0`" ⇒ 照文字做会**破坏 fallback** |
| `softRebootAfterRun` 默认 | ✅ 已 false→**true** |
| BootReceiver 绑 boot / 武装消费 / 重试预算 | ✅ 早已完成 |
| `MAGISK_PROTECT_BOOT` 默认 | ✅ 早已 `true` |
| 组件3：offsets 兜底 → `0x860` | ⚠️ **本机 profile 本来就是 `0x860`**；要改的是**别的内核族**的兜底 ⇒ 盲统一会改坏别的设备 |

## 2. ★ 方案 A（W3 非零值）必须否决 —— 代码自证

`tools/ghostlock-app/src/core/main.c:5847-5856`：

> "A NON-ZERO value is not free either … `Unable to handle kernel WRITE to read-only memory at virtual address
> 0000000100000000 ; pc : rb_erase+0x140` -- the faulting ADDRESS is the value we wrote, i.e. **`value` is used as a
> POINTER in that relink** … **the non-zero trick is a dead end for W3**."

把"写入值"换成页对齐指针换汤不换药：值非零 ⇒ `seccomp.mode != 0` ⇒ 过滤器仍生效。
改瞄 `thread_info.flags` 更糟：我们只有**全字 store**，做不了读-改-写清 bit 11。
⇒ **只做方案 B**（方案自己也列为首选；10-07 已实测：`boot_id` 不变、`su` 仍 `uid=0`、载荷 PID 存活）。

## 3. ★ 差点踩坏载荷：`build_runner.sh` 的 PROVEN 陷阱

脚本**默认 PROVEN 模式**发 `gl_dace44`（`6fda9675`, **2353912 B**, 9-28）；而**已装的是** `d252add5`
（**2401688 B**，= `gl225`）= 那条**认证成功**用的二进制。**没有跑它。**
实际上 `GhostLockApp/app/src/main/jniLibs/{arm64-v8a,armeabi-v7a}/libghostlock64.so` **本来就是 `d252add5`**
⇒ **重打 APK 即可，根本不需要重编 payload。**

## 4. 我补的那一环：app 路的 zygote 软重启

`softRebootAfterRun` 刚被改成默认 true，但**只有 `ShizukuJailbreak.kt:203` 消费它**；
`JailbreakActions.runNow` → `ExploitService` 跑完从不软重启 ⇒ **方案 B 在 app 路上落不了地**。
已在 `ExploitService.kt` 补：终局 stage 写完之后、`stopForeground/stopSelf` 之前，
闸门 `!dry && (ok || JailbreakActions.rootedNow(this)) && Jailbreak.softRebootAfterRun(this)`。
（`ok` 单独太严 —— 正是过滤器挡住了 handoff 才让它为 false。）

## 5. 构建 / 安装（幂等，可复核）

- `unset CLASSPATH` + 显式 `JAVA_HOME=JDK21` + `org.gradle.wrapper.GradleWrapperMain assembleDebug`
  ⇒ **BUILD SUCCESSFUL in 1m28s**。
- 新 APK：两 ABI payload **2401688 / `d252add5`（未变）**；`assets/ghostlock/recipe.env == canonical`。
- `adb install -r` ⇒ **Success**（`lastUpdateTime=2026-10-09 00:54:24`）。
- **结构证据**：dex 里能 grep 到我新加的 3 段字符串。

## 6. ★★★★★ BFU 自举实跑：**链路通了，死在 W1；根因是 owner 池**

`work/bfu-shot-1009_005702/`（工具 `work/bfu-boot-shot.sh`）。

**链路完全按设计工作**：
```
GhostLock: boot: ExploitService started
GhostLock: GhostLock 越狱开始（开机未解锁时触发）
GhostLock: recipe: 23 keys from ghostlock/recipe.env
GhostLock: magisk source: installed app com.topjohnwu.magisk
GhostLock: phantom limiter disable=true (canWriteSecure=true)
GhostLock: exec …/lib/arm/libghostlock64.so (full chain) (uid=10089 pid=2579)
```
⇒ `LOCKED_BOOT_COMPLETED` → 前台服务 → JNI 载荷，**不需要 AFU / Shizuku / PC**。
（武装本身也能在 BFU 做：`am start … --ez arm true`——`Jailbreak.sp()` 是 device-protected 存储。）

payload 走到：`heap spray start` → `mm spray + kernelsnitch ready (cpu=4)` → `payload ready` →
`route_done step=0 calls=1 success=1` → `=== W1: SELinux === target=0xffffff8002d240f8` →
`main requeue target waiter_tid=13494` → **panic**。
`console-ramoops`：`Unable to handle kernel read from unreadable memory at virtual address 0000000000000000`
（**空指针读** = `x27==0`，"stamp 没送到"那一类；不是 `+0x4b8`）。

### ★ 根因（payload 自述 + 代码自证）
```
[-] current task leak failed; forged waiter keeps init_task
[-] owner pool: nothing leaked -- falling back to init_task
[*] owner pool: 1 tasks
```
`main.c:1764-1769`：
> "Only fall back to it when nothing at all could be leaked, i.e. **before W1 has made the policy permissive
> and `perf_event_open` is still denied in the app domain.**"

⇒ **`untrusted_app` + enforcing 下 `perf_event_open` 被拒 ⇒ `perf_find_task()` 拿不到任何 task ⇒
池空 ⇒ 回退 `init_task` ⇒ W1 的 walk 走 init_task 的树 ⇒ stale PI link / 空指针 ⇒ panic。**
对照**成功那发**（shell 域 uid 2000）：`owner pool: 7 tasks`，`owner[0..6]` 七个互不相同。

**⇒ app 域路真正的墙是"owner 从哪来"，不是 seccomp/W3。方案的 W3 框架瞄错了目标。**

## 7. 同发其它观测（都要记住）

- `state … procs=2 … zone_free=0 pcp_sum=0 batch=0 high=0 mm_struct=?0/0/0`
  ⇒ **app 域在 BFU 读不到 zone/pcp/mm_struct 统计**，且 `/proc` 可见度被严重限制（`procs=2`）。
  这既是"owner 拿不到"的同一个原因，也意味着**在 app 域里这套回收几何无法被测量**。
- `chmod … EACCES`（app 改不动 nativeLibraryDir 的载荷，但 exec 仍成功）——小告警。
- **归档 logcat 每行重复 2–4 次且行首被截几个字符**（`ot1 owner == …` 实为 `[!] slot1 owner == …`）
  ⇒ `jni_bridge.c` 的 tailer（`fseek`/`ftell`）有重复读/截断缺陷。**归因时必须先还原整行**，否则会读错字段。

## 8. 设备终态

`boot_id=c905a94a`、uptime 55 s、`bootreason=kernel_panic,oops`、**BL 仍 `locked=1`/green**、
`enforce=1`、BFU、MemFree 215 MB、无残留载荷进程、app 进程存活。

## 9. 下一格（按机制排序，判据待写）

1. **owner 从哪来**（这是 app 域路唯一的真墙）：`perf_event_open` 在 `untrusted_app`+enforcing 下被拒。
   候选：① 先用 W1 把策略翻 permissive，**再**重建 owner 池（代码注释暗示的正是这条，但 W1 自己也用 init_task，
   而"走 init_task 的树"是已知的 `+0xfa8` 路线 ⇒ 需要先证明 W1-with-init_task 能过）；② 找一条不依赖
   `perf_event_open` 的 owner 来源；③ 确认 `GHOSTLOCK_OWNER_POOL=0`（显式 owner/stage）在 app 域是否更好。
2. **修 `jni_bridge.c` 的 tailer**（重复读 + 行首截断），否则 app 域的所有日志判据都不可靠。
3. 之后才轮到方案 B 的软重启是否真的把 seccomp 洗掉（本轮根本没走到那一步）。

---

## 10. 接力（01:14–01:30）：日志仪器修好，第二发复现同一崩类

### 10.1 Steve 的改动 + 我补的那一半
Steve 在 `jni_bridge.c`（01:13）给 tailer 加了 `last_good_pos` 与"不完整行留到下一轮"——**治的是症状**。
病因是**两个写者**：payload 的 `gl_log_mirror`（`util.c:265-272`，`O_APPEND`）**和** 桥把子进程 stdout/stderr
dup2 到**同一个路径**（`O_TRUNC`、非 append、偏移 0）⇒ 两个偏移语义不同的 fd 互相覆盖。
（payload 注释里那句 "the app mirrors this payload's stdout through jni_bridge" 是**旧设计**；
`util.c:245` 自己也说 "Every pr_* therefore **ALSO** comes here"，即 stdout + 镜像**两条都在写**。）

**修法（已落 `jni_bridge.c`）**：`GHOSTLOCK_PAYLOAD_LOG_SELF=1` 时子进程 stdout/stderr → `/dev/null`，
**只留 payload 一个写者**；tailer 保留（它是 logcat 上唯一能看到的载荷输出）。非 self 模式行为不变。

### 10.2 验证（两处独立证据）
- **结构**：APK 内 `lib/armeabi-v7a/libghostlock.so` `25f1da91`(8128 B) → **`f7a80f5e`(8288 B)**，
  且二进制里有新字符串 `payload mirrors its own log -> child stdout to /dev/null`。
- **实测**：`bfu-shot-1009_012225` 首次出现**完整成行**的关键记录 ——
```
mcast shape=A tri=0 pc=ffffff8002d240f0 right=ffffff804def4100 left=0000000000000000 lock=ffffff804def4e80 task=ffffff804def5280
mcast route enter walk#1 self=10948 cpu=0 waiter_tid=10948 page=ffffff804def4000 lock=ffffff804def4e80 task=ffffff804def5280 target=ffffff8002d240f8 value=ffffff804def4100 off=96 attempts=3 probe=0 restamp=50000
=== W1: SELinux === target=0xffffff8002d240f8 mode=1 leaf=0
```
  以前这些只以碎片出现（`ot1 owner == …` 之类）。**⇒ 日志仪器现在可用；app 域的判据从此可信。**

### 10.3 第二发结果：**同一崩类，可复现**
`bfu-shot-1009_012225`（`PANIC(offline)`，t=30 s）：
`Comm` 所属 **T10950 = consumer 线程**（日志 `consumer thread tid=10950 cpu=2`），
`Unable to handle kernel NULL pointer dereference at virtual address 00000000000005fd`，
`Code: f9401f9b 88dffd08 11000508 b9001348 (88dfff68)` ⇒ 故障指令 = **`ldar w8,[x27]`**（Rn=0x1B=`x27`，Rt=8）
= 我们记录的 **`+0x1b0`**，且 `pc=rt_mutex_adjust_prio_chain+0x1b0` 由驱动独立读出。
⇒ **`x27`（= `[x28+0x38]`，即 stamp 里 waiter 的 `lock` 字）读成了小垃圾值（0 / 0x5fd），
而 stamp 自己写的是 `lock=ffffff804def4e80`** ⇒ **帧在 consumer 走到它之前被覆盖** = "stamp 没送到"。
这**正是历史上 BFU 的主导签名（8/13）**，不是 owner 被污染那一类（`+0xfa8`）。
⇒ 结论：**app 域在 W1 上没有引入新的失败模式**；它踩的是 BFU 工况的主导失败。

### 10.4 但 app 域**另有一个独立且可复现**的问题
两发都是：`owner pool: nothing leaked -- falling back to init_task` + `owner pool: 1 tasks`。
根因 = `perf_event_open` 在 `untrusted_app`+enforcing 下被拒（`main.c:1764-1769` 注释自证），
而 payload 里**每条 owner 来源都走 `perf_find_task()`**（`g_leaked_current` 亦然，`main.c:5017-5019`）
⇒ 池必然是空的 ⇒ 全部走 `init_task`。**这一条会在 W1 之后咬 W2/W3**（`+0xfa8` 家族）。

**⇒ app 域路现在有两个各自独立、都已复现的问题：**
① **W1 的 stamp 覆盖**（BFU 主导类，与域无关）；
② **owner 池为空**（域相关，`perf_event_open` 被拒）。
**W3/seccomp 一个都还没轮到。**

