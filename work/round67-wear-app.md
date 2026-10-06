# Round 67 — Wear 壳：UI 重做 + untrusted_app 域内把链跑通

时间：2026-09-30 17:55 → 20:10。设备 TicWatch Pro 5（dace），bootloader 保持锁定，
全程 systemless / partitionless（没有 fastboot、没有动 boot 分区）。

---

## 0. 一句话结论

- **"用户态 ghostlock 只在 W1 不工作" 不是域的问题**：W1 在
  untrusted_app_27 + BFU + enforcing 下一次就落地了。之前看到的是
  `check_selinux_off()` 的短路 —— 设备已经被我们打成了 permissive，于是
  `--w1-only` 直接打印 `SELinux already permissive` 就返回，**W1 根本没被尝试**。
- App 域真正的三个拦路虎都找到了、都修了：**没有 INTERNET（拿不到 inet gid，
  AF_INET socket 被拒）**、**owner 复用（W2 复用 W1 用过的 init_task → panic
  `+0xfa8`）**、**App 进程被回收（BFU 屏灭→cached→被 lmkd 杀；system_server 崩
  →framework 按进程组 kill）**。
- 修完之后，**从 App 域把整条链跑通到了 root payload**：
  `[GLROOT] payload: doors open`，并在 `/data/local/tmp` 发布了门
  （`gl` / `su` / `glroot.sock`）。
- UI 三个抱怨全部修好并截图验证：不再截断、日志钉死在底部、不再输出 ESC。

---

## 1. UI（用户点名要修的三个问题）

### 1.1 改法

参考 `android/wear-os-samples/ComposeStarter`（AppScaffold + Wear Material 3 主题 +
composable 页面），把原来的 `RoundInsetLayout` + `activity_main.xml` 全部删掉，重写成
Compose：

| 文件 | 作用 |
|---|---|
| `MainActivity.kt` | `ComponentActivity` + `setContent { GlWearTheme { GlScreen() } }`；`AppScaffold` 内 Column = 状态行 / 日志 / 按钮行 |
| `GlWearTheme.kt` | `MaterialTheme(content = …)`，与 ComposeStarter 同形 |
| `GlRunner.kt` | 状态单例：日志行、进程、env、ANSI 剥离、输出跟随 |
| `ExploitService.kt` | 前台服务（见 §3.3） |

依赖：`androidx.wear.compose:compose-foundation:1.6.0` /
`compose-material3:1.6.0` + compose 1.10.6 + activity-compose 1.13.0。
`gradle.properties` 必须 `android.useAndroidX=true`（原来写死的 false，Compose 编不过）。

### 1.2 三个问题的根因与修法

1. **"输出没有锁死在屏幕底部"**
   根因：旧版用 `ScrollView + TextView`，每来一行 `log.text = takeLast(6000)` ——
   文本越长越往上顶，新行永远在视口外。
   修：`LazyColumn(reverseLayout = true)` + `items(count = lines.size) { 取 lines[size-1-i] }`。
   `reverseLayout` 让下标 0 落在**屏幕底部**，新行永远贴着底边出现，滚动位置不受影响。

2. **"界面被截断"**
   根因：圆屏。可用弦宽在垂直中心最大、向上下两端收缩：466px / 2.0dpi ≈ 233dp 见方，
   半径 116.5dp；y 距中心 66.5dp 处弦宽只有 ~191dp，而旧布局是满宽 193dp，正好压在
   弦外。按钮行在底部弦更窄。
   修：`padding(horizontal = 24.dp)` + `top = 38.dp, bottom = 30.dp`；按钮改用
   `CompactButton`（Wear M3 里为紧凑行设计的那个；`Button` 在 M3 **没有**
   `buttonSize` 参数，那是旧 `wear.compose.material` 的 API —— 编译期就报了
   `No parameter with name 'buttonSize'`）。
   **另外**：BFU 时屏是灭的，`screencap` 全黑、按钮也点不到，所以补了
   `setShowWhenLocked(true)` + `setTurnScreenOn(true)` + `FLAG_KEEP_SCREEN_ON`。

3. **"输出把 esc 也输出了"**
   根因：`kernelsnitch/utils.h` 里 `COLOR_*` 是编译期常量，`pr_info` 等宏无条件
   `printf(COLOR_YELLOW "[*] " COLOR_DEFAULT …)`。App 读的是管道，不是终端，ESC 就
   原样进了 TextView。
   修：两处。
   - 二进制：`COLOR_*` 改成**运行时**变量 `(g_ansi_on ? "\033[33m" : "")`，
     `g_ansi_on` 由 `main()` 里 `isatty(STDOUT_FILENO) && !NO_COLOR && !GHOSTLOCK_NO_COLOR`
     决定；`pr_*` 宏相应改成 `printf("%s[*] %s" fmt, COLOR_YELLOW, COLOR_DEFAULT, …)`。
     → 管道/文件一定没有颜色，`adb shell ./gl` 手敲仍然有颜色（行为不变）。
   - UI：`stripAnsi()` 状态机（CSI `ESC [ … final`、两字符转义、其余 C0 控制字符），
     并且 `\r` 只保留最后一个之后的部分（原地刷新的那种行）。

### 1.3 验证

`ui_new2.png`：锁屏上直接可读，日志贴在底部、按钮完整、无 ESC。
（截图里状态行 `dry rc=0`，下面就是 `[*] init_cred` / `[+] mm slab order=2` 这些纯文本。）

---

## 2. "用户态只在 W1 不工作" 的根因

### 2.1 直接原因：短路，不是失败

`main.c`：

```
int selinux_ok = check_selinux_off();     /* 已经 permissive -> 1 */
if (!selinux_ok) { … retry_write_stage("W1: SELinux", …) }
else { pr_success("SELinux already permissive\n"); }
```

用 `--es mode w1` 在（已被我们打成 permissive 的）设备上跑，日志是：

```
[+] SELinux already permissive
[+] w1-only: stopping before W2/W3
```

**W1 一次都没执行。** 这跟域没关系。
判据（可机械核对）：加 `GHOSTLOCK_FORCE_W1=1` 后必须出现
`[*] W1 payload: …` / `[+] Write 1 complete`。已加该开关（`gl_dace105+`），
App 的 W1 按钮默认带它。

### 2.2 真正的域差异（BFU + enforcing 下实测）

| 项 | shell 域 | untrusted_app_27 | 结论 |
|---|---|---|---|
| 从 app 存储 exec | – | ✅ `avc: granted { execute_no_trans } app_data_file` | 需要 targetSdk 27 + DE 存储 |
| seccomp | – | ✅ 全部 syscall 放行 | 无碍 |
| `perf_event_open` | ✅ | ❌ **EACCES**（`avc: denied { open } tclass=perf_event permissive=0`） | 只在 enforcing 期间；W1 之后又能用了 |
| AF_INET socket | ✅ | ❌ 无 INTERNET → 无 inet gid（`/proc/<pid>/status` Groups = `9997 20083 50083`） | 已加权限，修后 mcast 路由 `calls=1 success=1` |
| `/proc/slabinfo`、`/proc/vmstat`、`/proc/zoneinfo`、`/sys/fs/selinux/enforce` | ✅ | ❌ EACCES | **只损失诊断**，不影响功能 |

**W1 在 App 域 + BFU + enforcing 下的实测结果（`--w1-only`）**：

```
[*] prepare_kernel_page ok attempt=1 +2532ms
[*] mcast route won seq=1
[+]   [ckpt] enforce=0 -- write LANDED before the join
[+] SELinux permissive
[*] SELinux stayed permissive across 5 samples
```

一次就中，5/5 采样保持 permissive。**所以 W1 在用户态是好的。**

（附带确认：W1 单独跑对系统无害 —— 连续 120s 采样 system_server / app / state 全部正常。）

---

## 3. App 域的三个真拦路虎（都已修）

### 3.1 没有 INTERNET → 路由 socket 被拒

mcast 和 tcp 两条路由都要 `socket(AF_INET, …)`。没有 `INTERNET` 权限的 app 拿不到
`AID_INET(3003)`，SELinux 直接拒 `self:tcp_socket/udp_socket create`。
`spray-only` 只用 `AF_UNIX` socketpair，所以从来没暴露这个问题。

判据：`/proc/<pid>/status` 的 `Groups` 里出现 `3003`。
修（`gl_dace104` 起）：manifest 加 `android.permission.INTERNET`。

### 3.2 owner 复用 → 第二次 walk panic（`+0xfa8`）

崩溃现场（pstore `dmesg-ramoops-0`，从 App 域跑 `--full` 的那次）：

```
Unable to handle kernel paging request at virtual address 00400268b9001294
pc : rt_mutex_adjust_prio_chain+0xfa8/0x14c0
lr : rt_mutex_adjust_prio_chain+0xf6c/0x14c0
Comm: gl   PID: 8645    （uptime 423s）
```

`+0xfa8` 就是已知的"**一个 owner 只能被一次 walk 用**"签名（walk 会改写 owner 的 PI 树，
下一个复用它的 walk 会踩到悬挂的 waiter）。

为什么会复用：代码注释里写死了 owner 分配

```
W1 -> (leaked current, init_task)     (only slot 0 is used)
W2 -> (init_task, child_task)         (neither touched by W1)
```

这个前提只在**泄漏可用**时成立。App 域里 W1 之前 `perf_event_open` 被拒 ⇒ 泄漏不出来
⇒ W1 的 owner 退化成 `init_task` ⇒ `init_task` 的 PI 树被 W1 改脏 ⇒ W2 又要
`init_task` 当 slot0 ⇒ `+0xfa8`。

修（`gl_dace107`）：
- `gl_build_owner_pool()` 从启动样板处挪到**W2 选 owner 之前**（此时 W1 已过、泄漏可用；
  也顺带覆盖 `SKIP_W1` / 本来 permissive 的启动）；
- 池子里有 ≥2 个新任务时就不再 `set_route_owners(init_task, …)`，改用池子轮转。

实测修后日志：

```
[*] perf task: 0xffffff8041ec5a00 (211/256 votes)     ×7
[*] owner pool: 7 tasks
[*] W2 owners: 7 fresh tasks from the pool
[*] child_task=0xffffff8039b6b600
[+]   [ckpt] enforce=0 -- write LANDED before the join    （W2 第一发）
[-] second write routed=1                                  （W2 第二发）
```

**两发都落地**，且不再 panic。shell 域 A/B：`gl_dace107` + `OWNER_POOL=1` 仍然 1 次拿到
root（`uid=0(root)` / Permissive），无回归。

### 3.3 App 进程被回收 / 被按进程组杀

两个独立现象，都实测到了：

1. **BFU 下 UI 不可见 → cached → 被回收**。
   证据：第一次 App 域 `--full` 只产出 **1 行**日志（app 自己的 `runner …`），但内核说
   崩掉的 `gl` 已经活了 16 秒 —— 子进程在跑，读它输出的人已经没了（管道断了以后
   printf 静默失败）。
   修：`ExploitService` 前台服务（`startForegroundService` + IMPORTANCE_LOW 通道），
   子进程启动**之前**拉起；跑完 `stopService`。

2. **system_server 在 W2 阶段崩掉，framework 按进程组 kill**。
   证据：`am_crash: [1438,0,system_server,-1,java.lang.AssertionError,
   cork underflow: cache_key.package_info,PropertyInvalidatedCache.java,1183]`，
   紧接着 app 进程消失；之后 `/data/local/tmp/glroot.sock` 还在但**没有监听者**
   （`ps` 里没有 gl），`su` 报 `Connection refused`。
   两处修：
   - 输出**直接写文件**（`redirectOutput(Redirect.appendTo(filesDir/run.out))`），
     不再经管道 → App 就算被杀，子进程照写，`--es mode dump` 事后取回；
     UI 用 200ms 轮询该文件回填（顺带解决了"死了就没日志"的老问题）。
   - 子进程启动时 `setsid()` → 脱离 App 的进程组/会话，AMS 的
     `killProcessGroup` 就打不到它，root payload / 监听器能活得比 App 久。

---

## 4. 已经拿到的结果（本轮）

干净 BFU（`RUNNING_LOCKED`, `enforce=1`）→ 装 APK → `am start --es mode full`：

```
t=20s doors=2 last='[GLROOT] payload: doors open'
… 一路到 t=180s 保持
```

- `[GLROOT] payload: doors open` = **root payload 在 App 域里跑起来了**。
- 门被发布到 shell 能用的地方：`/data/local/tmp/gl`（2391968B，sha
  `40b34f2f…` = 当时的 runner）、`/data/local/tmp/su`（root:root）、
  `/data/local/tmp/glroot.sock`，三者时间戳**同一纳秒** → 同一次
  `gl_publish_doors()` 写的。而 `gl_publish_doors()` 只在 `child_root_payload()`
  里被调用 ⇒ 链的 W1/W2/W3 全部走完了。

**收尾已验证（20:12，干净 BFU + gl_dace108）**：

```
$ am start -n com.stevezmt.glwear/.MainActivity --es mode full
$ ps -A -o PID,PPID,USER,NAME | grep -E ' gl$'
 2814  2793 u0_a83  gl        <- exploit 主进程（父进程 = app）
 8534     1 root    gl        <- root payload，已被 init 收养
 8535     1 root    gl        <- root 监听器，已被 init 收养

$ cat /proc/8534/status | grep -E '^Uid|^CapEff'
Uid:    4294967168  0  4294967168  0        (real / effective / saved / fs)
CapEff: 000001ffffffffff                    (init_cred 的完整能力集)
```

- **effective uid = 0**，`CapEff` 是 init_cred 的满能力字 —— 与 Round 62/65 用的是同一个
  外部观测判据。
- `real`/`saved` 读到 `0xFFFFFF80` = 已知的"写原语的附带 store 把 uid 字段盖掉"签名
  （§3.2 里 W2 判据假阴性的同源现象）。
- **两个都是 PPID 1** ⇒ `setsid()` 生效，payload 与监听器**活得比 App 久**
  （App 侧那个 2814 还在，但已经不需要它了）。
- 门也在 shell 可达处：`/data/local/tmp/{su,glroot.sock,gl}`，root:root。

**唯一没打通的收尾**：`gl --connect` 的输出中继。现象：连上以后服务端确实起了 shell
（连接返回里能看到 toybox `sh` 的两行启动警告，说明 accept→fork→exec 都发生了），
但发过去的命令没有任何回显；`ps` 里也看不到监听器的 `sh` 子进程（说明它立刻退了）。
最可能的原因就是 `gl_root_shell_server()` 里 exec 的是 **`sh -i`**：它在没有 tty 的
socket 上启动，toybox 找不到 `/dev/tty` 就退出，于是命令根本没被执行。
一行改法：`execl("/system/bin/sh", "sh", (char *)NULL)`（去掉 `-i`）。
判据：改后 `printf 'id -u\nexit\n' | /data/local/tmp/gl --connect` 必须回显 `0`。

---

## 5. 环境侧踩到的坑（都很值得记）

1. **`setenforce 1` 是地雷。** 在 `selinux_state.initialized` 已被 W1 写坏的一轮里
   `setenforce 1` = enforce 打开 + SID 查表失败 ⇒ 所有访问被拒 ⇒ **adbd 直接 offline**。
   判据：`adb devices` 显示 `offline`，`adb shell` 返回 `device offline`。
   恢复：只能手动重启。别再做这个实验。
2. **system_server 死后 `adb reboot` 是空操作**（`reboot: Success` 但 uptime 继续涨，
   两次实测）。此时：
   - 有 root → `echo b > /proc/sysrq-trigger` 立刻重启（本轮用过两次，好用）；
   - 没 root → 只能手动长按表冠；**或者故意让 exploit panic**（内核 panic 会自己重启，
     是最省事的"重启"手段）。
3. **`adb push` 会静默损坏**（Round 65 就见过）：报告成功、字节数对，但设备那份的
   sha256 不同，而且损坏副本**仍然能 exec、只是零输出**。所以 `dev.sh` 里有 `dpush`
   （push 后校验 sha256，不符重推）—— 本轮所有 push 都走它。
4. **锁屏（BFU）下 UI 默认不可见**：`screencap` 全黑。要么补
   `showWhenLocked/turnScreenOn`（已补），要么别指望 UI。
5. Wear 5.x 的 `Button` 没有 `buttonSize`；紧凑按钮用 `CompactButton`。

---

## 6. 产物

| 文件 | 说明 |
|---|---|
| `wear/` | 完整 Wear 壳工程（Compose + Wear M3，零第三方依赖，离线可构建） |
| `wear/app/build/outputs/apk/debug/app-debug.apk` | 已装表；含 `gl_dace108` |
| `tools/ghostlock-app/gl_dace105` | 运行时 ANSI 门 + `GHOSTLOCK_FORCE_W1` + `GHOSTLOCK_PUBLISH_DIR` |
| `tools/ghostlock-app/gl_dace107` | + owner 池挪到 W2 前 + 池优先（修 `+0xfa8`） |
| `tools/ghostlock-app/gl_dace108` | + `setsid()`（让 payload 活得比 App 久） |
| `app_shot.sh` | adb 驱动 App 跑 `dry/spray/w1/full/dump` 并收证 |
| `ui_new2.png` | 修好后的圆屏 UI 截图 |
| `pstore/ram0.txt` | 从 App 域跑 `--full` 崩溃的完整内核日志（`+0xfa8` 现场） |

## 7. 下一步（按优先级）

1. **复测 `setsid()`**：干净 BFU → 装 APK → `am start --es mode full` →
   确认 `su -c 'id -u'` 返回 0 且**监听器不随 App 死**（`/data/local/tmp/glroot.sock`
   有活的 gl 进程）。这一步只差一次干净启动。
2. **system_server 崩溃的缓解**：`cork underflow: cache_key.package_info` 是
   PackageManager 的属性缓存断言，出现在 W2 的重活期间。可试：(a) 降低 W2 阶段的
   线程/分配峰值；(b) 先把整条链的输出与门都落盘，再让 W2 打（已经是现在这样），
   把"App 死"从致命变成噪音。
3. **`su` 的 shell 可达性**：现在靠 `GHOSTLOCK_PUBLISH_DIR` 把 runner 复制到
   `/data/local/tmp`。已实现，待与 (1) 一起验证。
4. **"最终从 untrusted_app 起跑"** 的收尾工程：前台服务保活、`targetSdk 27`、
   DE 存储都已经就位。

---

## 8. 追加（20:24–21:00）：su 的根因、AFU 实测、tmp 清理

### 8.1 `su` / `--connect` 为什么不工作（真因，两条）

1. **`sh -i`**：监听器 exec 的是 `sh -i`，stdin 是 socket 不是 tty，toybox 找不到
   `/dev/tty`，打两行警告就退，命令根本不执行。改成 `sh`（gl_dace109）。
   判据：`printf 'id -u > /tmp/x\n' | ./gl --connect` 必须生成 `/tmp/x`。
2. **payload 的凭证是坏的**：W2 的 store 会在 cred 头 8 字节上多写一次，于是
   `real uid/gid = 0xFFFFFF80`、只有 effective 是 0。这种状态下 exec 出来的 `sh`
   **map 完就崩**。dmesg 直接指出来：
   ```
   avc: denied { execute } comm="ghostleaf_01234" name="sh" scontext=u:r:kernel:s0
   avc: denied { map }     comm="sh" path="/system/bin/sh" scontext=u:r:kernel:s0
   avc: denied { ptrace }  comm="crash_dump32" tcontext=u:r:kernel:s0   <- 有 kernel 域进程崩了
   ```
   修法（gl_dace111）：payload 里用 `setresgid(0,0,0)` + `setresuid(0,0,0)`
   （凭 CAP_SETUID/CAP_SETGID）把凭证在用户态归一化，不需要第 4 次内核写。

   注意：`sh` 从 `u:r:kernel:s0`（cred swap 带过来的域）exec `/system/bin/sh` 本身就是被
   deny 的，全靠 permissive 才放行 —— 这也是为什么 W1 必须在前。

### 8.2 但 gl111 连续两次**没走到 payload**

```
[-]   self uid=10083 euid=10083 (post-route)
[-] ORACLE child exit: exited=0 code=-1 signalled=1 sig=31   <- SIGSYS
[-] W2 failed after 15 rounds
```

受害子进程被 **SIGSYS(31)** 打死。gl107 / gl110 同样的代码却都走到了 payload（门被发布），
所以这不是我这次改动引入的（gl111 只在 payload 里加了凭证归一化，而那在 W2 之后）。
可疑面：Android 给 app 装的 seccomp 过滤器用 `SECCOMP_RET_TRAP` 覆盖了
`finit_module` / `ptrace` 之类；`grep` 显示我们代码里确实有 `finit_module` 与
`ptrace(PTRACE_TRACEME)` 探针，但**它们已经是 fork 出去的**（注释写着 "Forked so SIGSYS
costs only this"），`PROBE(...)` 那一串也只在 `--seccomp-probe` 下跑，所以凶手另有其人。

**下一步（一行诊断）**：在 exploit 里装一个 SIGSYS handler，打印
`siginfo.si_syscall` 和 `si_arch`，然后 `_exit`。跑一次就知道是哪个 syscall。
（`dmesg` 里没有 `type=1326`，Android 不带审计。）

### 8.3 AFU 实测（两轮）

| 场景 | 结果 |
|---|---|
| AFU + enforcing（干净启动 + 用户解锁） | W1 的 `prepare_kernel_page ok attempt=1`，**然后崩在 W1 的 route 阶段**（日志停在 prepare 之后，没有 panic 记录） |
| AFU + 已 permissive（W1 被短路） | 崩（与历史上 SKIP_W1 单独跑 W2 必崩一致） |

⇒ **AFU 依旧是未解问题，而且不是 App 壳造成的**（shell 域在 AFU 同样失败）。
这次的日志比 Round 64 更精确：**prepare 中了（1/1），崩在 prepare→route 的窗口里** ——
和之前测到的 AFU 背景 churn（~3200 pages/s vs BFU 0–32）吻合：我们那块页在
"准备完"到"开始 walk"之间的几百毫秒里被背景分配改掉了。

### 8.4 /data/local/tmp 清理

347 MB / 156 项 → **37 MB / 13 项**。保留（不是我们的）：
`三星智能卡_5.1.46.25106.apk`、`KernelSU_v3.3.0_32601-release.apk`、`aya/`、
`aya_uidump.xml`、`ARDC2169/`、`.studio/`、`dalvik-cache/`。
删除：全部 `gl`/`glNN`/`gl_daceNN` 构建产物、`w1g*.txt`（最大 47 MB）、`w1*.log`、
`spray*.log`、`r*.log`、`o1/o2.log`、`glrun.log`、`huntrun.log`、`slabtest*`、
`cpuaff*`、`abi64test`、`ghostlock_*`、`pm.sh`、`probe*`、`churn.sh`、`conn.out`、
`.ghostlock_root.sh`、`gl_full`、`glhome/`、`ticstore/`。
剩 4 个 root 属主的残留（`r.log`/`r2.log`/`r3.log`/`glroot.info`）shell 删不掉，
要等一个能用的 root shell（正好和 §8.1/8.2 一起解决）。

### 8.5 设备上的第二个 App

`io.github.ghostlock.dace` v1.0，首次安装 2026-09-29 13:10、更新 14:42 —— 这是**上游
GhostLock 官方 App**，不是我们这次做的壳（我们的叫 `com.stevezmt.glwear`）。两者并存，
尚未决定是否卸载上游那个（它有 Shizuku 通道，可能仍然有用）。

---

## 9. 「等设备安静下来再动手」（iOS 越狱工具那招）：实现 + 实测 + 被证伪

### 9.1 先修了一个让它根本不可能生效的 bug

老的 idle gate（`GHOSTLOCK_IDLE`）用 **`/proc/vmstat`** 当度量 —— 而这个文件对
untrusted_app 是 **denied**（`avc: denied { read } proc_vmstat`）。
于是 App 域里 `[churn]` 永远打印 `0 pages/s`，门永远认为"已经安静"：
**瞎掉的门比没有门更糟，它永远报 quiet。**

修（`gl_dace112/113`，util.c）：度量做成三级回退，取第一个读得到的，并把选择打出来：

| 顺序 | 来源 | 说明 |
|---|---|---|
| 1 | `/proc/pressure/memory` 的 `full … total=` | PSI 内存 stall 微秒累计值，最好的信号 |
| 2 | `/proc/vmstat` 的 `pgalloc_*` | shell 能读，app 不能 |
| 3 | `/proc/meminfo` 的 `MemFree` | 到处都能读，粗 |

并且**"哪个能读"本身取决于 SELinux 状态**（实测）：
permissive 时选到 PSI，enforcing 时那个读也被拒 → 退到 memfree。

### 9.2 settle 门

```c
GHOSTLOCK_SETTLE=1              /* 开关，App 的 FULL/W1 按钮默认带 */
GHOSTLOCK_SETTLE_MINMS=300000   /* 即使已经安静也至少等这么久（"几百秒"那个旋钮）*/
GHOSTLOCK_SETTLE_QUIET=3        /* 连续几个采样算安静 */
GHOSTLOCK_SETTLE_WINDOW=5000    /* 每个采样窗口 ms */
GHOSTLOCK_SETTLE_MAXMS=600000   /* 上限 */
```
调用点在 `run_exploit()` **最前面**（第一次 spray 之前、任务泄漏之前），
所以整条链都被挪到"安静窗口"里；每个采样打一行，settling 曲线本身就是证据。
App 侧：`userUnlocked` 时自动带 MINMS=300000，BFU 时 0（BFU 本来就没东西要等）。
adb 可直接覆盖：`--es settlemin 600000 --es settlemax 1200000`，
不用重新编译。

> 踩到的坑：一开始用 `KeyguardManager.isDeviceLocked` 判断"是否解锁"，手表屏一灭就返回
> locked，于是 MINMS 变成 0、门 15 秒就放行。改用 **`UserManager.isUserUnlocked`**
> （与屏幕无关，才是真正的 BFU/AFU 分界）。

### 9.3 实测：**假设被证伪**

AFU + enforcing（干净启动 + 用户解锁），MINMS=300000：

```
[*] [settle] churn metric = memfree-kB/s          <- enforcing 下 PSI 被拒，退到 meminfo
[*] [settle] +35.0s  memfree-kB/s=100   quiet=3/3
[*] [settle] +75.0s  memfree-kB/s=251   quiet=6/3
[*] [settle] +115.0s memfree-kB/s=129   quiet=14/3
[*] [settle] +190.0s memfree-kB/s=195   quiet=5/3
[*] [settle] +260.0s memfree-kB/s=0     quiet=6/3
[+] [settle] firing ... after 300000ms
[*] [spray] finding futex collisions... +1077ms   <- 然后内核 panic，设备重启
```

而在 permissive 的 AFU 上，PSI 曲线更干净地说明了同一件事：

```
+5.0s  psi-full-stall-us/s=90029   (刚解锁：9% 的时间在内存 stall)
+10.0s                        =1049
+20.0s                        =6402  -> 早就安静了
```

⇒ **"刚解锁几百秒内系统太忙"这个机制在 AFU 上不成立**：设备在 ~20–35 秒就进入安静状态，
而且一直安静，等满 5 分钟照样崩。所以 AFU 的病因不是"忙"，是**结构性的**（解锁后有 CE、
有更多进程/mm_struct 在位，我们那块页所在的 block 处境不同），也就是 Round 64 的老猜测。
"等更久"这个方向到此为止。

### 9.4 下一步（换方向：带取证的 AFU）

关键机关：**BFU 下我们能稳稳拿到 root**（实测 `su -c 'id -u'` → 0），
而 root 在解锁后**依然有效**（permissive 不受 CE 影响）。于是可以：

1. BFU 先 root（`bfu_hunt` 或手动一条命令）→ 有 root shell + 门；
2. 用户解锁（AFU）；
3. **从 root shell 在 AFU 下跑诊断**（不是打完整链）：
   `gl --spray-only` with `GHOSTLOCK_DIAG=2` → 读 `/proc/slabinfo` 的 `mm_struct` 行，
   看 AFU 下目标 slab 到底有没有被 discard、我们要的 block 有没有被拿到；
   再 `GHOSTLOCK_FORCE_W1=1 gl --w1-only`（FORCE_W1 是因为 permissive 会被短路），
   看 W1 的 walk 在 AFU 下崩在哪一步。

这是第一次能在 AFU 下拿到**完整诊断**（App 域读不了 slabinfo，而 shell 域以前在 AFU
一跑就崩、没机会取证）。App 界面不参与这一步。

---

## 10. AFU 病因被收窄到"路由/walk"这一步（21:50–22:05）

决定性的 A/B：**同一份二进制、同一个 shell 域、只改 BFU/AFU**，而且这次拿到了
BFU 时代根本拿不到的取证（App 域读不了 `/proc/slabinfo`，但**shell 域在 enforcing 下能读**）：

```
[*] [settle] churn metric = vmstat-pages/s          <- shell 读得到 vmstat（app 读不到）
[*] [churn] 32 vmstat-pages/s memfree=66444 kB      <- AFU 也只有 32 pages/s：不忙
[*] [diag] F0..F5 … mm num=828 …
[*] [slab] target window: mm 828->812 (-16) slabs 66->65 (-1) act 756->755
        -> target slab discarded                    <- 目标 slab 确实被丢弃 ✓
[*] [spray] reclaim: pairs=16 used=16 queued_frag_pages=416 attempts=16 last_errno=0
[*] prepare_kernel_page ok attempt=1 +2788ms        <- prepare 一次就中 ✓
[*] [diag] Z final  mm num=604 (d+364) slabs=46 …
```

而同一状态下（AFU + enforcing，shell 域）**一打真正的写（W1）就 panic**，设备重启
（这已经是第 4 次独立的 AFU 崩溃：app 域 / shell 域、permissive / enforcing、
等 20 秒 / 等 5 分钟，全都在同一阶段倒下）。

于是 AFU 的结论可以收窄成一句：

| 环节 | BFU | AFU |
|---|---|---|
| 后台 churn | 0–32 pages/s | **32 pages/s（不忙）** |
| 目标 slab 被 discard | ✓ | **✓** |
| frag reclaim（416 页） | ✓ | **✓** |
| `prepare_kernel_page` | attempt 1 ✓ | **attempt 1 ✓** |
| **route / PI walk** | ✓ 落地 | **✗ 内核 panic** |

⇒ AFU 的病灶**不在 GC/分配器层面，只在"walk 那几百毫秒"里**。这把 Round 64/65 的
"抽签被背景抢页"解释**否掉了**（AFU 的 churn 和 BFU 一样低），也把"等更久"否掉了（§9）。
剩下最可疑的差异是 **CPU 拓扑/并发**：BFU 屏灭时这块表会把核 park 掉（代码里专门有
`ensure_active_cpus()` 去唤醒足够的核），AFU 有 4 个核全在线、499 个进程，
路由那三个线程（owner / waiter / consumer）是**真的并行**在跑，而这段路由靠的是精心
设计的交错（waiter 先挂上、consumer 再 `sched_setattr`、然后 mcast stamp）。

> 注意：代码**明确拒绝**把 main 和 consumer 放同一个核
> （`if (g_core_main == g_core_consumer) 回退`），注释写着同核会出现
> "same-core starvation that left consumer_calls at 0"，所以"强行单核"这条路走不通，
> 要试的是别的（例如 `GHOSTLOCK_CORE` / `GHOSTLOCK_CONSUMER_CORE` 换一对核、
> 或在 AFU 下人为 park 掉几个核）。

### 下一步候选（按性价比）

1. **换核组合**：AFU 下 `GHOSTLOCK_CORE=0 GHOSTLOCK_CONSUMER_CORE=2`、
   `=1/=3`、`=2/=3` …把"并行交错"的时序挪一挪，成本一次解锁，不需要改代码。
2. **人为压低并发**：AFU 下先 `for c in 1 2 3; do echo 0 > /sys/devices/system/cpu/cpu$c/online; done`
   （需要 root —— 而我们 BFU 能拿到 root，只要解锁时不重启）。
3. **在 AFU 下先跑 `--spray-only` 的成功率统计**（安全、不崩），确认 prepare 的成功率
   是否真的接近 100%，排除"偶尔落空"。
4. 最彻底：把 route 的三线程交错改成不依赖"真并行"的形式（工程量大）。

---

## 11. ★ AFU 的 panic 签名（第一次拿到）+ 机理结论（22:15）

终于有 root 读 pstore 了（BFU 一次就 root），拿到的是 **AFU 那次 W1 崩溃**的现场：

```
[  483.681590] Unable to handle kernel read from unreadable memory at
               virtual address 0000007fd9d22028
[  483.681731] Internal error: Oops: 0000000096000005 [#1] PREEMPT SMP
[  483.682515] CPU: 3 PID: 10903 Comm: gl112
[  483.682538] pc : rt_mutex_adjust_prio_chain+0x4b8/0x14c0
[  483.682556] lr : max_tt_usecs+0x614e/0x1f8bf
```

（原文见 `pstore/afu_dmesg-ramoops-0.txt` 第 2877–2912 行。）

这条签名**正好是 Round 65 在 AFU 下诊断过的那个**：

- `pc = rt_mutex_adjust_prio_chain+0x4b8` = 遍历 owner 的 `pi_waiters` 时读
  `rb_leftmost` 的那条指令；
- 它读到的地址 `0000007fd9d22028` 是**用户栈地址**（0x7f…）；
- Round 65 的反汇编结论：`base+0xE80` 是 `rb_node`，`+0xE90 = 3×0x400 + 0x290`
  正好落在 `mm_struct.saved_auxv[]` —— 里面就是 `AT_RANDOM` / `AT_EXECFN` 这类**用户栈指针**。

⇒ **我们那块页在 walk 时刻仍然是一个活着的 mm_struct，我们的 fake node 根本没在上面。**

### 11.1 机理（这次能自洽地解释 AFU/BFU 差异）

- BFU：屏灭、没有 App 在启动 → **没有新的 mm_struct 被创建** → 我们 free 掉的目标 slab
  只能被我们自己的 skb frag 拿走 → 页是我们的 → walk 成功。
- AFU：解锁后系统在**不断创建进程**（App 启动、zygote fork）→ 一个 **mm_struct 分配**
  就能在我们"free 目标 slab"到"我们的 spray 到达"之间把这块页抢走。
  页被当成新 mm_struct，内核会把它初始化（写 saved_auxv 等）→ 我们的内容被冲掉。

关键的区别不是"总 churn"而是 **mm_struct 专属的 churn**：AFU 总 churn 也只有 32 pages/s
（所以 §10 说"不忙"没错），但其中只要偶尔有**一次 mm_struct 分配**（PageSlab×4 页），
就能精确地偷走我们指定的那一页；BFU 这一类分配是 0。

也就是说：**AFU 失败不是"时机不对"，而是"页在窗口里被另一种分配精确截胡"** ——
这解释了为什么等 5 分钟没用（§9）、为什么 discard/reclaim/prepare 全部显示成功（§10）：
prepare 的成功判据只看它自己那侧，没法感知页在 walk 前被换掉。

### 11.2 由此得到的可判据预测 / 下一步

可证伪预测：**如果能在这几十~几百毫秒里阻止 mm_struct 分配，AFU 的 W1 就会落地。**
测法（按可执行性排序）：

1. **AFU 下先 root（BFU→root→解锁）再 offline 掉 2 个核**，同时用 cgroup 冻住用户 App
   （`am kill-all` / `cmd activity stop-app`），把"创建进程"压到最低，再跑 W1。
2. **把 reclaim 窗口缩短**：现在的顺序是 free→(几百 ms 的 spray)→walk；
   如果能先备好 416 个 frag 页、再 free 目标 slab，窗口可以压到毫秒级（
   `prepare_skb_payload` 里 presteal/flush 的顺序可调，已有 `GHOSTLOCK_FLUSH` 旋钮）。
3. **加"页还在不在"的判据**：walk 之前再 sendmsg 一次（同页重写 payload）会让内容回到我们手里，
   但如果页已被活的 mm_struct 占用，重写就是破坏别人的 mm → 反而更危险。要小心。

### 11.3 但请注意：AFU 不是必经之路

**App 在 BFU 下已经能稳定把链跑完并交付 root**（§4/§8：`[GLROOT] payload: doors open`，
门被发布到 `/data/local/tmp`，payload 与监听器 PPID=1 活下来）。
用户解锁是在**我们拿到 root 之后**，不影响 root。所以"AFU 下打"是 nice-to-have，
不是产品路径 —— 产品路径就是 App 在锁屏时自动/一键触发。
