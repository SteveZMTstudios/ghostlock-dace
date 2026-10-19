# round150 — futex 路 ~20% 的**机制级根因**：order-2 slab 回收彩票（vs 官方"栈内自证"）

日期：2026-10-11 22:4x（自主模式）· 只读读码 + 设备只读探针，未开火

## 1. 移植的真实机制（读 code 钉死，非推测）

`tools/ghostlock-app/src/core/util.c` / `main.c`：

1. **KernelSnitch 侧信道**泄露一个 `mm_struct` 的内核 VA（`kernelsnitch_bruteforce` → `ks->mm_struct`，
   util.c:2551-2557）——**无需 root**。
2. `base = leaked & ~(ORDER_SIZE-1)`（util.c:2576）= 该 mm_struct 所在 **slab 页基址**（order-2，16 KB）。
3. 用 pre/post 两组共 `2*objs_per_slab` 个 child 把该 slab 夹住，kill 掉后**整块 slab 掉到 inuse=0
   ⇒ 这块 16 KB 被 free 回 buddy/PCP**（util.c:1519-1530, 2470-2600）。
4. 用**发到 unix socket 的 skb frag 页（order-2）**把这块重占，frag 内容 = 我们构造的 payload
   ⇒ `payload_base = base (+delta)` 变成**"已知内核 VA + 内容我们控制"**的一页（util.c:1544-1568）。
5. 三条路由（mcast / tcp-zerocopy / pselect）只做一件事：把 UAF 后栈上 waiter 的
   `lock` 字段指向 `fake_lock = payload_base + LOCK_OFF`，让 PI walk 走**我们的伪锁**。
6. 见证（main.c:481-543）用 root worker 读 `/proc/kpageflags` 判这块是不是"我们的 order-2 块"
   （HIT=COMPOUND_HEAD 且非 SLAB/BUDDY）。

## 2. 为什么是 ~20%（机制级）

**W1/W2 的成败 = 第 4 步"skb frag 是否正好落在刚释放的那块 mm_struct slab 上"**。这是一次
**页分配器抽签**：
- 目标 free 若被冲进 buddy ⇒ `add_to_free_list()` 尾插 + `__rmqueue_smallest()` 取表头 ⇒ 目标永远轮不到
  （witness 报 `flags=0x400`=KPF_BUDDY，即页就空在 buddy 里没人申请）——配方 §2a 用
  `FLUSH=0/PRESTEAL=0` 把它留在 **PCP LIFO** 上来修，但即使修好，仍是"短表 LIFO 抽签"。
- **migratetype**：skb frag 是 `MIGRATE_UNMOVABLE`；目标块若落在 **MOVABLE** 列表则**打不到**
  （witness 读 `/proc/pagetypeinfo` 就为这个，main.c:513-521）。
- 竞争者 = softirq / 其他 CPU / kworker（内核态），用户态静音已证无效。

⇒ 这解释了全部历史观测：**"~20 个旋钮全平台在 ~20%"、"miss 必 panic `+0x4b8`"、"free 正确但输在可达性"**
都是同一个抽签的不同侧面。

## 3. 官方（Nebula，97%）为什么没有这道墙

官方链**没有"回收一页来做伪锁"这一步**：
- 悬垂的 `pi_blocked_on` **本身就指向栈上 waiter 的地址**；用 `PR_SET_MM_MAP` 的 auxv 栈缓冲
  / 其他非特权栈踩踏 **在原地**写入受控内容 ⇒ **不需要知道地址、也不需要回收**（自证式）。
- 写原语用 `rt_mutex_dequeue → rb_erase`，`parent` 直接选成"目标地址 − rb_left 偏移"
  ⇒ **写目标可以是任意可写内核地址（如 `inet6_protos[IPPROTO_UDP]`），不需要受控页**。
- x86 用 **CEA（CPU Entry Area）**做暂存；arm64 无 CEA。
- KASLR 用 **prefetch 侧信道**。

**对比**：官方 = "栈内原地伪造 + 借真实锁/任意写目标"；我们 = "**得先赢一页**才能放伪锁"。
前者确定性，后者抽签 ⇒ 20% vs 97%。

## 4. 由此得出的三条可行方向（供评估，未实现）

1. ★ **去掉"伪锁"这一步**（最根本）：仿官方让 UAF 后的 waiter 走得通——即**不把 `lock` 指到
   需要自己控制的一页**，而是让 walk 使用一个**已存在且一致**的锁（例如该 futex 自己的 rt_mutex），
   把"需要控制的内容"压到**只需在栈上原地伪造**。若能成立 ⇒ **回收抽签整个消失**。
2. **不用回收就能拿到"受控内核地址"**：KernelSnitch 已能**定位内核对象地址**；
   若它能定位**内容由我们控制的**对象（如我们自己 socket 的 skb / pipe buffer），
   则 `fake_lock` 可落在那个对象里 ⇒ 同样免抽签。（需查 KernelSnitch 是否只支持 mm_struct。）
3. 若 1/2 都不成立 ⇒ 诚实结论：**arm64（无 CEA）下这道回收抽签是本移植的硬底**，
   交付只能靠"有界跨启动重试"。

## 5. 立即可做的校验（未做，供下一轮）
- 在 dace 上跑 `GHOSTLOCK_DIAG=2` 一发 AFU，拿 witness 的 `flags/slab/buddy/pagetype(Unm/Mov)`
  逐项对照：若失败样本多为 `buddy=1` 或 `Mov>0` ⇒ 证实 §2 的 migratetype/LIFO 机理；
  若多为 `slab=1` ⇒ 说明是"被杀进程的 slab 没被完整 free"，是另一个可修的点。
