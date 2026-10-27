# 已知失败族（FAILURE FAMILIES）

**这是一份活文档。** 每次实验结束必须回来更新：新族要加行，已消失的族要标日期与证据，
不许只在对话里说"这条消失了"。

维护规则：
1. **一个族 = 一个可机器判别的签名**（`pc` 偏移 + 关键寄存器/内核打印），不是"感觉像"。
2. 判"消失"必须有**同条件的对照**（同一 payload/recipe/域），且写清 n。
3. 判"修好"必须写清是**哪个补丁/哪个改动**，以及用什么判据确认的。
4. 非崩溃类失败（没点火、写没落地、通道没起）也属于失败族，必须列，且**不得混进崩溃族的统计**。
5. **pstore 跨重启存活**：判某发崩没崩，必须先比 `stat -c %Y /sys/fs/pstore/dmesg-ramoops-0` 与本次开机时刻
   （`date +%s` 减 `/proc/uptime`）。比开机早 ⇒ 那是上一次开机的旧现场，**不能算到这一发头上**。
   （2026-10-27 22:45 我差点把 r2 的 `+0x1b0` 记到 s1 身上，而 s1 根本没崩。`hot.sh` 现已自动标 `STALE`。）

---

## A. 崩溃族（有 pstore / 内核打印）

| # | 签名 | 含义 | 状态 | 最近一次 |
|---|---|---|---|---|
| A1 | `pc : rt_mutex_adjust_prio_chain+0x1b0`；`x27` 为 0 **或为一个纳秒时间戳** | `ldar w8,[x27]` = `waiter->lock` 读到 0：stamp 没送到，或被 tick/深调用覆盖 | **未修** | 2026-10-27 q1（gl33）、g2；**注意 r1 的日志里也有一份 A1 的 pstore，但那是 q1 的旧现场**（`T19086`、uptime 127），不是 r1 崩。**2026-10-27 23:15 手动一发**：`x27 = 0x1eae306eb25` = 2108.342856 s，比 oops（2108.342877 s）早 **21 µs**，地址为奇数 ⇒ `FSC=0x21 alignment fault`。这是同一族的 **ktime 子型**：槽位被崩溃时刻的时间戳覆盖，与 0033/0034 无关（两个补丁都不写 `waiter+0x38`）。证据：`work/EVIDENCE-2026-10-27-manual-crash.log` |
| A2 | `pc : rt_mutex_adjust_prio_chain+0x1364` **或 `+0x14ac`**，`brk #0x800` | `BUG_ON(w->lock != lock)`：从 `lock->waiters` 走到的节点不是我们的 waiter | **未修** | 2026-10-27 g2；**23:25 基线 `cc06729b` 手动一发**：`+0x14ac`，调用栈 `rt_mutex_adjust_pi ← __sched_setscheduler ← __do_sys_sched_setattr`（consumer 打 stamp 时），`bootreason=kernel_panic,bug` ⇒ **该族在基线上照样发生**，与 0033/0034 无关 |
| A3 | `pc : rt_mutex_adjust_prio_chain+0x4b8` | 同一把锁被第二次 walk（`initmm` 模式必现） | **未修**；`LOCK_SRC=initmm` 因此只适合单次 walk（10-25 判定） | 10-25 |
| A4 | `pc : rt_mutex_adjust_prio_chain+0x600`，`x12` 来自 rbtree 遍历 | 读 `waiter->prio` 时 `x12` 不是 waiter | 未修 | 2026-10-27 e1-a4 |
| A5 | `pc : queued_spin_lock_slowpath+0x194`，`x27` = 本发自己的 `fake_lock` | 内核把我们的 lock 当真自旋锁去抢 | 未修 | 2026-10-27 e1-a1 |
| A6 | `pc : queued_spin_lock_slowpath+0x308`，`x0 = <page>+0x1b04`（= `fake_task+0x884`） | `try_to_wake_up(waiter->task)` 去拿**页内假 task** 的 `pi_lock` | **结构性不可达**（patch 0033 之后 owner 由 IP 条件提取 = 真 task）；截至 n=6 未再出现，**未证伪** | 10-27 之前；0033 后 0/6 |
| A7 | `pc : do_exit+0xce8`，`brk #0x800`，`Comm: init` | `do_exit` 在"摘除并 release 死子任务"之后撞不变量；**点着之后**才崩 | 未修，机制未定（`__bug_table` 被 strip） | 2026-10-27 n1（仅 1 次） |
| A8 | `rb_erase` / `rb_insert_color` 系列 | rbtree 重平衡时踩到伪造节点 | 未修 | 10-23 之前 |

## B. 非崩溃失败族（没有 oops，但这一发不算成功）

| # | 签名 | 含义 | 状态 | 最近一次 |
|---|---|---|---|---|
| B1 | `REFUSING to ignite` ×N → 放弃 | `prepare_good_kernel_page` 找不到能过自己闸门的页；**一次 walk 都没跑** | 未修；重试确实有用（n1 拒 2 次后第 3 次点着） | 2026-10-27 q4（×3） |
| B2 | `cred pair never closed (cred=0 real=2000)` | W2 两笔没都落地，拒绝 commit（否则 `BUG kernel/cred.c:459`） | 未修；`GHOSTLOCK_MAX_ATTEMPTS` 曾把它压到 5 次（已改回 15） | 2026-10-27 q4 |
| B3 | `NO root channel reachable (file channel rc=5)` | 接管阶段通道没起来（通常是上面某条失败的下游） | 症状，不是独立族 | 2026-10-27 q4 |
| B4 | `route won` + `success=1` 但 `enforce=1`（`ckpt_t=6`） | W1 写没落地 | 历史族；判据 = `/sys/fs/selinux/enforce` 翻 0 | 10-25 之前 |
| B5 | `selinux: 强制执行 -- read of /sys/fs/selinux/enforce refused` | `initialized=0` 的签名（SID 表坏） | 需在 write 原语层挡（parity 闸门） | 10-27 f1 |

## C. 已排除的"族"（不是缺陷，别再当缺陷追）

| 项 | 为什么不是族 |
|---|---|
| `+0x1b0` 出现在**不同 walk** | 不是族差异，是同一族；`hot.sh` 的 `attempts` 让每次重试都可能命中 |
| `owner pool: nothing leaked -- falling back to init_task` | 池空的下游症状（app 域 enforcing 下 `perf_event_open` 被拒） |
| 软重启后设备重启 | **harness**：连发时下一发的 clean boot 撞进 zygote 重启窗口。已加 framework 门控 |

## D. 每发记录（滚动追加，最近在上）

| 时间 | tag | payload/recipe | 结果 | 族 | 备注 |
|---|---|---|---|---|---|
| 23:32 | manual | **gl36 = 0033** / 15 / 6 | **MAGISK（app 手动点火）** | — | `uid_beacon lead_uid=0`；`su -c id` = `u:r:magisk:s0`；`magiskd` ×2；payload 日志 `doors open` → `SELinux restored through root (enforce=1 checkreqprot=0)` ×2 → `[+] enforcing restored`。**但通道在 restore 之后死亡**（`no answer for nonce` / `NO root channel reachable`），app 的 handoff 因此拿不到通道；屏幕无日志（app 的 `onLog` 回调与 `UiLog` 都没被喂到） |
| 22:40 | s1 | gl35 / 15 / pool=12 | TERMINAL | **B2（直接证据）** | 全 889 行读完。**W2 cred 一次就落**（`child uid = 0xffffff80` → `child is root!`，值是指针高半截压过 uid），W2b `routed=1`；随后 **second shot 跑了 13 次**：闸门拒 11 次（MISS(buddy)/MISS(slab)/MISS(no-chead)），**4 次 `flags=0x8000` HIT 且 4 次 `route won`**，但结尾仍是 `routed=0 (verified=0)` + `beacon lead_uid=2000 -- NOT rooted` ⇒ **"HIT + route won" 仍然可以完全不落地**，这一族（B2）的判据不能停在 `route won`。随后 `SELinux restore FAILED (enforce=0 checkreqprot=1)` → 通道 `no answer` → `NO root channel reachable`。**本发没有崩**：`hot-s1.out` 里那段 `+0x1b0 / x27=0` 是 **r2 的旧现场**（pstore mtime 22:32，本发 22:40 才开机）。`owner pool exhausted` ×1（13 次尝试 > 池 13） |
| 22:33 | r3 | gl33 / 15 / settle=0 | **MAGISK 50 s** | — | **W1 自己也要 4 次取页**（`prepare_kernel_page retry 3/12` → `ok attempt=4`）；`owner pool exhausted (walk_seq=8 of 7) -- rebuilding` ⇒ **重试次数与 owner 池是耦合的**：上限从 5 提到 15 后，一次 run 内的 walk 数会超过池容量，中途重建池（每次再漏 6 个 task） |
| 22:29 | r2 | gl33 / 15 / settle=0 | PANIC | A1 | W2 real_cred **重试到 attempt 8** 才拿到页：attempt 4/5/6/7 全被闸门拒（`MISS(buddy)`×3、`MISS(slab)`×1）；第 8 次 HIT 之后 walk#4 崩 A1（x27=0）。⇒ **多出来的尝试主要被 B1 吃掉，不是被"运气"吃掉** |
| 22:26 | r1 | gl33 / MAX_ATTEMPTS=15 / settle=0 | **MAGISK 50 s** | — | **W2 cred 用了 3 次**（attempt 1/2 `route won` 但 `child uid=2000`，第 3 次才 `child is root!`）⇒ "route won ≠ 落地" 当场复现；W2b 后 `child uid: no answer within 3s`（已知）；`waited 8900ms for the cred pair` 后 normalised；restore 成功 `enforce=1 checkreqprot=0`，`magiskd=3` |
| 21:47 | q4 | gl33 / MAX_ATTEMPTS=5 | TERMINAL | B2 | `W2: real_cred … attempt 5/5` 后 `cred pair never closed (cred=0 real=2000)` ⇒ 这就是把上限从 5 提到 15 的直接依据 |
| 21:39 | q2 | gl33 / 5 | MAGISK 70 s | — | |
| 21:33 | q1 | gl33 / 5 | PANIC | A1 | x27=0 |
| 21:04 | p1 | gl33 / 5 | MAGISK 45 s | — | cond 57/58、58/58；pool 7 全不同 |

## E. 当前基线（用于"消失/新增"的对照）

- payload `7f21e9a7b5154892`（gl33 = 12 个原补丁 + 0033），dex `4c8c47b18f263100`
- 2026-10-27 gl33 的 6 发：MAGISK ×3（p1 45 s / q2 70 s / m? ）、PANIC A1 ×1（q1）、TERMINAL B2 ×1（q4）、被打断 ×1（q3）
- 对照基线 gl268（`cc06729b`）同日 29 发：MAGISK 12、A1/A2/A4/A5/A6/A7 各若干
