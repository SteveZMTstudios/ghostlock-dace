# round152 — ★ 判决：AFU 下 `[fake_lock+0x10]` 读到用户 VA = **回收 miss**，不是 "stamp 老化"

日期：2026-10-11 23:1x（自主模式）· 站内 BTF 静态推导 + 与 round151 两发 panic 现场对照 · 未开火

## 1. 结论一句话
port 自己的代码注释（`fops.c:502-510`）把 `mcast route` 崩在
`rt_mutex_adjust_prio_chain+0x4b8`、且 `[x27+0x10]` 读出**用户 VA** 归因为
"**stamp 老化**（被 tick 抢占、帧被别的内核栈帧覆盖）"，并因此引入了 `MCAST_RESTAMP` 刷新循环。
**这个归因是错的。** 该用户 VA 是 **`mm_struct.saved_auxv[]` 的一项**，即
**那块页根本不是我们的 ⇒ 回收 miss**。

## 2. 推导（BTF，`work/fw/btf_mm2.py`）
`struct mm_struct`（dace，size 0x3e0）关键字段：
```
+0x000 mmap                +0x110 start_code    +0x140 start_stack
+0x008 mm_rb               +0x118 end_code      +0x148 arg_start
+0x010 vmacache_seqnum     +0x120 start_data    +0x150 arg_end
+0x018 get_unmapped_area   +0x128 end_data      +0x158 env_start
+0x020 mmap_base           +0x130 start_brk     +0x160 env_end
+0x028 mmap_legacy_base    +0x138 brk           +0x168 saved_auxv   (0x170 字节 = 46 项)
+0x030 task_size           ...
```
`rt_mutex_base`：`wait_lock`(0x00) + `waiters.rb_root`(0x08) + **`waiters.rb_leftmost`(0x10)** + `owner`(0x18)。
walk 崩在 `+0x4b8` 读的是 `[x27+0x10]` = **`rb_leftmost`**（与注释一致）。

`fake_lock = base + LOCK_OFF`，`LOCK_OFF = 0xe80`（日志 `lock=ffffff80562f0e80`，`page=ffffff80562f0000`）。
`mm_struct` slab：objsize 0x400、16 obj/slab。`0xe80 + 0x10 = 0xe90` → **slab 内第 4 个对象**（0xc00..0x1000），
对象内偏移 = `0xe90 - 0xc00 = 0x290`。

`0x290` 落在 **`saved_auxv[]` 内部**（0x168 + 0x128；index = 0x128/8 = **37**）。
`saved_auxv` 存的是 auxv (type,value) 对，**value 天然是用户态 VA**
（`AT_ENTRY/AT_BASE/AT_PHDR/AT_RANDOM/AT_SYSINFO_EHDR/AT_EXECFN…`）。

⇒ 两发实测读到 `0000007fc2296ff0` / `0000007fcf35a028` / `0000007ff90ec028`（都是 `0x7f…`）
**完全吻合**：`[fake_lock+0x10]` 读到的正是 `mm_struct.saved_auxv[37].value`。

## 3. 意义（三处）
1. **`MCAST_RESTAMP` 在治错的病**：它假设"帧被覆盖"，但按 §2，帧里的 `lock` 字仍是我们的
   （x27 = 我们的 fake_lock —— 注释自己也写了这一点），出问题的是 `[lock+0x10]`，而那在**页**里，
   不在栈上。刷新 stamp 永远改不了页的内容。
2. **与 round151 自洽**：两发 slab oracle 均 `target slab discarded`（free 正确）+
   panic 读用户 VA（`mm_struct` 型内容）⇒ 唯一解释是 **skb frag 没拿到那块 16 KB**。
3. **与 round150 模型合并**：整条链只需**页回收赢一次（每写一笔）**；`p≈q²` 的 `q` 就是
   "skb frag 落在那块刚 free 的 mm_struct slab 上"的概率，竞争者是**同族的 mm_struct 分配**（设备的 fork）。

## 4. 由此得到的可执行结论
- **不要再投 `RESTAMP`/ageing 方向**（已证不影响该崩点）。
- 提率的唯一真杠杆 = **让"受控内核地址"不再依赖回收**（round150 §4 方向①/②）。
  本轮的几何勘定给出一条具体路：mcast stamp 长 264 B、起于 `waiter-0x60` ⇒ **覆盖到 `waiter+0xa8`**，
  即 `waiter+0x60` 起还有 **0x48 B 在我们控制之下** ⇒ 一个 `struct rt_mutex_base`（0x20 B）
  **放得下**（`buffer[0xc0]` = `waiter+0x60`）。若能同时把 `lock->owner` 换成一个
  **真实（已泄露的）task**（port 已有 `GHOSTLOCK_TASK_LEAK=1`），则伪锁无需落在回收页
  ⇒ **回收整步消失**。
  ⚠ 未验证：`rt_mutex_adjust_prio_chain` 对 `lock->owner` 的字段需求（是否必须是真的 task_struct 的
  多个字段一致）。这是下一步要读/试的点。
- 次优（小改动、2×）：把 W1 也并进 W2 那页（页是 16 KB，加第 3 个 slot）⇒ 整轮 1 次回收赢，`p≈q≈0.45`。
