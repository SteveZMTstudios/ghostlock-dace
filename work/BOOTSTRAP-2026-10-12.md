# BOOTSTRAP — 2026-10-12：app 自举链路（app → Shizuku → runner → root 通道 → Magisk）

> 判据口径：**只认可核对字段**。「通道建立」= payload 自己的日志出现 `[GLROOT] payload: doors open`
> + 通道目录里出现 root 属主的产物；「接口可用」= 用 `su -c id` 向**内核**问 uid。

## 1. 链路与各段的身份

```
io.github.ghostlock.dace (uid 10089, u:r:untrusted_app:s0)
  │  arm=true + 触发
  ├─ BootReceiver(exported, BOOT_COMPLETED/LOCKED_BOOT_COMPLETED)   ← 开机自举入口
  │    或 RunActivity(exported, --ez autorun true)                  ← 主机/调试入口
  ▼
ExploitService (FGS, 不导出)
  │  写 env（recipe + derived + overrides）→ startForegroundService
  ▼
shizuku.ShizukuUserService (Shizuku 里的 UserService)
  │  在 **uid 2000 / u:r:shell:s0** 里 exec runner（这就是"可用路"的域）
  ▼
libghostlock64.so   (= tools/ghostlock-app 的 payload，静态 aarch64)
  │  静态 PIE，dace 用户空间是 32 位但内核是 arm64，所以 64 位 ELF 可直接 exec
  ▼
root 通道（GHOSTLOCK_HOME = app 的 device-protected filesDir）
  ├─ glroot.sock（AF_UNIX listener，enforcing 下 shell 域连不上，仅 permissive 有用）
  ├─ 文件通道 .glreq/.glout/.glstate/.gllive/.glpid（enforcing 下也可用）
  └─ su shim（exec runner --connect）
  ▼
Magisk 交接（dev-magisk-enable.sh：/debug_ramdisk tmpfs + magiskd + su policy Allow）
```

## 2. 前置条件（缺一不可，全部可核对）

| 条件 | 判据 | 实测值（2026-10-12） |
|---|---|---|
| AFU（用户已解锁） | `dumpsys user` 的 `Unlock time:` 是时间而非 `<unknown>` | `+13m24s` ✓ |
| Shizuku server 跑在 shell | `ps -A -o NAME,USER` 中 `shizuku_server` 的 USER = `shell` | pid 6694 / shell ✓ |
| Shizuku 权限已授 | `dumpsys package <pkg>` 的 `manager.permission.API_V23: granted=true` | granted ✓ |
| SELinux 可被写 | `enforce=1` 起手（W1 会把它打到 0） | enforce=1 ✓ |
| 电量高于闸门 | `Jailbreak.minBattery` 默认 30% | 79% ✓ |
| BL 保持锁定 | `ro.boot.flash.locked` | 1 ✓ |

Shizuku server 的自启：`bash work/shizuku-start.sh`
（执行 manager APK 自带的 `lib/arm/libshizuku.so`；**不要**手搓 token/`app_process`）。

## 3. 两个入口

**A. 开机自举（交付形态）**：`Jailbreak.setArmed(ctx,true)` → 重启 → `BootReceiver` 在
`BOOT_COMPLETED` 上：读上一轮结果（失败 cue + 有界重试预算）→ 清 per-boot 状态 →
电量闸门 → **先消费 arm** → 解析 Magisk bundle → 起 `ExploitService`（+ 全屏通知/唤醒屏）。
arm 是"恰好一次"语义，消费在开始时就发生 ⇒ 中途重启不会变成燃烧循环。

**B. 主机驱动（A/B 与验证形态）**：`bash work/app-shot-afu.sh <arm>`
（AFU 闸门 → 比对已安装 APK 的 asset 与 canonical recipe → Shizuku 前置 → 清 sticky override →
`am start -n <pkg>/.RunActivity --es route shizuku --es runner_env '<kv;kv>'`）。

### env 分层（`Jailbreak.runnerEnv`）

```
recipe(ctx)  +  derived  +  overrides        # overrides 在最后 ⇒ 显式覆盖永远赢
derived = GHOSTLOCK_CE(=unlocked/locked) / FLUSH=1 / MAX_ATTEMPTS=1 / round157 四键
```
> **本轮改的语义**：原来是 `recipe + overrides + derived`，派生键在后 ⇒ **操作者的覆盖被默认值否决**，
> 导致 app 路由**无法 A/B**。实测：app 强制 `FLUSH=1`（为 BFU 调的），而 AFU 的 canonical 配方是 `FLUSH=0`。
> 现在 overrides 最后应用，`app-shot-afu.sh f0` 就是那条单变量 A/B。

## 4. 应用接口与「是否可用」的核对手册

| 接口 | 位置 / 调用 | 核对命令 |
|---|---|---|
| 运行状态 | `ExploitService.statusFile` | `run-as <pkg> cat files/jailbreak/status`（`rooted`/`done`/`failed`） |
| payload 日志（跨 panic 的持久镜像） | `payloadLogFile` | `run-as <pkg> cat files/jailbreak/payload.log` |
| root 通道 shim | `suFile` | `run-as <pkg> ls -l su` |
| **端到端 root（向内核问）** | `ExploitService.runAsRoot` | `run-as <pkg> ./su -c id` → `uid=0(root) ... context=u:r:kernel:s0` |
| 通道活锁 | `.gllive` 的 flock | 有持锁者 ⇒ `su` 可用；无 ⇒ shim 自删（"no live root channel"） |
| 文件通道 | `.glreq`→`.glout`/`.glstate` | `cat .glstate` |
| Magisk 交接 | `dev-magisk-enable.sh` | `magisk -v` = `30.7:MAGISK:R`；`magisk su -c id` → `u:r:magisk:s0` |

> 注意：`su` shim 必须自带 `GHOSTLOCK_HOME=${0%/*}`（round157 修复）；否则 `--connect`
> 会去错误的目录、判"无通道"并**撤掉刚建好的门**。

## 5. 当前状态（诚实口径）

- **链路机械可用**：`app-shot-afu.sh def`（2026-10-12 11:51）实测 —— Shizuku 绑定成功、
  runner 被 exec、`startup context pid=7251 uid=2000 ... attr=u:r:shell:s0`、
  `trim=ON`（app 自己日志确认臂一致）、`walk_won=1`。**"能自举"这一半是成立的。**
- **未达成 doors**：那一发 W1 的路由赢了但**写入没落地**（`enforce=1` 一路到
  `Write 1 failed`），而 `MAX_ATTEMPTS=1` 没有重试 ⇒ 整轮止步于 W1。
  **未 panic**（boot_id 未变），是优雅失败。
- `app-shot-afu.sh` 输出里 `pc=rt_mutex_adjust_prio_chain+0x1364` 来自
  `/sys/fs/pstore/dmesg-ramoops-0`，那是**上一轮或更早的 panic**，不是本发 —— 本发没崩。
- ⇒ 剩余变量是**配置差异**（先验 suspects：`FLUSH=1` vs `0`；`am kill-all` trim），
  不是链路本身。下一步即 `app-shot-afu.sh f0` 的单变量 A/B。

---

## 6. app 路由与"已验证配置"的**两处差异**（本轮实测定位）

`app-shot-afu.sh def`（11:51）在 W1 就停了，逐条比对后发现 app 的 env 与 shell 侧 3/4 的配置
有**两处**实质性差异，都在 app 的派生层里：

| # | 项 | 配方/ app 派生 | 已验证（shell `fresh` 臂） | 实测后果 |
|---|---|---|---|---|
| 1 | `GHOSTLOCK_FLUSH` | app 强制 **1**（为 BFU 调的） | **0** | `def` 发 W1 **写入没落地**（`enforce=1` 一路 → `Write 1 failed`）。改 `FLUSH=0`（`f0` 臂）后 → W1 落地 ✓ |
| 2 | 第二笔写的**形状** | 配方 `W2_SECOND=realcred` + `FRESH=0`（slot1 / 同页） | `W2_SECOND=`（空）+ `FRESH=1`（fresh 臂） | `f0` 两发走到 `walk_won=2`（W1 落地 + W2 落地、`worker forked` 证明子进程已 root），**第 3 笔 walk 崩**（`+0x14ac` / `+0x1b0`）。而 shell 侧唯一到过 doors 的臂正是 `fresh` |

第 2 项还有一层独立证据（端口自己的注释，`main.c`）：同页第二笔在这台设备上
**consumer op 从不运行**（`mcast route seq=1..8 ... calls=0 success=0 ... step=55`，6/6 失败），
所以"第二笔必须自成一个 stage（新页）"。

⇒ 已在 `Jailbreak.runnerEnv` 的派生键里把这两项改成与 `fresh` 臂一致：
`GHOSTLOCK_FLUSH=0`（**注意：仍可被 runner_env 覆盖**）、`W2_SECOND=""`、`W2_SECOND_FRESH="1"`。

> 记录一次**回退**：第一次给 app 加这四项（round157 开关）时，我用 `=` 表达式体替换成了块体，
> 顺手把类的闭合括号吃掉了 → Gradle `Missing '}'` / `BUILD FAILED`，
> 而 `adb install -r` 仍报 Success（装的是**上一次**的 APK）。
> 教训：**构建失败后不要相信 install 的 Success** —— 要核对 APK 的 mtime/内容。

---

## 7. ★ app 路由首达 doors —— 以及暴露出的两处"接口不生效"

**12:36 发（装好 fresh 形状后）**：`result=DOORS-OPEN walk_won=3 doors=1
second shot (fresh page) routed=1 (verified=1)`。
设备实测：`/data/local/tmp/su -c "id; getenforce; grep ^Uid/CapEff/Seccomp /proc/self/status"`
→ `uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0` / `Permissive` / `0 0 0 0` /
`000001ffffffffff` / `0`。**app 路由（app → Shizuku → runner）能产出可用 root shell。**

但同一次验证暴露了**两处 app 侧接口是哑的**，都定到行级：

### 7.1 Shizuku 路径**没有转发** app 设的 payload 环境变量

`ShizukuJailbreak.kt`（原来）：
```kotlin
val env = Jailbreak.runnerEnv(ctx)        // recipe + derived + overrides
val envBlob = buildString { ... }         // ← 只有这些
```
而 runner 是在 **Shizuku UserService 进程（uid 2000）** 里 exec 的，`ExploitService.prepareEnv()`
用 `Os.setenv()` 设的东西只在 **app 进程**里有效 ⇒ 以下变量**全部到不了 payload**：
`GHOSTLOCK_HOME` / `GHOSTLOCK_STATUS_FILE` / `GHOSTLOCK_PAYLOAD_LOG` / `GHOSTLOCK_SELINUX_RESTORE` /
`GHOSTLOCK_MAGISK_*` / `GHOSTLOCK_HANDOFF`。

**实测后果**：通道被发布到 **`/data/local/tmp`**（payload 自己的默认 home）而不是 app 的
device-protected files 目录；`files/jailbreak/status` 与 `files/jailbreak/payload.log`
**从未被创建** ⇒ `ExploitService.suFile()`/`runAsRoot()`（找 `$HOME/su`）与 FGS 的状态轮询**全是空的**，
尽管 root 通道本身是好的。

**修法**：`ShizukuJailbreak` 在 `runnerEnv` 之上，把 app 进程里这些键的显式值一并写进 `envBlob`
（app 的显式值优先于 recipe 值）。

### 7.2 shim 里的 `%` 被 printf 吃掉（我自己引入的 bug）

`GL_SU_SHIM_BODY` 是当作 **printf 格式串**用的（`snprintf(..., GL_SU_SHIM_BODY, self)`），
所以 `${0%/*}` 里的 `%` 必须写成 `%%`。写成单个 `%` 时格式引擎把它吃掉，shim 里落地的是
`GHOSTLOCK_HOME=${0/*}` —— 而 `${0/*}` 展开成**空串** ⇒ `--connect` 回退到默认 home
（正是 7.1 里"通道跑到 /data/local/tmp"的第二个成因）。
已改为 `%%`，并在宏**外面**写注释（注释行没有行尾 `\`，写在宏里会截断宏 —— 本次就因此
`build rc=1`，而 Gradle 仍能打出 APK、`adb install` 仍报 Success，装的却是旧的 jniLibs）。

> **判据纪律**：`adb install` 的 `Success` **不代表**你构建成功。
> 构建失败时要核对 APK 的 mtime，以及 APK 内 `.so` 的字符串/尺寸。

---

## 8. 接口对齐的四个根因（本轮全部定位并修复）

在这一轮之前，**app 路由能拿到 root，但 app 自己的接口全是哑的**。逐层剥出四个根因：

| # | 根因（行级） | 症状 | 修法 |
|---|---|---|---|
| 1 | `ShizukuJailbreak.kt` 的 `envBlob` 只装 `Jailbreak.runnerEnv()`；runner 在 **UserService 进程**里 exec，app 进程的 `Os.setenv()` 到不了它 | `recipe keys=31 (app env forwarded=0)`；payload `runtime home=/data/local/tmp` | 把 app 的 payload 环境一并写进 blob |
| 2 | `Os.setenv()` **不更新 JVM 的 `System.getenv` 视图** | 第一版转发读回全 `null` | 改为进程内记录（`ExploitService.payloadEnv`） |
| 3 | `ExploitService.prepareEnv()` 只在 `mode=jailbreak` 调用；`RunActivity` 的 `route=shizuku` 直接进 `ShizukuJailbreak`，**从不经过它** | env 永远为空 | 抽出**唯一**定义 `ExploitService.payloadEnvFor(ctx,bundle,restore)`，两条入口共用 |
| 4 | `ShizukuUserService.execute()` **无条件**把 `GHOSTLOCK_HOME` 设成自己的 workDir（`/data/local/tmp`）；而 `statusFile()/suFile()/payloadLogFile()` 指 `deviceFilesDir` | 通道在 `/data/local/tmp`，app 去 `files/` 找 ⇒ 全"not found" | 让 app 的路径**跟随**实际 home（`ExploitService.payloadHome`，由 `ShizukuJailbreak` 在 `payloadEnvFor()` **之前**设好）；workDir 是对的，因为 payload 以 uid 2000 运行，写不进 app 的 0700 目录 |

另有两个**次级**但同样致命的小坑：
- `ShizukuJailbreak` 里 `payloadHome` 的赋值**排在 `payloadEnvFor()` 之后** ⇒ 第一版修好后又算出了旧路径（logcat 实测
  `GHOSTLOCK_STATUS_FILE=/data/user_de/0/<pkg>/files/...`）。**顺序是语义的一部分。**
- `jailbreak/` 目录若由 app 用默认权限创建（0700 u0_a89），payload（uid 2000）写不进去 ⇒
  `status`/`payload.log` 永远缺席。现按 0777 创建（`payloadPath()`）。

### 验证结果（2026-10-12 14:04 发，logcat 原文）

```
<s> recipe keys=36 (app env forwarded=0)
<s> env applied: 40 keys; GHOSTLOCK_HOME=/data/local/tmp
    GHOSTLOCK_STATUS_FILE=/data/local/tmp/jailbreak/status
    GHOSTLOCK_PAYLOAD_LOG=/data/local/tmp/jailbreak/payload.log
```
且 `app-verify-interface.sh` 已能读到 `/data/local/tmp/jailbreak/payload.log` 的**内容** ⇒ 日志接口活。
`jailbreak/status` 仍为空**是预期的**：payload 自己不写 STATUS_FILE（`grep GHOSTLOCK_STATUS_FILE` 在
port 源码里**零命中**），它由 Magisk 交接脚本（root 侧）写 —— 所以它要到第 9 节的交接跑通才会有内容。

## 9. Magisk 交接：已推进到 SELinux 域这一步

用活通道跑 `dev-magisk-enable.sh` 的实际输出：
```
[worker] magisk /debug_ramdisk/.magisk/worker tmpfs rw,seclabel,relatime,mode=755   <- tmpfs 挂载成功
[pts] devpts /debug_ramdisk/.magisk/pts devpts rw,seclabel,nosuid,noexec,... rc=0   <- devpts 成功
[stage --post-fs-data] rc=1 out=[runcon: Could not set context to u:r:magisk:s0: Invalid argument]
[magiskd] -v=Cannot connect to daemon
```
⇒ **阻塞点是 `u:r:magisk:s0` 这个域在当前策略里不存在**。交接脚本的一句注释正好解释了整条链：
> `GHOSTLOCK_MAGISK_APPLY_POLICY=1` —— 交接分支**会先应用 Magisk 的 SELinux 规则**，
> 域存在之后 `magiskd` 才起得来。

本轮是**手工**在通道上跑脚本，没有走 payload 的 `do_handoff`（那条路才有 apply-policy）。
⇒ 下一步：让交接走 payload 的 handoff 分支（`GHOSTLOCK_HANDOFF=magisk` + `APPLY_POLICY=1`），
而不是手工调 `dev-magisk-enable.sh`。

### 9.1 一个必须记住的副作用
手工 stage Magisk 会把 `su` 放进 `/data/adb/magisk`，而 ghostlock 的 `su` shim **按设计优先 exec
真实 root 管理器**（`for c in /debug_ramdisk/su /data/adb/magisk/su …; do exec "$c"`）
⇒ 之后 `su -c id` 变成 `Cannot connect to daemon`（magiskd 没起）+ SIGILL，
看起来像"通道坏了"，其实是**被自己的交接尝试抢占了**。诊断法是绕开 shim 直连 payload：
`GHOSTLOCK_HOME=/data/local/tmp <payload> --connect -c id` → `uid=0(root)`。

---

## 10. ★ 最后一里：root 窗口 → Magisk 会话（2026-10-12 下午，round159）

**Steve 的口径**：不是单独点一下，而是**"一键流程"里面的后续**。所以没有新按钮——
app 那一次"运行"本身就把它串下去。

### 10.1 缺失的那一步，一条命令

`magisk-enable.sh` 结尾是 `runcon u:r:magisk:s0 $MT/magisk --post-fs-data`，
而 **dace 原厂策略里没有 `magisk` 域**（Magisk 由 boot 时 magiskinit 打补丁创建）。
补上它、且必须在窗口仍 permissive 时：

```
magiskpolicy --magisk --live
```

实测：补丁前 `runcon u:r:magisk:s0 /system/bin/true` → `Invalid argument` rc=1；**补丁后 rc=0**。
这与 2026-10-10 会话 Magisk 成功时的 shim 日志前两行一致。

### 10.2 代码落点

| 文件 | 作用 |
|---|---|
| `MagiskHandoff.kt`（新） | 交接的**唯一实现**。探测活通道 → 落脚本 → 一条通道命令完成 `(0)运行时 →(1)magiskpolicy --live →(2)enable →(3)管理器 su policy →(4)verdict` |
| `RootChannel.kt` | `execHome()`：返回**哪个 home** 答的（app 路由 = Shizuku work dir `/data/local/tmp`） |
| `ShizukuJailbreak.kt` | 交接挂在 **`onLog` 看到 `doors open`** 那一刻（`AtomicBoolean` 只烧一次）；软重启前 join |
| `ExploitService.kt` | `runHandoffViaChannel()` 收敛为调用它；闸门从 `ok`（payload 从不写 status）改为活通道 |
| `ShizukuUserService.kt` | `waitBounded()`：payload 在 doors 之后**不退出**，`waitFor()` 会永久阻塞 ⇒ 有界等待，避免 UserService 永久 busy |

### 10.3 三条硬约束（都可证伪、都踩过）

1. **APK 路径与管理器 uid 必须由 app 域解析**。交接在内核域 root 子进程里跑，
   那里 `cmd: Can't find service: package`（rc=20）⇒ 远端 `pm path` / `dumpsys package` **永远失败**。
   所以 `--apk <path>` 与 `<uid>` 都由 `PackageManager` 在 app 进程里取好再传。
2. **交接不能依赖 `runner.run()` 返回**。payload 打完 `exploit complete` 后仍长期存活
   （实测 3m39s，`wchan=nanosleep`）⇒ `proc.waitFor()` 不返回，写在它后面的交接是死代码。
3. **staging 要能覆写别人留下的同名文件**。`/data/local/tmp` 0777 但**非 sticky**，
   早先 adb push 的同名脚本属主是 `shell` ⇒ app 截断失败 `EACCES`。
   四级回退：canonical 名 → unlink 后重写 → 私有子目录 → 每次唯一名。

### 10.4 验收

`bash work/verify-onetap.sh`（或 `verify-onetap-retry.sh 3`）。一次点击之后，外部必须看到：

```
magiskd   u:r:magisk:s0        magisk -v → 30.7:MAGISK:R
su -c id  → uid=0(root) … context=u:r:magisk:s0
/debug_ramdisk/magisk ino == /product/bin/magisk ino
policies  uid=2000→Allow(2)   uid=<manager>→Allow(2)
```
**必须在重启之后观察**：`/debug_ramdisk` 与 magiskd 都是每 boot 的。
