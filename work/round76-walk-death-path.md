# Round 76 — walk 死亡路径的指令级定案（静态反汇编，零 panic）

日期：2026-10-01 18:0x
方法：BFU 取 root（gl130 已验证配方，第 4/4 次成功）→ 拉 `/dev/block/by-name/boot`
（96 MB，`boot_dace.img`）→ 用 panic `Code:` 字节序列字节匹配定位故障 pc →
NDK llvm-objdump 反汇编。**不需要 pstore（已被覆盖），不需要再烧 panic。**

---

## 1. 故障点定位

探针 panic 的 `Code:` = `54007440 36000114 f9400b60 b40005c0 (f9401c08)`。
在 Image（文件 0x1000 起）中唯一命中：

```
faulting ldr 的 Image 文件偏移 = 0x1737b74
（rt_mutex_adjust_prio_chain 内，round 71 的 +0x4b8 同型站点）
```

## 2. 反汇编（`walk_window.asm`，完整窗口已归档）

```asm
1737b4c:  cmp   x27, x13
1737b50:  b.eq  ...                        ; 相等走别的分支
1737b54:  add   x8, x27, #0x18             ; ← pi_tree_entry（紧邻的第二个 rb_node）
1737b58:  ldar  x8, [x8]                   ;   读它的 __rb_parent_color
1737b5c:  and   x8, x8, #~1                ;   剥颜色位
1737b60:  cmp   x8, x5                     ;   parent == 期望?
1737b64:  b.eq  ...
1737b68:  tbz   w20, #0, 0x1737b88
1737b6c:  ldr   x0, [x27, #0x10]           ; ← tree_entry 的 rb_left（我们 stamp 的 0）
1737b70:  cbz   x0, 0x1737c28              ;   **为 0 → 安全跳出（BAIL）**
1737b74:  ldr   x8, [x0, #0x38]            ; ← ★故障指令：x8 = *(x0+0x38)（waiter->lock）
1737b7c:  cmp   x8, x27
```

结构背景（5.15 官方 profile：task_offset=0x30, lock_offset=0x38, waiter_off=96）：
`rt_mutex_waiter` 里 **tree_entry 与 pi_tree_entry 是相邻的两个 rb_node**（各 0x18 字节），
所以 x27+0x18 = pi_tree_entry 的 parent_color 字段——**这印证了 fops.c 注释
"The PI walk erases pi_tree_entry"**：walk 会同时走两棵树。

## 3. 指令级结论（三个）

1. **BFU 为什么能活**：shape A stamp 的 rb_left=0 落在 `x27+0x10` → `cbz x0` 命中
   → **安全 BAIL**。walk 期间 stale 的 `[x27+0x18]`（pi_tree_entry，未 stamp）只要
   通过 `cmp x8,x5`（不等即可，走 else 分支）就无害——BFU 的 3/3 生存不需要运气
   落在 stamp 上，只需要 **`[x27+0x10] == 0` 这一个 qword 是我们的**。

2. **AFU 为什么 panic**：流程到达 `ldr x8,[x0+0x38]` 说明 `[x27+0x10] ≠ 0` ——
   即 **那个 qword 不是我们的 stamp（stale mm 内容）⇒ payload 页没有被我们的
   frag 接住 = reclaim miss**。之后 x0 是页里任意的陈旧指针 → translation fault。
   **reclaim-miss 模型由此获得指令级实证**（不再是推断）。

3. **探针寄存器丢失的替代方案已闭环**：字节匹配法直接给出 pc 文件偏移，
   pstore 不再是必需品。任何后续 panic 的 `Code:` 行都可以这样定位。

## 4. 对修复方向的修正（重要）

* 生存条件从「整页都是我们的」收窄为 **「(leaked_mm→x27 映射的) +0x10 这一个
  qword == 0」**。这给了新的精确思路：只要 shape A 的 left=0 能落到 x27+0x10，
  即使 value/pc 周边内容不对，walk 也**安全空转**（BAIL），不会 panic——
  可以把「保命」和「命中」拆成两个独立问题。
* x27 的确切值 = leaked_mm + 0x60（waiter_off=96）推断需要一次带 `GHOSTLOCK_MCAST_PROBE`
  的**寄存器级**现场才能最终钉死（dropbox 裁掉寄存器；下次可让 panic 发生在
  root 会话存活时用 `echo c > /proc/sysrq-trigger` 之外的方式……或直接接受
  「+0x10 qword」这个充分条件建模）。
* §16 stash/activate 解决的是「页保活」，但生存条件只需要**一个 qword**——
  更便宜的修法优先：确保 reclaim 把这个 4 页块接住（§16 仍是候选，但
  「per-run 校验 +0x10==0 后再点火」不可行——无 root 读不了内核内存；
  所以仍然要在 reclaim 命中率上做文章，或把 BAIL 语义扩展到
  `[x27+0x18]`（stamp pi_tree_entry = **`GHOSTLOCK_MCAST_TRIPLE_OFF=0x18`
  上游放置**，让两棵树都被 stamp 覆盖）→ **下一个单变量实验**。

## 5. 设备状态

* boot.img 已拉本地（`binaries/boot_dace.img`），设备上的副本已删。
* unlabeled 残留（gl131/gl132/ab_flush.sh）已在本轮 permissive 窗口删除 ✓。
* 已 `adb reboot` 恢复 enforcing（bfuroot 留下的是 permissive）。
