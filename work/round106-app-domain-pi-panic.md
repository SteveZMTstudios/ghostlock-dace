# round106 — app 形态打通 Magisk：gl173 首次真正推进，下一个阻塞是内核 PI-walk panic

日期：2026-10-03 15:16–15:26。设备：TicWatch Pro 5 / dace / Android 13 / 5.15.144-android13-8-gc8ae98590581-ab151。

## 0. 本次要回答的问题

`round105` 把 app 域的失败归结到"端口自己的空回调"（`retry_write_stage` 调 NULL verify），并在 **gl173** 修掉。
本轮就是**第一次拿 gl173 真点火**，看 app 域链条现在能走多远。

## 1. 点火与时间线（全部有日志/属性佐证）

```
15:16:04  am start --ez arm true          -> logcat: "armed by intent"（并确认 dryRun=false）
15:16:13  adb reboot
15:16:46  adbd 回来；随后静置 175s 不碰设备
15:16:5x  boot #1 的 system_server 起（dropbox 出现 15:16:57 的 system_server_wtf 簇）
~15:18:16 boot #1 uptime 106s：**内核 panic**（见 §2）
15:18:57  boot #2 的 system_server 起
15:19:07  BootReceiver: LOCKED_BOOT_COMPLETED locked=true **armed=false**（→ 没有二次点火，循环修复有效）
```

`ro.boot.bootreason = kernel_panic,oops:_fatal_exception`。

**取证要点**：panic 会重启，**logcat 是 RAM，boot #1 的全部用户态日志随之消失**——这正是本轮前半段
"日志里找不到 payload 输出"的原因。能活下来的只有 pstore（`/sys/fs/pstore/console-ramoops-0` 与
`dmesg-ramoops-0/1`，shell 属 `log` 组，按完整路径 cat 可读）。

## 2. panic 现场（来自 `/sys/fs/pstore/dmesg-ramoops-0`）

```
<1>[  106.533332][T16410] Unable to handle kernel paging request at virtual address ffffffc01b5dbb5c
<0>[  106.533472][T16410] Internal error: Oops: 0000000096000007 [#1] PREEMPT SMP
<4>[  106.534223][T16410] CPU: 1 PID: 16410 Comm: libghostlock64. Tainted: G           OE
<4>[  106.534238][T16410] pstate: 004000c5
<4>[  106.534246][T16410] pc : rt_mutex_adjust_prio_chain+0xfa8/0x14c0
<4>[  106.534262][T16410] lr : rt_mutex_adjust_prio_chain+0xf6c/0x14c0
<4>[  106.534380][T16410] x2 : 0000000000000000 x1 : ffffff8002bc2f58 x0 : ffffffc01a72bb30
<4>[  106.534347][T16410] x11: ffffffc01b5dbb30 x9 : ffffffc01b5dbb30
<4>[  106.534394][T16410] Call trace:
<4>[  106.534398][T16410]  rt_mutex_adjust_prio_chain+0xfa8/0x14c0
<4>[  106.534407][T16410]  rt_mutex_adjust_pi+0x174/0x318
<4>[  106.534416][T16410]  __sched_setscheduler+0xdf8/0x1144
<4>[  106.534428][T16410]  __do_sys_sched_setattr+0x244/0x3c8
<4>[  106.534437][T16410]  __arm64_sys_sched_setattr+0x24/0x34
<4>[  106.534445][T16410]  invoke_syscall / el0_svc_common / do_el0_svc / el0_svc
<4>[  106.534498][T16410] Code: f940014b b40001eb aa0b03e9 b9402c0a (b9402d6b)   <- ldr w11,[x11,#0x2c]
```

`x0/x9/x11` 全是 **linear-map 地址**（`ffffffc01a…` / `ffffffc01b5d…`，即我们伪造的 task 页所在区），
`pte=0` ⇒ **walk 顺着伪造链走到了一个已经不映射的页**。

### 2.1 这是记忆里那条**已知签名**，但过去只在 shell 流程见过

`rt_mutex_adjust_prio_chain+0xfa8` 就是项目里记了很久的那条：

> 不开 owner 池 ⇒ 退回 `init_task` 当 slot-0 owner ⇒ 必踩 `rt_mutex_adjust_prio_chain+0xfa8`。
> （2026-10-03 02:4x 那次是 W2 第二发：`the PI walk chased W1/W2-cred's stale waiter through init_task's tree`。）

### 2.2 崩在哪个 stage：`sched_setattr` 就是写原语的触发器

`main.c:391`（`consumer_thread`）：

```c
long sched_ret = sched_setattr_tid(tid, consumer_nice);
```

consumer 线程反复调 `sched_setattr` **就是驱动 PI walk 做写入的手段**（不是普通的 nice 设置）。
所以"崩在 sched_setattr" ⇒ **崩在某个 stage 的 walk 上**。

候选 stage（app 域按序）：`W1` → `W2-cred` → `W2 real_cred (fresh page)` → **`W3`**。

已排除的部分（来自 `round105` 的 run4 日志）：
- run4 里 `W1 落地`（`[ckpt] enforce=0`）与 `W2-cred`（`cred pair now match`）都成了，
  而且 `owner pool: 5 tasks` / `W2 second owners: 5` ⇒ W1/W2-cred 的 walk 没问题。
- run4 崩在 W2-第二发的 **verify 回调**（NULL），**在它之后**。也就是说 W2-第二发的 walk 那次**没有**崩。
- **`W3` 是 run4 唯一没走到的 stage**（run4 父进程死在 W2-第二发的 verify，W3 在其后）。

⇒ 本轮 +0xfa8 最可能发生在 **W3**（app 域唯一会跑、shell 流程永远 `skipping W3` 的代码）。

### 2.3 结构上确实存在"必崩"的分支

`main.c:1334 gl_build_owner_pool()`：leaks 填不满 8 个时**一定会把 `SLIDE_INIT_TASK` 补进池**，
所以池几乎总是"n 个 leaked + init_task"。而两个 stage 在池不足时会**显式**拿 init_task 当 owner：

```c
gl_build_owner_pool();
if (g_owner_count >= 2)   pr_info("W2 second owners: %d fresh tasks from the pool\n", g_owner_count);
else                      set_route_owners((uintptr_t)SLIDE_INIT_TASK,
                                           g_child_task ? g_child_task : (uintptr_t)SLIDE_INIT_TASK);
```

（`main.c:4283-4288` 与 `4334-4338` 两处同构。）⇒ **`g_owner_count < 2` 时就是文档写的 +0xfa8 条件。**
本轮没有 payload 日志（见 §3），**无法确认**是否走了这条分支——这是下一轮要直接读出来的第一件事。

## 3. 本轮暴露的真问题：**app 形态下这一趟是"盲跑"**

`log_sync()` 只是 `fflush(stdout); fsync(STDOUT_FILENO)`；payload 的日志全部走 stdout，
由 `jni_bridge.c` 逐行转进 logcat。**logcat 在 RAM ⇒ panic 一并带走**，导致本轮连"崩在哪个 stage"都判不出来。

### 已修（app 侧，`jni_bridge.c` + `ExploitService.kt`）

JNI 桥现在把每一行**同时落盘**到 `$GHOSTLOCK_PAYLOAD_LOG`，App 把它设成设备保护目录下的
`jailbreak/payload.log`（panic/重启后仍在）：

```
10-03 15:25:11.894 I GhostLock: payload log -> /data/user_de/0/io.github.ghostlock.dace/files/jailbreak/payload.log (fd=70)
```

设计取舍：**fsync 粗粒度（最多每秒一次）**。payload 对 W1/W2 路由窗口内的 f2fs 回写很敏感
（`main.c:385` 的注释就在讲"一次 `write(2)` 把 stamp→walk 窗口拉宽到毫秒级"），
所以不能每行 fsync；丢最后一秒可接受，丢 stage 不可接受。

**工作流约束（重要）**：这个文件在**设备保护目录**，BFU 下 `run-as` 够不着（CE 未挂载）。
panic 之后要读它，**必须先在手表上解锁**，然后：

```sh
adb shell run-as io.github.ghostlock.dace cat \
  /data/user_de/0/io.github.ghostlock.dace/files/jailbreak/payload.log
```

## 4. 设备收尾（安全）

`enforce=1`、`checkreqprot=0`、`payload=0`、`magiskd=0`、bootid `3b6052d4…` 稳定；
panic 之前 SELinux 确实被翻过（`console-ramoops` 里有 `audit: rate limit exceeded`），
但**新建文件标签仍正确**（`/data/local/tmp/.gl_probe` → `u:object_r:shell_data_file:s0`、无 unlabeled）
⇒ **gl154 的奇偶守卫守住了**，panic 没有留下标签损坏。
`armed` 已在 boot #1 被消费 ⇒ boot #2 不再点火，**没有循环**。

## 5. 结论与下一步

**结论**：gl173 是有效的——它把 app 域链条从"崩在 W2 的 verify 空回调"推进到了"走完 W2-第二发之后"。
新的、也是现在唯一的阻塞是**一个内核 panic（PI walk，+0xfa8）**，位置在 W2-第二发之后，
最可能是 **W3**。

**下一步（按顺序）**：
1. **带修复再点一次火**，这次会拿到 `jailbreak/payload.log`（解锁后读）⇒ 直接看到停在哪个 stage、
   以及 `owner pool: N tasks` / `W2 second owners: N` / 有没有 `W3:` 行。**这一步是判决性的**，
   也避免"改了错的东西"。
2. 拿到日志后二选一：
   - 若是 **W3** 的 walk 崩：W3 是 app 域专属路径，先做**最小化单变量**（`W3-0 leaf dir` 关闭后能否活）
     或直接按下面第 3 条做**fail-safe**。
   - 若是 **W2-第二发走 init_task 分支**：确认 `g_owner_count`。
3. **把"必崩分支"改成安全失败**（payload 侧，需重建 + `--dry-run` 复验几何）：
   `g_owner_count < 2` 时**不要写**（return 失败），而不是 `set_route_owners(init_task, …)`。
   语义＝"没有可用 owner 就不打这一发"，把 panic 换成安全失败——这是"可重复"的前提。
4. 之后才谈"打通 Magisk"的最后一环：`W3` 落地后 `child_root_payload()` 发布的
   `<HOME>/su` 会自动优先走 `/data/adb/magisk/su` 或 `magisk su`（`main.c:983-996` 的 `GL_SU_SHIM_BODY`），
   而 shim 已把运行时组装好 ⇒ **不需要再改路由代码**。

---

## 6. 第二次点火（15:44）：**复现**，且这次拿到了 payload 日志

15:44:32 点火 → boot #1 → **uptime 181 s 又是 `rt_mutex_adjust_prio_chain+0xfa8`**（`Comm: libghostlock64`，`T21915`）
→ 自重启 → boot #2（`396417b8…`）。**两次都崩 ⇒ 这是确定性的，不是抽签。**

### 6.1 先补掉"读不到日志"这一步（否则永远是盲跑）

payload 日志在设备保护目录，**BFU 下 `run-as` 够不着**。但 **app 自己拥有这个文件**，所以让 app 把它读出来打进
logcat 即可，不需要用户先解锁：

```
adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez dumplog true
adb logcat -d -s GhostLock:V | grep 'PL|'
```

（新增 `MainActivity.dumpPayloadLog()`，`--ez dumplog true` 触发；实测抓到 **284 行**完整 payload 输出。）

### 6.2 日志直接点名了根因与崩点

```
[-] perf_event_open failed errno=13                         ×5（全部重试都失败）
[-] current task leak failed; forged waiter keeps init_task   ← ★ 文档里 +0xfa8 的确切前提
[*] owner pool: 1 tasks                                      ← 第一次建池只有 init_task
[*] [T+0ms] pre-W1 drain
[*] === W1: SELinux === target=0xffffff8002d240f8 mode=1 leaf=0
[*] owner pool: 5 tasks
[*] W2 owners: 5 fresh tasks from the pool                    ← W1 落地转 permissive 后 leak 才成功
[*] === W2: cred === target=0xffffff8035c23d98 mode=2 leaf=0
[*] owner pool: 5 tasks / W2 second owners: 5
[*] === W2: real_cred (fresh page) === target=0xffffff8035c23d90 mode=… leaf=0
[+] W2: both stores on the target (cred=1 real_cred=1); the pair is closed …
[*] W3: TIF_SECCOMP+mode attempt 1/6
[*] === W3: TIF_SECCOMP === target=0xffffff8035c23600 mode=1 leaf=1     ← ★ 崩在这一发
```

**三条硬结论：**

1. **崩点＝`W3`**（不再是推断）。W1 / W2-cred / W2-第二发全部成功，日志里有它们各自的 `=== … ===` 行。
2. **app 域的结构性差异＝`perf_event_open` 被拒**（`errno=13 EACCES`，且发生在 SELinux 还 enforcing 的时候）。
   `perf_event_open` 正是 `perf_find_task()`（找"我们自己的 task_struct"）的实现手段；被拒 ⇒
   `current task leak failed` ⇒ **伪造 waiter 只好继续用 `init_task`**。设备上 `perf_event_paranoid=-1`（内核侧是放开的）
   ⇒ 这是 **SELinux/app 域策略**的结果，不是 sysctl。
   **转 permissive 之后就恢复了**（`owner pool: 1 → 5`）——所以 W1 之后不再受此限。
3. **`leaf` 是 W3 的独有属性**（`main.c:510-529`）：`leaf=1`＝**唯一能写入"值 0"的 payload 臂**
   （`pselect_child_node = leaf ? 0 : 1`；`leaf=1` 要求 `fake_right==0`）。W3 要往 `TIF_SECCOMP` / `seccomp.mode`
   **写 0**，所以只能用 `leaf=1`；而 W1/W2 写的是非零页地址，用 `leaf=0`。
   **关键**：`process_has_seccomp()` 为假时 payload 会 `no app seccomp filter (adb/shell flow); skipping W3`
   —— 也就是说 **shell 流程从来不走 W3，这条 leaf/value-0 臂在本机从未被执行过**。

### 6.3 由此得到的修法方向（下一轮）

- **首选：绕开 W3 的 execve 前提**。W3 存在的唯一理由是源码注释写的
  "execve resets dispositions, so an exec'd shell still needs the W3 / TIF_SECCOMP path"。
  若让 `child_root_payload()` **不再 `execl("/system/bin/sh", …)`**，而是在**进程内**完成同等工作
  （它已经装好 `gl_install_sigsys_tolerance()`，且 `setresuid` 是唯一放行的凭据 syscall），
  就**根本不需要 W3**，崩点随之消失。代价：root 脚本（`main.c:2989` 的 `execl(sh, g_root_script_path)`）
  也是 execve，要做同样的"进程内化"才能彻底去掉。**这是本轮最有价值的结论。**
- **次选：把 leaf/value-0 臂做到至少"不崩"**。它在本机零验证，且崩在 `+0xfa8`。
- **低价值但便宜**：`GHOSTLOCK_W1_LEAF=1` 这条现成开关（`main.c:3923-3928`）本来可以拿 W1 来单独验证
  leaf 臂——但 `initialized` 奇偶守卫（gl154）会**拒绝偶数字节 0**，所以 W1 走 leaf 会被守卫挡下，
  验证不到 W3 的情形。**不要指望这条捷径。**
