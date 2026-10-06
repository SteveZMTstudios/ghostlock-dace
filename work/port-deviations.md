# 端口偏离台账（PORT DEVIATION LEDGER）

> 为什么有这份文件：这个端口是从上游 `YuKongA/ghostlock-app`（`support/util.cpp`）改出来的，
> 但**长出了三个上游没有的机制**。它们都是为绕开某个症状加的，而症状常常被记下来了、
> **理由没有**——于是工作树就变成了民间传说：上下文一长，谁都说不清"这一坨到底为什么在"。
> 所以每个偏离都必须有条目：**WHAT / WHY / EVIDENCE / SWITCH / STATUS**，
> 任何一次实验改变了其中任何一项，就回来更新。代码里同一份台账在 `util.c` 顶部。

---

## 0. 基线：上游的 prepare() 收尾

```c
sendmsg(pcp_shaping_sv[0], &msg, 0);          // 先占一个 frag 块
pin_to_core(main_cpu); sched_yield() x4;
close(pre_ctx.memfds[i]);                      // 批量释放 mm_struct slab
close(post_ctx.memfds[i]);                     // （除最后一个）
close(spray_ctx.memfds[i]);                    // 步长 objs_per_slab
close(pcp_shaping_sv[0]); close(pcp_shaping_sv[1]);   // 释放那个 frag 块
sched_yield() x4;
close(leak_fd);                                // 目标 slab free
for (i = 0; i < SKB_RECLAIM_SENDS /*=4*/; i++) sendmsg(reclaim_sv[0], &msg, MSG_DONTWAIT);
```

要点：**shaping free 与目标 free 之间什么都没有**，目标块因此压在 PCP 的 LIFO 顶端，
上游整个 reclaim 只要**一个 socketpair、4 次 sendmsg**。

上游常量：`MM_ORDER=3`（32 KiB slab）、`SKB_SEND_SIZE=65536`、`SKB_RECLAIM_SENDS=4`。
本端口在 dace 上：`MM_SLAB_ORDER=2`（16 KiB slab）、`SKB_SEND_SIZE=20096`、
`SKB_RECLAIM_PAIRS=64`（默认 48）× ~26 sends。

---

## D1 — `presteal_pool()`　开关 `GHOSTLOCK_PRESTEAL`（默认 1，=0 关闭）

| | |
|---|---|
| **WHAT** | 在 mm_struct spray 期间**持有** ~1040 个 order-2 块，然后在 `close(memfd_leak)` 前**一次性全放**。一个 buffer 干两件事。 |
| **WHY（持有的那半边）** | 抽干 MIGRATE_UNMOVABLE 的 order-2 池，逼 spray 的 slab 页走 `__rmqueue_fallback()`，从而把被偷的 pageblock 重新标成 UNMOVABLE。**没有这一步，目标那 4 页会被丢到 MOVABLE 的 pcp 链表上，UNMOVABLE 的 skb frag 永远取不到它。** |
| **WHY（释放的那半边）** | 把 `pcp->count` 顶过 `high`，于是目标页的 `free_unref_page_commit()` 走 `free_pcppages_bulk()` 落到 buddy；在 buddy 上 reclaim 自己的分配才可能耗尽 UNMOVABLE、触发 `move_freepages_block()`。 |
| **上游有吗** | 没有。上游靠纯 LIFO 顺序。 |
| **EVIDENCE** | 2026-10-01：`PRESTEAL=0` 在 BFU 照样 ROOT（3 次 walk 全 `won seq=1`）⇒ **不是 BFU 的正确性必需品**；而 `PRESTEAL=0` **不能修 AFU**（AFU 仍第一次 walk panic）⇒ **也不是 AFU 的元凶**。 |
| **STATUS** | 保留为默认（BFU 已证），但**必要性未证**。不要当成承重结构，也不要无实验地删掉。 |

---

## D2 — `flush_pcp_burst(pre-close)`　开关 `GHOSTLOCK_FLUSH` bit0（默认开）

| | |
|---|---|
| **WHAT** | 在 `close(memfd_leak)` 之前，每个 slab 戳一个 `prepare_ctx` memfd（制造一次 full→partial 转变）。 |
| **WHY** | `__slab_free()` 会把每次 full→partial 送进 `put_cpu_partial()`；累计量超过 `s->cpu_partial` 后 `__unfreeze_partials()` 把**空的**交 `discard_slab()`、其余挪到 node partial 链表——顺便把 `n->nr_partial` 抬过 `min_partial`，这是**后来"最后一个对象被释放"能走 `slab_empty` 分支**的前提；否则目标 slab 会永远停在 frozen-and-empty。 |
| **上游有吗** | 没有。 |
| **EVIDENCE** | 2026-10-01：`FLUSH=0` 在 BFU **可复现地 panic**（早先 gl101；本轮 gl122、gl123 配 `PRESTEAL=0` 各一次）⇒ **bit0 是承重的**。 |
| **STATUS** | **保留。** 想"简化"掉它之前，先重跑 `FLUSH=0`。 |

---

## D3 — `flush_pcp_burst(post-close)`　开关 `GHOSTLOCK_FLUSH` bit1（默认开）

| | |
|---|---|
| **WHAT** | 同一套戳法，在 `close(memfd_leak)` **之后**再跑一遍，用互不相交的 slab。 |
| **WHY** | 文档写的理由是：它是唯一能把"在最后一次 free 时已经 frozen-and-empty"的目标 slab 回收回来的手段。 |
| **EVIDENCE** | **每一次观测到的运行都打印 `post=0`** —— 它从来没有真的戳到过 slab。 |
| **STATUS** | 保留（无害，事实上不生效）。**重要含义：`FLUSH=1` 与 `FLUSH=3` 在本设备上等价**，所以别去解读那个 `3` 的含义。 |

---

## 附：两个"容易忘、但会在别处咬人"的事实

1. **`prepare_kernel_page ok` 不证明页是我们的。**
   它只检查我们**自己选的** `fake_right` 落在 `selinux_state.initialized` 上的那个字节非 0。
   它**不验证** reclaim 是否真把 `base` 那块页拿回来了 —— payload 页在整条链里**没有任何证人**。
   因此**一次 miss 必然以 panic 收场**（AFU 现状就是这么来的：
   `[slab] target slab discarded` ✓、`reclaim 1248` ✓、`prepare ok attempt=1` ✓，
   然后第一次 walk 撞在陈旧 mm_struct 上）。

2. **W1 存的是 `base+0x100`，它的字节 2 落在 `selinux_state.initialized` 上。**
   那个字节为 0 会**静默剥掉此后所有新建 inode 的 SELinux 标签**
   （磁盘属性 `u:object_r:unlabeled:s0`，**重启不修**；蓝牙的 `bt_config.conf` 就是受害者）。
   校验必须**按阶段**判定（`target == data_addr(SELINUX_ENFORCING)`），**不能按路由判**——
   W1 走的是 mcast，按 `pselect_custom_write` 判会让校验静默失效（这正是它的历史 bug）。

---

## 现在的 prepare 收尾顺序（本端口）

```
[presteal hold 1040 blocks]                     ... spray ...
pin_to_core(CORE); yield x4
churn_report_and_idle_gate()                    <-- /proc 读，窗口外
mm_slab_probe()  (F0)                           <-- /proc 读，窗口外
close(pre memfds) / close(post memfds-1) / close(spray memfds)     <-- 批量 free
[if FLUSH&1] flush_pcp_burst("pre-close", off=0)                    D2
close(pcp_shaping_sv[0..1]); yield x4                              <-- shaping free
[if g_diag>=2] diag_snap("F5")                 <-- 现在是 diag-only（本轮改）
[if g_diag>=2] mm_slab_probe()   (mm_probe5)   <-- 现在是 diag-only（本轮改）
[if PRESTEAL && !HOLD] presteal_pool(0)          D1
close(memfd_leak)                                                  <-- 目标 free
[if FLUSH&2] flush_pcp_burst("post-close", off=objs_per_slab)      D3（实际不触发）
reclaim: sendmmsg 48 pairs x ~26
```

> 注：`pcp_shaping` 与目标 free 之间现在只剩 `sched_yield()` 和 `close()`（默认 `g_diag=0`）。
> 本轮把原本**无条件**执行的 `mm_slab_probe()`（`/proc/slabinfo`：seq_file + kvmalloc + 遍历所有
> cache）移出该区间，是朝上游对齐的一步；但实验证明它**不是** `FLUSH=0` 崩机的原因
> （gl123 + `FLUSH=0` 仍 panic）。

---

## 未解问题（按优先级）

1. **AFU 稳态**（第一优先级）。已排除：reclaim 广度、D1（presteal）、窗口内 /proc 读。
   下一步：照上游**逐行重写**这段顺序（把 D1/D2/D3 逐项做成开关），
   在 **BFU churn 试验台**上重测——先弄清"哪些机制真有必要"，再谈 AFU。
2. `FLUSH=0` 到底为什么在 BFU 会崩（机制层面），目前只知道"会崩"。
3. D1 是否存在任何场景下的必要性（目前两头都没证据）。
4. 用户报的"解锁后按任意按钮无反应"：解锁后 `MemFree` 仅 17 MB，`am kill-all` 后回到 319 MB
   —— 低内存/LMK 抖动是首要嫌疑，与 exploit 的因果链未查。

---

## 附二：从内核源码（5.15 mm/slub.c）核实到的两条事实（2026-10-01）

用户提示"设备是 GKI，能弄到大部分源码"后，直接核对了 `__slab_free()` / `discard_slab()` /
`put_cpu_partial()` / `__unfreeze_partials()` 的语义。

### 1. `num_slabs` 证人**不含糊**（原以为含糊，其实不是）

```
static void discard_slab(struct kmem_cache *s, struct page *page) {
        dec_slabs_node(s, page_to_nid(page), page->objects);   // n->nr_slabs--
        free_slab(s, page);
}
```

`n->nr_slabs` **只**由 `dec_slabs_node()` 递减，而后者**只在 `discard_slab()` 里**被调用。
以下情形都**不会**递减 `nr_slabs`：
- slab 变空但 `n->nr_partial < s->min_partial` → 作为空 partial 保留；
- slab 变空且 `!prior` 且启用 cpu partial → `new.frozen = 1` 后 `put_cpu_partial(s,page,1)`；
- 本来就在冻结状态的 slab → `FREE_FROZEN` 直接返回。

⇒ `/proc/slabinfo` 的 `num_slabs -1` 意味着**那块 slab 真的被 discard、4 页真的回到了 buddy**。
所以 **AFU 的失败是确定的"reclaim 没拿到那 4 页"**，而不是"slab 压根没被释放"。

### 2. D2 的精确机制（终于有源码依据了）

```c
if (unlikely(!new.inuse && n->nr_partial >= s->min_partial))
        goto slab_empty;          /* 只有这里才会 discard_slab() */
```

且 `MIN_PARTIAL = 5`（`min_partial` 由 `set_min_partial()` 按 CPU 数在 5..10 之间定）。
`__unfreeze_partials()` 是**唯一**同时做这两件事的地方：
- 对非空页 `add_partial()` → `n->nr_partial++`（**抬过 `min_partial` 的唯一途径**）；
- 对"空且 `nr_partial >= min_partial`"的页 `discard_slab()`。

而 `put_cpu_partial()` 只在 `oldpage->pobjects > slub_cpu_partial(s)` 时才把旧链交给
`__unfreeze_partials()`。**D2（`flush_pcp_burst(pre)`）就是靠制造足够多的 full→partial 转变
把这条链灌满、逼出一次 drain。** 这就是"为什么必须有它"的机制级答案。

> 可检验预测：`FLUSH=0` 崩机的机制应当是"目标 slab 被留在 frozen 状态、4 页**从未**回到 buddy"。
> 检验方法只有一行——跑一次 `FLUSH=0`，看日志里 `[slab] target window ... -> discarded`
> 还是 `TARGET SLAB NEVER FREED`。（注意：若显示 discarded，则这个预测被否掉，
> 说明 FLUSH=0 是别的原因，需要另找。）

### 3. payload 页证人（`/proc/kpageflags`）：接线成功，但**本机的返回值不可信**

新增 `verify_payload_page()`（`gl_dace124/125`，`GHOSTLOCK_DIAG>=1` 且需 root）：
按 `pfn = (base - DIRECT_MAP_BASE) >> 12` 读 `/proc/kpageflags`，期望"HIT = COMPOUND_HEAD、
非 BUDDY、非 SLAB"。

实测（BFU，root，`--spray-only`）**异常**：`pfn-4 .. pfn+6` 这 11 个连续 PFN 返回**完全相同**的
`flags=0000000100000000`（bit 32，不是任何已定义的 KPF）；另两次单点读分别得到 bit 20
（KPF_NOPAGE）与同一个 bit 32。**连续 11 个 pfn 同值**说明这份 `/proc/kpageflags` 没有按
PFN 给出真实 page flags（要么索引/偏移假设错，要么该文件在本内核被 stub 掉）。

⇒ **证人目前不可用**，用它得出的任何"命中率"都无效。下一步要么先用"已知页"标定
（root 下 mmap 一页 → `/proc/self/pagemap` 得真 PFN → 读该 PFN 的 kpageflags 看是否合理），
要么换一个安全 oracle。

### 4. 顺带：为什么一直没有安全 oracle

一次 miss 必然 panic（walk 会解引用陈旧页里的垃圾指针），所以整条链**没有可重试性**。
要拿到"命中率"这种可迭代的量，必须有一个**不经过 walk** 的观测通道 —— 这正是上面那个
证人的目的，也是 AFU 目前无法逐次迭代的根本原因。

---

## 附三：`PHYS_OFFSET` 标定结果（2026-10-01，`--pagectl`，gl_dace126/127/128）

### 结论：本机 `PHYS_OFFSET = 0x40000000`（1 GiB），**不是 0**

`/proc/iomem`（root）：

```
40000000-456fffff : System RAM          52917000-5fffffff : System RAM
45f1b000-45ffefff : System RAM          61f00000-7edfffff : System RAM
46300000-4aafffff : System RAM          80000000-bfffffff : System RAM
40010000-427fffff : Kernel code         42a70000-42d6ffff : Kernel data
MemTotal: 1816976 kB                    block_size_bytes=0x8000000 (128 MiB)
```

**独立交叉验证**：exploit 自己打印的 `init_cred image=ffffffc00ab7cab8 alias=ffffff8002b7cab8`。
取 **linear alias** 的偏移 `0x2b7cab8`（43.4 MiB）加上 `memstart=0x40000000` 得
`0x42b7cab8` —— **正好落在 `Kernel data 42a70000-42d6ffff` 区间内**。所以
`va = DIRECT_MAP_BASE + (phys - 0x40000000)`，即

```
pfn(va) = ((va - DIRECT_MAP_BASE) >> 12) + 0x40000
```

（我原先写的 `(va - DIRECT_MAP_BASE) >> 12` 少了 `0x40000`。）

### `/proc/kpageflags` 本身是好的

用一个**我们自己的匿名页**标定（root 下 `/proc/self/pagemap` 给出真 PFN）：

```
pagemap=81000000000b2fee present=1 pfn=b2fee
pfn=b2fee* flags=0000000000005828 count=1  slab=0 buddy=0 mmap=1 anon=1 uptodate=1 lru=1
```

flags 完全合理（匿名、已映射、在 LRU、uptodate、引用计数 1），而且相邻页各自独立返回。
⇒ **文件可用**，之前"11 个连续 PFN 同值"是因为我没加 `0x40000`、读到的是**内存空洞**（返回 0 或常数）。

### 仍未解释的异常（明确的开放问题）

拿泄漏的 `task_struct` 地址测，**三个候选偏移全部返回 `flags=0, count=0`**：

```
VA ffffff80679e0000  rel pfn=679e0
  +0x40000 -> pfn=a79e0  flags=0   (phys 2.62 GiB，按 iomem 落在 System RAM 里)
  +0       -> pfn=679e0  flags=0
  +0x80000 -> pfn=e79e0  flags=0
```

但 **W2 明明能写中 `child_task+0x790/0x798`**，所以该地址**低位一定是真的**。
于是只有两种可能：
1. 泄漏出来的地址**不是线性映射的别名**（exploit 自己就在区分
   `init_cred image=…` 与 `alias=…` 两套映射），而 `flags=0` 说明它落在
   非 managed 的 carve-out（qseecom / adsp / display / CMA 这些 reserved-memory 节点在
   `/proc/iomem` 里是 System RAM 的**子节点**，`grep 'System RAM'` 看不到）；
2. 我对 kpageflags 的读法仍有误。

**下一步（不需要解锁）**：不要再用猜的 `memstart`。exploit 自己已经知道"某个 phys ↔ 某个 virt"的
一对实例（`kernel_phys_load` 与 offsets 里的 kernel image 符号），应当**从这套既有关系里导出
va→pfn**，然后拿 `init_cred` 的 linear alias 做判据（它必定在 `Kernel data` 区间内且是 SLAB 页）。

---

## 附四：`panic_on_oops=0` 实验（2026-10-01，重要且**有限**）

动机：一次 miss 必然 panic ⇒ 整条链没有可重试性。若能把 oops 变成"只杀进程"，就能迭代。

### 结果：oops 确实变成非致命，但**只多换到一次探测**

设 `echo 0 > /proc/sys/kernel/panic_on_oops`（root，BFU）后，跑那个**必崩**的配置
（`FLUSH=0 PRESTEAL=0`）：

```
[ 1445.871340] [  T727] Unable to handle kernel paging request at virtual address 1cf40000879ce02c
[ 1445.871456] [  T727] Internal error: Oops: 0000000096000004 [#1] PREEMPT SMP
[ 1445.872233] [  T727] CPU: 1 PID: 727 Comm: gl129
[ 1445.872256] [  T727] pc : rt_mutex_adjust_prio_chain+0xfa8/0x14c0
```

**设备活了下来**：`bootid` 未变、uptime 从 1401 连续涨到 1488、只有 `gl129` 那个任务死了。
⇒ **`panic_on_oops=0` 确实把"崩机"降级成"杀进程"**。

### 但随后的状态是**被污染的**

同一次启动里紧跟着出现第二个 oops，而且类型变了：

```
[ 1446.801876] [T30262] Internal error: Oops - BUG: 00000000f2000800 [#2] PREEMPT SMP
```

注意是 **`Oops - BUG`**（`BUG()` 触发的），说明第一次 oops 把 PI/futex 的内部状态留在了
不一致的状态；随后再跑一次**已知良好**的配置（`FLUSH=1 PRESTEAL=1`）时：

```
[ 1522.789190] [ T4699] Internal error: Oops - BUG: 00000000f2000800 [#3] PREEMPT SMP
→ 设备从 USB 上消失，自行重启（新 bootid → BFU）
```

### 结论（诚实版）

| 手段 | 换到什么 | 代价 |
|---|---|---|
| `panic_on_oops=0` | 一次 miss 变成**可观测**（oops 记在 dmesg，设备不倒）| PI 状态被污染，**下一次尝试会 BUG 并重启** |

⇒ 它**不是**免重启的迭代循环，最多算"每启动多一次观测"。要真正做逐次迭代，仍然必须
有一个**不经过 walk** 的 oracle（见附三的未解异常）。

**副作用提醒**：`panic_on_oops` 会保持到重启为止；本实验后设备已自行重启，该值已复原（BFU、enforce=1）。

---

## D4 — `presteal_pool()` 的「种子」形态　开关 `GHOSTLOCK_PRESTEAL=2`（**默认关，已证伪**）

| | |
|---|---|
| **WHAT** | 在**第一个 mm_struct slab 被分配之前**，把 ~1040 个 order-2 块先分配再立刻释放（而不是像 D1 那样持有到目标 free 前）。 |
| **WHY（当时）** | 目标 slab 是泄漏子进程的 mm_struct，它在 spray 期分配。D1 的「持有」会**故意抽空** `free_area[Unmovable][2]`，逼 slab 分配走 `__rmqueue_fallback()` 去赌一个 pageblock 能不能被改标。种子的想法是反过来：先把 UNMOVABLE 链表喂满，让 slab 分配**直接**拿块，从而 pageblock 天然是 UNMOVABLE。 |
| **EVIDENCE** | 2026-10-01（gl130/gl131）：**AFU 上照崩**（首步 walk）；**BFU 上 W1 过、W2 崩** —— 默认形态（PRESTEAL=1）在同样条件下 BFU 两次全过。⇒ 它不是在修 bug，是在**换一个地方崩**。 |
| **STATUS** | **默认不开。** 保留开关只为复现，不要再当成候选修法。 |

### 由此学到的一般结论（比 D4 本身重要）

`/proc/pagetypeinfo`（BFU、root）实测：`pageblock_order = 10`（4 MB），
`free_area[Unmovable]` 在 order 0..10 上分别是 `2934/2111/1284/594/574/216/54/11/4/5/7` 页。

* BFU 上 **order-2 的 UNMOVABLE 空闲块有 ~321 个**，slab 分配直接到手 → pageblock 天然 UNMOVABLE；
* 就算全抽干（实测 held 3900 块 ≈ 61 MB，远超整个 UNMOVABLE 空闲池），
  `__rmqueue_fallback()` 仍能偷到**大块**，而 `current_order >= pageblock_order` 时
  `change_pageblock_range()` 会把整个 4 MB pageblock 改标 → **自愈**。
* ⇒ 「pageblock migratetype 是决定变量」这个说法在 BFU 上**不可证伪**（怎么弄都对），
  所以它不能解释 AFU。AFU 的差异在别处（见 round72 的 H3）。

---

## D5 — `log_machine_state()` / `GHOSTLOCK_BALLOON_MB` / `GHOSTLOCK_PRESTEAL_PAIRS`（观测工具）

| | |
|---|---|
| **WHAT** | ① 启动横幅新增一行 `state …`（AFU/BFU + 内存/分配器/进程数摘要）；② `GHOSTLOCK_BALLOON_MB=<n>` 持有 n MB 匿名内存（MOVABLE），用来在 BFU 上造出 AFU 那种「只剩小块」的碎片化；③ `GHOSTLOCK_PRESTEAL_PAIRS=<n>` 把抽干规模从默认 40 对放大到最多 256 对（见 `SKB_PRESTEAL_PAIRS_MAX`）。 |
| **WHY** | Round 71 整轮白跑的原因是**日志里分不清 AFU/BFU**；而 AFU 上拿不到 root ⇒ 读不了 `/proc/kpageflags`、`/proc/pagetypeinfo`。这两样是仅有的 ground truth。工具让「AFU 条件」可以在 BFU 上**可读地复现**。 |
| **EVIDENCE** | 立竿见影：`[state]` 直接证伪了「AFU 内存紧张」——AFU 失败跑 `zone_free=87329`，BFU 成功跑 `zone_free=68294`，**AFU 更空闲**。balloon 250 MB + held 3900 块后，证人在 BFU 上翻成 `slab=1, chead=0`（**页不是我们的**），而目标 slab 仍报 discarded。 |
| **STATUS** | 保留。默认全关（`BALLOON_MB` 不设、`PRESTEAL_PAIRS` 不设 = 40），不影响 BFU 已验证形态。 |

---

## 附（本轮新增的两条「容易忘」）

3. **`prepare_kernel_page ok` 和「target slab discarded」都不构成"页是我们的"的证据。**
   2026-10-01 实测：同一跑里 `mm 1264->1248 (-16) slabs 79->78 (-1) -> target slab discarded`，
   而 kpageflags 显示 `base` 那块页 `slab=1`（仍是活 slab）。全局 slab 计数 -1 只说明
   **有**一个空 slab 被丢弃，**不保证就是 `base` 那一块**。
   唯一真判据是 `/proc/kpageflags` 的 `chead/ctail/slab/buddy`（需要 root）。

4. **`/proc/kpageflags` 的索引必须加 `PHYS_OFFSET >> 12`（本机 `0x40000`）。**
   arm64 `__virt_to_phys(va) = (va & ~PAGE_OFFSET) + PHYS_OFFSET`，`PHYS_OFFSET = 0x40000000`。
   少加会读到物理上差 1 GiB 的另一页 —— 这就是证人一直是摆设的原因（已修）。
   独立旁证：`/proc/zoneinfo` 的 `start_pfn: 262144`。
