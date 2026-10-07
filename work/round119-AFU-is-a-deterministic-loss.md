# round119 —— AFU 是**确定性失败**：13 发 0 成功，而且我把自己的假说否掉了

日期：2026-10-07 23:0x–24:0x
前提（round118 确立）：**交付工况 = AFU**；BFU 的成功数不作数。

---

## 1. 全部 AFU 尝试（致命点统一由 `crash-parse.py` 取，不用 sweep 的 CSV 首行）

| 臂 | payload | n | `+0x4b8` | `+0x1b0` | 成功 |
|---|---|---|---|---|---|
| **基线 `PRESTEAL=2`** | gl220 | **7** | **7** | **0** | 0 |
| balloon 12 MB + release | gl221 | 3 | 1 | 2 | 0 |
| balloon 4 MB + release | gl221 | 3 | 2 | 1 | 0 |
| `PRESTEAL=0` | gl221 | 3 | 2 | 1 | 0 |
| **合计（非基线）** | | **9** | 5 | 4 | 0 |

**AFU 累计 13 发，0 成功。**

## 2. ★ 基线本身的"整齐"才是异常

`PRESTEAL=2` 在 AFU 下是 **7/7 `+0x4b8`，一次 `+0x1b0` 都没有**。
`+0x4b8` = 走到**不属于我们的** mm_struct（页不是我们的）；
`+0x1b0` = **写落地了**、但伪造对象没活过 PI 链（页是我们的）。

**只要动一下内存整形，`+0x1b0` 就出现了**（非基线 9 发里 4 发）——
也就是说：**接头有时会成功，但基线配置让它一次都不成功。**

（7/7 vs 5/9 的 Fisher 精确检验 p≈0.08，**不足以下结论**，我只能说"这个整齐是配置特异的现象"。）

## 3. 我必须否掉自己上一轮提出的机制

上一轮我写下的判据是：**"若崩点纹丝不动 ⇒ pageblock migratetype 不是 AFU 的决定变量，这条推断作废。"**

- balloon **12 MB**：`+0x4b8` 从 7/7 掉到 1/3 —— 看起来"有效"；
- balloon **4 MB**（不会打破分配）：**`+0x4b8` 回到 2/3，与基线一致**。

⇒ **12 MB 那次不是修好，是把钱花光了**：它占掉 AFU 空闲池的一半，样本开始死于
`__alloc_pages_slowpath`（分配失败），根本没走到同一个地方。
**在不会打破分配的前提下，崩点纹丝不动 ⇒ 按事先写下的判据，pageblock migratetype 不是决定变量。
这条推断作废。**（我不拿有利的那一臂当结论。）

## 4. 仍然站得住的硬事实（都有原始日志）

| 事实 | 证据 |
|---|---|
| **目标 slab 确实被 discard** | `[slab] target window: mm 824->808 (-16) slabs 59->58 (-1) -> target slab discarded` |
| 回收自称拿到全部 frag 页 | `reclaim: pairs=48 used=48 queued_frag_pages=1248 attempts=48 last_errno=0` |
| **起飞前无法验证页归属** | `verify_payload_page` → `kpageflags: Permission denied (needs root)`；`/proc/buddyinfo`、`/proc/pagetypeinfo`、`/proc/kpageflags` 在 shell 域**全部 DENIED** |
| W1 只能"未验证就点火" | `witness[W1: SELinux]: no worker yet (child not rooted) -- page … unverified` |
| **AFU 空闲池 < payload 工作集** | AFU `zone_free` 5 217–7 687 页 / `memfree` 12–31 MB；payload 需求 ≈ 1248 块(4992 页) + seed 1040 块(4160 页) ≈ **9152 页** |
| 一次 run 会吃掉半台机器的不可回收页 | `[diag]` A0→F6+F7：`unrecl` +4 880 页 |
| 每发都把**不同的**活 mm_struct 当锁 | `x0=[x27+0x10]=0x0000007f…ff0`（用户栈地址），`x27=ffffff80…` 每发不同 |

## 5. 所以"不吃运气"现在是什么意思

**在 AFU 下，当前的失败比"抽签"更糟：它是确定性的输。**
基线 7/7 全在同一个点，而且那个点意味着"页从来不是我们的"。

已经排除的：
- ✗ slab 没被释放（已证被释放）
- ✗ churn/插队者（settle 已能真正等到安静，`cap=0`，结果不变）
- ✗ pageblock migratetype（本轮按判据否掉）
- ✗ 起飞前验证页归属（本设备无可用 oracle：shell 域 `CapEff=0`）

仍然指向的：**payload 的工作集比 AFU 的整机空闲池还大。**
AFU 下每一次 order-2 分配都只能走慢路径（reclaim/compaction），
慢路径会在"目标 free → 我们的 frag 分配"窗口里塞进它自己的分配。
这不是 migratetype 问题，是**尺寸问题**——而所有尺寸旋钮都是在 BFU（内存宽裕）下调出来的，
从来没有按 AFU 重新推导过。

**下一步应当做的是"按 AFU 重定尺寸"，而不是继续在 migratetype/回收参数上找。**
而且要做**单变量**：`PAIRS`（回收，临界时刻最大的一块）与 `PRESTEAL`（池的瞬态）要分开测。
本轮已经把 `PRESTEAL=0` 测了（0/3，`+0x4b8` 2、`+0x1b0` 1）——**结果与基线不同但也不成功**。

## 6. 本轮附带修掉的仪器缺陷（都是我自己的）

1. `presteal-sweep.sh` 的 `pstore_pc()` 取的是**第一条** `pc :`，而规则是**最后一条**。
   23:08 那发的 CSV 因此写成 `__alloc_pages_slowpath+0xa68`（无害的 `WARN_ON_ONCE_GFP`），
   而同一发真实致命点是 `+0x4b8`。已改为归档后调用 `crash-parse.py`；
   并用 4 MB 臂的 CSV 与 crash-parse **逐条比对过**（三项全一致）。
2. CSV 增加 `memfree_kb`/`procs`（工况）与 `settle_metric`/`settle_cap`（settle 是真等到安静还是硬上限）。
3. **bash 增量读脚本这个坑**：我在 23:14 改了 `presteal-sweep.sh`，而 23:15 启动的那批
   已经越过那一行，所以它仍用旧提取。⇒ **改 harness 后必须重新起批次，不能指望"当前批次"吃到改动。**

## 7. 新旋钮（已实现，未证明）

`GHOSTLOCK_BALLOON_RELEASE=1` + `GHOSTLOCK_BALLOON_MB=N`：
早分配 balloon，**在 mm_struct slab 分配之前 munmap**，现场造一个"近乎空"的 MOVABLE pageblock，
想让 `steal_suitable_fallback()` 的 `>=512/1024` 条件重新成立。
**实测：不能单独作为修法**（见 §3）；但它确实把失败分布从"7/7 同一类"推向"两类混合"，
所以它是一条**可用的扰动杠杆**，不是答案。
payload `a1e48d5c`。**默认关闭。**
