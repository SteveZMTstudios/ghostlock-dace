# round108 — owner 复用已修好；新的（也是更本质的）阻塞＝PI-walk 捡到用户态指针

日期：2026-10-03 16:22–16:40。app 冻结为 `io.github.ghostlock.dace`。三次点火（run7/run8 为两次新样本）。

## 0. 本轮目标与结论（先给判断）

用户目标：**今天**让整条链路达到 release 水准 —— 全新同内核机器、**无 adb**、只装 PoC + Magisk、
用户点几下 + 重启即可拿 root 并交给 Magisk，稳定度 95%（对齐 yukonga main 基准）。

**本轮判断：今天做不到，而且剩余工作不是"再调几个旋钮"。** 但有实质推进，且阻塞点已经被推进到
"单一、可定位的内核侧问题"。

## 1. 已修（`gl174` + app 侧 env）

### 1.1 payload：owner 池的两处根治（`main.c: gl_build_owner_pool()`）

```c
g_owner_count = 0;
g_walk_seq    = 0;      /* ← 新增：重建后从 index 0 重新消费，而不是接着上一池的位置 */
...
if (g_owner_count == 0) {   /* ← 由 "< 8" 改成 "== 0"：init_task 只在【一个都没 leak 到】时才补 */
  g_owner_pool[g_owner_count++] = (uintptr_t)SLIDE_INIT_TASK;
  pr_warning("owner pool: nothing leaked -- falling back to init_task\n");
}
```

**真机验证（run7/run8 payload.log）**：

```
[-] owner pool: nothing leaked -- falling back to init_task     ← W1 之前（perf 被拒）走这条，符合预期
[*] owner pool: 1 tasks / owner[0]=0xffffff8002bc26c0
[*] owner pool: 6 tasks                                          ← W1 之后 leak 恢复
[*]   owner[0..5] = 0xffffff80461bec00 … 0xffffff803153a400     ← 6 个真实 task，init_task 已不在池里
[*] W2 owners: 6 fresh tasks from the pool
```

**效果**：run6 那种"两次重建都在 `owner[4]` 放 init_task、W3 第一次写就 `+0xfa8` panic"消失了。
run7 里 W3 变成了**可重试的失败**（`W3 chain retry 2/3`、`3/3`），而不是立即崩。**这是真实的进步。**

### 1.2 app：`GHOSTLOCK_LEAKS` 4 → 6（`wear` 当年验证过的值，理由见其 GlRunner.kt 注释）
### 1.3 app：打开 settle 门（`SETTLE=1 / MINMS=3000 / MAXMS=60000 / QUIET=3 / WINDOW=5000`）

**settle 未奏效**：run8 与 run7 是同一个 panic，且 payload.log 里没有 settle 生效的痕迹
（`[churn]` 仍 2129 kB/s，不是"安静"）。⇒ settle 这条 lever 对当前症状**无效**，不要再在它上面加码。

## 2. 新阻塞（现在唯一的内核侧阻塞）：walk 捡到用户态指针

```
run7: Unable to handle kernel read from unreadable memory at virtual address 0000007ff3839fbf
      pc : rt_mutex_adjust_prio_chain+0x4b8/0x14c0
run8: 同上，地址 0000007ff6e74fbf，pc 同为 +0x4b8        ← 可复现
      Code: 54007440 36000114 f9400b60 b40005c0 (f9401c08)
```

**关键判读**：致命指令是 **`f9401c08` = `ldr x8, [x0, #0x38]`**，而 `x0 = 0x7ff6e74fbf - 0x38` 是
**用户态地址**（`0x7ff…` 是用户栈区）。也就是说 **PI walk 把一个用户栈上的值当成了 task/lock 指针**。

这正是 `main.c` 里那条注释预警的机制：

> "The waiter's stamp lives at absolute stack depth [Ein+0x250, Ein+0x358] on *the waiter's* stack and
> survives **only as long as the waiter itself does not re-enter the kernel**."

⇒ **waiter 一旦重入内核（被抢占 / 自己再发一次 syscall），那个栈深度上就是别的帧，walk 于是跟着垃圾指针跑。**
这与"设备吵"相关，但 run8 表明**单纯"等安静"不够**（churn 2129 也没救回来）。

**注意这不是 owner 问题**：池里已是 6 个 fresh task，仍然崩 ⇒ owner 复用只是**第一层**，
这一层是**第二层**（stamp 的时效）。

## 3. 下一步（按优先级；第 1 条不需要点火）

1. **把 `rt_mutex_adjust_prio_chain+0x4b8` 钉到源码行**（`round76` 的方法，不需要设备）：
   用 `Code:` 字节 `f9401c08` 在 `work/boot_dace.img`（Image 偏移 0x1000）里定位 → objdump 出该函数的
   C 语义 → 就能确定它读的是 `task->pi_blocked_on` 还是 `rt_mutex_owner(lock)`，
   从而知道**到底是锁指针还是 task 指针变成了用户地址**。这一步会把"下一步改什么"变成确定的事。
2. 依据 (1) 的结果二选一：把 stamp 从"依赖栈深度"改成"不依赖"（例如让 walk 的输入只来自我们伪造的
   页，而不来自 waiter 的栈），或给 stamp 加**时效校验**（walk 前确认那一格仍是我们的值，否则放弃本次并重试）。
3. **无 adb 的幽灵进程闸门**（"只装 PoC + Magisk"的硬要求）：`PhantomProcs` 现在全靠
   `WRITE_SECURE_SETTINGS`，而该权限**只能 adb 授**。三条候选：
   (a) 把 exploit 的**并发子进程压到 32 以下**（实测被 trim ×212 ⇒ 现在远超）；
   (b) 让 payload **脱离 app 的进程树**（double-fork 重挂到 init）⇒ 不再算 app 的 phantom；
   (c) 接受"第一次要靠用户手点"并把它做成一次性的。
   **这一条不解决，"无 adb"就不成立。**
4. 95% 基准：需要 (1)(2) 都修好 + owner 预算（已做）+ settle/idle 真正生效，再跑多次采样统计。

## 4. 设备状态（安全）

三次点火都 panic 并自重启（`bootreason=kernel_panic,oops:_fatal_exception`），但每次收尾：
`enforce=1`、`checkreqprot=0`、`payload=0`、`magiskd=0`、新建文件标签仍为
`u:object_r:shell_data_file:s0` ⇒ **无标签损坏**。`armed` 每次都在 boot #1 被消费 ⇒ **没有循环**。
当前二进制 **gl174**（sha `5ae9cfd7…`，2,374,880 B），APK 33,806,627 B 已装。
日志：`work/run7-20261003/`、`work/run8-20261003/`。
