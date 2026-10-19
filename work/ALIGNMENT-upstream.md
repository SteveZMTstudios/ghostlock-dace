# 与上游 ghostlock-app 的对齐台账

> 目的：把"两个项目"的差距逐条列出，每条带**证据**、**现状**、**动作**。
> 依据：`work/upstream-ghostlock/`（HEAD）+ `work/PHONE-upstream-reference-2026-10-13.log`（上游在真机上
> 的完整运行日志，24.7 s 跑完、AFU + app 域、`exit code=0`）。
> 对照物：`work/tools/ghostlock-app/`（我们的 fork）+ `work/GhostLockApp/`（carrier app）。
>
> 状态标记：`[DONE]` 已对齐 / `[TODO]` 待做 / `[BLOCKED]` 已知反面证据，需先解冲突 / `[N/A]` 设备差异，无法对齐

---

## A. 配置面（已对齐第一步）

| # | 上游 | fork（改前） | 状态 |
|---|---|---|---|
| A1 | 49 个 `GHOSTLOCK_*` 键，**单一来源**（GLK1 profile + 少量 env） | **79 个 `getenv` 调用点**，其中 **53 个从没人设**；且 `recipe.env` 与 app 派生 map **两个 setter 静默冲突** | **[DONE]** 收敛成 `src/core/config.h` 一张表；app 侧 9 个派生键删除，只剩 `CE` |
| A2 | 改配置 = 改 profile 二进制 → 必须重新生成 | 今天可以 `--es runner_env "K=V"` 在两次运行之间**悄悄翻掉**一个承重值 | **[DONE]** 表键不再读环境，override 无效 |
| A3 | — | `recipe.env` 与 app 派生 map 在 **7 个承重键**上冲突，各有实测依据 | **[DONE]** 冲突连同两边证据写进 `config.h` 注释，不再静默 |

**这是唯一一条我已交付的对齐。** 它不提升成功率，它只是让"改了什么"第一次变得可追溯。

---

## B. 结构差异（每一条都是随机性的来源）

| # | 上游（手机，24.7 s / 稳定） | fork（手表，~50 s + 90–180 s settle） | 状态 |
|---|---|---|---|
| B1 | **`pselect`** 路由（`build config … main=pselect`） | **`mcast`** 路由（`GHOSTLOCK_MCAST`），内层 3 次 | `[N/A]` **我先前判错了，已更正**：`round149-dace-capability-corrections.md:22,31,36` 明写 **5.15 上 pselect 路线坏**（"UnPlus 模板用 pselect 路线在 5.15 必败"），手机用 pselect 只因为它是 **6.6**。**5.15 上用 mcast 是对的，不构成偏离。** |
| B2 | 锁 = **页基址**（`fake_lock=ffffff827ac40000` = page） | 锁 = **泄漏的 `mm_struct + 0x330`**（`LOCK_MM`） | `[BLOCKED]` 实测关掉 `LOCK_MM` ⇒ walk#1 立刻 `+0x4b8` 崩（2026-10-13） |
| B3 | 假 task = **页 + 0x400**（`fake_task=ffffff827ac40400`） | **内核任务地址池**（perf 启发式挑真 task） | `[BLOCKED]` `FAKE_OWNER=1` 路径已实现但从未启用；与 B2 耦合（锁不在页里就没法在页里种 owner） |
| B4 | **没有"第二跳"**：`W2: cred` 一次，`child uid = 0` | `W2_SECOND_FRESH=1` → **独立第二跳**关 cred pair | `[BLOCKED]` 这是当前唯一挡住 Magisk 的一步；且它引出的 pair-wait 让子进程"等两个字段"，而上游子进程**不等、不 commit** |
| B5 | 每阶段 **W1 8 / W2 10 / W3-0 4 / W3 6** 次 | 全局 `MAX_ATTEMPTS=1`（一张票） | `[BLOCKED]` 提高实测**有害**：W2 的 verifier 天生读不到东西 ⇒ 重试 = 同一件事重做 N 遍 + 多走 walk ⇒ `+0x14ac`（`util.c:1993` "一次 boot 一次成功路由"） |
| B6 | **没有 settle 门** | `SETTLE_MINMS=90000 / MAXMS=180000` | `[TODO]` 这是 round133 唯一"可测提率"的杠杆，但它花掉的墙钟是**整个 exploit 的 4–8 倍**；上游不做这事也稳 ⇒ 说明上游的路由对噪声远不敏感（回到 B1） |
| B7 | **GLK1 profile**（`offsets matched: 6.6.118-…`），`--load-prebuilt-profile` | `target.h` **写死** dace 偏移；另有一条 `offsets.json` 解析器 | `[TODO]` fork **已有** `app/src/main/assets/ghostlock/glk1/dace.bin` 和 app 侧提取代码（`ensureUpstreamProfile`），但**载荷不读它** —— 只读 `offsets.json`。这条是纯代码工，且能让"改一台设备"不再需要改源码 |
| B8 | route／groom 全部由 profile 参数化 | 4 个自创机制：`mcast`、`LOCK_MM`、owner 池、第二跳 | `[TODO]` 见 B1–B4 |

---

## C. 诚实结论

**我没有把握。** 依据：

- 2026-10-13 实测 **9 发 4 中（≈44%）**，其中 3 发是干净重启命中；我试的每个配置改动
  （`MAX_ATTEMPTS=5`、`WITNESS_GATE=1`、`LOCK_SRC=initmm`、`SKIP_POST_W2=1`）**没有一个是正的**。
- 唯一确认有效的一处修复是 `waiter->task`（杀死 `try_to_wake_up` 在 `task+0x884` 上的 BRK 族）。
- 挡住 Magisk 的是 **B4**（W2 第二跳），它同时受 B2/B3/B5 牵制：**锁不在页里 ⇒ owner 不能种在页里 ⇒
  子进程要"等两个字段" ⇒ 必须有第二跳 ⇒ 第二跳要新页 ⇒ 撞上回收抽签。**

**这四条是一条链，不是四个独立问题。** 上游没有这条链，因为它的锁和 owner 都在**它自己赢下来的那一页**里。

## D. 下一步（按依赖排序，不是按难度）

1. **B1（pselect）**——最便宜，且 B6 的结论（上游不需要 settle 门）直接指向"上游的路由对噪声不敏感"。
   一次运行就能判定；若 pselect 在 dace 上能通，B6 可以一起砍掉，单发墙钟从 ~4 min 降到 ~30 s。
2. **B7（profile）**——纯代码，无设备依赖，可立刻做；做完后 B1/B2/B3 的参数都落在同一个文件里。
3. **B2+B3 一起**（锁与 owner 回页内）——必须一起动；单独动任何一条都已经实测崩过。
   前提是**回收必须先稳**，而回收稳定正是 B1/B6 要换来的东西。
4. **B4（去掉第二跳）**——依赖 3；3 成了之后第二跳自然消失。

> 我没有把 D 写成时间表，因为 3/4 能否成立取决于 1 的实测结果，而设备现在不在线。

---

## E. ★★★★ 真正的对齐坐标（来自 fork 自己的 `round149`，我先前漏读了）

`work/round149-dace-capability-corrections.md` §5/§6/§7 给出了**"我们 vs 官方链"的可靠性差在哪**，
这条比 A–D 任何一条都重要：

| 环节 | 官方（Google kernelCTF，**97%**） | 我们的 fork（**~20%**） |
|---|---|---|
| UAF 对象 | **内核栈上的 `rt_mutex_waiter`**（`task_struct->pi_blocked_on` 悬垂到已销毁栈帧），**不是堆** | 同 |
| **栈帧回收载体** | `prctl(PR_SET_MM, PR_SET_MM_MAP)`：内部把 auxv `copy_from_user` 进**固定大小的栈缓冲** `user_auxv[AT_VECTOR_SIZE]`（≈44 项）⇒ **布局确定** | mcast **栈踩踏**（`mcast_waiter_off=0x60`，往"死的 futex 帧"里塞 264 字节）⇒ **布局靠预测** |
| 写原语 | fake waiter → `rt_mutex_dequeue → rb_erase` 受限写 | W1/W2 盲写，miss 必 panic |
| KASLR | prefetch 时序侧信道 | profile 直给（dace 无物理 KASLR） |

**关键三条**：
1. `round149 §6` 实测：**dace shell `CapEff=0` ⇒ 无 `CAP_SYS_RESOURCE` ⇒ `PR_SET_MM_MAP` 对 uid 2000 不可用**。
   官方那条载体在 dace 的 shell 域**走不通**。
2. 但官方 PoC 注释列了**七种非特权**栈踩踏 syscall：
   `setsockopt(MCAST_JOIN_SOURCE_GROUP)` / `getsockopt(TCP_ZEROCOPY_RECEIVE)` / `pselect6` /
   `keyctl` / `process_vm_*` / `timerfd+F_DUPFD` / `futex`。
   **我们只真正用了第 1 种（mcast），另两种（tcp-zerocopy / pselect）在 fork 里有代码但未作为主力验证过。**
3. `round149 §6` 还实测：`CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT` **未设** ⇒ **内核栈大概率未随机化**
   ⇒ 排除了"栈随机化导致 20%"这个解释。

**`round149 §7` 的原文结论（我今天的操作直接违反它）**：

> **"专攻『栈帧回收』的确定性。……**不要**再动分配器旋钮（已证全部 ~20% 平台）。"**

⇒ **2026-10-13 我一整天在翻 `MAX_ATTEMPTS` / `WITNESS_GATE` / `LOCK_SRC` / `SKIP_POST_W2` ——
全是分配器/重试旋钮，正是这条明令禁止的方向。** 那几个 A/B 全败不是运气，是方向错。

**⇒ 对齐上游 = 对齐"栈帧回收"这一步**：换/补齐官方列出的非特权载体、
把**栈深、时序、CPU 绑定**逐项与官方对齐，找出 80% 失败里"没踩中"的具体原因。
这直接对应 Steve 要的"单轮 3/3"，也是唯一还没被证伪的方向。

---

## F. ★★★★ 闭环：所有偏离都指向同一个根因（2026-10-13 20:5x）

把 E 与 B 合起来看，`LOCK_MM`、stamp 三元组、owner 池、第二跳**不是四个独立选择，是一条咬死的链**：

```
回收（页/栈）赢不赢  ← 唯一的根
   │
   ├─ 赢了？→ 锁就在我们的页里 → lock->waiters.rb_leftmost = 我们种的节点
   │                              → walk 能到达节点（上游形态，不需要 stamp 三元组）
   │
   └─ 怕输 → LOCK_MM：把锁搬到 mm+0x330（其 +0x10 = mm->ioctx_table，无 AIO 时为 0）
                 → walk 在 `ldr x0,[lock+0x10]; cbz x0` 干净早退
                 → 但它从此**到不了页里的节点**
                 → 于是必须把节点塞进 **stamp**（fops.c:704 那个三元组）
                 → 而 stamp 住在**本线程死的 futex 帧**上，靠"不进内核"保命
                 → 又因为锁不是页、owner 不能种在页里 → **owner 池**（perf 启发式挑真 task）
                 → 又因为 owner 是别的 task、子进程要"等两个字段" → **第二跳**
                 → 第二跳要**新页** → 又撞回收抽签
```

**证据（全部来自 fork 自己的注释与实测）**：
- `fops.c:409-424`："unlike the tcp/pselect carriers the 264-byte multicast stamp covers the
  whole rt_mutex_waiter"，且"removing it makes W1 oops, **so on this device's page layout the
  stamp really does carry the node**"。
- 上游 `payload_builder.cpp`："The crafted rb_node is NOT in the stamp: it lives in the payload
  page … and the walk reaches it through `lock->waiters.rb_leftmost`, which is also page content."
- `LOCK_MM` 的 `+0x10` 语义见 `util.c:426-431`（core_state/ioctx_lock/ioctx_table/owner）。
- 2026-10-13 实测：关掉 `LOCK_MM` → walk#1 立刻 `+0x4b8`（`*(lock+0x10)` 不是我们种的值）
  ⇒ **那一发是回收没赢**，不是锁的选择错。

**⇒ 结论**：`LOCK_MM + stamp 三元组 + owner 池 + 第二跳` 是**四个联合的回收失败补偿**。
它们能跑，但它们把"一次回收的成败"放大成了"四次独立抽签"。
**对齐上游 = 先把回收做成确定性的**，然后这四件补偿会**一起消失**（锁回页、节点回页、
owner 回页、第二跳不需要存在）。逐个去动它们（今天做的事）必然全败 —— 因为每一个都在替另一个兜底。

**这也解释了 `round149 §7` 的那句禁令**：*"不要再动分配器旋钮（已证全部 ~20% 平台）"* ——
分配器旋钮动的是"四次抽签"各自的概率，而根在那一次回收。

---

## G. ★★★★★ 对外部事实的核实（2026-10-13 20:5x，按铁律 000 执行）

§E 的关键事实原先**全部转引自 `round149`（我自己写的文档）**，按铁律 000 不算证据。
已对公开源核实（5 个来源：NebuSec/lavx/threatcluster/cyberpress/ojeo + zone.ci）：
**结论：`round149 §5` 的转述基本正确**，并捡到一条它漏掉的技术。

| 事实 | 来源强度 | 结论 |
|---|---|---|
| CVE-2026-43499 = GhostLock，VEGA@Nebula Security，**97% 稳定**的本地提权 + 容器逃逸，kernelCTF **$92,337** | 4 源一致 | ✅ 确认 |
| 根因 = `remove_waiter()` 在 requeue-PI 代理回滚时清 `current->pi_blocked_on` 而非 `waiter->task->pi_blocked_on`；waiter 线程带着**悬垂 `pi_blocked_on`** 回用户态 | 4 源一致 | ✅ 确认 |
| **"Following the rollback there is no time pressure: a follow-up `sched_setattr()` walks the chain whenever it likes."** | 官方 writeup 转述 | ✅ **★ 最关键**：官方明确说**不需要时机** |
| 栈回收载体 = `prctl(PR_SET_MM_MAP)`，把 auxv `copy_from_user` 进**固定大小栈缓冲**，与已释放的 waiter 帧重叠 | 4 源一致 | ✅ 确认 |
| **"Other syscalls with large, controlled stack locals could fill the same role on some targets."** | **官方原话** | ✅ **印证"非特权栈踩踏"路线成立** |
| 触发需要**三个 futex 字 + 三个线程**构成 PI 依赖环 `waiter → f_pi_target → owner → f_pi_chain → waiter` | 2 源 | ✅ 与我们一致 |
| **★ 用 `fallocate(PUNCH_HOLE)` 延长 `copy_from_user` 窗口** | ⚠️ **仅 1 个中文源（zone.ci）** | **待核实** —— 英文四源均未提 |
| `RANDOMIZE_KSTACK_OFFSET` 会把确定性栈复用变成 ~1/32–1/64 猜 | 2 源 | ✅ |

### ★ 由此得到的、唯一还没被证伪的对照

> 官方在**没有 kstack 随机化**时是 **97%**；`round149 §6` 实测 dace 的
> `CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT` **未设**（栈大概率未随机化）——**同一前提**。
> 而我们只有 ~20%。
> **⇒ 差距不在运气、不在设备、不在 bug，只在"载体 + 窗口"这两件事上。**

### ★★ 可执行的两条（都来自官方材料，不是我的推断）

1. **窗口：官方把 `copy_from_user` 的窗口"拉长"，我们把窗口"压短"。**
   我们的做法（`fops.c:412-419`）是"不进内核、bare `yield`、让 stamp 活在被踩出来的死帧里"——
   靠**死帧不被覆写**；官方靠**让那次 `copy_from_user` 一直留在内核里**（帧是活的）。
   ⚠️ `PUNCH_HOLE` 这条只有单一中文源，**必须先核实**；但"帧活/帧死"这个方向差异是英文源支持的
   （官方说的是 "copies attacker-controlled auxv into a fixed-size stack buffer **near** the old
   waiter frame" —— 重叠是**在 copy 进行中**发生的）。
2. **载体：官方列了"其它带大栈局部变量的 syscall 也能顶替"，我们只把 `MCAST_JOIN_SOURCE_GROUP`
   当主力。** fork 里已有 `getsockopt(TCP_ZEROCOPY_RECEIVE)` 与 `pselect6` 两条实现，未做主力验证。

**⇒ 下一次设备会话的第一件事**：不是再翻旋钮，而是**量出"回收到底赢不赢"**，并对上面两条各做一次单变量。
