# round156 — "子进程已 root" 之后的收尾：三个具体阻塞点

## 0. 本轮配置（全部默认关的 A/B 开关）

```
fresh 臂 + GHOSTLOCK_LOCK_MM=1
         + GHOSTLOCK_WITNESS_GATE=0
         + GHOSTLOCK_MAX_ATTEMPTS=1
         + GHOSTLOCK_SKIP_FINAL_EXEC=1        (gl233+)
         + GHOSTLOCK_SKIP_POST_W2=1           (gl234)
```

## 1. ★ 已确证：W2 落地 ⇒ 子进程进入通道发布路径

`afu-1012_012749-fresh`（gl232）ramoops：

```
[  436.612012][ T8363] GLROOT payload entered
avc: ... name="glroot.info"  tclass=file       (创建成功)
avc: ... name="glroot.sock"  tclass=sock_file  (创建成功)
kernel BUG at kernel/cred.c:459!
  Comm: sh  pc: commit_creds+0x47c/0x4e4
  Call trace: commit_creds <- begin_new_exec <- __arm64_sys_execve
```
- `GLROOT payload entered` 写在 `child_root_payload()` 里（`main.c:3131`），
  且该函数**只在 `gl_is_privileged()` 为真时才被调用** ⇒ 这是"子进程拿到了 root cred"的**直接证据**。
- `glroot.info` / `glroot.sock` 的 avc 记录（`permissive=1` ⇒ 放行）证明**通道产物确实被创建**。
- 崩溃点是**末尾那次 `execve("/system/bin/sh")`**：`begin_new_exec → commit_creds`，
  而 `commit_creds()` 有 `BUG_ON(task->cred != old)`（old = real_cred）。
  ⇒ 已加 `GHOSTLOCK_SKIP_FINAL_EXEC=1`（所有门都在 exec **之前**发布）。

## 2. 剩下的三个阻塞点（按出现频率）

| # | 现象 | 现场 | 归因 |
|---|---|---|---|
| A | W2 后**任何**额外 walk 都崩 | `p` 上，`kworker/0:5`；panic 现场：`pc: rt_mutex_adjust_prio_chain+0x1364`（真的 `BUG_ON(w->lock != lock)`，`x27=lock`） | LOCK_MM 的锁在 `mm+0x330`，其 `rb_leftmost` = **`mm->ioctx_table`**（BTF 0x340）。若该 mm 有 AIO context ⇒ 非 0 ⇒ `rb_entry()` 得到假 waiter ⇒ BUG。**这是移植注释自己写的"前提：目标进程不用 AIO"。** |
| B | W2b（`init_cred+8`）的 consumer 崩 | `queued_spin_lock_slowpath+0x308 ← try_to_wake_up+0x404 ← rt_mutex_adjust_prio_chain+0x1384`；`x20=task`, `x21=task+0x884`(pi_lock) | `try_to_wake_up(top_waiter->task)`。task 由 owner 池给出（**已改成真实 task**），但其 `pi_lock` 仍可能是坏的 ⇒ 池里的 task 生命周期/地址可能已失效 |
| C | 末尾 `execve` 崩 | `commit_creds` ← `begin_new_exec` ← `__arm64_sys_execve` | cred 对（`task->cred` vs `real_cred`）不一致 |

## 3. 已做/待做的对照实验（本轮）

| 版本 | 改动 | 结果 |
|---|---|---|
| gl230/231 | LOCK_MM + 关门控 | `walk_won=2`，W2 后 W2b 崩（B） |
| gl232 | + `fake_task` 改指真实 task | 同上；但**出现 GLROOT + 通道产物**（本轮最亮的点） |
| gl233 | + `SKIP_FINAL_EXEC` | 不再每次都崩；`result=exited` 两发（其中两发是 W1 没落地的随机 miss） |
| gl234 | + `SKIP_POST_W2` | 首发仍崩，但崩点变成 **A**（`+0x1364`，walk#1 就崩，`walk_won=0`） |

## 4. 下一步（按性价比排序）

1. **先验 A**：把 `mm+0x330` 换成**不经过 `ioctx_table`** 的等价锁。
   例如把 `waiters.rb_leftmost` 也用真值 0 —— 只能选一个 `rb_root_cached` 两字段都恒 0 的对象；
   或者干脆承认这个 mm 有 AIO，改「必须先确认 `ioctx_table==0`」再启用 LOCK_MM。
   *可证伪*：若 A 是主因，那么把锁改成"两字段恒 0 的对象"后，`+0x1364` 应彻底消失。
2. **验 B**：owner 池里的 task 是否在池建好之后仍然存活（`/proc/<pid>` 是否还在）。
   若池 task 已死 ⇒ `try_to_wake_up` 打的是已回收的 `task_struct` ⇒ 换"长寿 task"（如 init_task/自身主线程）再测。
3. **验 C**：`SKIP_FINAL_EXEC=1` 后，通道是否真能用（`glh/su -c id`）——
   这取决于 A/B 是否先被打掉（设备不能崩）。

## 5. 判据纪律（本轮踩过的坑，必须记住）

- `write_landed` **是空洞计数**（`enforce==0` 的 ckpt 数；W1 之后恒真）。
- `mcast route won` = 路由成功，**≠ 写落地**（实测 `walk_won=1` 而 `enforce` 保持 1）。
- 真判据只有三个：`enforce` 1→0（W1 落地）；子进程 `witness: worker forked`（= 已进 payload）；
  dmesg `GLROOT payload entered` / `glroot.info` / `glroot.sock`（= 通道发布）。
- harness 的 `[keep] root-owned '<BIN>' is the ROOT CHANNEL HOLDER` 是**假阳性**（只看 `ps` 的 USER 列）。

---

## 6. gl234 实测补记（`SKIP_POST_W2=1` 只挡住了一半）

| 发 | 结果 | 说明 |
|---|---|---|
| run 1（`afu-1012_020035-fresh`） | PANIC `walk_won=0`，崩在 `+0x1364`（`BUG_ON(w->lock != lock)`），**walk#1 就崩** | 阻塞点 **A**：LOCK_MM 的锁 `mm+0x330` 的 `rb_leftmost` = `mm->ioctx_table` 非 0 ⇒ 假 top_waiter |
| run 2（`afu-1012_020608-fresh`） | PANIC `walk_won=2`；`worker forked`（W2 已落地）但 `GLROOT=0` | `SKIP_POST_W2` 挡住了 W2b，**但没挡住 `GHOSTLOCK_W2_SECOND_FRESH=1` 那条"新页第二笔"**：walk#3 的 `target=child_task+0x790`（real_cred）⇒ 崩 |

⇒ `SKIP_POST_W2` 还需覆盖 `W2_SECOND_FRESH` 那条路径。
但**第二笔写不能简单去掉**：子进程的 cred-pair 等待循环靠它闭合
（gl232 的日志 `waited 11100ms for the cred pair (cred/real_cred now match)` 就是这条路径），
否则 45s 后 `_exit(3)`。

⇒ **第二笔写必须能做、且必须不崩** —— 这是当前的第一优先。

## 7. 三个阻塞点汇总（本轮的净结论）

```
A. walk#1 就崩：BUG_ON(w->lock != lock)  ←  mm+0x330 的 rb_leftmost = ioctx_table ≠ 0
B. W2 后额外 walk 崩：try_to_wake_up(top_waiter->task) 的 pi_lock 坏
C. 末尾 execve 崩：commit_creds 的 BUG_ON(task->cred != real_cred)   ← 已用 SKIP_FINAL_EXEC 绕开
```
三者都不是"分配器抽签"，都是**结构/生命周期**问题 ⇒ 都可修，且都已有可证伪的判据。
