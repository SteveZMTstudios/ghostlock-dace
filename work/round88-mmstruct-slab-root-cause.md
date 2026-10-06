# 2026-10-02 — AFU/BFU 命中率崩塌的**机制级根因**（带数据）

## 一句话

我们要抢的 16 KB 块，是 **`mm_struct` 的 slab**（16 对象 × 1 KB = 4 页 = order-2）。
而今天 `active=224 / total=224`、`slabdata 14/14` —— **缓存零空闲**：
被 `close(memfd_leak)` 放掉的那个对象，它所在的 slab 里另外 15 个对象是别的进程的，
**这个页永远不会因为"空 slab"而还给伙伴系统 ⇒ 我们的 skb frag 永远抢不到它**。

## 数据（2026-10-02 20:2x，BFU，只读）

```
/proc/slabinfo（shell 可读 ✓）
mm_struct   224  224  1024  16  4 : slabdata 14 14    ← 全满，零空闲
vm_area_struct 75124 75582  232  17  1 : slabdata 4446 4446
task_struct   1361 1442  4608   7  8
kmalloc-16k（居然没有该缓存行；只有 8k/4k）
```

* `objsize=1024`、`objperslab=16`、`pagesperslab=4` ⇒ **一个 slab = 16 KB = order-2**，
  与 exploit 里的 `ORDER_SIZE`（4 页）**完全一致** ⇒ 目标块的身份确认。
* 0xe90 落在第 4 个对象（0xc00 起）内的 +0x290 —— 5.15 的 `mm_struct` 带
  `__randomize_layout`，具体字段名不可静态推定；但**值形态**（用户 VA、以 `ff0` 结尾）
  与 `start_stack`/栈顶一类字段吻合。

## 机制链（从"老化"到"100% miss"）

1. `mm_struct` slab 只有在**整页 16 个对象全空**时才会被缓存还给伙伴系统。
2. 今天设备上 **224 个 mm_struct 全在用**（371 个进程），缓存零空闲 ⇒
   任意一次 fork 立刻占走刚释放的对象 ⇒ **slab 永远不可能变空**。
3. 因此 `close(memfd_leak)` 释放的那个对象所在页**根本没有回到伙伴系统**，
   skb frag / memfd / 页缓存三条 reclaim 流**都不可能拿到它**。
4. 观察到的 200 页/秒 稳态 churn（昨天同一把尺子曾读到 **1 页/秒**）正是这个"持续补位"
   的宏观表现 ⇒ **昨天能命中是因为当时缓存有余量（有空 slab 可回收），今天是零余量。**
5. 这也解释了 `PRESTEAL=0/1/2`、`settle`、`MOVRECLAIM` 全部无效：**问题不在我们这一侧的
   参数，而在目标页压根没被归还。**

## 由此得到的**可执行杠杆（app 侧也能做）**

* **给 mm_struct 缓存制造余量**：fork 大量子进程（每个持有一个 mm_struct）→ 缓存被迫
  申请新 slab；随后集中释放 → 空 slab 被还给伙伴系统，缓存留下 `min_partial` 个空 slab。
  此时 exploit 释放的对象所在 slab **有机会整体变空并被回收**，我们才有机会回收该页。
* **判据（可机械核对，不需要 root）**：fire 之前读 `/proc/slabinfo` 的 `mm_struct` 行，
  要求 `num_objs - active_objs` 与 `num_slabs - active_slabs` **大于 0**（有余量）。
  今天的状态是 `224/224`、`14/14` ⇒ **按这条判据就不该点火**（点了必 miss 必 panic）。
* 这条判据可以直接写进 app：**先看余量，余量不足就先造余量（或者等/不点火）**。

## 下一步（单次、有人在场、一次一个）

1. 只读基线：连续记录 `mm_struct` 的 active/total/slabs（几分钟即可）。
2. **造余量**：fork ~128–256 个子进程并保持 → 记录 slabinfo 变化 → 集中释放 → 再记录
   （预期：`num_slabs` 上升后回落，`active_objs` 回落，出现空 slab）。
3. 在同一次会话里**点火一次**，比对：命中 ⇔ 余量存在。
   （每步都要先给用户确认；脚本禁止无人看管批量运行。）
