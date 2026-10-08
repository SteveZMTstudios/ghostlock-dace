# round122 — AFU 的真实图景：不是"第一页拿不到"，而是**第二发的新页拿不到**

日期：2026-10-08 13:0x–13:3x ｜ 目标：**Shizuku（shell 域）× AFU**（Steve 口径：是 "and"，不是 "or"）

---

## 0. 一句话

我用**全部归档的枚举**把 `+0x4b8` 的语义改正回"**页不是我们的**"（推翻我自己 round120 的
"stamp 老化"），并由此推出 AFU 的**硬算术**；然后 13:09 的那一发在 AFU 下**跑到了 W2b 才失败** ——
**W1、W2 首笔、W2b 的回收全部成功**，唯一失败的是 `W2_SECOND_FRESH=1`（"另开新页"的第二发）。

---

## 1. 两个崩点各自的**指令级**语义（vmlinux 反汇编自证，不是推理）

```
ffffffc009737b6c: f9400b60   ldr x0, [x27, #0x10]   ; x0 = lock->waiters.rb_leftmost
ffffffc009737b70: b40005c0   cbz x0, ...             ; 0 是被"处理"的，不是崩点
ffffffc009737b74: f9401c08   ldr x8, [x0, #0x38]     ; x8 = w->lock     <-- +0x4b8 崩这里
ffffffc009737b7c: eb1b011f   cmp x8, x27             ; rt_mutex_top_waiter() 的 BUG_ON(w->lock != lock)
```
`x27` 的来源与 `+0x1b0` 同一模式：`ldr x27,[x28,#0x38]`（`x28` 在**内核栈**上 = 被 stamp 覆盖的死
`futex_wait_requeue_pi` 帧）⇒ `x27 = waiter->lock = 我们 stamp 里的 fake_lock`。

⇒ **stamp 把 `fake_lock` 送到了**；坏的是 **`page_base` 那页的字节**。

```
ffffffc00973786c: 88dfff68   ldar w8, [x27]         <-- +0x1b0 崩这里（x27 = [x28,#0x38]）
```
⇒ `waiter->lock == 0`：**那份 waiter 的 `lock` 字是 0**，即 **stamp 没送到/被覆写成 0**。

| pc | 含义 | n | 判定 |
|---|---|---|---|
| `+0x4b8` | `[lock+0x10]` 不是我们的 `page+W0_OFF(0x1180)` | **62** | **页不是我们的**（回收/接头 miss） |
| `+0x1b0` | `waiter->lock == 0` | 34（x27=0 占 33） | **stamp 没送到** |

---

## 2. 决定性判据：`x0` 的**形态**（62/62，没有例外）

模板写的是（`util.c:1755-1757`）：
```c
put32(p, S_LOCK + 0x00, 0);        /* wait_lock */
put64(p, S_LOCK + 0x08, S_W0P);    /* waiters.rb_root      = page+0x1180 */
put64(p, S_LOCK + 0x10, S_W0P);    /* waiters.rb_leftmost  = page+0x1180 */
put64(p, S_LOCK + 0x18, S_TASKP);  /* owner */
```
⇒ 若页是我们的且完好，`x0` 应为 `page+0x1180`（**内核**地址，低 12 位 `0x180`）。
**实测：`x0` 是用户地址 62/62，且低 12 位恒为 `0xff0` 62/62**（高位随 ASLR 变）。

低 12 位恒定 ⇒ **不是随机垃圾**；`0x0000007f…ff0` 是**用户栈指针**的指纹（`page+0x10` 对应一个
活 mm_struct 里形如 `start_stack/arg_start` 的字段）。⇒ **那一页不是我们的。**

> **我犯的推理错误（记录）**：round120 我用"`x27 == fake_lock`"推出"页是我们的"。
> 这是**非逻辑**：`x27` 只证明 **stamp 里那个 `lock` 字活着**，与 `page_base` 的归属无关。
> **通则：地址相等 ≠ 内容归属。**

另外我这一轮还踩了一个**自己的仪器 bug**：第一版 awk 在同一个 `$0` 上做了两次 `gsub`，第二次找不到
`x0 : ` ⇒ 把 `x27` 当成 `x0` 输出，于是"x0 == x27"看上去成立。**判定必须来自单一可核对字段、
且解析器要单独验证。**

---

## 3. 几何在 AFU 下**装不下**（硬算术，`common.h` 是官方口径）

`SKB_FRAG_SIZE = ORDER_SIZE = 16 KiB = 4 页`；`SKB_DATA_DELTA = -0xe80`；`SKB_FRAG_BIAS = 0`
（⇒ 布局自洽：锁在 `page+0xe80`、waiter 在 `page+0x1180`）。

| 项 | 量 | 页 |
|---|---|---|
| 回收 48 pairs × ~26 frags = 1248 frags | ×16 KiB | **≈4992** |
| presteal 池 40 pairs ≈ 1040 order-2 块 | ×4 页 | **≈4160** |
| **合计** | | **≈9152 页 ≈ 36 MB** |
| **AFU 实测 memfree**（本批 `state` 行） | | **3020–3760 页（11.8–14.7 MB）** |

`common.h:134-140` 自己写明代价：`presteal_pool(0)` 在目标 free 前**一条指令**释放 ~1040 个 order-2 块
⇒ *"the target block is one entry among a thousand and the reclaim used to queue only 416 frags"*
⇒ 于是把 reclaim 从 416 发加宽到 1248 发硬扫（**上游只 4 发**：两个 free 之间什么都不做，目标落在
PCP LIFO 头部）。**BFU 扫得到，AFU 扫不动。**

---

## 4. ★★★★★ 13:09 那一发：AFU **不是**第一页拿不到

`sweep-2026-10-08_130816` 的第一发（`gl223`，`PRESTEAL=2`，`PAIRS=48`，**未 panic**）：

```
[+] state pid=4869 ce=locked procs=429 memfree=13924 kB ... zone_free=3481 pcp_sum=958 pcp_max=457 high=452
[*] mcast route enter walk#1 page=ffffff8035174000 lock=ffffff8035174e80 ... restamp=50000
[*] mcast route done=1 calls=1 success=1 step=0 errno=0 restamps=21
[+] [ckpt] enforce=0 -- write LANDED before the join          ← W1 落地
[*] mcast route done=1 calls=1 success=1 step=0 errno=0 restamps=42
[+] [ckpt] enforce=0 -- write LANDED before the join          ← W2 首笔落地
[*] witness: worker forked pid=13239 (reads /proc/kpageflags as root)
[*] witness[W2b: repair init_cred+8]: page=ffffff8063140000 flags=0x8000 chead=1 -> HIT   ← W2b 的页是我们的
[*] witness[W2: real_cred (fresh page)]: page=ffffff802bf14000 flags=0x400 slab=0 buddy=1 -> MISS(buddy)   ×5
[*] witness[...]: window -4:0400 -3:0400 -2:082c -1:082c +0:0400 ... +4:5828 +5:5828 +6:082c
[-] page ... is NOT ours -- REFUSING to ignite on it (retry_write_stage will respray)
[-] second shot (fresh page) routed=0 (verified=0)
[-] W2 failed after 15 rounds
```

`0x400 = KPF_BUDDY`：**目标 4 页当时是"空闲在 buddy 里"** —— 不是被写坏，是**从没被我们取到**。
旁边是活的 anon/mapped 页（`0x082c` = MMAP|LRU|UPTODATE|REFERENCED；`0x5828` = SWAPBACKED|ANON|MMAP…）。

**⇒ 结论重写**：AFU 下 W1/W2/W2b 的回收**都能成**；**唯一系统性失败的是 `W2_SECOND_FRESH`
（"另开新页"的第二发）**，而它恰好是在机器已被 W1+W2 消耗过、`memfree≈13.9 MB` 时去要**新的一页**。

**并且**：因为 witness 闸门把"页不是我们的"变成**拒绝点火**而不是点火，**AFU 现在不再 panic**
⇒ AFU 迭代**不烧 panic 预算、不用反复重启**（本条本身是工程收益）。

---

## 5. 已落地的改动

| 改动 | 文件 | 说明 |
|---|---|---|
| `PAIRS` / `PRESTEAL` 变成显式臂 + **设备端按名字/按值校验** | `presteal-sweep.sh` | 原先 `GHOSTLOCK_PAIRS=48` **写死**在 KV 列表里 ⇒ 2026-10-07 的 `PRESTEAL=0` 臂**根本没生效**（它仍然喷 1248 个 frag）。校验不过就 `exit 6`。 |
| 单发有界驱动 | **`afu-shot.sh`**（新） | 一发一次，硬超时，判据取自**本发自己的日志**；含 AFU 闸门、配方按名/按值校验、日志重试归档。 |
| 交错 A/B 驱动 | `afu-geom-ab.sh`（新） | 几何臂（`PRESTEAL=0 PAIRS=6`）的配对运行器；本轮先跑一发即发现瞄错问题，已停。 |
| MEMORY.md 纠正 | `.workbuddy/memory/MEMORY.md` | 删掉"stamp 老化 = AFU 真因"，改为本文件第 1–3 节；历史过程移入 `ARCHIVE-MEMORY.md`。 |

---

## 6. 事先写下的判据 → 下一格

**臂 `slot1`**：`GHOSTLOCK_W2_SECOND=realcred` + `GHOSTLOCK_W2_SECOND_FRESH=0`
（第二发**复用同一页的 slot 1**，`LOCK2_OFF=0x2800` / `W02_OFF=0x2A00`；`util.c:1740` 原文：
*"This device grants one successful mcast route per boot, so the second shot of a two-write sequence
must reuse this page -- hence a byte-identical duplicate of the lock/waiter/task triple at a
different offset"*）。**它不需要任何新的回收。**

**判据（跑之前写死）**：
- 若 AFU 的堵点是"新页周转（压力下的第二次回收）"⇒ `slot1` 的日志必须出现
  `second shot (...)` **routed=1 verified=1**，并出现 **AFU 下第一次 `doors open`**；
- 若 `slot1` 也失败 ⇒ 堵点不是周转，而是 slot 1 自身（`LOCK2_OFF` 几何）或 cred 对闭合，
  下一格就是把 `LOCK2_OFF/W02_OFF` 的页内容与 slot 0 逐字节对比。

**另一条排队中的杠杆**：`GHOSTLOCK_MOVRECLAIM=<pages>`（MOVABLE 侧 order-0 流，靠"连续 4K 分配切开
目标 order-2 块"；源码注释明说**在 AFU 从未跑过**，而账本 D1 恰好说"没有池子时目标 4 页会落到 MOVABLE
链表"）。以及 `sweep` 自带的 TRIM 注记：回收要求 mm_struct SLUB **必须申请新页**，而 churn /
`am kill-all` 产生的空闲对象会让它复用旧 slab（历史实测 adb 67% vs Shizuku 14%）。
