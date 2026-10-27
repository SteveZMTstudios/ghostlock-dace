# 项目交接 / 复原说明 — 2026-10-26 00:45

> **给接下来接手的人（或三个月后的 Steve）**：这份文件是“复原这个项目”的唯一入口。
> 它写于 2026-10-26 00:45，之前一整天的实验记录见 `.workbuddy/memory/2026-10-25.md`。

---

## 1. 一句话状态

TicWatch Pro 5（`dace`，BL 锁定，5.15.144，纯 32 位用户空间 + arm64 内核）的
**会话级 Magisk 一键 root**：payload 侧**已经能走通整条链并拿到 root**（见 §3 证据），
但**当前设备条件下 8/8 发崩在 `rt_mutex_adjust_prio_chain+0x1b0`**，
且 **app 侧的 Magisk 交接（最后一 Mile）不可靠**——这是目前唯一的未修缺陷。

---

## 2. 复原所需的三样东西（都在 git 里）

| 东西 | 位置 | 说明 |
|---|---|---|
| **已证明的二进制** | `work/gl268`（`cc06729b…`，2,487,392 B） | shizuku 域唯一验证到 `u:r:magisk:s0` 的那一份 |
| **当前候选二进制** | `work/gl276`（`8f1243d5…`，2,488,104 B） | = 0001–0014 + 0017 + 0018 + 0025 |
| **构建入口** | `bash work/build_payload.sh <name>` | 基线 `work/GL226-PROVENANCE/`（只读），补丁在 `work/PATCHES/` |

**构建判据（唯一可信的）**：`llvm-nm -S <bin> | grep -w run_exploit`
- gl268 = `0x5978`；gl276 = `0x597c`。
- **`run_exploit()` 体内加任何代码都会动这个尺寸，而 route 几何硬编码在它的帧上** ⇒ 一动就可能全线崩。
  要复现 gl268：把 `PATCHES/0017|0018|0025` 移进 `PATCHES/DISABLED-*/`。

**配方**：`work/GhostLockApp/app/src/main/assets/ghostlock/recipe.env`（29 键）。
关键键：`GHOSTLOCK_CORE=3`（承重）、`GHOSTLOCK_OWNER_POOL=1`、`GHOSTLOCK_MCAST_ATTEMPTS=3`、
`GHOSTLOCK_MAX_ATTEMPTS=5`、`GHOSTLOCK_WITNESS_GATE=1`、`GHOSTLOCK_SETTLE_MAXMS=180000`。
**app 只认 `runner_env` 的第一个键**，所以临时覆盖一次只能给一个键。

---

## 3. 已经证明成立的事实（都有日志/哈希）

1. **整条链能走通并拿到 root**：`work/ARCHIVE/s30-2026-10-25_1611-root/`
   （16:11 一发，`su -c id` = `uid=0(root) … context=u:r:magisk:s0`，`magiskd=1`，无 panic）。
2. **W2 落地可被独立见证**：20:33 那发 `payload creds normalised to uid=0 gid=0`、
   `real_cred store verified: child real_cred uid 2000 -> 0`（×2）、`W2 witness: beacon lead_uid=0`。
   ⇒ 不再依赖 route 的自述。
3. **`+0x1b0` 不是今天改动引入的**：回退到与 gl268 **逐字节相同**的二进制后照样崩
   （`cmp` 通过，设备上 APK 内 .so 哈希核对过）。
4. **boot 分区可被内核级冻结**：`blockdev --setro` 在本机 `rc=0`、读不受影响、`--setrw` 可恢复
   （防 Magisk Install 写 boot；但 `from_app.sh` 里 `GHOSTLOCK_MAGISK_PROTECT_BOOT` 的执行链没端到端验证）。

---

## 4. 未解决的三件事（按优先级，都别重新发明）

1. **app 侧交接触发器**（最高优先级，纯 app 代码）：
   `ShizukuJailbreak.kt:320-329` 自己记着这个 failure mode——它读 payload 日志的 tailer 会在
   payload 截断文件时**静默卡死**，于是 `doors open` 触发器永不触发。20:33 与今晚全部失败都出自这里。
   **修法**：把触发改成“直接问通道要 `id`”（`RootChannel.exec(ctx,"id",…)` 返回 uid=0 即触发），
   不读日志。**不要把交接搬进 payload 主流程**——今晚试过，见 §5。
2. **`+0x1b0` 的第二个子类**：`x27` 是**垃圾值**（对齐错 FSC=0x21），不是 0。
   `x27=0` 那一类已由补丁 0018 修掉（10-24 记录：gl273 `--w1-only` 五发零崩溃）；
   今晚 8 发崩的都是垃圾值那一类，**未修**。
3. **落地率**：今晚 6 发可测的 settle 全部 `after 180000ms, 36 samples [CAP -- never found a quiet]`。
   **下一步命令**（不碰代码）：
   ```
   POSTBOOT_WAIT=600 bash work/hot.sh mcast-quiet-1
   ```
   依据：settle 在 180 s 里一次都没 quiet ⇒ 开机后 6 分钟机器仍在忙，而我们自己是噪声源之一
   （hot.sh 每 5 s 全量 `logcat -b all -d`、Shizuku manager 在跑、app tailer 在轮询）。

---

## 5. 今晚踩过的坑（照抄，别再踩）

- **不要用 `| tail` 截断 `hot.sh` 的输出**——它自己的 `RESULT=` 和 40 行摘要会被吃掉。
- **不要包自己的 `adb reboot`**——`hot.sh` 自己会做 clean boot，会重启两次。
- **payload 的 survivable log 是跨发追加的**：读数必须按最后一个 `exploit start` 切段
  （今晚我因此把上一发的 settle 当成本发的，差点得出错误结论）。
- **`run_exploit()` 体内不要加代码**：帧尺寸一变，route 几何就错（见 §2 判据）。
- **route 窗口内不要有文件 syscall**：beacon 线程就是因为这个被关掉的（`main.c:2110-2116`）。
  把交接做成 main() 里的 watcher 线程也不行——它每秒 `access()` 一样在窗口里。
- **`hot.sh` 的安装守卫只认真错误**（`Failure`/`INSTALL_FAILED`），
  不要用 `tail -2 | grep Success`（今晚它挡掉过一发合法的）。
- **`hot.sh` 装 release APK**，且装完会 pull 设备上的 APK 比对其内 .so 哈希；
  `HOT_APK=debug` 可切回 debug 包（5-0 那几发用的是 debug 包，但该变量已被数据排除，见 §6）。

---

## 6. 已被数据排除的假设（别再提）

| 假设 | 反证 |
|---|---|
| `attempts=3` 是崩溃主因 | `GHOSTLOCK_MCAST_ATTEMPTS=1` 生效（日志 `attempts=1`）照样崩 |
| owner 选择（池 vs init_task） | 0025 强制的 init_task 被后续建池覆盖；`OWNER_POOL=0` 只换了 slot2，仍崩 |
| debug / release app 包是变量 | 同一 app 同一 payload：20:33 满分一发、23:09 崩一发 |
| settle 是否 CAP 决定成败 | **未证实**（我本想用 20:33 佐证，复核失败，见 §5 第三条） |

---

## 7. 怎么打（复原后第一天就该这么跑）

```bash
# 单发（正规入口，它自己等 boot/解锁/起 shizuku/点火/判定/拉日志）
bash work/hot.sh <tag>
POSTBOOT_WAIT=600 bash work/hot.sh <tag>          # 想先让机器静下来

# 连发（1 负继续，2 负停手回滚——项目自己的纪律）
bash work/batch.sh "<GHOSTLOCK_KEY=VALUE>" <tag> 3
bash work/batch.sh - <tag> 3                        # 不加覆盖，纯基线

# 验收判据（唯一算数的）
adb shell "su -c id"        # 期望 uid=0(root) … context=u:r:magisk:s0
adb shell "ps -A | grep -c magiskd"   # 期望 1
ls /sys/fs/pstore/          # 期望没有新增 ramoops（崩过就会有）
```

**设备当前状态**：`enforce=1`、`u:r:shell:s0`、无 magiskd、无 payload 进程；
装的 APK 内 payload = `work/gl276`（`8f1243d5`）。要回到“已证明”状态就把 gl268 装回去
（`cp work/gl268 work/GhostLockApp/app/src/main/jniLibs/armeabi-v7a/libghostlock64.so`
→ `cd work/GhostLockApp && ./gradlew assembleRelease` → `adb install -r -d`）。

---

## 8. 交接时我留下的东西

- `work/ARCHIVE/s30-2026-10-25_1611-root/` —— 唯一一次完整成功的存档（MANIFEST + APK + 配方 + 日志 + 哈希）。
- `work/ledger.sh` / `work/SHOT-LEDGER.tsv` —— 把历史日志整理成表（含 boot_ms/settle/witness/结果）。
- `work/ui-best3.sh` —— UI 三局脚本（注意：`input tap` 不可靠，手表的 AutoResume 会把 app 挪到后台）。
- `.workbuddy/memory/2026-10-25.md` —— 今天的完整时间线，含每一次失败的归因。
- `work/hot.sh` / `work/batch.sh` —— 正规试跑与连跑入口（今天修过三处，见 §5）。

---

## 9. 01:00 之后新增的两条实测（补在最后，最有用）

### 9.1 点火时机：`POSTBOOT_WAIT=300` 让崩溃消失（1/1）

| 批次 | boot_ms | 结局 |
|---|---|---|
| 今晚前 9 发（`POSTBOOT_WAIT` 默认 180 → boot_ms≈280 s） | ≈280 s | **9/9 `PANIC_REBOOT`** |
| `POSTBOOT_WAIT=300`（boot_ms≈400 s，落进 5-0 的 399–491 s 区间） | ≈400 s | **链走完、`exploit complete`、不崩** |

⇒ **把 `POSTBOOT_WAIT=300`（或更大）当作默认**。5-0 五发的 `boot_ms` 全在 399–491 s，
今晚崩的那 9 发全在 ≈280 s。这是唯一一条既能解释崩溃、又已被单发验证的变量。

### 9.2 交接仍然 0/11，但已经排掉一个嫌疑

- `WATCHDOG_MS = 900_000L`（15 分钟）⇒ **不是 watchdog 窗口太短**（一次跑约 250–300 s）。
- 那个 watchdog 一旦真的问到通道，会打印 `<s> channel answers uid=0 (asked directly, not read from the log)`；
  今天 11 发**一次都没出现** ⇒ `RootChannel.exec(ctx,"id")` 在 app 侧一直没答上来。
- 但 16:11 那发 `magiskd=1` ⇒ 交接**确实成功过一次**，所以不是硬权限拦截，是间歇性失败。
- 下一步（按性价比）：① 跑的时候把 `MainActivity` 放在前台（16:11 与 20:33 的差别之一）；
  ② 查 `RootChannel.exec` 在 `untrusted_app` 域下写 `/data/local/tmp/.glreq` 是否被挡（`/data/local/tmp` 通常 0771 root:shell）；
  ③ 实在不行就退回“app 直接用 `Runtime.exec("su -c …")`”，因为到那时 `su` 已经存在。

**屏幕显示 `exit`** 的解释：payload 正常退出后 restore agent 脚本最后一行是 `exit`，app 把它当最新状态显示。
**`exit` = 跑完了；`PANIC_REBOOT` = 崩了。** 两者不要混。

### 9.3 ★★★ 交接 0/11 的根因（01:06 定位，两行代码）

**症状**：屏幕上只显示到 `settle` 几行；`doors open` 之后什么都没有；`magiskd=0`。

**根因**：shizuku 路给 payload 的 env 里**没有 `GHOSTLOCK_STATUS_FILE`**。

证据链：
1. `recipe.env:296-297` 那两行是**被注释掉的**：
   `# GHOSTLOCK_STATUS_FILE = <HOME>/jailbreak/status`
   `# GHOSTLOCK_PAYLOAD_LOG = <HOME>/jailbreak/payload.log`
2. 只有 app 域那条路会设它：`ExploitService.kt:599`
   `m["GHOSTLOCK_STATUS_FILE"] = homePath(ctx, "jailbreak/status").absolutePath`
3. shizuku 路走的是 `ShizukuUserService`，它只补 8 个键（HOME/TMPDIR/…），**不含状态文件**，
   而它自己的日志里就写着这句（`:182-185`）：
   > GHOSTLOCK_STATUS_FILE / GHOSTLOCK_PAYLOAD_LOG, the blob never carried them,
   > and the only symptom was an absent file
4. 于是 `Jailbreak.stage(ctx)` 永远读不到 `stage=rooted`
   ⇒ `fireHandoff()` 的唯一另一个触发器退化成“读日志的 tailer”
   ⇒ tailer 在 payload 截断文件时静默卡死（`:320-329`）⇒ **交接永不触发**。
   **屏幕只显示 settle** 是同一个 bug 的另一面：UI 也只能从那条 tailer 拿日志。

**修法（2 行，不动 payload、不动 recipe）**：
在 `shizuku/ShizukuUserService.kt` 补 env 的那一段（现在在 142-155 行，和
`GHOSTLOCK_HOME`/`HOME`/`TMPDIR` 一起）加：
```kotlin
env["GHOSTLOCK_STATUS_FILE"] = File(wd, "jailbreak/status").absolutePath
env["GHOSTLOCK_PAYLOAD_LOG"] = File(wd, "jailbreak/payload.log").absolutePath
```
并把 `wd` 换成 **app 自己的私有目录**（`ExploitService.statusFile(ctx).parentFile`），
而不是 `/data/local/tmp` —— payload 是 root，能写进去；app 能读自己的目录；
**这条链完全绕开 tailer 和 SELinux 的 `shell_data_file`**。

**验收**：屏幕应出现 `stage=rooted` 之后的阶段；日志出现
`<s> channel answers uid=0` 或 `<s> magisk handoff ok=true`；`magiskd=1`；`su -c id` = `u:r:magisk:s0`。

### 9.4 ★★★★ 01:20 发现：payload 是被 app 的 idle 看门狗掐死的，不是崩

```
01:20:04 W/GhostLockSvc: no payload output for 180s -- releasing the service
01:20:04 I/GhostLockSvc: releasing the service (exit=null, terminal token seen=false)
01:20:04 I/GhostLock: <b> payload exited code=1
```
同一时刻 payload 自己：`[T+36327ms] heap spray start` / `[spray] … ready`。

⇒ **`ShizukuUserService.waitBounded(idleMs = 180_000)` 在 tailer 停读 180 s 后释放了 service
并收掉进程**，而 payload 当时正活在 spray 阶段（settle 180 s + 链内 36 s ≈ 216 s）。
`idleMs` 比“settle + 链首段”还短 ⇒ **只要 tailer 卡一次，健康的一发必被掐死**。

**三个症状同一个因**（tailer 从 settle 之后停读）：
1. 屏幕上只有 settle；2. `exited=1`；3. 交接/`magiskd` 根本没机会发生。

**必须改的两处**（app 代码，按序）：
1. **tailer 不要持有流**：每轮重新打开并按整文件读（或记住 inode+size，发现被截断就从 0 重读）。
   payload 每发都会 `logFile.writeText("")` 截断，持流式的 tailer 必然卡死。
2. **`waitBounded` 的 idle 判据不要只看“有没有新行”**：它把“读不到”等同“跑死了”。
   最低限度：`idleMs` 必须 > settle_max(180 s) + 链首段(≈60 s)，即 **≥ 300 s**；
   更好的做法是用 payload 的状态文件（`GHOSTLOCK_STATUS_FILE`，§9.3 已接线）判定存活。

### 9.5 ★★★ 01:36 更正：W2b 只走了 1 次（`routed=1`），崩的是**第二发**的 walk#4

原始日志（`work/rn-native-0129.log` 末段，第 70 行起）：

```
[*] W2b repair routed=1                       <- W2b 真的点火了，只 1 次
[-] child uid after W2b: no answer within 3s  <- 校验器问不出话（见下），不是 miss
[spray] geometry slab_order=2 ...             <- 第二发开始
witness[W2: real_cred]: page ... slab=1 buddy=0 chead=1 -> MISS(slab)
  -> REFUSING to ignite (retry_write_stage will respray)
[spray] geometry ...                          <- 重喷
witness: page ... slab=0 ... -> HIT            <- 这次是对的页
mcast route enter walk#4 ... success=0         <- 走进去了，没回来 -> +0x1b0
```

**两条更正**：
1. **W2b 不是 15 次盲试**：它这次只走 1 次就 `routed=1`。之前“15 次烧完导致崩”的推断**作废**。
   （15 那个预算仍然值得砍，但它不是本次崩点。）
2. **`child uid after W2b: no answer within 3s` 是结构性的假失败**：child 一旦被 root 就不再服务
   command pipe（记忆 10-03 已记录），所以这个 3 秒 pipe 探测**永远拿不到 post-W2/W2b 的答案**。
   要看 W2b 成败，只能用 `routed=` 或回读 `init_cred+8`，**不能用这个探测**。

**本次真实崩点**：第二发拿到 `HIT` 之后，`walk#4` 仍然 `success=0` —— 即
**页选对了，但这条锁的 walk 没走完**。第一张页 `MISS(slab)`（页落在 slab 里，不是我们的 frag）
只是被 witness 正确拒掉、触发重喷，不是崩因。

⇒ 下一步的重点回到 **`walk#4 为什么 success=0`**（锁一次性 / owner 已被消费），
而不是 W2b 的重试预算。

### 9.6 !!!! 01:38 更正：`gl275` / `gl276` 的构建其实是**失败**的，它们不是我以为的那套补丁

```
build-gl275.log: FATAL: patch did not apply: …/0017-mcast-latency-instrument.patch
build-gl276.log: FATAL: patch did not apply: …/0017-mcast-latency-instrument.patch
```

⇒ **0017 无法应用在「0001-0014 之上」**（它依赖 0015/0016，而那两个在 `DISABLED-2026-10-25/`）。
所以 23:31（gl275）和 23:42（gl276）那两发**测的二进制并不是"0017+0018+0025"那套**——
`work/gl275`(`1cac8eb5`)、`work/gl276`(`8f1243d5`) 这两个文件确实存在且被装进过 APK，
但**它们的补丁来源没有证据**。§2 里"gl276 = 0001-0014 + 0017 + 0018 + 0025"这句**作废**。

**仍然可信的只有两份**：
- `work/gl268`（`cc06729b`）= **与 `work/ARCHIVE/s30-…` 里那份逐字节相同**，有 `cmp` 与设备哈希双证；
- `work/gl272` = 重建后与 gl268 逐字节相同（`cmp` 通过），证明"只上 0001-0014"是可复现的。

**要测 0017/0018/0025，先得把 0015/0016 一起放回 `PATCHES/`**（因为 0017 依赖它们），
然后重建、用 `llvm-nm -S | grep run_exploit` 记尺寸、再装。**不要再拿 gl275/gl276 当基线。**

## 10. 最后一 Mile 搬到 service（2026-10-26 11:3x，提交 `cacd8ba`）

**为什么搬**：触发原先只活在 app 进程里。实测两发（同一命令、同一 APK）：
02:16 成功（`magisk-handoff.log` 02:20 被写），11:2x 失败（三个通道文件全停在 02:23，
`magisk-handoff.log` 也没动）——而 payload 已经打印 `exploit complete` + `root channel USABLE`。
⇒ **不是交接执行失败，是触发根本没发生**：app 进程在那个时间点不在。

**搬到哪**：`ShizukuUserService` —— 它是 payload 的父进程，整场都在，uid 2000，
而且它本来就在读 payload 的 stdout。

三处改动：
1. `MagiskHandoff.runFromService(homePath, apk, managerUid)`：不需要 Context 的入口，
   用 `RootChannel.execIn` 发同一条 bring-up 命令；**并且第一次在 `magiskpolicy --live` +
   `magisk-enable.sh` 之后做 `setenforce 1`**（即"交接后还原 SELinux"，之前从来没人做，
   因为 payload 自带的 restore agent 跑在通道建立之前就放弃了）。
2. `ShizukuUserService.runJailbreak`：起一个 `ghostlock-handoff` 线程，每 2 s 读一次日志，
   看到 `doors open` / `root channel USABLE` 就调 `runFromService`（只调一次）。
3. `ShizukuJailbreak`：把 `magisk-enable.sh` + `from_app.sh` stage 到 work dir，
   并通过 env 传 `GHOSTLOCK_MANAGER_APK` / `GHOSTLOCK_MANAGER_UID`
   （这两个是唯一必须由 PackageManager 解析的事实）。

**状态**：代码已提交并装进设备（APK 3,407,483 B，payload 仍是 `cc06729b`）；
**但截至 11:40 还没有一发走到 `doors open`**（11:36 那发在点火瞬间把设备带下去了），
所以这条新路径**尚未被验证**。验收判据：`magisk-handoff.log` 出现
`== svc handoff` 行 + `enforce_after=Enforcing` + `magiskd=1` + `su -c id` = `u:r:magisk:s0`。

## 11. 救援通道（debugsu）：Steve 2026-10-26 17:58 提出，**尚未实现**

### 为什么需要
Magisk 交接是今天最不稳的一环（也是 app 侧唯一还会失败的一环）。交接失败时，
我们凿出来的那条 root shell **必须还在**——否则"意外没给 Magisk"就等于一无所有。
**注意不能靠 Magisk 自己授权（循环依赖），也不能假定 Magisk 一直在（可能中途被卸载）。**

### 实测：今天没有救援通道
payload 退出后往 `.glreq` 写请求，`.glstate` 仍是旧 nonce、`.glout` 为空 ⇒ listener 已死。

### 销毁点（已定位）
`main.c` 的 `init_runtime_paths()` **会 purge 掉 `.gllive/.glpid/glroot.sock` —— 也就是通道本身**
（该函数自己的注释在 `:6180` 附近写明这一点）。所以通道不是"自己退出"，是被清理掉的。

### 设计（补丁 0032，待实现）
1. 新增 env `GHOSTLOCK_RESCUE=1`（由 UI 开关控制，默认开）：
   - listener 里 `prctl(PR_SET_PDEATHSIG, 0)`、`signal(SIGHUP/SIGTERM, SIG_IGN)`；
   - rescue 开启时**不 unlink** `.gllive/.glpid/glroot.sock`；
   - 空闲 30 min 后自行退出并 purge（避免永久留后门）。
2. 附带 `debugsu` 包装脚本（asset）：`debugsu <cmd>` = 写 `.glreq` / 轮询 `.glstate` / 打 `.glout`，
   让 shell 或 app 都能一句话用到这条 root 通道。
3. **验收**：跑完一发（payload 已退出）→ `debugsu id` 应回 `u:r:magisk:s0`；
   再 `magisk --remove-modules` 或手动停 magiskd 后重复一次，仍应成功 ⇒ 证明它不依赖 Magisk。

### 落地时必须先做的检查
`run_exploit` 的函数尺寸必须保持不变（`llvm-nm -S work/gl<NAME> | grep -w run_exploit`，
今天证明只要你在这个函数里加一行，route 就整片崩）。本补丁应只改 listener 与清理路径，不碰它。

### 11.1 Steve 的定案（2026-10-26 18:05）——按这个实现，别自创

| 项 | 规格 |
|---|---|
| UI 开关 | **"拆掉 root 通道（省后台）"**，**默认开 = 拆**；关掉才留 |
| env | 与开关对应（建议 `GHOSTLOCK_CHANNEL_TEARDOWN=1/0`，默认 1） |
| 保留时的入口 | `debug_su`，或 `/data/local/tmp/debug_su` |
| 能力限制 | **只有 root + `-c`**：不接受切用户/切组（无 `-u/-g/-s`，无 `user` 位置参数） |
| 自毁 | 会话里执行 `debug_su drop` ⇒ 销毁这条管道（kill listener + unlink 通道文件 + 删 `su`/`debug_su`） |
| 拆除点 | `main.c` 的 `gl_purge_artifacts()`（`:2580` 起），文件表 `su / glroot.info / glroot.sock / gl / .glreq / .glout / .glstate / .gllive / .glpid` |
| listener 存活 | `prctl(PR_SET_PDEATHSIG, 0)`；`signal(SIGHUP/SIGTERM, SIG_IGN)`；空闲 30 min 自退 |

**注意**：payload 已经会落一个 `$HOME/su` 垫片（同一张表里），rescue 模式要**保留它**——
`debug_su -c '<cmd>'` 可以直接转发给它；`debug_su drop` 才是新逻辑。

**实现约束**（今天用血换的）：只改 `gl_purge_artifacts` / listener / 新增脚本，
**不要碰 `run_exploit`**；建完先 `llvm-nm -S | grep -w run_exploit` 核对尺寸。

### 11.2 实测：rescue 分支跑了，但 listener 仍被 `kill -9`（2026-10-26 18:44）

**成功的部分**（都已验证）：
- `GHOSTLOCK_CHANNEL_TEARDOWN=0` 真的送到了 payload —— 日志出现
  `[*] file channel: rescue mode -- outliving this run (30 min cap); debug_su is the way in`；
- 通道文件活过了整场：`.gllive` / `.glstate` 在 payload 退出后仍在（18:44）；
- `debug_su` 已由 app stage 到 `/data/local/tmp/debug_su`（1933 B）；
- `debug_su -u 0 id` 被正确拒绝（只认 `-c` 与 `drop`）。

**失败的部分**：`debug_su -c id` → `no answer in 12 s`；`.glstate` 冻在 18:44；
`ps` 里出现 `[libghostlock64.]`（僵尸）。

**根因（精确到行）**：`main.c:1465`，payload 生成的 root 脚本里：
```sh
(sleep 8; kill -9 $LPID 2>/dev/null) &
```
**8 秒后 SIGKILL 掉 listener**。SIGKILL 不可屏蔽 ⇒ 之前的 `PDEATHSIG` / `SIGHUP` / `SIGTERM` 处理对它无效。

**修法**：这一句要受 `GHOSTLOCK_CHANNEL_TEARDOWN` 控制 —— teardown=1（默认）照旧 8 秒后杀；
teardown=0 时**不杀**（改由 listener 自己的 30 min `alarm()` 收尾，`debug_su drop` 也能提前收）。
该字符串在 `write_root_script()` 里，**不在 `run_exploit` 内**，但仍须重建后核对
`llvm-nm -S | grep -w run_exploit` 是否仍为 `0x5978`。

**顺带记下另一个真 bug（已修）**：`--es runner_env` 在 shizuku 路**从来没被应用**
（`runnerEnvOverrides()` 只被 app 域的 `runnerEnv()` 用）。已在 `ShizukuJailbreak` 里补上，
顺序放在偏好之后（per-run 覆盖必须赢）。这一条也解释了今晚若干次"覆盖没生效"的困惑。

## 12. 基线产物 vs 源码：仓库已回不到 7-0 那份（2026-10-27 01:0x）

### 问题
无法用任何 git 提交复现 s33（02:16）成功那发所用的 app 二进制。

### 证据（都可机械复核）
1. **R8 输出是确定性的**：同一份源码两次 `clean assembleRelease` → `classes.dex` 都是
   `6aa37e1ec3ea`。所以 dex 哈希**可以**当 app 层的身份判据。
2. s33 存档的 dex = `790142f05ef0`；当前源码（`f1d62d1` + runner_env 一行）构建 = `6aa37e1e` ⇒ **不同**。
3. 试过 `97817bd`、`37980d5`，以及 clean 构建，都得不到 `790142f0`。
4. **字符串常量层面两者一致**：`GHOSTLOCK_STATUS_FILE`=1、`KEEP_PERMISSIVE`=1、`SETTLE`=6。
   标识符（`suExec`/`channelTeardown`/`runnerEnvOverrides`）在 release dex 里被 R8 改名，计数恒为 0，**不能**作判据。
5. **payload `.so` 全部一致**：`cc06729bc47f195a`（= gl268）⇒ PoC 二进制确实是同一个，差异只在 app 层。

### 结论
s33 是用**未提交的工作树**构建的，那部分 app 代码从未进 git。
⇒ 任何"回到某个提交 = 回到基线"的说法都不成立（今晚我据此改了好几轮，全部无效）。

### 可复现的基线 = 产物本身
`work/ARCHIVE/s33-2026-10-26_0216-plain/app-release.apk`（dex `790142f0`，payload `cc06729b`），
**四次验证**：02:16、16:53（s34）、17:08（s35）、**01:06（base2，40 秒）**。

### 当前源码相对基线多出来的东西（= "不一致"的全部）
| 提交 | 内容 |
|---|---|
| `68adea8` | `suExec`；软重启走 `su`；boot 冻结（step 2b）；`setenforce 1`（step 2c） |
| `f1d62d1` | `ok = magiskd>=1 && suOk`（判据收紧） |
| `ed793fb`→回退 | 救援通道（已撤） |

这些都在 `doors open` **之后**执行，属于 bring-up 命令里的额外步骤。

### 一个反常但重要的观测
`base2`（基线产物）从点火到 `RESULT=MAGISK` 只用 **40 秒** ⇒ settle 那 3 分钟**不是必付**的，
机器安静时它会立刻放行。所以"settle 打满 7/12"是那批运行的状态，不是它的固有行为。

### 12.1 ⚠ 更正（2026-10-27 10:35，开包比对后）：源码没丢，是本节的推论错了

按 Steve 指示把 s33 的 APK 解开与 `5f0fbff`（s33 的存档提交）重建结果逐项比对：

| 检验 | 结果 |
|---|---|
| s33 字符串集合 vs `5f0fbff` 构建 | **`comm -23` 为空**；反向多出 347 条，全是 `Landroid/app/Activity;` 类类型描述符 |
| R8 确定性（同树两次 clean build） | 两次均 `1318a582` ⇒ 确定性成立 |
| `5f0fbff` 重建 vs s33 | `1318a582` ≠ `790142f0` |
| 把 `gl268` 放回 `jniLibs/` 再建（payload 本靠此进包） | dex 仍 `1318a582`，payload 为 `cc06729b` ⇒ 与 payload 无关 |
| s33 → HEAD 的 app 层全部差异 | 5 文件 **+96/−4**（`JailbreakUi` suExec / `MagiskHandoff` setenforce+判据 / `MainActivity` 软重启 / `ShizukuJailbreak` +1 行 / `debug_su`） |

**结论**：s33 不含任何本仓库没有的行为（子集关系是硬证据）；对不上的只有 R8 少保留的
347 个类型描述符 ⇒ 当时的**依赖/类路径解析**与现在不同，**不是"未提交的源码"**。
因此 **dex 哈希不能当"哪份源码"的判据**——本节原先正是从"哈希不匹配"跳到"源码丢失"。

**新的可复现基线（源码级）= 提交 `5f0fbff`**；发货仍用存档 APK（byte-identity 未复现）。

### 待办
把 s36 的三项能力（SELinux 复位 / boot 只读 / 判据收紧）改成**基线产物之上的可选补丁**，
每项单独测落地率——因为每一项都在 `doors open` 之后增加了实际动作。

## 13. 今日研究存档（2026-10-27 01:2x，收工版）

### 一句话现状
PoC 可用（**10 中 / 39 发 = 26%**，全天同一启动条件），但**仓库已无法复现产生成功的二进制**；
可发货的基线是**存档产物** `s33`。

### 可验证的结论（每条都有机械判据）
| # | 结论 | 判据 |
|---|---|---|
| 1 | payload 二进制全天未变 | 所有存档 + 当前构建的 `.so` = `cc06729bc47f195a`（= gl268） |
| 2 | app 源码 ≠ 基线 | R8 确定性（两次 clean build 均为 `6aa37e1e`）而 s33 dex = `790142f0` |
| 3 | 基线产物仍可用 | 装 s33 APK → `RESULT=MAGISK`（01:06，40 秒），累计 4 次成功 |
| 4 | settle 不是必付成本 | 中位 178 s，7/12 打满 CAP；但 4 次成功的全部是打满 CAP 后照样中，base2 只用 40 秒 |
| 5 | 空置时长不影响结果 | 39 发的 boot→fire 都在 4m25s–4m46s，成功/失败中位数同为 5m，交替出现 |

**追加（01:26）**：`idle1` 静置 **900 s** 后点火 → `RESULT=PANIC_REBOOT after 40s`。
空置时长假设**已否**；`base2` 的 40 秒成功是方差。收工统计 **10 中 / 40 发 = 25%**。
| 6 | 救援通道**无证据** | 4 种形态 0/8 中；撤掉后 1/1 中——但 A/B 被"逐行 logcat"与"stage 写文件"污染，结论不可用 |
| 7 | settle 关掉不提升成功率 | nosettle 1/3 |

### 当前设备状态（收工时）
- 装的是 **s33 基线 APK**（dex `790142f0`）
- `PATCHES/` = 0001–0014；`0032-rescue-channel.patch` 在 `PATCHES/DISABLED-2026-10-25/`
- 设备**已关机**，电脑待 Steve 关闭

### 明早接手顺序
1. 读本文件 §12（基线不一致的完整证据）+ §13
2. **不要**再从 git 找基线——用 `work/ARCHIVE/s33-2026-10-26_0216-plain/app-release.apk`
3. 若要把 s36 的三项能力（SELinux 复位 / boot 只读 / 判据收紧）拿回来，
   一次只加一项，**每项至少 3 发**再下结论（今天所有单发结论全部被推翻）
4. 26% 是本机当下的固有成功率，任何"提升成功率"的说法都必须以 ≥10 发对比为基础

## 14. 收工前的对照实验（2026-10-27 02:2x）

### 同一时间窗内的 A/B（各 3–5 发，逐发记录）

| 产物 | 组成 | 结果 | 成功率 |
|---|---|---|---|
| **s33**（`790142f0`） | 基线，**无**三项能力 | PANIC / **MAGISK 40s** / **MAGISK 45s**（+ 01:06 **MAGISK**、01:26 PANIC） | **3/5 = 60%** |
| **s37**（`6aa37e1e`） | 基线 + boot 冻结 + `setenforce 1` + 软重启走 `su` + `runner_env` 转发 | PANIC / PANIC / **MAGISK 50s** | **1/3 = 33%** |

两次成功的 s33 都是 **40–45 秒**完成；s37 唯一成功是 50 秒。

### 结论（按样本能支持的范围）
- 今晚这个窗口里，**s33 > s37**；三项能力没有带来收益，反而在这个小样本里更差。
- n 太小，不能断言"三项能力有害"——只能说**没有证据支持它们，且有微弱反向证据**。
- 因此**发货产物定为 s33**（`work/ARCHIVE/s33-2026-10-26_0216-plain/app-release.apk`），
  s37 留档（`work/ARCHIVE/s37-2026-10-27_three-features/`）供后续单独测。

### 全天汇总（40+ 发）
| 小时 | 结果 |
|---|---|
| 17:00–20:59 | **5/5** |
| 21:00 之后 | 3/21 ≈ 14%（含 21:08/21:18 两发用 gl284 改过 payload 的必崩） |

21:22 回滚 payload 后仍未恢复 17–20 点的水平，**至今没有解释**；
已排除：payload 变更（回滚后仍低）、settle、空置时长、源码版本（s33 也降到 60%）、
残留救援进程（收尾时 `ps` 计数为 0）。

### 收工时设备状态
- 安装：**s33 基线产物**
- `/data/local/tmp` 仍有 root 属主的 `magisk*` / `glstage*` / `glroot.*`（无 root 删不掉，下次运行会覆盖）
- 进程：`libghostlock` / `magiskd` 均为 0

## 15. "21 点之后说不通"的第一个真答案：我们把三种崩法平均成了一个成功率

### 15.1 硬发现：崩溃点那个"垃圾指针"是纳秒时间戳

`rt_mutex_adjust_prio_chain+0x1b0` 的 `ldaxr w8,[x27]` 里，`x27` 一直被当成"随机垃圾"。
对 05:52 那发（`hot-b3-1.out`）做字节算术：

| 项 | 值 |
|---|---|
| `x27` | `0x46b4428f13` = **303,671,971,603 ns** |
| oops 时间戳 | `303.672921 s` |
| 差 | **0.949 ms** |

同一个时钟域、恒定偏 ~1 ms。把所有 pstore 去重（旧现场会被后续日志反复引用，
例如 `[197.619914]` 在 17:38–19:18 的 5 个日志里重复出现 = 那段时间根本没有新 panic）：

| 类型 | `x27` 内容 | 数量 | 含义 |
|---|---|---|---|
| **TS** | 纳秒时间戳，恒为崩前 **0.95–1.05 ms** | ~9 | 内核把 `ktime` 类时间值写进了 waiter 槽位 |
| **PTR** | 低 12 位恒为 `0x330/0x730/0xb30/f30`，即**我们自己的 `fake_lock`（mm+0x330）** | 5 | 内核把我们写的 lock 当 waiter 指针读了（形状/偏移错） |
| **NULL** | `0` | ~7 | 那一格是零（对应代码注释里已知的 `waiter->lock == 0` 分支） |

### 15.2 由此得到的结论

1. **"一次失败"不是一个事件。** 至少三种互不相同的故障，被我们汇总成同一个"成功率"，
   再做二进制 A/B。这种 A/B 比的是两个混合物的比例，不是同一个量。
2. **TS 类才是"时序/寿命"型故障**：stamp 存在 waiter 线程死掉的 `futex_wait_requeue_pi`
   栈帧 [Ein+0x250, Ein+0x358] 里，任何后续内核进入都会覆盖它（`ktime` 就是覆盖物之一）。
   它的概率跟着**调度延迟**走，因此天然随系统活动漂移，且与二进制无关。
   —— 这与"同一 sha 60%→29%、改 payload 又回滚都无效、重启/空置/清进程都不管用"完全一致。
3. **PTR / NULL 类是确定的代码缺陷**（形状或偏移），不该参与"概率"讨论，任何一次出现都算 bug。
4. 代码侧相关常数：`MCAST_POST_SETSOCKOPT_HOLD = 2000` 自旋（≈2 µs，几乎为零）、
   `tcp_wait_for_consumer_idle` = 100M 纯用户态自旋（注释明说 2M≈4–5 ms 曾导致 18/18 `calls=0 step=55`）。
   route 线程**就是** waiter 线程（日志 `self == waiter_tid`）。

### 15.3 被数据否掉的假设（今天不要再提）

- CPU 被降频/节流：`scaling_max_freq` 节点不存在，实测四核 `cur=1708800`，无节流。
- "prepare 阶段慢 ⇒ 必崩"：22 发的 `[T+pre-W2]` 分布重叠（成功 4551–11012 / 失败 4423–17826）。
- "只在 walk#3 死"：四个 walk 都出现过；每发都只打印 `seq=1`，是首次 `setsockopt` 即崩。
- "`calls=0` = 上一拍没落地 ⇒ 会合失败"：它是循环开始前的初值，不是落地判据。

### 15.4 下一步（按性价比）

1. **给每发 panic 归因**，而不是计成功率：`hot.sh` 已经每次读 pstore，把 `x27` 自动分类成
   TS/PTR/NULL/SHAPE 并写进日志。判据：同一时间窗里 TS 与 PTR/NULL 的**比例**是否变化。
   （如果 TS 比例不变、绝对数下降，那就不是帧寿命问题，回头查调度/拓扑。）
2. **正对照**：在 stamp 之后故意插一次内核进入（一个 `getpid()`），TS 类应显著上升。
   如果没有 —— 帧寿命理论错，别再往这个方向修。
3. ~~负对照：打开 re-stamp（当前 `restamps=0` 从未跑过）~~
   **撤回（2026-10-27 11:00，检索记忆后）**：`restamp=50000` 是默认开，22/22 发的 enter 行都是
   `off=96 attempts=3 probe=0 restamp=50000`，与 10-19 记录的配方逐字相同；`restamps=0` 的含义是
   consumer 在进入 restamp 循环前就已经完成，不是"功能没开"。此条作废。

## 16. 良率下降的第一层原因：被测二进制一直在悄悄换（2026-10-27 10:50）

### 发现（机械可复核）
1. `hot.sh` 的 `pick_apk()` **只返回本地构建路径**，且每发开头 `install -r` 覆盖设备上的 APK。
2. 它只校验 **payload sha**，**从不校验 dex**。日志里的 `payload on device = cc06729b`
   只证明 PoC 没变，**不能证明 app 层没变**。
3. 实测设备当前 APK：`dex = 6aa37e1e`（= HEAD，含三项能力），**不是 s33 `790142f0`**。
4. ⇒ 昨晚 `adb install s33` 之后跑 `hot.sh`，安装步骤把它覆盖了 ⇒
   **"s33 3/5 vs s37 1/3" 两支实际是同一份二进制，该 A/B 无效**；
   也解释了 **"回滚 s33 无效"——回滚根本没发生**。
5. 17:40–21:05 之间 app 源码改过三次（`68adea8` 17:24 / `f1d62d1` 17:53 / **`ed793fb` 18:46 救援通道**），
   每发的 dex 无记录 ⇒ "39 发同一配置"的序列是**至少 3 个二进制混在一起**。
   20:45 那次重建对应 `ed793fb` 的救援守护（doors-open 时刻写 `.glreq` + 轮询 6 s），
   `f1e5e21` 的 commit 已写过它是"21:47 那发 6-0 与之后 PANIC 连击之间唯一的差异"；
   但它后来被回退（`c12d1d2`/`9847163`），所以今天的 2/6 **不能**用它解释。

### harness 已改（2026-10-27 10:53）
| 改动 | 用法 / 判据 |
|---|---|
| `pick_apk()` 支持任意路径 | `HOT_APK=ARCHIVE/s33-…/app-release.apk bash hot.sh tag` |
| 新增 `EXPECT_DEX` | `EXPECT_DEX=790142f05ef03e51`，不符则在**安装前**退出 4 |
| 安装后**同时校验 dex** | 与 payload 同级；不符退出 5 |
| 每发日志写身份 | `apk=… payload=cc06729bc47f195a dex=790142f05ef03e51`（在闸门**之前**打印） |
| `classify_shot.py` 增加 `dex` 列 | 老日志显示 `?`（它们本来就没有这一列） |

自检（未点火）：`HOT_APK=<s33> EXPECT_DEX=deadbeef…` →
`退出码 4`，输出里先给出 `dex=790142f05ef03e51` 再拒绝。

### 当前状态与下一步
- 设备现在装的是 **`6aa37e1e`**（HEAD）。今天 B0 六发全部是它。
- 真 A/B 现在才可做：**s33(`790142f0`) vs HEAD(`6aa37e1e`)，各 ≥10 发**，
  每发先看 `dex=` 再谈结果。在此之前，任何"良率"数字都不可比——
  包括 10-27 上午那个 `p=0.085`：它只说明标签序列没有显著转折，
  **无法区分环境与二进制，因为标签不等于二进制**。

## 17. 为什么"新修复"出了问题：它在 SID 表已损坏的那一刻把 SELinux 切成 enforcing（2026-10-27 11:20）

### 两发单变量 A/B（唯一变量 = app 层 dex，payload 都是 `cc06729b`）
| | **f1 = HEAD** `6aa37e1e`（含 68adea8 三项能力） | **f2 = s33** `790142f0`（无） |
|---|---|---|
| 结果 | **MAGISK 65 s** | **MAGISK 55 s** |
| doors open | 11:09:00.010 | 11:15:32.025 |
| handoff 开始 | 11:09:00.122 | 11:15:32.140 |
| **handoff 返回** | **永不返回**（90 s 窗口内零输出） | **11:15:41.680，9.5 s，`ok=true`，`magiskd 27274`** |
| 2b/2c | 执行（app 侧日志 11:09:10 已见 `强制执行`） | 不存在 |

⇒ **两发的漏洞利用都成功**；差别 100% 在 app 层的 handoff。且 `2b` 的 12 次 `blockdev` 已跑完
（否则到不了 2c）⇒ **2b 不是卡点；卡点在 2c 之后。**

### 因果链（每一步都有日志）
1. `rn-f1.log`：`store bytes: 00 c1 58 / 00 81 9e / 00 68 …`（第 3 字节 = `initialized`），
   全是偶数，且 payload 自己写了 `(bit0=0 -> every SID lookup fails)` ⇒ **W1 把 `initialized` 清 0**（100%）。
2. doors open 时 `enforce=Permissive`（f1 的 app log 原文）。
3. **2c 执行 `setenforce 1`** ⇒ 进入 `enforcing + initialized=0` —— 这正是 `MEMORY.md` 记为
   "属性写全拒 → system_server FATAL → zygote 退出 → `adb reboot` 变空操作" 的那个状态。
4. 同一条命令里紧跟着 `ps -A -o NAME,LABEL` / `magisk -v` / `su -c id`。同一个 `su -c id`
   在 f2（permissive）9.5 s 返回，在 f1 永不返回 ⇒ **`su` 在全拒状态下挂在 magiskd 上**。
5. 命令不返回 ⇒ `MagiskHandoff.run()` 不返回 ⇒ `<s> magisk handoff ok=` 永不打印 ⇒
   `magisk-up` 不设置 ⇒ `ok` 之后的一切（含本来要做的收尾）都不发生。

### ⚠ 更正（2026-10-27 11:40，Steve 质疑后）
上面"永不返回"和"2c 导致挂死"两条**都不成立**，原因是我读错了代码：

- `MagiskHandoff.CHANNEL_TIMEOUT_MS = 120_000L`，`RootChannel.execIn` 是**写请求文件 + 轮询 state
  文件 + 到点返回**，结构上**不可能"永不返回"**。我的观察窗只有 **90 s**，比超时短 30 s
  ⇒ "永不返回"只是"还没到 120 s"。
- f3（HEAD，第三次）**在 doors-open 之前就 PANIC 了**（55 s，0 次 walk）⇒ 对 2b/2c 零信息。
- f1 里 11:09:10 的 `selinux: 强制执行` 只能证明"有人切了 enforcing"，**不能证明是 2c**；
  payload 自己的 restore agent 也在同一窗口跑（11:09:00.019 起）。

⇒ **目前只有两个硬事实**：f1(HEAD) 在 +90 s 时 handoff 未完成；f2(s33) 9.5 s 完成。
**机制未定。** 下一步应读代码而不是继续打：`RootChannel.execIn` 的轮询周期与
`state` 文件的写入时机、以及 2b 的 12 次 `blockdev --setro` 在 dace 上单次耗时（是否 >90 s）。
下面是**已作废**的猜测，保留以示区分。

### 结论（作废）（两发都拿到 root）。它坏在**时机**：把 `setenforce 1` 放在
**payload 的 `load_policy` 修复之前**、SID 表还坏着的窗口里，于是：
- handoff 永远挂着（app 层记录不到成功）；
- 设备被留在 `enforcing + initialized=0`，比留在 permissive 危险得多。

### 修法（三选一，需重编）
1. **删掉 2c**，把恢复交回 payload（但 payload 的 restore agent 目前只打一行就没了，要查）；
2. **2c 加闸门**：先验 `initialized==1` 的健康签名（`/proc/2/attr/current` 只有 `kernel` 可读、
   其余 `EINVAL` 即为坏），坏就不切 enforcing；
3. **把 2c 移出 channel 命令**，等 payload 的 `load_policy` 之后再由 app 用 `su` 做。

## 17.1 修法（2026-10-27 11:55，已改，未验证前的判据写在这里）

不改任何"能不能拿到 root"的逻辑，只改**测量与控制流的顺序**：

| 改动 | 为什么 |
|---|---|
| **判据区提到最前**，并且每条都加 `timeout 8`（`T=` 前缀，`command -v timeout` 不存在时自动退化） | 一条不返回的命令会让整个 handoff 在 120 s 窗口里只留下"没结果"；有界化把"永不"变成"在 N 秒超时"，可诊断 |
| **2b（12 次 `blockdev --setro`）+ 2c（`setenforce 1`）移出判据路径**，改成判据之后 `( … ) >>"$H/protect.log" 2>&1 &` **detach** | 两步都不参与"产生 root"。2c 还会在 payload 已把 `selinux_state.initialized` 清 0 的窗口里切 enforcing —— 这一步放在测量之前，等于先改环境再量环境 |
| `hot.sh` 每发拉 `/data/local/tmp/magisk-handoff.log` 与 `protect.log` 到 `rn-$TAG-handoff.log` / `rn-$TAG-protect.log` | 转录是**唯一**逐步骤记录；2026-10-27 f1 那发 handoff 超过 90 s 没有任何记录，就是因为没人拉它（app 的 `[m]` 行只在命令返回后才打） |

**这次改动同时是实验**：除了被摘出去的两步，其它一切不变。判据：
- 新发 handoff 若在 ~10 s 内返回 ⇒ 那 90 s 由 2b/2c 造成（f1 的"慢"被解释）；
- 若仍超时 ⇒ 与 2b/2c 无关，去找 `magisk-enable.sh` 或 listener 本身。
- `protect.log` 里要能看到 `(2b)` 的 `RO:/FAIL:` 与 `(2c)` 的 `enforce_before/after`，
  否则说明 detach 段没跑，改动无效。
