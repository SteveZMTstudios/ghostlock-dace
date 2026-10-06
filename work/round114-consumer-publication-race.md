# round114 — app 域 PI-walk panic 的真凶：**consumer 发布顺序竞态**（gl178）

> 起因：round111 §F 猜测"spray 扣住上千页只初始化一页"。本轮用反汇编 + 上游源码 + 现场寄存器把这条猜测**证伪**，
> 并找到一条**确定性可修**的竞态。
> 修复：`gl178`（`main.c` + `fops.c`，2,378,744 B）。

---

## 1. 先把 §F 的猜测处理掉（它是错的）

round111 §F 的推理是"spray 一次扣住 ~1040–1248 个 frag 页，而 `build_frag_page()` 只写被 reclaim 的那一页"。
读代码后 **三个事实否掉它**：

1. **每一次 send 都用同一个 `iov`**（`util.c:2265` 区：`iov.iov_base = skb_buf; iov.iov_len = SKB_SEND_SIZE;`
   在 **循环外** 只构造一次）。⇒ **所有 frag 页的内容逐字节相同**，不存在"未初始化页"。
2. `SKB_FRAG_COUNT = 1`、`SKB_FRAG_SIZE = ORDER_SIZE = 16384`（`common.h:113-115`）⇒ 每次 send 写 **4 个页**，
   而构造循环 `for (chunk = 0; chunk < SKB_FRAG_SIZE * SKB_FRAG_COUNT; chunk += SKB_FRAG_SIZE)` 把同一套布局
   在**每 4 KB 重复一次** ⇒ 4 个页都有布局。
3. 偏移是自洽的：`SKB_DATA_DELTA = -0xe80`、`LOCK_OFF = 0x0E80` ⇒ `fake_lock = base - 0xe80 + 0xe80 = base`；
   `SKB_LINEAR_PREFIX = 0xe80`、`SKB_FRAG_BIAS = 0` ⇒ 缓冲偏移 `b` 映射到页偏移 `b - 0xe80`。
   日志印证：`page=ffffff8067d70000 lock=ffffff8067d70e80` ⇒ `lock = page + LOCK_OFF`。

⇒ **"每页都写 0 以求安全跳走"这个修法在本设计里是空操作**，而且会破坏我们真正需要的那页。**撤回。**

## 2. 崩点再钉一次：读的是**页**里的锁，不是栈里的 waiter

`boot_dace.img`（偏移 0x1000 = Image）里按 `find_walk.py` 的字节串命中 `Image+0x1737b74`，用
`llvm-objdump` 反汇编 `rt_mutex_adjust_prio_chain`（`Image+0x17376bc`，长 0x14c0）：

```
1737b4c:  cmp  x27, x13
1737b50:  b.eq 0x17389e4
1737b54:  add  x8, x27, #0x18
1737b58:  ldar x8, [x8]          ; x8 = *(lock+0x18)          ← owner（acquire）
1737b5c:  and  x8, x8, #~1
1737b60:  cmp  x8, x5
1737b64:  b.eq 0x17389ec
1737b68:  tbz  w20, #0x0, 0x1737b88
1737b6c:  ldr  x0, [x27, #0x10]  ; x0 = lock->waiters.rb_leftmost   ★
1737b70:  cbz  x0, 0x1737c28     ; ★★ 生存条件：这一个 qword 为 0 就安全跳走
1737b74:  ldr  x8, [x0, #0x38]   ; x8 = waiter->lock            ★ 崩在这
1737b78:  str  x0, [sp, #0x20]
1737b7c:  cmp  x8, x27           ; 一致性检查 waiter->lock == lock
1737b80:  b.eq 0x1737c2c
```

这段与 `rt_mutex_top_waiter()` 逐条对应：

```c
static inline struct rt_mutex_waiter *rt_mutex_top_waiter(struct rt_mutex *lock) {
	struct rb_node *leftmost = lock->waiters.rb_leftmost;
	struct rt_mutex_waiter *w = NULL;
	if (leftmost) { w = rb_entry(leftmost, ...); BUG_ON(w->lock != lock); }
	return w;
}
```

⇒ 布局是 `wait_lock@0x00(4B) → waiters(rb_root_cached)@0x08 → owner@0x18`，
**`lock+0x10` = `waiters.rb_leftmost`**，`x27` = `struct rt_mutex *lock` = **我们的 fake lock**（地址页对齐 + LOCK_OFF ✓）。

同时把 `+0xfa8` 也钉了：`Image+0x1738664` = `ldr w11, [x11, #0x2c]`，其值来自 `[x9+0x10]`（rb_left），
上下文是 `rt_mutex_enqueue` 的 `rb_insert` 循环 —— 即 port 注释里那条
"`rb_left == target` 让节点在 `task->pi_waiters` 里成为坏公民，`rb_first()` 顺着 rb_left 走进 selinux_state 再掉出映射"。

## 3. 现场寄存器说明"页是我们的，只是锁字被污染"

bench 那次（`work/bench-2026-10-03_183959/`）：

```
x27 = ffffff8047f64e80   (低 12 位 = 0xe80 = LOCK_OFF)   ← 我们的 fake lock
x0  = 0000007ff9c02f87   ← 从 lock+0x10 读出来的 rb_leftmost，是【用户栈地址】(奇数)
pc : rt_mutex_adjust_prio_chain+0x4b8    lr : max_tt_usecs+0x614e（符号对不上 ⇒ lr 也不是真函数）
```

`x27` 的形状对得上我们的 fake lock，所以"页不是我们的"（§F 的猜测）**解释力不足**；
真正要解释的是：**为什么 `lock+0x10` 里会有一个用户栈地址**。

## 4. 真凶：consumer 的发布顺序

`main.c` 的 consumer 每次点火这样发布状态：

```c
atomic_fetch_add(&consumer_calls, 1);
atomic_store(&consumer_release_ack, seq);   /* ← ① 先发布 ack */
atomic_store(&consumer_inflight, 1);        /* ← ② 再发布 inflight */
long sched_ret = sched_setattr_tid(tid, consumer_nice);   /* ③ 走查在这里 */
```

而路由侧的"排水"（`fops.c:70 tcp_wait_for_consumer_idle`）是：

```c
for (spin...) if (atomic_load(&consumer_release_ack) == seq) break;   /* 等 ① */
atomic_store(&punch_consume_go, 0);
while (atomic_load(&consumer_inflight)) yield;                       /* 等 ② */
```

**① 早于 ②** ⇒ 路由线程可以在观察到"新鲜的 ack"之后，读到**上一轮遗留的 `inflight == 0`**，
于是判定"consumer 已经空闲"、**在走查还在飞行时离开窗口**，接着做 `pr_info()`（`write(2)`，f2fs 深路径）
＋ `log_sync()`（`fsync`）—— **而路由代码跑在 waiter 线程自己的栈上**（见 `waiter_thread()`：futex 返回后
直接 `do_multicast_fake_lock_route()`，`self == waiter_tid`）。

这次内核入口会把 stamp 所在的那批栈字重写成**它自己帧里的内容**，其中最显眼的就是
`__arm64_sys_setsockopt` 帧里的 `optval` —— 那正是**用户态的 `stamp[264]` 数组地址（0x7ff…）**。
于是走查把用户地址当 `rb_leftmost` 读出来 ⇒ `ldr x8,[x0,#0x38]` 取用户地址 ⇒
`Unable to handle kernel read ... at virtual address 0000007ff9c02fbf`。**与现场逐字吻合。**

另外注意：**不能**把"`setsockopt` 返回 0"当门。实测 `stamp_ret = -1 / stamp_errno = 99 (EADDRNOTAVAIL)`
是**每一次都如此**（run9/run12/run13/bench 全部），因为内核先 `copy_from_user` 把 stamp 写进死帧、
**再去校验源地址是否是本机地址**——这个"失败"恰恰是设计的一部分（上游 `ROUTE_OK` 也接受
`stamp_result != 0`，只要 `consumer_success > 0`）。我差点加上这道门，会把路由整个废掉。

## 5. 修复（gl178）

```c
/* consumer：inflight 必须先于 ack 发布 */
atomic_store(&consumer_inflight, 1);
atomic_store(&consumer_release_ack, seq);
...
/* 走查（含 futex 兜底）真正返回之后，才推进 done_seq */
atomic_store(&consumer_done_seq, seq);
atomic_store(&consumer_inflight, 0);

/* 路由：两个条件都要，inflight==0 单独不够（它也可能是上一轮的旧值） */
for (spin...) if (atomic_load(&consumer_inflight) == 0 &&
                  atomic_load(&consumer_done_seq) == seq) break;
```

* 新增 `consumer_done_seq`（`main.c` 定义 + `common.h` 声明 + `reset_main_route_state()` 复位）。
* 排水循环**保持在纯用户态**（只有 `yield`；此前用 `usleep` 的写法本身就会毁掉 stamp，
  pselect 路由里还留着那一段，见 §7）。

## 6. 真机验证

见 §8（本轮点火结果）。

## 7. 尚未处理 / 已知同类隐患

1. **pselect 路由**（6.6 用，本机未选）的排水是 `usleep(1000)` 轮询 `inflight`（`fops.c:974-979`）——
   同样是"在 waiter 线程上做内核入口 + 只看 inflight"，同类竞态。**本机跑不到，未改**（不改不能测的代码）。
2. **tcp 路由**共用 `tcp_wait_for_consumer_idle`，所以已随本次修复受益。
3. **`rt_mutex_adjust_prio_chain+0xfa8`**（enqueue 的 rb_left 遍历）在 `GHOSTLOCK_W1_UPSTREAM_SHAPE=0`
   （perongh leaf shape，`rb_left = 0`）下**本应消失**，但 run11 实测仍崩 —— 因为那时的崩点其实是
   本次这条竞态（同一 `+0x4b8`）。修复后应重测这条单变量。
4. `TASK_SECCOMP_OFF` 的四个候选值（0x8E8 / 0x9C8 / 0x800 / **运行时 0x860**）仍未独立验证。

---

## 8. 第一次验证（gl178，19:35）—— 竞态修好了，露出**第二个**确定性失败

```
== score: w1_landed=1 doors_open=1 w3_bypassed=0 panic=1 last_stage_ms=131s
          crash_site=rt_mutex_adjust_prio_chain+0xfa8
```

**这是 app 域目前走得最远的一次**（此前都在 12–30 s 崩，崩点 `+0x4b8`）：

```
=== W1: SELinux === → mcast route won seq=1 → [ckpt] enforce=0 -- write LANDED
owner pool: 6 tasks   owner[0..5]=0xffffff804465ec00 … 0xffffff8064cc6c00
=== W2: cred ===    → route won seq=1 → [ckpt] write LANDED
second write target=…990 mode=2 (same page, no respray) → route won seq=2
[GLROOT] payload: doors open                       ← ★ 子进程真的拿到 root
[+] W2: both stores on the target (cred=1 real_cred=1); the pair is closed
[-] ORACLE child exit: signalled=1 sig=31          ← 子进程被 SIGSYS(31) 杀死（app 域 seccomp，已知）
[-] SELinux restore through root FAILED ... REBOOT NOW
=== W3: TIF_SECCOMP === target=0xffffff8044659200 mode=1 leaf=1
[T+131104ms] heap spray start → panic +0xfa8
```

崩点从 `+0x4b8` 变成 `+0xfa8`，说明 §5 的修复确实拿掉了前者。

### 8.1 第二个根因：**owner 池只有 6 格，而这一轮用了 7 次走查**

`main.c` 里 `GL_OWNER_LEAKS_MAX = 6` —— 池**硬上限 6**（`GHOSTLOCK_LEAKS` 最大也只能给 6）。
每个 owner 是一个 `gl_owner_leaker` 线程 leak 自己得到的**真 task_struct**。

日志里的走查计数：`mcast route won` 共 **7** 次
（W1 ×1；W2-cred：cred + 同页第二发 = 2 次/尝试 × 3 次尝试 = 6；W3 第 1 发）。
`util.c:1437-1439` 按 `g_walk_seq % g_owner_count` 发 owner 且**只增不减** ⇒ 第 7 次走查
**回绕到 owner[0]** —— 而 owner[0] 已被 W1 走查过（它的 PI 树被就地改写）⇒
`rt_mutex_adjust_prio_chain+0xfa8`（`rt_mutex_enqueue` 的 `rb_left` 遍历撞上前一次走查留下的
悬空 waiter）。**与 port 里那条最古老的签名逐字一致。**

而日志里只有**一次** `owner pool: 6 tasks` —— 说明现有的"按阶段重建"（`main.c:4137/4162/4600/4653/4802`）
覆盖不到 **`retry_write_stage()` 内部**的多次走查：W2-cred 一个阶段内就走 6 次。

### 8.2 修复（gl179）：在**每一次走查之前**按需补池

`do_one_write()` 里、`run_main_route_threads()` 之前：

```c
  if (g_owner_count >= 2 && g_walk_seq + 2 > g_owner_count) {
    pr_info("owner pool exhausted (walk_seq=%d of %d) -- rebuilding ...",
            g_walk_seq, g_owner_count);
    gl_build_owner_pool();
  }
```

* `gl_build_owner_pool()` 会**新起 6 个 leaker 线程**，每个 leak 自己的 task_struct ⇒
  **重建得到的是真正没被走查过的 owner**（不是同一批），而且它会 `g_walk_seq = 0`（gl174 的改动）；
* 只在"这个池已经供不起本次走查"时重建 ⇒ 线程增长上界 = 每 6 次走查多 6 个 parked 线程；
* W1 之前 `g_owner_count == 0` ⇒ 条件为假 ⇒ 行为不变（仍回退 init_task）。
* 另外补了前置声明（`do_one_write` 在定义之前调用）。

## 9. 未解决：**子进程被 SIGSYS(31) 杀死**才是现在挡住 root 的那一环

`[-] ORACLE child exit: signalled=1 sig=31` + `[-] NO root channel reachable`：
子进程拿到 root（`doors open`）之后，**exec 出来的东西仍带 app 域的 seccomp filter** ⇒ 被 SIGSYS 杀掉
⇒ `su`/通道没发布 ⇒ payload 自带的 SELinux 恢复也做不了（`REBOOT NOW`）。
这正是 W3 存在的理由（`fork()` 在 `seccomp.mode != 0` 时重挂 `TIF_SECCOMP`）——
**W3 落地是唯一出路**（round107/round111 已论证），而 W3 现在是"能路由、但被 owner 耗尽打断"。
所以 gl179 若把 +0xfa8 拿掉，下一个要看的就正是 W3 的两次写能不能真正落地。

---

## 10. ★ 更正 round111 的核心结论：**崩点上的 `x27` 不是我们的 fake lock**

round111/round109 断言"`x27` 低 16 位恒为 `ce80` = `page + 0xe80` = `LOCK_OFF` ⇒ `x27` 就是我们的 fake lock"。
**用同一轮的 route 日志可以正面否掉它。** 第二次 gl178 点火（`work/bench-2026-10-03_194612/`）里，
全部 6 次 route 打印的 page/lock 是：

```
W1            page=ffffff8037690000 lock=ffffff8037690e80
W2 cred       page=ffffff80476d8000 lock=ffffff80476d8e80
W2 第二发     page=ffffff80476d8000 lock=ffffff80476da800   (= page + LOCK2_OFF)
W2 第二次尝试 page=ffffff803a4e4000 lock=ffffff803a4e6800
W3 TIF_SECCOMP page=ffffff80456a8000 lock=ffffff80456a8e80
W3 seccomp mode page=ffffff8042a84000 lock=ffffff8042a84e80
```

而 panic 的 `x27 = ffffff8026face80` ⇒ 页 `ffffff8026fac000` —— **不在上面任何一页里**。

`page + 0xe80` 是个**通用偏移**，不是我们的签名：spray 的目标 slab 是 1024 B 对象 × 16/16 KB ⇒
偏移 `0xe80` = **对象 #3 内部 +0x280**；若那页是**活着的 mm_struct slab**，`*(+0xe80+0x10)` 就正好是
mm_struct 的一个字段，而 mm_struct 里到处是**用户态地址**（`start_stack` / `arg_start` / `env_start`）——
实测 `x0 = 0x0000007fe1234f87`（奇数、用户栈区）**完全吻合**。

⇒ **真相是 port 自己的 WITNESS 注释里写的那条**（`util.c:1689` 起）：

> "a reclaim that missed looks exactly like one that hit -- the difference surfaces only as a kernel panic
> inside the walk (**rt_mutex_adjust_prio_chain reading a stale mm_struct**). **Every miss is therefore fatal**,
> which is why AFU cannot simply be retried."

也就是说：**`+0x4b8` 这一类崩 = 走查拿到的 `lock` 指针不是我们的页**（来自一次 reclaim 未命中的阶段的残留
stamp），于是它读到一个 **活的 mm_struct**，把里面的用户地址当成 `rb_leftmost` 再去解引用。
这同时解释了为什么它**概率性**、为什么 `x27` 形状"看起来像"我们的锁、以及为什么 `W1` 常能过
（开机刚起、内存干净，reclaim 命中率高）而 `W2/W3`（13 s 后、机器已被搅动）常丢。

### 10.1 由此得到的、必须做的一件事
`prepare_good_kernel_page()` **至今没有任何"这页是不是我们的"证人**（`prepare_kernel_page ok` 只验我们自己
选的值的奇偶）。而现有证人 `verify_payload_page()`（`util.c:1707`）**在 app 域不可用**：
它要 `/proc/kpageflags`（0400 root-only），而且 `--pagectl` 已经测出这页上该文件对连续 11 个 PFN 返回同一个常量。

**唯一可行且可落地的设计**（下一步）：**让已经拿到 root 的子进程当证人**。
W1 之后 permissive、W2 之后子进程是 uid 0 —— 把 `base` 通过已有的 uid/nonce 管道交给它，由它读
`/proc/kpageflags` 判断 `COMPOUND_HEAD && !SLAB && !BUDDY`；**不过关就重 spray、不点火**。
这样"miss"从**致命**变成**安全重试**，也正是 `retry_write_stage` 想做的事却做不到的前提。
（W1 自己那次没有 root 子进程，只能沿用现状——但 W1 实测 10/10。）

---

## 11. gl179 点火（19:55）：又换了一个失败面 —— **`BUG_ON(w->lock != lock)`**

`runner sha=e32575c9e67e`（确认 gl179 就位）、`w1_landed=1`、`last_stage_ms=9s`（停在 W2-cred 的第一次 walk）。
`bootreason = kernel_panic,bug`：

```
------------[ cut here ]------------
kernel BUG at kernel/locking/rtmutex_common.h:118!
Internal error: Oops - BUG: 00000000f2000800 [#1] PREEMPT SMP
pc : rt_mutex_adjust_prio_chain+0x14b0/0x14c0        ← 函数末尾的 BUG()
Code: d4210000 17ffffe4 97feb8e1 d4210000 (d4210000) ← brk #0
Call trace: rt_mutex_adjust_prio_chain+0x14b0 → rt_mutex_adjust_pi+0x174
            → __sched_setscheduler+0xdf8 → __do_sys_sched_setattr
x27: ffffff80429c4e80      ← = 本阶段 slab_base(ffffff80429c4000) + 0xe80 = 我们的 fake_lock ✓
x0/x8/x9/x28: ffffffc0222b3b18   ← 内核栈地址（另一个线程栈上的 waiter）
```

`rtmutex_common.h:118` 是 `rt_mutex_top_waiter()` 里的 **`BUG_ON(w->lock != lock)`** —— 而 **port 自己早就见过它**
（`fops.c:1551` 注释："a second pass over the same lock trips rt_mutex_top_waiter() BUG_ON
(observed: rtmutex_common.h:118, Comm: gl87)"）。

### 11.1 三个崩点其实是**同一处读取**的三种表现

| 崩点 | 同一个 `ldr x0,[x27,#0x10]`（= `lock->waiters.rb_leftmost`）+ `ldr x8,[x0,#0x38]`（= `w->lock`）读到什么 | 结果 |
|---|---|---|
| `+0x4b8`（run10/11/13/bench-183959/194612） | `rb_leftmost` = **用户栈地址**（`0x7ff…`，奇数）| `Unable to handle kernel read` 致命 |
| `+0x4b8`（bench-193555） | `x27` 的页**不在本轮任何 route 的 page 列表里**（`page+0xe80` 落进**活 mm_struct slab 的对象内部**，字段是用户 VA）| 同上，但**页根本不是我们的** ⇒ 上一阶段 reclaim miss 的残留 |
| `+0x14b0`（gl179，19:55） | `x27` = **本阶段的页**（`slab_base+0xe80` ✓），但 `rb_leftmost` 指向一个 **内核栈上的 waiter**，`w->lock != lock` | `BUG_ON` |

⇒ **统一的一句话**：**我们的锁在 `waiters.rb_leftmost` 上不是"我们的、且属于这把锁的"节点。**
两种成因都指向 **"同一把锁被走查了两次"**（port 早已记录过这个结论）：
第一次走查把 stamp 的 waiter 入树/出树，`rb_leftmost` 被改成指向**某个内核栈上的节点**；第二次走查再读，
就拿到 `w->lock != lock`（BUG）或（当那页已经被换掉/根本不是我们的）直接 fault。

### 11.2 因此下一轮要做的事（按性价比排序，都已具体到代码位置）

1. **保证"一把锁只被走查一次"**（最直接）：`fops.c` 的 `MCAST_ROUTE_ATTEMPTS=8` 重试循环、
   以及 `retry_write_stage()` 的 15 次重试，都可能在**同一把锁**上再点火。
   最小改动：每次 `do_one_write()` **只用一次 walk**（消费者没点火 → 换新页重来，而不是在同一页上重试），
   并在日志里把"这一发在哪把锁上"打出来，让"重复"可见。
2. **给页归属做证人（把 miss 从"致命"变成"安全重试"）**：见 §10.1 —— 用已经拿到 root 的子进程读
   `/proc/kpageflags` 判定 `base` 是不是我们的（`COMPOUND_HEAD && !SLAB && !BUDDY`）。
   `verify_payload_page()` 已有实现，只缺"给谁跑、怎么把 `base` 送过去、不过关就重 spray"这三步。
3. `GHOSTLOCK_W1_UPSTREAM_SHAPE=0`（`rb_left=0` 的 leaf shape）现在可以**干净重测**了：
   run11 那次是 0x4b8（竞态）污染的，而 +0xfa8 的那一类（`rt_mutex_enqueue` 的 `rb_left` 遍历）
   在"一把锁只走一次"之后才有意义。

### 11.3 设备终态
三次点火都 `panic`，但每次都收在 `enforce=1`、`checkreqprot=0`、`system_server=1`、`payload=0`、`magiskd=0`，
新建文件标签 `u:object_r:shell_data_file:s0`、**无循环**（`armed` 在第一次开机就被消费）。
