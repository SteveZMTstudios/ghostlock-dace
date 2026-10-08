# round123 — AFU：边界、否证与交接（2026-10-08）

目标口径（Steve）：**Shizuku × AFU 是 "and"**；app 域全链自举是加分项，不是门槛。

---

## 1. 结论一句话

**链条在 AFU 下能打通，但只在"机器还轻"的时候**（实测成功那发载荷自己读到 `memfree=83 MB`）。
一旦落到 `memfree ≤ 30 MB`，回收（尤其**第一笔 W1**）本身就开始输，而一次运行**要连续赢 3–5 次**。

---

## 2. 今天在 AFU 下的全部尝试（判据一律取**载荷自己的 `state` 行**）

| # | 时刻 | 臂 | procs | memfree | walk_won | 结果 |
|---|---|---|---|---|---|---|
| 1 | 13:08 | `fresh` | 429 | 13.9 MB | 3 | W1/W2/W2b 落地，**第二发（新页）5×MISS(buddy)** ⇒ 无 root |
| 2 | **13:15** | **`slot1`** | **501** | **83 MB** | **4** | **DOORS-OPEN ⇒ 有 root（四项判据）** |
| 3 | 13:19 | `slot1` | 582 | 14.8 MB | 0 | W1 就 miss ⇒ panic |
| 4 | 13:23 | `slot1` | 463 | 23 MB | 1 | W1 落地，后面某笔 miss ⇒ panic |
| 5 | 13:26 | `slot1` | 521 | 29.8 MB | 0 | panic |
| 6 | 13:33 | `slot1` + `SETTLE=0` | 461 | 14.6 MB | 0 | panic |
| 7 | 13:39 | `slot1` + `PAIRS=6`+`PRESTEAL=0` | 424 | 13.2 MB | 0 | panic |
| 8 | 13:44 | `slot1` + `SETTLE=0` + 早解锁 | 506 | 13.3 MB | 0 | panic |

**不把 "1/8" 当率来报**：失败都能指到同一件事（开火时内存已深），成功也能指到它的缺席（83 MB）。
按 Steve 的元规则，一次失败也必须能归因——这里每一条都能。

---

## 3. 两个崩点的语义（vmlinux 反汇编自证）

```
+0x4b0  ldr x0,[x27,#0x10]   ; x0 = lock->waiters.rb_leftmost
+0x4b4  cbz  x0,...          ; 0 是被处理的
+0x4b8  ldr x8,[x0,#0x38]    ; w->lock                     <-- 崩这里
+0x4bc  cmp  x8,x27          ; rt_mutex_top_waiter() 的 BUG_ON(w->lock != lock)
+0x1b0  ldar w8,[x27]        ; x27 = waiter->lock == 0     <-- 另一个签名
```
`x27` 在两种情况下都来自 `ldr x27,[x28,#0x38]`（`x28` 在内核栈 = 被 stamp 覆盖的死 futex 帧）
⇒ **stamp 把 `fake_lock` 送到了**。模板在 `page+0x10` 写的是 `page+0x1180`；
**全部归档枚举：`+0x4b8` 的 `x0` 是用户地址 62/62，且低 12 位恒 `0xff0` 62/62**
（活 mm_struct 里的用户栈指针字段）⇒ **`+0x4b8` = page_base 那页不是我们的**。

**结论纠正两次、最终落点**：旧笔记"x27=mm_struct ⇒ 回收 miss" → 我 round120 改成"stamp 老化"（**错**：
`x27` 只证明 stamp 里的 lock 字活着，不证明页归属）→ 现在回到 **"页不是我们的"**，但证据换成了 62/62 的 x0 形态。
**通则：地址相等 ≠ 内容归属。**

---

## 4. 今天的否证清单（都是**先写判据再跑**，失败即作废）

| 假说 | 判据 | 结果 |
|---|---|---|
| stamp 老化是 AFU 主因 | `MCAST_RESTAMP` 应减少 `+0x4b8` | ✗ 两臂都 `+0x4b8`；且 62/62 的 x0 形态否掉它 |
| pageblock migratetype | 12 MB balloon 臂"有效" | ✗ 4 MB 臂（不打破分配）崩点纹丝不动 ⇒ 12 MB 是"把钱花光"不是修好 |
| churn / settle | settle 真等到安静（`cap=0`） | ✗ 结果不变 |
| **总足迹** | `PAIRS=6`+`PRESTEAL=0` 应 `walk_won≥1`（需求 9152→624 页） | ✗ 13 MB/3300 页空闲下仍 `walk_won=0` |
| 抢"刚开机浅水窗口" | 早解锁应能把开火时内存拉回浅水 | ✗ 解锁成功时只有 30 MB、开火时 11–13 MB |

---

## 5. 仍然站得住的事实

- **`[slab] target window … -> target slab discarded`** ⇒ slab 侧**确实**被丢弃；
- `reclaim: pairs=48 used=48 queued_frag_pages=1248 last_errno=0`（自称成功）；
- 深水区那发 witness 报 **`flags=0x400` = KPF_BUDDY**：**目标块当时空闲在 buddy**，
  即**我们的喷洒从没去申请新页**；
- 与之吻合的、项目自己写下的机制（`presteal-sweep.sh` 头部）：
  > 回收依赖 **mm_struct slab 从我们刚释放的 order-2 块里取 NEW 页**；
  > `am kill-all` 会把 mm_struct SLUB 灌满空闲对象 ⇒ 喷洒复用旧 slab ⇒ miss。
  > 历史实测 **adb 67% vs Shizuku 14%**（Shizuku 路会 trim）。
- **AFU 判据（只有这两条站得住）**：`dumpsys user` 的 **`Unlock time:` ≠ `<unknown>`**；
  （"能列出 CE 目录真名"在 shell 域不可用）。**不是**判据的：`/data/user/0` 挂载计数（开机 38 s 也为 1）、
  `Last logged in`（跨启动持久）、单独用 `procs`（只是旁证）。
- ⚠️ **`afu-shot.sh` 的 AFU 是我自己解锁造出来的**（`input text <PIN>`），必须如实说明。

---

## 6. 交接：工具与下一格

**新工具**
- `work/afu-shot.sh` — 单发有界 AFU 驱动；臂 `fresh`/`slot1`；`EXTRA_KV` 逐键**在设备上回读校验**；
  判据取自本发自己的日志；**root 持有的残留 = 结果，绝不重启**（原因见 §7）。
- `work/unlock-afu.sh` — 稳健解锁（`Unlock time` 判据、`BOOT_WAIT=0` 可不等 boot_completed），
  打印内存现状；不能确立 AFU 就拒绝。
- `work/presteal-sweep.sh` — `PAIRS=`/`PRESTEAL=` 现在是**显式臂**并在设备上按名+按值校验
  （原先 `GHOSTLOCK_PAIRS=48` 写死 ⇒ 把 2026-10-07 的 `PRESTEAL=0` 臂整条废掉）。

**下一格（按机制排序，判据都要事先写死）**
1. **排序**：`add_to_free_list()` 若是 FIFO 尾插，则新释放的块**最后**才被发出（分配取表头），
   ⇒ 目标被埋在 buddy 尾。**测法：`GHOSTLOCK_FLUSH=0` + `PRESTEAL=0`**（不冲高 PCP，
   让目标落在 PCP 表上而不是 buddy 尾）。判据：深水区 `walk_won ≥ 1`。
   注：账本说 `FLUSH=0` 在 **BFU** 必 panic ⇒ 这条只在 AFU 有意义。
2. **SLUB 侧**：先把 mm_struct SLUB 的现货吃掉（提高 prepare/spray 的 mm 分配量，或先 drain），
   逼喷洒取新页。判据：`flags` 不再是 `0x400`。
3. **`GHOSTLOCK_MOVRECLAIM=<pages>`**（MOVABLE 侧 order-0 流，靠"连续 4K 分配切开目标 order-2 块"；
   源码注释明说**在 AFU 从未跑过**）。
4. **给 W1 一个页归属 oracle**：把"W1 输"从 panic 变成拒绝（W2/W2b 已经能做到）。

---

## 7. 我自己造成的两次损失（都写进记忆，别再犯）

1. **round120 的推理错误**：用 `x27 == fake_lock` 推出"页是我们的"（非逻辑）。
2. **守卫用 `adb reboot` 杀掉了刚拿到的 root**：它把 **root 持有**的载荷当成垃圾。
   修法：root 残留 ⇒ 报告 + 拒绝测量（exit 8），**绝不重启**。
   **通则：「拒绝一次测量」的代价远小于「毁掉交付物」。**

## 8. 设备现状（本轮结束时）

rootless（我要为此负责）、`flash.locked=1` / `verifiedbootstate=green`（**BL 始终锁定**）、
BT `crashed 0`、MemFree 恢复、`enforce` 按配方回到请求态。
