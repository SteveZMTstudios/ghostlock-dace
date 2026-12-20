> 历史研究记录（2026-10）。当前状态与构建步骤见根目录 `README.md`。

# 为什么我们的 mcast 会撞 `rt_mutex_adjust_prio_chain+0x1b0`

2026-10-24 03:0x。纯上游线已回滚，本文是回到 fork 后对"为什么我们原来的会撞"的实测。

**一句话**：`waiter->lock` 是**别人的内核栈上的一段死帧**，任何一次内核进入都可能把它覆盖；
真正让 W1 能落地的不是"写对了一次"，而是 **restamp 在不断重写它**。
restamp 一停，它立刻死——这不是推论，是下面三发的对照。

---

## 1. 崩溃点在读什么（设备自己的反汇编）

```
ffffffc0097376bc <rt_mutex_adjust_prio_chain>     (+0x1b0 = 0xffffffc00973786c)

+0x19c  91004348   add  x8,  x26, #0x10
+0x1a0  f9401f9b   ldr  x27, [x28, #0x38]    ← 从 waiter 重读 lock（x28 = waiter）
+0x1a4  88dffd08   ldar w8,  [x8]
+0x1a8  11000508   add  w8,  w8, #1
+0x1ac  b9001348   str  w8,  [x26, #0x10]
+0x1b0  88dfff68   ldar w8,  [x27]           ← 崩溃点：读 lock->owner
```

`rt_mutex_waiter`：`tree_entry=0x0 / pi_tree_entry=0x18 / task=0x30 / lock=0x38 / size=0x58`。
⇒ `+0x1b0` 的崩溃值就是 **`waiter->lock` 这 8 字节**。

## 2. 实测：三发，只改 restamp

全部 shell 域、`--w1-only`、gl270（= 0001–0016，`run_exploit` 帧闸门 `0x2000+0x580` 未变）。

| restamp | 结果 | 关键行 |
|---|---|---|
| **0**（关） | **立刻崩** `rt_mutex_adjust_prio_chain+0x1b0` | `x28=ffffffc00fc4bb18`(waiter 在**另一个线程的内核栈**上) / **`x27=0`** ⇒ `waiter->lock == 0` |
| **200** | 前两次 attempt **没有 walk**，第 3 次中 | `restamps=600`(=3×200) / `mcast route won seq=3` / 路由耗时 **15 s** |
| **50000**（默认） | 第 1 次就中 | `restamps=472` / `route done=1 calls=1 success=1` |

⇒ **restamp 是承重件**。它不是"提高成功率"，它是在**维持 stamp 的存在**。

## 3. 为什么需要不断重写（设备自身的几何）

stamp 的位置固定：`[Ein+0x250, Ein+0x358]`（`greqs=S-0x358`、`rt_waiter=S-0x2f8`、`off=0x60`、`optlen=264`）。
`waiter_thread` 的流程是：`FUTEX_WAIT_REQUEUE_PI` 阻塞 → 被 requeue 唤醒 → `pr_info("waiter futex done")`
→ `do_multicast_fake_lock_route()` 用 `setsockopt(MCAST_BLOCK_SOURCE, stamp, 264)` 把 264 字节盖回同一段栈。

`el0t_64_irq` 到 `task_tick_fair` 的压栈深度（逐条 `sub sp` / 前索引 `stp` 累加，`vmlinux.elf`）：

```
向量 0x150 + el1_interrupt 0x50 + gic 0x50 + handle_domain 0x40 +
generic_handle_domain_irq 0x60 + arch_timer_handler_virt 0x40 +
tick_handle_periodic 0x40 + tick_periodic 0x30 + update_process_times 0x30 +
scheduler_tick 0x70 + task_tick_fair 0x40                      = 0x420
```

`0x420 > 0x358` ⇒ **一次 tick 的脚印完整覆盖 stamp**；`HZ=250` ⇒ 每 4 ms 一次。
只要这个线程在内核外的自旋里，tick 就会把那 264 字节按自己的帧重写。

**但这条不是"唯一写者"，也不是"必然在 4 ms 内死"**——下面这条实测把它证伪了：

> `GHOSTLOCK_MCAST_SLACK_US=20000`（stamp 之后、发布 go 之前插入 20 ms **纯用户态**忙等，
> 约 5 个 tick）**仍然 `Write 1 complete`，W1 落地**。

原因是那个 20 ms 延时的**后面**紧接着 restamp 循环，它立刻把 stamp 又写回去了。
所以 4 ms 只是"单次 stamp 的存活上限"，不是"进程必死的时间"。

## 4. 由此得到的真实机制

```
stamp 的有效期 = 距上一次 restamp 的时间（µs 级）
               ≠ 距上一次 tick 的时间（ms 级）

walk 落在有效期里  → 读到 fake_lock → rb_erase 落地 → Write 1 complete
walk 落在有效期外  → 读到 tick/深调用留下的 0 或垃圾 → +0x1b0 崩，或"route won 但写不落地"
```

这解释了全部历史观察，且不需要新假设：

- **restamp=0 立刻崩**：唯一一次写之后没有任何东西维持它，而 walk 要到消费者被调度才来（实测第 2 节：200 轮窗口内都可能不来）。
- **restamps=472 就中**：walk 确实是在 restamp 窗口内到达的。
- **restamp=200 前两次没 walk**：窗口太短（~ms），消费者没进来；第 3 次进来才中。
- **r40/r41 读到 f2fs 指针**：那个线程之前某次 `write()` 的深调用留下的，正是"任何内核进入都会覆盖它"的直接证据。
- **`MCAST_RESTAMP` 以前被判定"修不了"**：那说的是 walk **内部**（`+0x0fc` 读到、`+0x1a0` 重读之间）被改写的窗口 —— restamp 确实够不着那里；但它在**窗口之外**是承重的，这两件事不矛盾。

## 5. 结论与下一步（按性价比排序）

1. **不要再把 restamp 当调参项关掉**——它是 stamp 的续命机制。真正该调的是
   "**restamp 窗口必须覆盖到消费者真正进场**"，而不是轮数本身。
2. **让消费者可预测**：现在它在 attempt 1/2 完全不进场（`restamp=200` 那发），
   说明它的唤醒延迟是**秒级**且不稳定。要么把它预热成纯用户态自旋（不经过 futex 唤醒），
   要么把 restamp 的退出条件从"轮数用完"改成"看到 ack 再退"（今天 `committed` 只清 go，
   循环仍靠 `consumer_done_seq` 或轮数退出）。
3. **把 walk 的到达时刻测出来**：在 go 发布与 `consumer_release_ack` 之间打 `cntvct_el0` 差值，
   路由结束后打印。这个数决定 restamp 窗口该多长，也直接把"秒级延迟"钉成数字。

**不要再做**：换 CPU 对、调 attempts、调 settle —— 它们都改不了"stamp 只能活到下一次内核进入"。

---

## 6. 结案（2026-10-24 03:2x）：`waiter->lock=0` 是 **restamp 自己写出来的**

instrument（补丁 0017）把两个时刻量出来了：`go→ack` 与 `go→done`（纯用户态 `cntvct_el0`）。

```
r1  go_ack_us=4    restamps=1   Write 1 complete
r2  go_ack_us=20   restamps=5   Write 1 complete
r3  restamps=0 (GHOSTLOCK_MCAST_RESTAMP=0)      Write 1 complete
```

**消费者从 go 到 ack 只要 4–20 µs** —— 根本不是之前以为的"秒级/毫秒级"。
而那 50000 轮 restamp 是**在 ack 之后继续**跑的（旧循环只认 `consumer_done_seq`），
也就是**整个 PI walk 期间那条线程还在不停 `setsockopt()` 重写同一段栈**。
每次 `setsockopt` 都是一次内核进入、把 264 字节分几步写回，中间存在
`waiter->lock` 为 0 的瞬间 —— 这正是 `+0x1b0 / x27=0` 的来源。

**修法（补丁 0018）**：看到 `consumer_release_ack == seq` 就**立刻 break**，停止 restamp。
stamp 在 walk 期间不再被任何人写，只剩 tick 这一个潜在写者，而 walk 只有 µs 级。

**实测（gl273 = 0001–0018，shell 域，`--w1-only`，三发）**：

| 发 | restamp | go→ack | restamps | 结果 |
|---|---|---|---|---|
| r1 | 默认 | **4 µs** | 1 | `Write 1 complete` |
| r2 | 默认 | **20 µs** | 5 | `Write 1 complete` |
| r3 | **0**（完全不 restamp） | — | 0 | `Write 1 complete` |

⇒ 三发全中、零崩溃。restamp 从"续命必需品"降级为"可有可无"：
ack 之前的几微秒里它最多写 1–5 次，ack 之后一次都不写。

### 补充（04:0x）：ack 延迟不是常数

再五发 `--w1-only`（gl273），全部 `route won`、零崩溃：

```
go_ack_us = 4 / 20 / 5 / 3821 / 5          restamps = 1 / 5 / 1 / 645 / 1
```

**其中一发是 3.8 ms（645 次 restamp 才等到 ack）**。这条把策略钉死了：

- ack **之前**必须继续 restamp —— 否则 3.8 ms 这种发次里 stamp 早在 walk 之前就被 tick 冲掉；
- ack **之后**必须立刻停 —— 否则就是本节开头那个 `waiter->lock = 0`。

即 0018 的正确形态是"**等到 ack，然后立刻停**"，而不是"少 restamp"或"不 restamp"。
