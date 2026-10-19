# round159 — 会话级 Magisk 复现，并接进"一键"流程（2026-10-12）

> 目标（Steve）：让 magisk 在解锁后成为**一键流程里的后续步骤**，而不是单独一次点击。
> 结论：**做到了**。而且找到了上一次失败的确切原因——缺一条命令。

---

## 1. 根因：一句话

`magisk-enable.sh` 的结尾是 `runcon u:r:magisk:s0 $MT/magisk --post-fs-data`，
而 **`u:r:magisk:s0` 这个域在 dace 的原厂策略里根本不存在**——Magisk 是在 boot 时由
magiskinit 打补丁创建它的，本机从未 boot-integrated。

补上它只要一条命令，且必须在窗口仍 permissive 时执行：

```
magiskpolicy --magisk --live
```

**实测（2026-10-12，活通道上，非推测）**：

| | `runcon u:r:magisk:s0 /system/bin/true` |
|---|---|
| 补丁前 | `runcon: Could not set context to u:r:magisk:s0: Invalid argument` rc=1 |
| 补丁后 | rc=0 |

这与 2026-10-10 那次成功会话的 shim 日志完全一致——它的第一段就是：

```
[*] magisk-shim: applying live sepolicy patch: magiskpolicy --magisk --live
[*] magisk-shim: policy reloaded
[*] magisk-shim: daemon bring-up via magisk-enable.sh (verified recipe)
```

⇒ 2026-10-12 13:44 我**手工**跑 `dev-magisk-enable.sh` 失败，不是配方错，是**少跑了前一步**。

---

## 2. 会话级 Magisk 已复现（外部取证）

在 `/data/local/tmp/glh` 的活通道上执行 `(1) policy → (2) enable` 后：

```
magiskd:  8021 root magiskd  u:r:magisk:s0          (x2)
magisk -v: 30.7:MAGISK:R
magisk su -c id: uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
bare su:         uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
[layout] su inode: 12 (magisk) / 29 (su symlink)
[su] policies: uid=10089|policy=1|until=0 uid=2000|policy=2|until=0
magic mount inodes MATCH: /debug_ramdisk/magisk ino=12 == /product/bin/magisk ino=12
stub.apk: CONSUMED_ok
```

与 `MILESTONE-2026-10-10-session-magisk-3-via-dedup.md` 的验收项**逐条相同**。

---

## 3. 运行时的来源：用户的 Magisk APK（不是第二份拷贝）

`from_app.sh` 直接读**用户装的** `com.topjohnwu.magisk`（30.7, 30700）的 APK：

```
[*] apk=/data/app/~~hrMaovlmbk5URM8Wn5cQuQ==/com.topjohnwu.magisk-.../base.apk (11613864 bytes)
[*] apk version: 30.7 (30700)
[*] abi=armeabi-v7a
[*] magisk -c = 30.7:MAGISK:R (30700)   (apk says 30.7 ... 30700)
[*] env_check: missing=[] boot-only-missing=[] util_ver=MAGISK_VER='30.7' util_code=MAGISK_VER_CODE=30700
```

**一个必须记住的限制**：交接跑在 payload 的**内核域 root 子进程**里，而**那个上下文够不到
`package` binder 服务**：

```
cmd: Can't find service: package        (rc=20, u:r:kernel:s0)
```

⇒ 远端的 `pm path <pkg>` **永远失败**。所以 APK 路径必须由 **app 域**（`PackageManager` 可用）
解析好，再以 `--apk <path>` 传过去。这是 app 侧代码必须自己解析、不能交给脚本 `pm path` 的原因。

---

## 4. 接进"一键"流程（本轮代码改动）

**问题**：交接原本是 `ExploitService` 的私有方法 `runHandoffViaChannel()`。而
`ExploitService` 是 **app 域**入口，`RunActivity`/`MainActivity` 的 **shell 域（Shizuku）路线
根本不碰它**——也就是说：**唯一能到 doors 的那条路，从来没有做过 Magisk 交接**。

**改法**：

| 文件 | 改动 |
|---|---|
| `MagiskHandoff.kt`（新） | 交接的**唯一实现**。探测活通道（`id`，不是文件）→ 把 `magisk-enable.sh`/`from_app.sh` 落到通道 home → **一条**通道命令完成 `(0)运行时 → (1)magiskpolicy --live → (2)enable → (3)verdict`；结果写 `stage=magisk-up`/`result=已召唤 Magisk <ver>` |
| `RootChannel.kt` | 新增 `execHome()`：返回**是哪个 home**答的。交接必须把脚本放到那个 home（本机是 Shizuku 的 work dir `/data/local/tmp`，不是 app 的目录） |
| `ShizukuJailbreak.kt` | run 结束时，若 `rc==0` **或**日志里见过 `doors open` ⇒ 自动 `MagiskHandoff.run()`。**放在软重启之前**（软重启会重启 zygote、杀掉本进程，而通道从这里驱动） |
| `ExploitService.kt` | `runHandoffViaChannel()` 收敛为调用 `MagiskHandoff.run()`；闸门从 `ok`（status 文件，**payload 从不写**）改为 `ok \|\| rootedNow`（活通道） |

**没有加第二个按钮**：Steve 明确「不是单独点一下，而是在一键流程里面的后续」。

---

## 5. 判据（可证伪）

一次一键触发之后，外部（adb，非 app 自述）必须看到：

1. `ps -A -o NAME,LABEL | grep magiskd` → `magiskd u:r:magisk:s0`
2. `/debug_ramdisk/magisk -v` → `30.7:MAGISK:R`
3. `su -c id` → `uid=0(root) ... context=u:r:magisk:s0`
4. `/data/local/tmp/magisk-handoff.log` 里有 `policy_rc=0` 与 `enable_rc=0`

且**观察必须在重启之后**：`/debug_ramdisk` 与 magiskd 都是**每 boot** 的，
不重启就无法排除"看到的是上一轮留下的会话"。

脚本：`work/verify-onetap.sh`。

---

## 6. 仍未做

- **率未测**：一键流程端到端（含 Magisk）的成功率需要 n≥8 的独立干净启动。
  目前已知的失败源仍是原语①的两个（leaked task 假阳性 → `pi_lock` BRK；`BUG_ON(w->lock != lock)`）。
- Magisk 的 **Zygisk / 模块挂载对新进程生效**需要重启 zygote（`from_app.sh --zygote`），
  本轮未开。

---

## 7. ★ 一个把交接彻底堵死的坑：`runner.run()` 在 doors 之后**永不返回**

第一次一键验收（`appshot-f0-1012_144814`，14:48）结果：

```
[verdict] DOORS-OPEN  walk_won=3 second shot (fresh page) routed=1 (verified=1)
GL| [*] file channel: listener forked pid=19387
GL| [GLROOT] payload: doors open
GL| [+] root channel USABLE via the file channel (/data/local/tmp/.glreq -> .glout)
GL| [*] [T+44384ms] exploit complete          <-- 最后一行
```

- 通道**是活的**（设备上 `su -c id` → `uid=0 ... u:r:kernel:s0`，payload 进程 PPid=1 仍在）
- **但 app 侧一条交接日志都没有**，也**没有 `<b> payload exited code=`**（`ShizukuUserService.kt:192`）

⇒ 根因：payload 打完 `exploit complete` **不退出**（它 fork 出来的通道 listener 还在），
所以 `ShizukuUserService` 的 `proc.waitFor()` **永远不返回**，
`runner.run()` 之后的一切（包括我第一版写在它后面的交接）都是**死代码**。

**修法**：交接不再依赖 `run()` 的返回，而是**挂在 `onLog` 看到 `doors open` 那一刻**，
用 `AtomicBoolean` 保证只烧一次，落到本对象的协程作用域里跑；软重启前 `join()`（带超时）等它收尾。

> 这条同时也是 2026-10-12 13:16 / 12:57 那几发"到 doors 但接口是哑的"的解释之一——
> 那些发同样卡在这里。

---

## 8. ★★★ 一键流程端到端验收通过（2026-10-12 15:23，产物 mtime 15:18）

一次用户动作（app 的"运行"）→ 全链条自动完成：

```
GL| <s> root window open -- summoning the Magisk session
staged ghostlock/magisk-enable.sh -> /data/local/tmp/magisk-enable.sh (fallback #1)
staged ghostlock/from_app.sh     -> /data/local/tmp/magisk_from_app.sh (fallback #1)
handoff: home=/data/local/tmp pkg=com.topjohnwu.magisk uid=10096 apk=/data/app/.../base.apk
handoff: ok=true ver=30.7:MAGISK:R rc=0
```

**外部取证（adb，非 app 自述）**：

```
boot_id=d71b261c…   ro.boot.flash.locked=1   enforce=Permissive
magiskd   : 14436/14456/14472  root  magiskd  u:r:magisk:s0
magisk -v : 30.7:MAGISK:R
su -c id  : uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
magisk su : uid=0(root) ... context=u:r:magisk:s0
inodes    : /debug_ramdisk/magisk=12  /product/bin/magisk=12  /product/bin/su=10
policies  : uid=2000|policy=2(Allow)   uid=10096|policy=2(Allow, 管理器)
```
设备侧 transcript 里 `policy_rc=0` / `runcon_now=rc=0` / `enable_rc=0` / `stub.apk: CONSUMED_ok`。

**验收脚本**：`work/verify-onetap.sh`（重启清场 → 装机 → 一次触发 → 外部取证 → 可重试点检查）、
`work/verify-onetap-retry.sh N`（重试到中为止；miss 便宜，不走分配器旋钮）。

---

## 9. 三处需要纠正/补充的事实（都是实测）

### 9.1 payload 在 doors 之后**不退出**（不是"跑不完"，是"活着不动"）
实测（15:24）：app 路由 doors 打开后 3m39s，payload 进程仍在，
`state=S`、`wchan=__arm64_sys_nanosleep`、`PPID = ShizukuUserService 进程`。
⇒ `ShizukuUserService` 的 `proc.waitFor()` **永不返回**，`running` 标志永不释放
⇒ **此后每一次点击都被回 "a jailbreak is already running in this UserService"，直到重启**。

**修法**：`ShizukuUserService.waitBounded(proc, 120s, tailer)` —— 有上限地等；
超时且日志里已有终局 token（`doors open` / `exploit complete`，由 tailer 记录）则视为成功（rc=0），
否则 rc=1。不杀进程（通道 listener 是另一个 setsid 进程，且 payload 可能仍在收尾）。
理由写进代码注释：<=30s ksu-log 轮询 + 20s enforce 轮询，120s 远超正常收尾。

### 9.2 管理器（Magisk app）自己的 su policy 必须由 app 域提供
`magisk-enable.sh` 用 `dumpsys package com.topjohnwu.magisk` 取管理器 uid —— 那是
package-service 调用，**在内核域 root 里拿不到**（同 §3 的 `pm path`），实测 `[su] manager uid=` 为空。
⇒ 管理器自己被判 Deny(1)，Magisk app 本身用不了 root。
**修法**：app 域解析 uid（实测 10096）并交给交接，插入
`INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (<uid>,2,0,1,1)`。
实测落库：`uid=10096|policy=2|until=0`。

### 9.3 "通道是活的"必须用 `id` 验，不能用文件在不在
通道文件（`.glreq/.glout/.glstate/su`）**跨 run、跨重启都留着**，
`ls` 通过而监听者早死。交接的前置检查因此用 `RootChannel.execHome(ctx,"id")` +
`Exec.uid0`（正则 `\buid=0\b`，不是子串——`uid=1000` 会被子串匹配）。

---

## 10. ★ 二次回归与修法：**不要把"门开了"这件事押在日志管道上**

### 10.1 现象（`appshot-f0-1012_153947` 及其前两发）
- app 侧 logcat 里 payload 日志**停在 `mcast route won walk#2`**，
- 而 payload 自己的镜像 `/data/local/tmp/.ghostlock_native.log` 已经写到
  `[GLROOT] payload: doors open` + `exploit complete`；
- ⇒ 挂在 `onLog` 上的交接触发**从未点火**（没有 "root window open" 行）；
- ⇒ `waitBounded` 到 120s 超时（`payload exited code=1` 出现在 exec 后**正好 120s**）。

### 10.2 两个独立根因，都已修
1. **tailer 在前向读取时被截断卡死**（`ShizukuUserService.forward`）。
   payload（以及 app 自己的 run prologue）会以 `O_TRUNC` 重开日志文件；
   而 reader 只处理 `len > offset`，截断后 `len < offset` 就**永远静默不动**。
   修法：`if (len < offset) { offset = 0; partial = StringBuilder() }`。
2. **触发不能只有一个来源**。日志要经过 tailer → binder 回调，任何一环落后就丢事件。
   修法：加一个**看门狗**，每 5s 直接问通道
   `RootChannel.exec(ctx, "id", 2s)`，`uid=0` 即点火（`WATCHDOG_MS=15min`）。
   通道是地面真值；**已有的旧会话也会答，而那是正确的——它确实是一个活的 root 窗口**。
   同时把终局判据改成 `window = rc==0 || sawDoors || fired`。

### 10.3 判据纪律（这一轮又被自己坑了一次）
- 我第一版验收脚本读 `/data/local/tmp/magisk-handoff.log` 当"本次的 transcript"，
  但那个文件**跨重启残留**——15:42 那几发读到的其实是 15:23 那次的成功记录
  （`magiskd` pid 都是 14436/14456/14472，不可能跨重启存在）。
  脚本已改为**在触发前删除**该文件与 `.ghostlock_native.log` / `payload.log`。
- 同一类错误在本项目出现过多次：**产物 ≠ 证据**，必须把"这个产物是这一轮产生的"一起验掉。

---

## 11. ★★★ 最终验收（2026-10-12 16:22，构建 mtime 16:07）

`bash verify-onetap-retry.sh 5` → **attempt 2 ACCEPTED**。app 侧时序：

```
16:22:35.332  GL| <s> root window open -- summoning the Magisk session
16:22:35.711  GL| <b> payload exited code=0          <-- 有界等待"见 token 即放行"，不再等 120s
16:22:46.601  handoff: ok=true ver=30.7:MAGISK:R rc=0
                [magiskd] 13970 root magiskd u:r:magisk:s0
                [magiskd] -v=30.7:MAGISK:R
                [magiskd] stub.apk: CONSUMED_ok
                [stage --service] rc=0  [stage --boot-complete] rc=0
                [su] policies: 10089|1  10096|2  2000|2
################ magiskd UP after attempt 2 -- ACCEPTED ################
```

**最终外部取证（adb，当前 boot）**：

```
boot_id=3994aaff-…   ro.boot.flash.locked=1   ro.boot.verifiedbootstate=green   enforce=Permissive
magiskd : 13970 root magiskd u:r:magisk:s0
magisk -v: 30.7:MAGISK:R
su -c id : uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
magisk su: uid=0(root) ... context=u:r:magisk:s0
inodes   : /debug_ramdisk/magisk=12  /product/bin/magisk=12  /product/bin/su=10     (MATCH)
policies : uid=10089|1   uid=2000|2 (Allow)   uid=10096|2 (Allow, Magisk 管理器)
```

**attempt 1 是一次真实 miss**（`walk_won=1`、`timeout`、无 doors）——原语①的回收抽签，
与交接逻辑无关；5 发里 1 中，与既有的 AFU 率量级一致。

**结论**：一次用户动作（app 的"运行"）即可从 AFU 走到**可用的会话级 Magisk**，
BL 全程锁定；中间没有第二次点击。
