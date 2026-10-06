# Round 77 — MOVABLE reclaim 流（gl139）：针对 AFU 失败模式的第二个原语

日期：2026-10-01 18:3x　|　二进制：**gl139**（= gl138 + MOVABLE 流，默认关）

---

## 1. 机制（为什么这是对的靶子）

walk 死亡路径已在 round76 定到指令级：**当且仅当 `[node+0x10]` 那一个 qword 是我们的
stamp 时，walk 走 BAIL 安全退出**；AFU panic ⇔ 该 qword 是陈旧内容 ⇔ 页没被我们接住。

页为什么接不住？端口的 D1 注释自己写了失败模式：**目标 4 页的 pageblock 若仍带
MIGRATE_MOVABLE，它落在 MOVABLE 的 pcp/伙伴链表上，任何 UNMOVABLE 的 skb frag 都弹不到。**
`__rmqueue` 只有把 UNMOVABLE free_area 耗尽才会 fallback——而 **D1 的 release 恰好在
目标 free 前一个指令把 1040 个 UNMOVABLE 块灌进去**，于是 fallback 永远不会发生。
BFU 之所以稳，是 BFU 启动期 UNMOVABLE order-2 池满是订单，mm slab 天然来自
UNMOVABLE pageblock；AFU 下进程多、池早被抽空，新 slab 来自被偷的 MOVABLE pageblock。

## 2. 解法：从**另一侧**分配

`GHOSTLOCK_MOVRECLAIM=<pages>`（默认 0=关）：用**页缓存**做 reclaim——
`GFP_HIGHUSER_MOVABLE` 的 **order-0** 分配，且**内容就是我们的 payload、并由页缓存钉住**
（walk 前偷不走）。

* 内容正确性：文件按 **16 KiB tile 重复写**（tile = payload[0..16K]），window 内**按序**
  读文件偏移 0、4K、8K…；每个 4K 页读之前先用 `POSIX_FADV_DONTNEED` 驱逐，保证
  **每次读都是真分配（不是缓存命中）**，且携带它 tile 位置对应的字节。
* 命中机制：order-0 请求把伙伴里的 order-2 块 **2→1+1→0+0 拆开**，
  **连续 4 次 order-0 分配正好把目标块的 4 页按序全部拿走** → 块内内容逐字节等于 payload。
* 时序：`close(memfd_leak)` 之后**立刻**跑（此时 D1 的 release 已把 pcp->count 顶过 `high`，
  目标块在伙伴里），**早于** frag 扫射——两条流并存，UNMOVABLE 型的目标由 frag 扫射接住，
  MOVABLE 型的由本流接住。

## 3. 已验证（安全路径）

```
--dry-run                     通过（无内核写入）
--spray-only + MOVRECLAIM=512  [mov] stream armed: 512 pages (2064 KiB), content tile = payload[0..16384]
                               [spray] reclaim: … mov_pages=512        ← 512 次 in-window 读全部执行
                               spray-only 完成，无 panic
```
BFU 保护：不设该变量时 `mov_stream_arm()` 立即返回，窗口内多出的只有一次
「返回 0」的函数调用；BFU 交付仍用 gl130。

## 4. 待验（AFU，需解锁）

```
quiet（关 wifi/BT + am kill-all）+ GHOSTLOCK_SETTLE=1 \
  GHOSTLOCK_MOVRECLAIM=512 GHOSTLOCK_W2_TARGET=swapcred8 GHOSTLOCK_W2_SECOND=realcred \
  GHOSTLOCK_HANDOFF=magisk ./gl139
```
判据：walk 存活（`enforce=0 -- write LANDED`）→ `child uid=0` → `magiskd>0` → `su -c id`。
分支：仍 panic ⇒ 目标既不在 UNMOVABLE 也不在可按序拆分的 buddy 位置（下一站 = §16
stash/activate 或 snitch 误报排查）；uid=2000 ⇒ 只差 W2 方向（换 `swapcred`）。

---

## 5. 实测（18:4x，AFU）：未救回，嫌疑转向 snitch

settle 14 pages/s 点火 → `[mov] stream armed: 512 pages` → `mov_pages=512`（流确实执行）
→ `prepare_kernel_page ok attempt=1` → walk → **panic**（第 9 次）。

**⇒ 两条 reclaim 流都接不住 ⇒ 目标不在任何可达位置 ⇒ 头号嫌疑改为
`base` 不是泄漏子进程的块（KernelSnitch 假碰撞）**：瞄错物理位置时，任何 reclaim 原语都无效。

**判别实验（一次跑，零代码）**：
`GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_W2_TARGET=comm`（不设 W2_SECOND）——
shape B 是无条件 `*(target)=value`，comm 可由 `/proc/<pid>/comm` 直接读回：
* comm 被写入 ⇒ snitch 对、页是我们的 ⇒ 只剩 shape A 条件落点问题；
* comm 未变 ⇒ snitch/base 错 ⇒ 转向 KernelSnitch 碰撞校验，与 reclaim 无关。

设备已自恢复（enforce=1、BFU、仅剩 glroot.sock 待清理）。
