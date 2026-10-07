# round120 —— AFU 的 `+0x4b8` 原来是 **stamp 老化**，不是回收

日期：2026-10-08 00:1x–01:0x ｜ 设备：TicWatch Pro 5（`dace`），BL **仍锁定**
收工状态：干净 stock boot，BT `crashed 0`，无残留 payload

---

## 1. 先纠正报数（纪律）

AFU 全部尝试是 **16 发**，不是 13：

| 目录 | n | `+0x4b8` | `+0x1b0` | 成功 | 臂 |
|---|---|---|---|---|---|
| `sweep-2026-10-07_223627` | 5 | 5 | 0 | 0 | 基线 `PRESTEAL=2` |
| `sweep-2026-10-07_230224` | 2 | 2 | 0 | 0 | `DIAG=2` |
| `sweep-2026-10-07_231520` | 3 | 1 | 2 | 0 | balloon 12 MB + release |
| `sweep-2026-10-07_233103` | 3 | 2 | 1 | 0 | balloon 4 MB + release |
| `sweep-2026-10-07_234608` | 3 | 2 | 1 | 0 | `PRESTEAL=0` |

上一轮把 5 发读成 7 发、并漏掉 230224 整个批次。**教训重复了：没对全集枚举就下结论。**

## 2. `+0x4b8` 的指令级语义（自己看反汇编，推翻旧结论）

`.prio2.asm`，`rt_mutex_adjust_prio_chain`（base `ffffffc0097376bc`）：

```
+0x4a8: ldr  x0, [x27, #0x10]   ; x0 = lock->waiters.rb_leftmost
+0x4ac: cbz  x0, ...            ; 0 是【被处理】的，不是崩溃路径
+0x4b8: ldr  x8, [x0, #0x38]    ; <== 崩在这里：读 waiter->lock
+0x4c0: cmp  x8, x27
```
同一段前面有 `ldar x8,[x27+0x18]; and x8,x8,#~1; cmp x8,x5`
⇒ `[x27+0x18] & ~1` = **`RT_MUTEX_OWNER_MASKALL`** 形式的 `lock->owner`。

**⇒ `x27` 是 `struct rt_mutex_base*`（一把 rt_mutex 锁）**：
`owner@+0x18`、`waiters.rb_leftmost@+0x10`。
旧笔记写的 "x27 = mm_struct ⇒ 回收 miss" **是错的**。

### 现场与日志对得上（关键）
`223627/presteal40-a1`：`x27 = ffffff8034024e80`、`x0 = 0000007fc2296ff0`、fault `0000007fc2297028`。
同一发的日志：`mcast route enter walk#2 … page=ffffff8034024000 lock=ffffff8034024e80`。

**`x27` 正是我们自己的 `fake_lock`（`page + LOCK_OFF(0xe80)`）** ——
内核是**顺着我们 stamp 里那格 `waiter->lock` 走进我们自己的假锁**的。
也就是说：**页是到过手的**（那个地址是我们自己算出来的），坏掉的是**持着 stamp 的那一帧**。

## 3. 根因：stamp 老化（代码里 2026-10-03 就记下了同一签名）

`main.c:384-391`（`consumer_inflight` 旁边）原文：

> setsockopt()'s own frame holds `optval` == the USER address of stamp[], so the walk then read a
> user pointer as `lock->waiters.<...>` and took an unreadable-memory fault. Observed signature
> (2026-10-03): `pc : rt_mutex_adjust_prio_chain+0x4b8  x0 : 0000007ff9c02f87  x27 : ffffff8047f64e80`

机制：stamp 是 264 字节，写在 **waiter 线程**已经死掉的 `futex_wait_requeue_pi` 栈帧上
（绝对深度 `[Ein+0x250, Ein+0x358]`），由**另一个核**上的 consumer PI 遍历去读。

> **"让这个线程别进内核"是必要但不充分的。**
> 时钟中断会**抢占一个在自旋的线程**，而抢占 → 调度路径的栈帧会伸到 `Ein+0x358` 以下，
> 把 stamp 直接覆盖成"在途 syscall 自己的缓冲区用户指针"。

- **BFU**（~200 MB、安静）：自旋线程几乎不被抢占 ⇒ 能成 —— **有记录的成功全部在 BFU**。
- **AFU**（400+ 进程 / 4 核）：几百 µs 内必被抢占 ⇒ **12/16 全躺在这里**。

`+0x1b0` 是同一件事的另一半：那一格被覆写成 **0**，于是 `x27 = [x28+0x38] = 0`，`ldar w8,[x27]` 空指针。

**⇒ AFU 的瓶颈不是 D4 / pageblock migratetype（上轮已否）、不是 churn（settle 真等到安静仍 0/5）、
也不是"payload 工作集太大"。是 stamp 在等到 consumer 之前就过期了。**

## 4. 已落地的修改（payload `dfef1075`，2,399,968 B）

新键 **`GHOSTLOCK_MCAST_RESTAMP`**（默认 50000 轮；`=0` 恢复旧行为，供 A/B）：

> 不再指望 stamp 不老化，而是**不让它老化**。
> stamping `setsockopt` 是**幂等**的（同样 264 字节、同一个槽、返回路上不再碰它），
> 所以把它放在紧循环里重发，直到 `consumer_done_seq == seq`（即那次 PI 遍历真的返回）。
> stamp 的"年龄"被限制在**一轮之内**，无论 consumer 多久才轮到、无论本线程被抢占多少次；
> 抢占从此无害 —— 下一轮会在遍历读它之前把那一帧重写。

仍然**一个锁只走一次**：`punch_consume_go` 在**看到 ack 的瞬间**清 0
（ack 是在 `sched_setattr` **之前**发布的），这是 "ONE WALK PER LOCK" 那条铁律要求的。

### 途中我自己抓到的缺陷（没让它出数据）
第一版把 `punch_consume_go` 留到循环结束才清 ⇒ consumer 的内层条件 `punch_consume_go == seq`
会**在同一个锁上反复开火**，正是文档 `fops.c:430-448` 禁止的 "a walk is DESTRUCTIVE to the lock
it lands on"。**在 44 s 处停掉批次**（round 1 arm A、0 发完成、无残留进程）后改成 ack 即刻清 0。

payload 链：`a1e48d5c` → `63d09422`(有缺陷) → **`dfef1075`**。

## 5. A/B 部分结果：**不支持，也未能否证**

`work/mcast-restamp-ab.sh`（arm A `=0` / arm B `=50000`，交错），跑到 **20m50s** 被叫停：

| 轮/臂 | RESTAMP | 崩点 |
|---|---|---|
| r1 A | 0 | `rt_mutex_adjust_prio_chain+0x4b8` |
| r1 B | 50000 | `rt_mutex_adjust_prio_chain+0x4b8` |
| r2 A | 0 | `+0x4b8`（半途，被截） |

事先写下的判据是"arm B 应让 `+0x4b8`/`+0x1b0` 变少"。**arm B 第一发仍是 `+0x4b8`。**
⇒ n=1/臂：**"stamp 老化 = AFU 真因" 既未被证实、也未被推翻。**

### ★ 我自己引入的仪器缺陷（下一轮之前必须先修）
arm 验证写成"看每发日志的 `restamps=<N>`"，**但那一行只在路线跑完时打印**
（`mcast route done=… restamps=N`）—— 而**崩在遍历里的路线永远走不到那里**。
三发归档里 `restamps=` **一次都没出现** ⇒ 在 panic 发上无法验证臂是否生效，
即**恰恰在最需要验证的那类样本上失明**。
⇒ 修法：把重发计数放进 **stamp 之前** 的那行（`mcast route enter …` 一定落盘），
或走 `route_stamp_ret` 那条带外通道。**修掉之前不要再花 panic 预算跑这个 A/B。**

## 6. 设备与环境

- 收工：`boot_id 484142ce…`、`boot_completed=1`、`enforce=1`、BFU、MemFree 194 MB、
  BT `crashed 0`、**`flash.locked=1` / `verifiedbootstate=green`（BL 仍锁定）**、无残留 payload。
- 会话中途手表从 USB 掉线（重启 adb 服务后设备列表为空），**重新插线**后恢复；
  `boot_id` 与会话开始一致 ⇒ **没有重启，只是链路掉了**。
- 新踩的 harness 坑：`panicsite` 列若走旧逻辑会取到无关的首条 pc
  （`__alloc_pages_slowpath+0xa68`、`slatecom_pm_notifier+0x108`）—— 一律以 `crash-parse.py` 直方图为准。

## 7. 下一步（按优先级）

1. **修仪器**：把 restamp 计数放到 stamp 之前的日志行（见 §5）。
2. 每臂至少 4 发再判（现在是 1 发/臂）。
3. 若 arm B 确实无效，下一个候选是把**长等待整体挪到 stamp 之前**：
   让 route 先等 consumer 进入"已就绪且正在自旋"（在 `punch_consume_go` 上主动发布一个
   `consumer_armed`），这样 stamp→遍历 的窗口天然只剩几微秒，而不是靠重发去补。
4. 顺带可测 `GHOSTLOCK_CORE` / `GHOSTLOCK_CONSUMER_CORE` 换核（AFU 下哪两个核最闲）。
