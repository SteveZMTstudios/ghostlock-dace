# round155 — 门控关闭后：三笔全落地，暴露出两个"页依赖"缺口

## 0. 本轮做了什么（可复现）

| # | 配置 | 结果 |
|---|---|---|
| 1 | `LOCK_MM=1` slot1（**门控默认开**） | `walk_won=2 write_landed=3`?? 实为 `walk_won=1`；**W2 五次全被 witness 拒绝**（`MISS(buddy)` → `REFUSING to ignite`）→ 没 root |
| 2 | `LOCK_MM=1;WITNESS_GATE=0` (gl230) | **`write_landed=3`**（W1+W2a+W2b 全落地）；随后 **PANIC** `rt_mutex_adjust_prio_chain+0x14ac` |
| 3 | 同上 + `SYNTH_CRED=1` (gl231) | `walk_won=1 write_landed=2`；PANIC `queued_spin_lock_slowpath+0x308` ← `try_to_wake_up`，`x0 = page+0x1b04` |
| 4 | gl232（`fake_task`→真实 task）+ 门控关 | 首发 `walk_won=0`，PANIC `+0x1b0`（既有"stamp 没送到"随机失败，`x27 = waiter->lock = 0`）→ 不计入 |

## 1. ★ 结论 A：`+0x14ac` **不是 `BUG_ON(w->lock != lock)`**

反汇编 dace `rt_mutex_adjust_prio_chain`（`fw/vmlinux.elf`，符号 `0xffffffc0097376bc`）：

```
+0x134c  ldr  x8, [x27, #0x10]        ; top_waiter = rb_first_cached(&lock->waiters)
+0x1350  cbz  x8, ...
+0x1354  ldr  x9, [x8, #0x38]         ; w->lock            (waiter 的 lock 在 +0x38)
+0x135c  cmp  x9, x27
+0x1364  brk  #0x800                  ; ← BUG_ON(w->lock != lock) 在这里，不是 0x14ac
...
+0x14a8  bl   __stack_chk_fail
+0x14ac  brk  #0x800                  ; ← 实际 panic 点 = 栈金丝雀被踩
```
⇒ 触发者是 **`__sched_setscheduler` → `rt_mutex_adjust_pi` → 链走**，把某个栈帧的金丝雀写坏了
（rb 重平衡写 + 假节点里 `pc=target-8` 的 parent 指针）。

## 2. ★ 结论 B：walk 会 `try_to_wake_up(waiter->task)`，而 `task` 是**页地址**

`fops.c:704`：`put64(stamp, off + 0x30, (uint64_t)fake_task);`，`fake_task = payload_base + FAKE_TASK_OFF`。
`rt_mutex_adjust_prio_chain`（`+0x1384` 附近）：
```
ldr x0, [x8, #0x30]   ; waiter->task
ldr w1, [x8, #0x40]
bl  try_to_wake_up
```
⇒ `try_to_wake_up(fake_task)` → `spin_lock(&fake_task->pi_lock)` = **page + 0x1280 + 0x884**。
页不属于我们时那里是垃圾 → `queued_spin_lock_slowpath` 里 BRK（实验 3 实测 `x0 = page+0x1b04`）。

**这就是 witness 门控存在的物理理由** —— 而 `util.c` 的**页模板** `S_W0+0x30` 用的是**真实 task**（`S_TASKP`），
只有 stamp 用 `fake_task`：**两者不对称，是移植的缺口。**

## 3. 改动（`util.c`）

新增 `g_lock_mm_task[2]`（`common.h` 导出），在 `prepare_skb_payload()` 里用选好的 owner-pool 两个真实 task 填充；
`GHOSTLOCK_LOCK_MM=1` 时把 `fake_task`/`fake_task2` 指过去，`select_route_slot()` 同步。
⇒ stamp 的 `waiter->task` 变成真实 task，walk 不再解引用 payload 页。
产物 `gl232`（`b36ac7...`；实测日志有 `task override: fake_task=... (real owner-pool tasks)`，确认生效）。

## 4. 仍未解决：LOCK_MM 破坏了「一个 owner 只能 walk 一次」

`util.c:326-336` 的硬规则：walk 会把伪造 waiter 链进 **owner 的 `pi_waiters`**，留下悬垂链；
**下一次用同一 owner 就崩**（原始签名 `+0xfa8`）。移植用 `g_owner_pool`（4~7 个真实 task）+ `g_walk_seq` 轮换来规避。

而 `LOCK_MM` 把 `lock->owner` 固定成 **`mm->owner`**（同一 mm 恒定）⇒ **owner 不再是池里轮换的那个**：
- 同一 stage 的两次写（slot1：W2a + W2b，同页同 mm）⇒ **owner 重复** ⇒ 违规。
- `fresh` 臂（第二笔换新页 ⇒ 新 mm ⇒ 新 owner）按理可以规避。

⇒ **下一步单变量**：`LOCK_MM=1;WITNESS_GATE=0` + **`fresh` 臂**
（`GHOSTLOCK_W2_SECOND=;GHOSTLOCK_W2_SECOND_FRESH=1`）。

## 5. 顺带修正

- `+0x1b0` = stamp 未送达（`x27 = waiter->lock = 0`），是**既有随机失败**，勿归因于本轮改动。
- 此前"LOCK_MM 让回收整步消失"的说法**过强**：`lock` 那一半是消失了，但 `task` 那一半还在页里（本轮补上）。
- harness 的 `[keep] root-owned ... ROOT CHANNEL HOLDER` 判据是假阳性（只看 `ps` 的 USER 列）。

---

## 6. ★★ 判据纠错：`write_landed` 是**空洞计数**，不能当作"落地笔数"

`main.c:764`：
```c
pr_success("  [ckpt] enforce=0 -- write LANDED before the join\n");
```
它打印的条件是 **`enforce == 0`**（`main.c:~735-765` 的轮询）。而 `enforce` 在 **W1 成功之后恒为 0**
⇒ **此后每一次 walk 的这个 ckpt 都会打印**。

所以：
| 字段 | 真实含义 |
|---|---|
| `walk_won=N` | **N 次真实的路由成功**（`mcast route won` 行数），有意义 |
| `write_landed=M` | 只是 **M 个 ckpt 处 `enforce==0`**；W1 之后**恒真**，**无信息** |

修正后重读本轮全部实验：
- `LOCK_MM;GATE=0` 各发实际是 **`walk_won=2`**（W1 的 walk#1 + W2 的 walk#2），
  然后第 3 次（W2b "second write"）的 consumer `sched_setattr` 崩。
- **W2 的写从未有过独立见证**（`witness[W2: cred]` 全部是 `no worker yet ... unverified`；
  `W2 witness: beacon lead_uid=2000 -- NOT rooted` 只在更早那发出现过）。
- 我此前"三笔全落地"的表述**作废**。

⇒ **教训**：把一个"读某状态 == 期望值"的检查当作"某动作成功"的见证，是错的；
两者必须由**独立字段**分别佐证（Steve 的元规则：判据只来自可核对字段）。

---

## 7. ★★★ 关键发现：`fresh` 臂下**子进程真的被提权了**

`afu-1012_011609-fresh`（`LOCK_MM=1;WITNESS_GATE=0`，fresh 臂），`verdict: walk_won=4`：

```
walk#1  W1        -> route won
walk#2  W2 try#1  -> route won
[*] witness: worker forked pid=16124 (reads /proc/kpageflags as root)   <-- ★
walk#3  W2 try#2  -> route won    witness ... MISS(buddy)
walk#4  W2 try#3  -> route won    witness ... -> HIT
walk#5  W2 try#4  -> route won    → PANIC  BUG_ON(w->lock != lock)  (+0x1364)
```

**`witness: worker forked` 只出现在 `child_root_payload()` 内部**（`main.c:2956`，紧跟在
`child_main` 的 1s alarm tick 判定 `gl_is_privileged()` 之后）。
⇒ **W2 的 cred 写确实落地了，子进程已进入通道发布路径**（它在里面先 fork 了 kpageflags worker）。
ramoops 里 `GLROOT` 计数 = 0，是因为**父进程紧接着的第 4 次 W2 重试把内核打崩了**，
子进程还没走到写 `/dev/kmsg` 那一步（`main.c:3131`）。

⇒ **当前唯一的阻塞 = "子进程已 root，但父进程不知道，继续重试 ⇒ attempt 2+ 必崩"。**
这一点连源码注释都写着（`main.c:3782-3785`）：
> "Every route after the first is unreliable on this device (**attempt 2+ panics**)"

而父进程的"已 root"判据（`verify_cred_swap_stage` → 读 `/proc/<pid>/status` 的 `CapEff`）
本应短路重试，实测**没有生效**（日志一直走到 `attempt 2/5..4/5`）。待查：`__task_cred()` 读的是
`real_cred`，而 W2 写的是 `task->cred`（+0x798）——二者可能不是同一字段。

## 8. 下一步（单变量，已启动）

`fresh` 臂 + `LOCK_MM=1;WITNESS_GATE=0;` **`GHOSTLOCK_MAX_ATTEMPTS=1`**
⇒ 每个 stage 只做一次 walk（W1 + W2 + W2b = 3），避开 attempt 2+ 的必然崩溃，
让已经 root 的子进程把通道发布完。

可证伪预测：若通道真能建立 ⇒ 首次出现 `doors open`，`glh/` 下出现 `.glout/.glstate/.gllive` 与 `su`。
