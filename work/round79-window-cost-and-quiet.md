# Round 79 — 窗口耗时量化，与一个改变方向的结论：**安静 > 窗口长度**

日期：2026-10-01 19:0x　|　二进制：gl140 / gl141　|　日志：`work/afu_b.log`

---

## 1. 新后端：memfd 一次 write（快 7 倍）

`GHOSTLOCK_MOVRECLAIM=<n>` 现在默认走 **memfd**（tmpfs/shmem），旧页缓存实现保留为
`GHOSTLOCK_MOVRECLAIM=pc:<n>` 供 A/B。

* memfd：**一次 `write()`** → 内核在我们自己的 CPU 上、一次系统调用内连续分配
  N 个 shmem 页（`GFP_HIGHUSER_MOVABLE`、order-0），内容就是我们预填的 payload，
  **零 I/O**；页被 memfd 引用钉住，walk 前不会被偷。
* 页缓存：N 次 `pread`，每次可能碰 f2fs ⇒ 逐个几百 µs~ms，**全在竞态窗口里**。

**窗口内耗时实测**（vDSO `clock_gettime` 计时，结果留到窗口后打印，不碰 stamp）：

| 后端 | 512 页窗口内耗时 |
|---|---|
| `pc:512` | **28 567 µs（28.6 ms）** |
| `512`（memfd） | **4 151 µs（4.2 ms）** |

## 2. 但更快并没有换来命中（关键否定结果）

`afu_b.log`：**不用 settle 门**、在噪声中的 AFU 上跑
`shape=B + MOVRECLAIM=512 + W2_TARGET=swapcred8 + handoff=magisk`：

```
[*] mcast shape=B tri=0 pc=ffffff806a3fc100 right=0 left=ffffff8002d240f8
    → W1 walk 即 panic（第 10 次）
    Code: 54007440 36000114 f9400b60 b40005c0 (f9401c08)   ← 与历次同址 Image+0x1737b74
    ESR 0x9600005，线程 = consumer
```

按 round76 的指令级模型：shape B 下若页是我们的，`[x27+0x10]` = left = target
（合法内核地址）→ 解引用必不 fault。**fault 了 ⇒ 页不是我们的 ⇒ reclaim miss。**

**对照实验（同一份代码）**：
* 18:38：安静（1 page/s 点火）+ `pc:512`（28.6 ms 窗口）→ **三次 walk 全存活**；
* 19:0x：有噪声 + `512`（4.2 ms 窗口，快 7 倍）→ **W1 walk 就 miss**。

⇒ **决定胜负的是分配安静度，不是窗口长度。** 这是本轮最重要的结论，也直接回答了
「搬进 app 怎么办」：**在 app 里等一个空闲窗口再点火**（JobScheduler / 屏幕熄灭 /
设备 idle 判定；工具侧现有的 settle 门就是它的雏形），而不是试图用更快的原语硬吃噪声。

## 3. 下一个结构性候选（未验证）

让 mm slab **确定性地**落在 UNMOVABLE pageblock：点火前 fork 大量子进程，
把 UNMOVABLE order-2 池抽干，逼内核 steal + relabel MOVABLE 页块为 UNMOVABLE，再释放；
这样目标块 free 后进的是我们 frag 能弹的 UNMOVABLE 链表（LIFO 头部 = 第一个 frag 就拿到）。
D1 的 1040 块 hold（≈16 MiB）在 BFU 够用，AFU 下进程多、池大，可能不够——
**这条可以用下面 §4 的平台直接量出来，而不是猜。**

## 4. 新平台：AFU + root 诊断（下一步的首选）

**BFU 取到 root 后只解锁屏幕、不重启**，root 会一直活着（payload 是内核态进程，
解锁不影响它）⇒ 第一次能在**真 AFU 状态**下带 root 观测：

* `/proc/pagetypeinfo`：各 migratetype/order 的空闲块数与 steal 计数（点火前后各一次）；
* `/proc/kpageblockmigratetype` + 泄漏地址 → PFN：**直接读出目标块所在页块的 migratetype**；
* `/proc/kpageflags`：目标块 4 页在 free 后落到哪个链表（配合 kpageflags 的 buddy 标志）；
* `/proc/slabinfo`：mm_struct 活动对象数（核对"几何"）。

有了这些，"AFU 到底为什么 miss" 就从推断变成测量。
