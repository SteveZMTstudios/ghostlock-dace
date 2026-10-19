# round151 — DIAG=2 实测：**回收 miss 的崩点/竞争对象被钉到具体形态**

日期：2026-10-11 22:5x（自主运行，Steve 授权）· 2 发 AFU sc0 臂 · 设备 panic 2 次后自恢复（boot_id 变更）

## 0. 命令（可复现）
```
# 设备端
BIN=gl228   # 由 tools/ghostlock-app 当前源码重编（build.sh gl228）
bash afu-diag-slab.sh 2      # = afu-shot-sc0.sh sc0 + GHOSTLOCK_SYNTH_CRED=1 + GHOSTLOCK_DIAG=2
```
产物：`diagslab-1011_225031/`，单发日志 `afu-1011_225039-sc0/`、`afu-1011_225429-sc0/`。

## 1. 两发的 verdict
| 发 | 结果 | walk | 说明 |
|---|---|---|---|
| 1 | PANIC(offline) | `walk_won=0` | W1 的 route `calls=0 success=0`（walk 从未触发） |
| 2 | PANIC(offline) | `walk_won=1 write_landed=2 doors=0` | **W1 赢且落地**（`[ckpt] enforce=0 -- write LANDED`），随后 **W2(cred) `calls=0`** |

## 2. ★ 关键新事实：free 正确，miss 的形态是"页里仍是 `mm_struct`"
两发 slab oracle 都报：
```
[slab] target window: mm 772->756 (-16) slabs 64->63 (-1) act 731->730 -> target slab discarded
```
⇒ **free 侧完全正确**（那块 order-2 slab 确实被丢弃）。排除"没释放/对象选错"。

再爆点（`ramoops.txt`）两发**同形态**：
```
[1]  [T11170] Unable to handle kernel read from unreadable memory at virtual address 0000007fcf35a028
[2]  [T10856] Unable to handle kernel read from unreadable memory at virtual address 0000007ff90ec028
```
- 两个 tid 都是 **consumer 线程**（日志 `consumer thread tid=... cpu=1 (target=1)`）。
- 两个地址都是**用户态 VA**（`0x7f...`，47 位）。

⇒ 解释（唯一自洽）：stamp 已把 `waiter->lock` 指向 `fake_lock`（**这一步与回收无关，恒成**），
随后 PI walk 读 `fake_lock->waiters.rb_leftmost`；**因为回收没拿到那块页**，该偏移上仍是原来的
**`mm_struct`**，而 `mm_struct` 天然含**用户 VA**（`start_code/start_stack/arg_start…`）
⇒ `rb_leftmost` = 用户 VA ⇒ walk 解引用 ⇒ 崩。
**这与历史记录"页非我们 ⇒ 低 12 位恒 0xff0 用户 VA"完全一致，本轮把它钉到了指令级形态。**

⇒ **竞争对象 = 另一个 `mm_struct` 分配**（设备上某个进程 fork/exec）。这比"分配器抽签"更具体：
在那段窗口里，**任何一次 mm_struct 分配**都会把刚释放的块抢走。

## 3. 顺带排除的一个假设（留证，避免后人重查）
怀疑过"consumer 被钉到 CPU1、而 dace 只有 0/2 活动 ⇒ 钉核失败 ⇒ 竞态前提破坏"。
读码 + 实测排除：`kernelsnitch/utils.h:250 pin_to_core_other()` **会把 mask 放宽后逐个
用 `sched_setaffinity` 验证**，失败就重采样；本轮 `target=1` 且 `sched_getcpu()` 回读 1 ⇒
**钉核确实成功、consumer 与 main(CPU0) 在不同核**。（`sched_getaffinity` 在 dace 上会
谎报 1/3 可用，但该函数不依赖它单独成立。）

## 4. 由此得出的结论与可选项
1. **机制模型（round150）被独立实测确证**：墙 = "order-2 mm_struct slab 被 skb frag 重占"
   这一步；free 正确、miss 由**同族分配**（别的 fork）抢走。
2. **"W1/W2 共用一页"是当前唯一看得见的小改动**：代码里 `do_one_write()` 已有
   "SECOND WRITE, SAME PAGE"（`select_route_slot(1)`，main.c:896-956），但那被限定在
   **W2 内部**（cred+real_cred）。若把 W1 也并到同一页（用第 3 个 slot），则整轮只需 **1 次回收赢**
   ⇒ p 从 `q²≈0.20` 升到 `≈q≈0.45`。**代价**：要改阶段间页生命周期（核心逻辑）——
   按 Steve 的规矩属"大改，需先问"，**未实施**。
3. 更激进（免回收）须走 round150 §4 的方向 ①/②（机制级重构）。

## 5. 交付现状（不变）
- futex 路单发 ~20%；`doors open` 在 2 发中出现 0 次（本轮样本小，且 sc0 臂非交付配方）。
- 设备已恢复、boot_id 已变更（panic 重启），BL 仍锁定、设备可用。
