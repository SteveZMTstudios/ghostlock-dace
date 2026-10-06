# round115 — 一把锁只走一次（gl180）+ **W3 的判据本身是坏的**（gl181）

> 本轮起点：round114 §11.2 的三条下一步。
> 结论有三条，其中第 3 条把前面的基准表**部分作废**。

---

## 0. 一句话

1. `MCAST_ROUTE_ATTEMPTS=8` 在**同一 slot** 上连打 8 次走查 ⇒ 改成"一把锁只走一次"（gl180）。
2. `verify_seccomp_probe_stage()` 在 W3 阶段**结构上永远不可能为真**（子进程被 root 后就不再服务管道）
   ⇒ 基准表里的 `W3 0/10` **至少有一部分是测量缺陷**；W3 的两次写可能早已落地。
3. harness 的采集窗口（固定 `sleep 8`）会**静默地**把一轮好运行打成 `w1_landed=0`——已经踩到并修掉。

---

## 1. gl180：把 mcast 内层 attempts 从 8 改成 1

`fops.c`：`#define MCAST_ROUTE_ATTEMPTS 8` → `mcast_route_attempts()`，默认 **1**，
`GHOSTLOCK_MCAST_ATTEMPTS` 可覆盖（1..8），并新增 `walk#N` 与 lock 的日志（"这一发落在哪把锁上"可数）。

理由（写进代码注释与配方）：走查对锁是破坏性的——`rt_mutex_adjust_prio_chain` 会把 stamp 里的 waiter
入 `lock->waiters`（改写 `rb_node`/`rb_leftmost`），`rb_erase` 再消费 entry。
**port 自己在 `util.c:1551` 就写过这条规则**（"a second pass over the same lock trips
rt_mutex_top_waiter() BUG_ON (observed: rtmutex_common.h:118, Comm: gl87)"），两 slot 页的设计也遵守了它，
只有这个 8 次循环没遵守。

**命中率代价为零**：把历史日志里所有 `mcast route won seq=` 统计一遍 —— **`seq=1` 250 次，`seq=2` 只有 6 次**，
而那 6 次全部是 `calls=0 success=0`（消费者在 seq=1 根本没被调度，锁还是干净的），不是"走查过但没存下"。
⇒ 内层重试几乎没有被用到，删掉它不损失任何东西，而 miss 现在由
`retry_write_stage → do_one_write → prepare_good_kernel_page()` **换新页**重来（新锁 + 新 owner）。

## 2. gl180 的真机结果（`bench-2026-10-03_205712`）—— **目前最深的一次**

```
W1 落地（[ckpt] enforce=0 -- write LANDED）
W2: cred attempt 1/3 → walk#2 route won；second write routed=0
W2: cred attempt 2/3 → walk#4 route won；walk#5 route won → second write routed=1
W2: cred attempt 3/3 → [GLROOT] payload: doors open          ← 子进程拿到 root
owner pool exhausted (walk_seq=6 of 6) -- rebuilding ...      ← gl179 的逻辑生效
[+] W2: both stores on the target (cred=1 real_cred=1); the pair is closed
=== W3: TIF_SECCOMP === walk#7 route won
=== W3: seccomp mode === walk#8 route won
[T+159644ms] PI route done                                    ← 历史最深的 last_stage（此前 12–155 s）
=== W3: TIF_SECCOMP === attempt 2/6 → walk#9 …
=== W3: seccomp mode === <spray> → panic
```

即：**W1 落地 = 1，doors_open = 1，W2 cred/real_cred 两发都落地（pair closed），W3 两次写两次 `route won`。**
唯一崩点是 W3 判定失败后重试那一发的 spray。

## 3. 崩点归属：两次 panic 都**不是**在我们自己的页上

| 运行 | 崩点 | `rb_leftmost` 读到 | `lock`(x27) 是不是我们的页 |
|---|---|---|---|
| 195555（gl179） | `+0x14b0` `BUG_ON(w->lock != lock)` | `ffffffc0222b3b18`（**内核栈**） | 是**本阶段**页（`slab_base+0xe80`） |
| 205712（gl180） | `+0x4b8` `Unable to handle kernel read` | `0000007fce52af87`（**用户地址**） | `ffffff803d430000+0xe80` —— **本轮日志里 0 次出现** |

第二条很关键：`ffffff803d430000` 在本轮 8 次 spray 的 `slab_base` 列表里**完全不存在**。
所以那条走查用的 `lock` 指针**不是**我们任何一次 spray 造出的页 ⇒ 它来自一个**被改写的 stamp**
（`waiter->lock` = stamp+0x38 被写成了别的帧里的值），也就是 round114 §4 那一类
（"stamp 帧被另一个内核入口改写"）。
⇒ round114 §11 把 `+0x14b0` 单独归给"同一把锁被走查两次"是**不完整的**：
**两种崩点都存在"走查读到的 waiter/lock 不是我们写的那一份"的可能**，而"页不是我们的"与"stamp 被改写"都能造成它。

## 4. ★ 本轮最重要的发现：**W3 的判据是坏的**

`verify_seccomp_probe_stage()`（`main.c:3571`）靠 `write(cmd_w, "F")` + 管道回读子进程的答案。
但 W2 的注释（`main.c:3141-3153`）自己就写了：

> 子进程一旦看到自己有特权凭据，`child_root_payload()` 就接管，**从此不再服务管道**。

而 **W3 永远发生在一次成功的 W2 之后** ⇒ 这个探测**在结构上永远拿不到答案**。
于是：W3 两次写 `route won` → 判定失败 → `attempt 2/6`（重 spray + `gl_build_owner_pool()`）→ 崩。
**"W3 0/10" 里有多少是真的没落地、有多少只是没被看见，此前从未被区分过。**

### 4.1 修法（gl181）：让子进程自己写判据

- `uid_beacon()` 扩展：读取**子进程自己**的 `/proc/self/status`，把
  `uid= euid= gid= pid= seccomp= seccomp_filters=` 写进 beacon 文件。
  为什么必须由子进程读：swap 之后它是 uid 0 / `u:r:kernel:s0`，**父进程 `ptrace_may_access()` 会失败**
  （uid 不同；permissive 不免除这个 DAC/uid 检查）。
- **只在 (uid, seccomp) 变化时写**：整轮 2–3 次微写，而不是每 200 ms 一次
  ——保留原注释警告的"beacon 扰动路由窗口"的规避，同时把答案带出来。
- 新增 `verify_child_seccomp_beacon()`，在 W3 循环里**优先**于管道探测使用（轮询 ≤1 s）。
- 配方新增 `GHOSTLOCK_UID_BEACON=1`（`"1"` = `$GHOSTLOCK_HOME/uid_beacon`）。

⇒ W3 现在有两个可能的结论，且都可观测：beacon 报 `seccomp=0`（落地）或一直 `seccomp=2`（真的没落地）。

## 5. harness 修复（都写成了代码，不是纪律）

1. **采集窗口**：原来固定 `sleep 8` 后取一次 `dumplog`。本轮 gl180 那次因此拿到 **0 行**、
   被打成 `w1_landed=0 doors_open=0 w3_bypassed=0`，而真实值是 `1/1/0`、`last_stage=159s`。
   现在改为**最多 5 次重试、每次 15 s，取最大的一份**，并以 `mcast route enter` 出现为收敛判据。
2. **W3 列**：接受第二条证据 `W3 beacon: the CHILD reports seccomp=0`。
3. 已按真实日志回填 `bench-results.csv` 的 205712 行（`1,1,0,1,159s`）。

## 6. ★★ gl181 点火（21:07）——beacon 给出确定的答案，并暴露出 W3 的**真机制**

```
walk#1..#3 (W1, W2 cred, W2 real_cred) → [GLROOT] payload: doors open
[+] W2: both stores on the target (cred=1 real_cred=1); the pair is closed
=== W3: TIF_SECCOMP === target=0xffffff80418eec00  → walk#7 route won
=== W3: seccomp mode === target=0xffffff80418ef460  → walk#8 route won
[-] W3 beacon: child still reports seccomp=2 after 1s      ← 可靠判据：没落地
（attempt 2/6: walk#9/#10 同样 route won，beacon 仍 seccomp=2）
（attempt 3/6: walk#11/#12 同样 route won）
```

⇒ **W3 不是"测量错觉"**：子进程自己读 `/proc/self/status`，三次尝试都报 `seccomp=2`。
而路由 **12 次全部 `route won`**。所以矛盾是精确的：**路由成功，但那个字没被改**。

### 6.1 原因：**形状的选择条件把"写 0"排除在外**

`util.c` 构造 payload 时：

```c
if (upstream_shape && write_right) {      /* ← 条件里有 write_right！ */
  /* YuKongA: pc = value, right = 0, left = target  → 无条件 *(target)=value */
} else {
  /* PeronGH: pc = target-8, right = value, left = 0 → 有条件 */
}
```

`write_right` 就是"要存的值"。日志逐字印出了它选了哪条：

| 阶段 | value | 日志里的形状 | 存储语义 | 结果 |
|---|---|---|---|---|
| W1 | `ffffff801c1fc100`（非零） | `[upstream shape]` `{pc=value, right=0, left=target}` | **无条件** `*(target)=value` | 落地 10/10 |
| W2 第二发 | `init_cred`（非零） | `[upstream shape]` | **无条件** | `pair closed` ✓ |
| **W3** | `0`（`leaf=1`） | `[perongh shape]` `{pc=target-8, right=0, left=0}` | **有条件**（`*(target)` 必须等于节点地址，否则写到 `target-8`） | **永不落地** |

**W3 要写 0，而"写 0"恰好把形状踢进了有条件的那条臂。** 这就是"W3 0/10"的真机制
——比"页归属/owner"解释力强得多，而且完全可测（beacon 就是判据）。

### 6.2 由此得到的 W3 修法（下一轮，单变量、无需新机制）

既然形状由"值是否非零"决定，而我们要的只是**目标字变成 0**，那就**给一个非零但低字节全 0 的值**：

* `seccomp.mode`（`+0x860` 处的 4 B int）：存 `0x0000000100000000`
  ⇒ 低 4 字节 `{00,00,00,00}` ⇒ `mode = 0`，且 `write_right != 0` ⇒ 走**无条件**臂。
* `thread_info.flags`（`task+0`，8 B）：TIF_SECCOMP = **bit 8** ⇒ 需要字节 0/1 的 bit8 为 0，
  即存 `0x0000000000010000`（低两字节 0 ⇒ bit0..15 全清；bit16 置位）。
  ⚠️ 这会顺带清掉其它低位 TIF_*（SIGPENDING/NEED_RESCHED/FOREIGN_FPSTATE…）并置起 bit16，
  **是否安全必须实测**，不能推理；先只在 `mode` 上做单变量，`flags` 单独一轮。
* 判据：beacon 报 `seccomp=0`。

> 这与 round114 的"页归属无证人""owner 复用"是**三条独立**的失败面：
> 页归属解释 `+0x4b8`/`+0x14b0` 的 panic；owner 复用解释 `+0xfa8`；
> **而 W3 从不落地的原因是这条——值 0 走了有条件臂。**

## 7. 下一步（顺序）

1. ★ **W3 值形状**（§6.2）：`seccomp.mode` 单变量 → beacon 判据。这是当前唯一挡住 root 的东西。
2. **消除 W3 重试引发的 panic**：判定现在可靠了，就不该为了判定而重 spray
   （beacon 可以在同一页上多等一会儿，而不是换页）。
3. `GHOSTLOCK_MCAST_STAMP=upstream` 干净重测（见 §3 的 stamp 改写线索）。
4. 之后才谈 95% 采样与"无 adb"闸门。

---

## 8. 状态提示（声音/振动）——两侧都做，因为"不许碰设备"是硬约束

用户要求：`重启后为了保持稳态不要触摸操作`，而用户**无法得知程序什么时候开始、什么时候结束**；
并指定了三个音效。前两条 cue 用 Windows Media，说明它要覆盖的是**电脑前的人**；但 release 场景没有 adb/PC，
所以两侧都实现了。

### 8.1 PC 侧 `work/alerts.sh`（有 adb 的开发/bench 回路）
* `play start|success|fail`；`wait [timeout]` 盯一轮点火并给 cue。
* 音效映射（可被 `ALERT_*` 覆盖，`ALERT_MUTE=1` 静音）：

  | cue | 音效 | 含义 |
  |---|---|---|
  | start | `Windows Proximity Connection.wav` | payload 真的开始跑了（第一条 `PL|`） |
  | success | `Windows Proximity Notification.wav` | 拿到 root / seccomp 被摘掉 |
  | fail | `chord.wav` | panic / 放弃 / 超时 |

* 播放用 **`ffplay -nodisp -autoexit`**（随 ffmpeg 提供，实测可用），后台执行以免阻塞轮询。
* `bench.sh` 把固定的 `sleep 260` 换成 `alerts.sh wait 330`：**有判据就提前结束**，等于顺带缩短等待。
* 判据刻意用"每几秒 `logcat -d` 一次"而不是流式读取：panic 会杀掉数据流**并清空 RAM 日志**，
  重新查询才活得下来；panic 那一路靠 `ro.boot.bootreason` 判。

### 8.2 ★ 顺带修掉一个真实事故：`adb wait-for-device` 会永久阻塞
21:35 那次点火，手表从 adb 上掉了（`adb devices` 为空），于是 harness **静默卡了 15 分 49 秒**——
既没有输出也没有声音，正好是"用户无法得知状态"的最坏形式。现在换成**有界等待 180 s**，
超时打印可能原因（线/电源/重启循环）并播失败音。这次事故本身就是加 cue 的最好论据。

### 8.3 手表侧 `Cues.kt`（无 adb / 无 PC，release 场景）
* `VIBRATE` 权限（normal 级，装机即授；已核对它真的进了 APK：`strings -el` 复核过
  —— 注意 AXML 里权限串是 UTF-16LE，普通 `strings` 会给出**假阴性**）。
* 三种**不看也能分辨**的节奏 + 音（`STREAM_ALARM`，媒体音量低也听得见）：
  1 短脉冲＝开始；两段升调＝成功；两段沉重＝失败。
* 挂点：
  * **start** → `BootReceiver`：arm 被消费、payload 即将执行时（`Cues.start`）。
  * **终态** → `ExploitService` 的状态轮询收尾（`Cues.success` / `Cues.fail`）。
  * **panic 那一路无法自报**（内核先死），所以"**上一次没跑完**"的失败提示放在**下一次开机的
    `BootReceiver`**：在清理 per-boot 状态**之前**读 `Jailbreak.stage`，若既非空、也不是
    `done`/`dry-run`，就播失败音。两条路径合起来覆盖所有结局，且都不需要碰设备。
* 设计原则与 `ScreenWake`/`Notif` 一致：best effort，任何异常只记日志，绝不影响点火。

## 9. gl182：W3 的 `seccomp.mode` 单变量（值形状修法）

`GHOSTLOCK_W3_MODE_VALUE=0x100000000`：
* 非零 ⇒ 走**无条件**臂（`write_right != 0`）；
* 低 4 字节为 0 ⇒ `*(mode_target)` 的 4 字节 = 0 ⇒ `seccomp.mode = 0`，
  同时 `struct seccomp` 的 `filter_count` 变成 1（装了一个 filter 的正常值）。
* `mode == SECCOMP_MODE_DISABLED` 让 `secure_computing()` 立即返回，且跨 `fork()`/`execve()` 继承
  ⇒ **`thread_info.flags`（TIF_SECCOMP）本轮故意不动**，保持单变量。
* 实现：`g_fake_right_override` 只在这一次 `do_one_write` 周围设置并还原
  （W2 的 swapcred 路径也用这个全局量，不能泄漏）。

## 10. ★★ gl182 点火（22:02）——无条件臂选对了，但露出这条臂的**隐含前提**

```
[-] W3 mode value = 0x0000000100000000 -> UNCONDITIONAL arm; its low 4 bytes 0x00000000 land in seccomp.mode
[*] === W3: seccomp mode === target=...cf460 mode=1 leaf=0
[*]   pi_tree = {pc=0000000100000000 right=0 left=ffffff80431cf460} -> 0x...7c4 *(target)=value [upstream shape]
...
oops: Unable to handle kernel WRITE to read-only memory at virtual address 0000000100000000
pc : rb_erase+0x140        lr : rt_mutex_adjust_prio_chain+0x5a4
x27: ffffff8043ccce80      x1 : ffffff8043ccce88 (= fake_lock + 8)
call trace: rb_erase+0x140 → rt_mutex_adjust_pi+0x174 → __sched_setscheduler
```

* 崩点从 `+0x4b8`/`+0x14b0`/`+0xfa8` 变成 **`+0x5a4`（经由 `rb_erase+0x140`）**，而且 oops 地址
  **恰好等于我们给的 value**。⇒ **形状切换生效了**，失败面因此换了。
* 读法：`*(target) = value` 这一发是成功的；崩的是**同一条臂的附带重连**——
  `__rb_change_child(node, tmp=rb_left=target, parent=pc&~3=value, root)` 要把 `target` 写进
  `parent` 的 child 槽，而 **`parent` 就是 value** ⇒ 往 `0x100000000` 写 ⇒ 写只读内存。
* ⇒ **这条臂的隐含前提是"`value` 必须是一个可写地址"**。上游的用法正好满足：
  `value = page + 0x100` 是我们自己 spray 的页，重连落在自己的页里（`util.c` 的注释原话：
  "its relink lands inside our own page (because parent == value)"）。
  而 `0x100000000` 不是地址。

### 10.1 由此得到两条硬结论（下一轮按这个走）

1. **`seccomp.mode` 用本原语写不出 0。** 要写 0 就得让 value 的低 4 字节为 0；
   要活下来就得让 value 是可写地址；而可写地址（页地址）的低 4 字节**不可能是 0**
   （那要求 4 GB 对齐，本机只有 2 GB 物理内存）。两条要求互斥。
2. **`thread_info.flags`（TIF_SECCOMP = bit 8）却可以清掉**，而且这才是真正需要的那一位：
   存一个**页对齐地址**（裸 `page_base`，不带 `+0x100`）到 `task+0`：
   * 页对齐 ⇒ `(value >> 8) & 1 == 0` ⇒ **bit 8 必为 0** ⇒ TIF_SECCOMP 清除；
   * value 是页地址 ⇒ 附带重连落在我们自己的页里 ✓（不会崩）；
   * 内核快路径就是查 `_TIF_SECCOMP`：清掉这一位等于**根本不进入 `secure_computing()`**，
     跨 `fork()`/`execve()` 的"重新挂上"也是挂这一位 ⇒ 与 mode 是否为 0 无关。
   * ⚠️ 代价必须实测：一次 8 字节 store 会把 bit 0..11 清零（SIGPENDING / NEED_RESCHED /
     NOTIFY_RESUME / **FOREIGN_FPSTATE**）并把地址的高位置进 flags。**FOREIGN_FPSTATE 值得警惕**
     （FP/SIMD 状态恢复），所以这一轮的目标是**只做 flags 单变量**并盯 system_server/子进程存活。
   * 实现：需要一个新的"value = 裸 base"记号（现有 `leaf=0` 会给 `base+0x100`）。

---

## 11. ★★★ 撤回 §4 的结论：**beacon 测错了 task**（thread ≠ 我们写的那个 task_struct）

### 11.1 事实

22:25 那次点火（`bench-2026-10-03_222522`，gl183）拿到了第一份**完整**的 beacon 行：

```
W3 beacon line after 1s: uid=10089 euid=10089 gid=10089 pid=5757 seccomp=2 seccomp_filters=1 comm=[ghostleaf_01234]
```

而**同一次运行的父进程**刚刚打印过 `W2: both stores on the target (cred=1 real_cred=1)`。
子进程仍然报 `uid=10089`。

### 11.2 原因：Linux 上**线程各有自己的 task_struct**

`cred` 与 `seccomp` 都是 **per-task** 的。而：

* W2/W3 写的是 `child_task` —— 来自 `perf_find_task()`，也就是**子进程主线程**（thread-group leader，
  所以 `tid == pid`）的 task_struct；
* `uid_beacon` 是一个 **pthread**，它有**自己的 task_struct**。

⇒ beacon 里读 `/proc/self/status`，读的是**一个从来没有被写过的 task**，
所以它**必然**永远显示 `uid=10089 / seccomp=2`——即使整条链完美。

⇒ **§4 的结论（"三次尝试都报 seccomp=2 ⇒ W3 确实没落地"）必须撤回**：那个数字对 W3 的结果没有证明力。
（同理，它也不能用来证明 W2 失败——`uid=10089` 只是 beacon 线程自己的 uid。）

### 11.3 修法（gl184）

beacon 改为读 **`/proc/<getpid()>/status`**，即 **leader**（`pid == leader 的 tid`），
那正是 `child_task`。行格式改成互不混淆的键：

```
thr_uid=.. thr_seccomp=.. lead_ok=.. lead_uid=.. lead_seccomp=.. lead_filters=.. lead_errno=.. comm=[..]
```

判决改为落在 **lead_\*** 上，并且有了一个**新的强证据**：

| 观察 | 含义 |
|---|---|
| `lead_ok=1 && lead_seccomp=0` | **W3 落地**（我们写的那个 task 的 mode 变 0） |
| `lead_ok=0` | leader 的 status **读不到了** ⇒ 它的 uid 已经变成 0（beacon 线程仍是 10089，跨 uid 的 `ptrace_may_access` 失败）⇒ **W2 落地**（而且这条通道从此对该 run 失效，必须如实报"无法判定"，不能当成功） |
| `lead_ok=1 && lead_seccomp=2` | W3 真的没落地（这一次是有证据的） |

`bench.sh` 的 W3 判据串同步改成 `W3 beacon: THE TASK WE WROTE (the leader) reports seccomp=0`。

### 11.4 教训（第二次栽在同一件事上）

> **判据本身可能是错的，而且比 exploit 错了更难发现。**
> 第一次是"用管道问一个已经不再服务管道的子进程"（§4），第二次是"用线程的 per-task 状态代表进程主线程的状态"。
> 两次都是"看起来有判决、其实测的不是那件事"。
> ⇒ 以后加任何判据，必须能回答：**这个读数属于哪个 task？谁写的它？两者是不是同一个？**

### 11.5 顺带确认：`doors_open` 也要重新审视

`[GLROOT] payload: doors open` 的打印者身份尚未钉死（22:25 那次它在
`file channel: listener forked pid=11264` 之后出现，而 victim 子进程 pid=5757）。
在把它当作"拿到 root"的证据之前需要先确认它由**哪个进程**打印——这正是同一个"读数属于谁"的问题。

---

## 12. gl184（22:35）：**修好判据后的干净判决**——W2 被证实，W3 被重新证实不落地

```
W3 beacon line after 1s: thr_uid=10089 thr_seccomp=2 lead_ok=1 lead_uid=0
                                  lead_seccomp=2 lead_filters=1 lead_errno=0 comm=[ghostleaf_01234]
  -> leader uid=0 seccomp=2: W3 is NOT in effect on the task we write
（attempt 1/6、2/6、3/6 三次完全一致；父进程同期打印 `W2: both stores ... (cred=1 real_cred=1)`）
```

1. **`lead_uid=0` ⇒ `child_task`（我们写的那个 task）真的被 root 了。**
   这是 **W2 第一次被独立证实**：此前它只有父进程自己说的 `both stores`（那是"路由成功"，
   不是"生效"）；现在由一个**同进程内的另一个 task** 读出 `uid=0`，也就是 cred 指针真的被换掉了。
2. **`lead_seccomp=2` ⇒ W3 在正确的 task 上确实没落地**（形状 A，3/3 一致）。
   ⇒ §11 撤回的是**证据链**，不是结论；**实质结论现在被正确判据重新证实**。
3. ★ 我在 §11.3 写的推论 `lead_ok=0 ⇒ W2 落地` **是错的**：beacon 线程与 leader **同属一个
   thread group**，`ptrace_may_access()` 有 `same_thread_group()` 短路，所以即使 leader 是 uid 0
   **也读得到**。好在 `lead_uid` 本身就是比"读不到"更强的直接证据——判据仍然成立，只是理由要改。
4. `comm` 未变 ⇒ 形状 A 也没碰到 comm ⇒ **结论：形状 A 根本没有对 target 产生可观测写入。**
5. 本轮 `last_stage=187s`（史上最深）、673 行日志；崩点仍是 `+0x4b8`（某次 W3 尝试的 spray）
   ⇒ **头号阻塞仍然是那一类**，而不是 W3 的写原语。

### 12.1 收敛后的局面

| 阶段 | 状态 | 证据 |
|---|---|---|
| W1（SELinux） | ✅ | `[ckpt] enforce=0`（读 selinuxfs，独立于写） |
| W2（cred/real_cred） | ✅ | **`lead_uid=0`**（同进程另一个 task 读出的 uid） |
| W3（seccomp） | ❌ | `lead_seccomp=2` ×3；`comm` 未变 ⇒ 形状 A 无写入 |
| 端到端存活 | ❌ | `+0x4b8` 那一类在 34–187 s 之间随机杀轮 |

⇒ 两条待办，优先级如下：
1. **`+0x4b8` 那一类**（杀轮的主因）：round114 §10.1 的页归属证人——现在**可行**，
   因为 W2 落地后 `child_task` 是 uid 0（**已验证**）⇒ 它可以读 `/proc/kpageflags`；
   通道用 `fork()` 前建的 `MAP_SHARED` 匿名页面即可（子进程是 `fork()`，`main.c:3193`，无 exec），
   **零 syscall**。先只做"读 + 判决 + 打日志"，确认判决与后续是否崩相关，再接成闸门。
2. **W3 的写**：形状 A 观测不到写入 ⇒ 只剩形状 B，而它要求 `value` 是可写地址。
   因此 `mode`（要 4 个零字节）无解；可试的是 `thread_info.flags` 的 TIF_SECCOMP（bit 8）：
   存**裸页对齐地址**（`(value>>8)&1==0` ⇒ bit8 必清，重连落在自己页里）。
   ⚠️ 代价：一次 store 清 bit0..11（含 FOREIGN_FPSTATE）并置高位 ⇒ **活任务的未验证改写**，须单变量实测。

---

## 14. DIRECT 触发（用户提出）：省时成立，但先踩了三个坑

### 14.1 为什么成立
payload 配的就是 BFU 流程（`GHOSTLOCK_CE=locked`），而**手表从未解锁**⇒ 它想要的状态就是它已在的状态；
重启原本只用于"到达 BFU + 满足 BootReceiver"。核实 app **本来就支持 headless 触发**
（`MainActivity.kt:73/176-179`：`--ez autorun true --es mode w1` → `startRun(mode)`）
⇒ `am start --ez autorun true --es mode jailbreak` 即可起 payload，**无需重启**。

实测：**3 分 31 秒/轮**（reboot 路 7–11 分），`w1_landed=1`。

### 14.2 坑①：陈旧的 `ro.boot.bootreason` 会**误判并打断正在跑的点火**
不重启 ⇒ 该属性仍是**上一轮 boot** 的原因（`kernel_panic,oops`）⇒ `alerts.sh` 在 **8 秒**喊 FAIL，
harness 提前收工，**把一轮正在跑的点火打断在半路**，并**把设备留在 permissive**。
修：`alerts.sh` 先采样 `boot_id`，**只有 boot_id 变了**才信 bootreason 的 panic；
并识别 payload 自己的终局串（`REBOOT NOW` / `W2 failed after` / `runner exited rc=`）。

### 14.3 坑②：DIRECT 模式没人负责恢复 SELinux
reboot 模式是"重启本身"把 `selinux_state` 复位掉的；direct 模式没有这一步，
而 payload 自己会喊 `SELinux restore through root FAILED (enforce=0 checkreqprot=1) -- REBOOT NOW`。
修：harness 收尾**检查 `enforce/checkreqprot`，不达标就重启并重新核验**（铁律#1）。
（本轮已按此恢复并核验：`enforce=1 checkreqprot=0 bootreason=reboot,shell ss=1`。）

### 14.4 坑③：`score()` 会捡到上一轮 pstore 里的旧 oops
⇒ `panic` / `crash_site` 改为**以 boot_id 是否变化为门禁**（未变 ⇒ `panic=0` / `crash_site=none-boot-unchanged`）。

### 14.5 这一轮同时也是 **W2 独立证人的首次生效**
```
[*] child uid = 10089 (0x00002769) -- NOT rooted
[*] W2 witness: beacon lead_uid=10089 lead_seccomp=2 -- NOT rooted      ← 判决来自 leader，不经过路由
[-] W2 failed after 15 rounds
[*] mcast route done=0 calls=0 success=0 step=55                        ← 路由根本没起来
[bridge] runner exited rc=1                                             ← 干净退出，没有 panic
```
★ 注意 direct 模式的**可能代价**：跑在"热"系统上，W2 的 consumer 一次都没被调度（`calls=0`）。
这正是 `bench-results.csv` 新增 `trigger` 列的意义——两种工况不能混在一起统计。
现状：**reboot n=22（w1 20、doors_open 11 = 50%）、direct n=1**。


---

## 13. ★★★ 两个只读分析兵的结论（反汇编 + 判据审计）——含一条对我 §10 的推翻

### 13.1 反汇编（ground truth）：**被 erase 的是 stamp 里的节点**，gl182 是 ARM-LEFT 的第二发

`rt_mutex_adjust_prio_chain` 的 `rb_erase(node, lock->waiters)` 用的是 **`tree_entry`**，
而 `MCAST_STAMP=port`（默认）会把 triple **写进 stamp**；fops.c 的 `shape_b`（只有 `GHOSTLOCK_MCAST_SHAPE=b` 才为真）
决定它的形状 ⇒ 默认：

```
stamp 的 tree_entry = { pc = (target-8)&~3, rb_right = value, rb_left = 0 }   →  rb_left == 0  ⇒  ARM-LEFT
              +0x70 : str x8,[x11]   *(target 或 target+8) ← rb_right (= value)        ← 落地的那一发
              +0x140: str x9,[x8]    *(value)             ← node->pc (= target-8)      ← 仅当 rb_right != 0
```
gl182 的现场逐条吻合：oops FAR `= 0x100000000` **正是我们给的 value**，`x8 = value`，`x9/x10 = target-8`。

⇒ **§10 里"这是形状 B 的附带重连"的解释是错的**（那条臂在 gl182 那次根本没被走到）。
⇒ 唯一活下来的结论，而且更精确：**`value` 必须是已映射的可写地址**（否则 `+0x8c`/`+0x140` 崩）；
   并且 `value ∈ {1,2,3}` 会污染树根。
⇒ **`MCAST_STAMP=port` 是 load-bearing**：上游不写这个 triple，而默认路径下**就是这个 triple 被出树**。
⇒ **"形状 A 为什么观测不到写入"没有定案**：ARM-LEFT 的 `+0x70` 本来就该执行 `*(target)=0`。
   ⇒ §6/§10 里"形状 A 写不出 0"的机制说法**撤回**，改成"形状 A 的零写入**成因未定**（运行时/观测问题）"。

### 13.2 `g_last_write_routed` **既非充分也非必要**
它只是"`sched_setattr` 返回了 0"。所以：
* 可以**为 1 却零写入**（游走没走到我们的节点，见 13.1 的未定案）；
* 也可以**为 0 却已写入**（写在返回之后、崩溃之前）。
⇒ `w2_ok` 里用它宣布 `both stores on the target` 是**不成立的**；W2 的落地判据应该用**独立读数**
（beacon 的 `lead_uid==0`，22:35 已验证可得）。

### 13.3 判据审计：同一 bug 类**至少还有三处活着**
1. ★ `g_last_write_routed` 当 W2 成功判据（唯一会**假报** W2 成功的判据）——优先级最高；
2. `root_watchdog()` 是 pthread，读的是**它自己**的 cred ⇒ 在"只 swap leader"下**永不触发**（默认关，但注释把人带反）；
3. `verify_leaf_dir_stage()` 与 W3 的探测**同一条死管道**（只在 `!tcp_route_selected()` 时走到）。
另有：`alerts.sh` 的成功判据串过期（**成功音永不响**，已修）；
`perf_find_task()` 的地址**无内容校验**（"对象可能不是你以为的那个"的总根源）；
Kotlin `jailbroken = (stage=="ready")` 而 `from_app.sh` **无条件**写 `ready`（可报"越狱成功"但 `su` 不可用，
真正的端到端检查 `runAsRoot()` 存在却没接进去）。
`doors open`：出厂配方下由**子进程主线程**（alarm 路径）打印 ⇒ 是"leader 被 root"的**弱证据**，
**不是** pair 关闭或 W3 成功的证据。

### 13.4 我自己修掉的第三处：`crash_site` 列取错了行
规则改为"**取 payload 自己那个 oops 块（`Comm: libghostlock64`）里的 `pc:`**"——因为
`bench-2026-10-03_223557` 的 pstore 里**前面有一个无关的驱动线程 oops**（`Comm: irq/187-qcom-sl`，
`__alloc_pages_slowpath`，40 s），我们的那次在 253 s。已回填两行：
`220241 → rb_erase+0x140`（正是 13.1 的 `+0x5a4` 站点）、`223557 → rt_mutex_adjust_prio_chain+0x4b8`。

### 13.5 已落地（gl185，`c32b2eb7890eea9e`）
* **页归属证人，阶段一只读**：W2 落地后子进程是 uid 0（已验证）⇒ 由**已 root 的 leader fork 出 worker**
  读 `/proc/kpageflags`；通道是 **fork 前的 `MAP_SHARED` 匿名页**（零 syscall，不进入路由窗口）。
  判决 HIT/MISS，并打 **pfn 窗口（d=-4..+6）**——把一个错的 pfn 换算与"reclaim 真的没命中"区分开。
* beacon 现在同时报 **leader 的 comm**（审计指出原来那一个是 beacon **线程**的 comm ⇒ "comm 未变"没有证明力）；
  这也让 W3-0/leaf-dir 写 `child_task+COMM_OFF` 的落点第一次变成**可观测**的。

---

## 15. ★★★★ 更正："死在 spray 内部"是**误读**；崩的永远是 route 自己的走查

### 15.1 证据：三次崩溃的调用栈逐帧相同
```
rt_mutex_adjust_prio_chain+0x4b8 (或 +0x14b0)
  rt_mutex_adjust_pi+0x174 -> __sched_setscheduler+0xdf8
  -> __do_sys_sched_setattr -> invoke_syscall -> el0_svc
```
`bench-2026-10-04_012557` / `bench-2026-10-04_000113` / `bench-2026-10-03_195555` 三次一致。
而 `sched_setattr` 在 payload 里**只有一个来源**：route 的 consumer 线程
（`consumer_thread()` -> `sched_setattr_tid()`）⇒ **崩溃永远发生在我们自己那次 route 的走查里**。

### 15.2 为什么日志看起来"停在 spray"
payload 的 stdout 经 app 镜像落盘，**panic 会丢掉管道里未取走的那段**；而 route 的几行
（`waiter futex done` / `mcast route enter` / `route won`）正好是紧挨崩溃的最后几行。
⇒ **日志尾部截断 ≠ 崩在 spray 内部**。§11/§14 里那些"死在 spray"的判断**属于误读，撤回**。
（实测佐证：012557 的日志文件 119 行，而 logcat 里 `PL|` 一条都没有。）

### 15.3 两个家族（用"崩溃时的 fake lock 页"对比"日志里最后一次 spray"）
| 轮 | 崩溃 `x27` 的页 | 日志最后一次 spray 的页 | 判读 |
|---|---|---|---|
| 000113 | `ffffff804c4d0000` | `ffffff804c4d0000` | **同一页** ⇒ 就是那次 spray 之后的 route |
| 195555 | `ffffff80429c4000` | `ffffff80429c4000` | **同一页** ⇒ 同上 |
| 012557 | `ffffff802cdac000` | `ffffff8046d10000` | **不同页** ⇒ 它用的锁**不在本轮任何 spray 里** |
| 205712 | `ffffff803d430000` | （不在本轮任何 slab_base 列表里） | 同上 |

* **家族 A：崩在我们刚造的那页上** ⇒ 页本身有问题（reclaim 未命中 / 页内容被改写）。
  **这正是证人闸门能拦下的一类。**
* **家族 B：崩在一个本轮从没造过的锁上** ⇒ 来自**被改写的 stamp**
  （`waiter->lock` 被另一个内核入口改写），或上一阶段的残留。
  **闸门对它无效**（它不是我们刚用的那页）⇒ 闸门是改进，不是万能药。

### 15.4 本轮附带修掉的两处 harness 问题
1. watcher 的每次 adb 调用**加 8 s 超时**：panic 重启期间 `adb shell` 会阻塞，
   实测因此**漏掉 bootid 变化**、白等满 330 s；
2. start 判据放宽到也认 **app 自己**的日志行（payload 的 stdout 镜像在快速 panic 时可能一条都没进
   logcat —— 实测文件 119 行 / logcat 0 行）。

