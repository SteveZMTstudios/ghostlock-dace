# round158 — 率测量：**3/4 DOORS-OPEN**（4 个独立干净启动），第 4 发的失败已定责

日期：2026-10-12 09:39–10:10。产物：`gl236`。配置同 round157（见下）。

## 1. 结果

| # | 时刻 | run 目录 | boot_id | doors | walks | verdict |
|---|---|---|---|---|---|---|
| 1 | 09:39:24 | `afu-1012_094044-fresh` | dae172c2 | **1** | 3 | DOORS-OPEN |
| 2 | 09:48:06 | `afu-1012_094920-fresh` | ab4216d9 | **1** | 3 | DOORS-OPEN |
| 3 | 09:55:41 | `afu-1012_095655-fresh` | e47793ce | **1** | 3 | DOORS-OPEN |
| 4 | 10:03:19 | `afu-1012_100432-fresh` | c2c9f2f0 | 0 | 0 | **PANIC(offline)** |

⇒ **3/4 = 75%**（4 个独立 boot，每个 boot 都是一次干净测量）。
三发成功都有 harness 的**独立判据**：
`beacon lead_uid=0 -- child_task really is uid 0 (independent of the route)`
（不是只看路由标志）。

配置：
```
fresh 臂 + LOCK_MM=1 + WITNESS_GATE=0 + MAX_ATTEMPTS=1 + SKIP_FINAL_EXEC=1 + SKIP_W2B=1
```

## 2. ★ 第 4 发的失败：**leaked task 是假阳性**

Panic 现场（`T13147` = 本次 walk 的 consumer）：
```
pc : queued_spin_lock_slowpath+0x308/0x3a0
lr : try_to_wake_up+0x404/0x8b4
Call trace: queued_spin_lock_slowpath <- rt_mutex_adjust_prio_chain+0x1384
            <- rt_mutex_adjust_pi <- __sched_setscheduler <- __arm64_sys_sched_setattr
x0 : ffffff804cc22504      (= task + 0x884 = task->pi_lock)
x1 : 00000000dc898eb2      (= 该 "pi_lock" 里的内容 —— 一个合法 qspinlock 不可能是这个值)
Code: ... (d42aa240)       = BRK
```
日志里同一发：`task override: fake_task=ffffff804cc21c80 ... (real owner-pool tasks)`
⇒ 走的是 **`try_to_wake_up(top_waiter->task)` → `spin_lock(task->pi_lock)`** 这条路
（`main.c` 把 stamp 的 `waiter+0x30` 指向真实 task，见 round155 §2）。
**`0xffffff804cc21c80 + 0x884` 处的值不是一把锁** ⇒ 这个"task_struct"不是 task_struct。

来源：`perf_find_task()` 用 **perf 采样寄存器**、按"得票最多"从候选里挑（`main.c`，
已有一层"离 init_task ±512MB 的静态量直接丢弃"的前置过滤）。它是**启发式**，
会漏出假阳性；这一次漏到了 slot 0，于是 W1 的 walk 在 `try_to_wake_up` 上崩。

**为什么只有 1/4**：好的池（如前 3 发）里每个地址都落在真的 task_struct slab 上；
`try_to_wake_up` 只取 `+0x884` 一把锁，所以一个坏地址就足以致命。

## 3. 这次的失败**不是**下列任何一项（逐条排除）

- **不是**回收抽签（`LOCK_MM` 已把"锁"从回收页上摘掉；这发 `lock=` 仍是 `mm+0x330`）。
- **不是** witness 门控（`WITNESS_GATE=0`，只记录不拒绝）。
- **不是** attempt 2+（`MAX_ATTEMPTS=1`，且这是 walk#1）。
- **不是** W2b / 第二笔（`SKIP_W2B=1`；panic 发生在 W1）。
- **不是** SELinux 域或 cred 对（还没走到 W2）。

## 4. 下一步（按性价比）

1. **给 leaked task 加一道可核对的判据**。现在只按"得票数"挑；可加：
   - 要求候选在**多个独立 perf 采样轮**里都得票（假阳性通常是偶发的一次性寄存器值）；
   - 或用 `kpageflags` 在**已 root 之后**（witness worker 可用）复核该地址落在 slab 页、且不是
     `KPF_BUDDY`/`KPF_SLAB(free)`；
   - 或**复用 child_task**：W2/W2b 的 `fake_task` 用 `g_child_task`（它是被 payload 自己验证过的
     活地址，因为整个 W2 就是往它上面写）。W1 仍需要池/`g_leaked_current`。
2. 采到 **n≥8** 再报率（现在 3/4 的置信区间很宽）。
3. 率的另一半来源（round157 已证）是把总 walk 数压到 3；任何"再加一笔写"的想法都要先付一次 walk 风险。

## 5. 判据纪律

- 成功判据用**两条独立证据**：`[GLROOT] payload: doors open`（payload 自己的日志）
  + `beacon lead_uid=0`（另一条路径）。
- 失败判据用 `boot_id` 变化 + `ramoops` 的 `pc`/调用栈；
  **不要**用 `write_landed`（空洞计数）。
- 采样脚本的 `adb reboot` 竞态已修：必须等到 **`boot_id` 变化**，而不是 `boot_completed=1`
  （round158 前有一次因此把"同 boot 上被 stray 守卫拒绝"误记成一次失败）。

---

## 6. 补充：Magisk 交接前的两次预备发（10:15–10:34）

| 时刻 | 结果 | 原因 |
|---|---|---|
| 10:16 / 10:22 | `log_ok=0 walk_won=0` | **staging 失败**：`afu-magisk-1012.sh` 漏了 `chmod 755`，payload 是 0666，`run.sh` 报 `can't execute: Permission denied`。**看起来像 exploit 失败，其实是脚手架失败**（已修）。 |
| 10:28 | PANIC `walk_won=0` | **阻塞点 A**：`kernel BUG at rtmutex_common.h:118`（`BUG_ON(w->lock != lock)`），`x1 = <fake_lock>+0x08`。与 §2 的"坏 task"是**两个不同的失败模式**。 |

⇒ 目前见到**两种**非回收类失败：
- **模式 1**：leaked task 假阳性 ⇒ `try_to_wake_up` 的 `pi_lock` BRK（rate 第 4 发）；
- **模式 2**：`BUG_ON(w->lock != lock)` ⇒ `lock->waiters` 的 rb 状态与我们的 waiter 不一致（10:28 发）。
两者都有可证伪判据，也都不在"分配器抽签"这一层。
