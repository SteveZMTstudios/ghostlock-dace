# rn-u3 panic 定性（2026-10-21 22:20）

## 现场

`work/rn-u3.log` 68 行，止于 `heap spray done`；`adb bugreport` 的 `LAST KMSG` 给出 Oops：

```
Unable to handle kernel write to read-only memory at virtual address ffffffeaeb909110
ESR = 0x9600004f   FSC = 0x0f: level 3 permission fault   CM = 0, WnR = 1
Internal error: Oops: 000000009600004f [#1] PREEMPT SMP
Code: d503249f f9800111 885f7d09 1100052a (880b7d0a)
Kernel panic - not syncing: Oops: Fatal exception
```

## 定案：调用者是 `rt_mutex_adjust_pi`，不是历史那个 `+0x1b0`

之前用 20 字节字节序列在 vmlinux 里搜到 588 个候选，无法定位。本轮改用符号表定界：

```
$ llvm-nm -n fw/vmlinux.elf | grep -E '^ffffffc009739[0-9a-f]{3} '
ffffffc00973965c T rt_mutex_adjust_pi
ffffffc009739974 T console_conditional_schedule      <-- 下一符号，+0x318
```

panic PC `0xffffffc009739794` = `rt_mutex_adjust_pi + 0x138`，**落在函数体内**。
（早先 objdump 把它标成 `kvm_get_kvm` 是因为该区域符号边界失效，`nm` 定界后已纠正。）

## 故障指令与 x8 的来源

```
+0x138: add   x8, x19, #0x38      <-- x8 = lock + 0x38
+0x1e8: ...   b    -> +0x224
+0x224: bti   j
        prfm  pstl1strm, [x8]
        ldxr  w9, [x8]
        add   w10, w9, #1
+0x138: stxr  w11, w10, [x8]      <-- 故障指令（32 位 store-exclusive）
        cbnz  w11, -> retry
        cbnz  w9,  -> exit        <-- atomic_inc_not_zero 语义：旧值非 0 则退出
```

寄存器来源（同函数内，均已核对）：

| 寄存器 | 来源 | 含义 |
|---|---|---|
| `x19` | `mov x19, x0`（prologue +0x28） | 参数，`task_struct *` —— **推断，待验证** |
| `x20` | `add x20, x0, #0x884` | `&task->pi_lock`（`raw_spin_lock` 的 `casa` 在此）—— 推断 |
| `x21` | `ldr x21, [x19, #0x8b0]` | `task->pi_blocked_on` → `rt_mutex_waiter *` —— 推断 |
| `x8` | `add x8, x19, #0x38` | `task + 0x38`，被当作**可写**的原子计数 —— 推断 |

`x8` 走的是 `ldxr/add #1/stxr` 且 `cbnz w9` 时退出，即 **`atomic_inc_not_zero()`**；
配合 `x8 = task + 0x38`，最可能是 `refcount_t usage`（`task_struct` 的首 个字段区），
也就是 `get_task_struct()`。

> **推断依据与待验证说明（本轮按要求不再展开）**：
> 依据是同函数内三处偏移的形态自洽 —— `+0x7c` 与常量 `120`（`MAX_RT_PRIO`）做 `csel`
> 比较（`task->prio` 语义），`+0x358` 与 `waiter+0x48` 比较（deadline 语义），
> `+0x8b0` 取出后再读 `+0x44`（与 stamp 里 `W0_OFF + 0x44` 的 `prio` 位置一致）。
> 三者都指向 `x19` 是 `task_struct *` 而非 `struct rt_mutex *`。
> **待验证**：未对照 5.15 `include/linux/sched.h` 的实际 `task_struct` 布局逐项核对，
> 也未拿到 oops 的寄存器组（`adb bugreport` 的 `LAST KMSG` 段未包含）。

`+0x20c` 处 `cbz w1` / `bl queued_spin_lock_slowpath` 与 `+0x218` 的 `ldr x21,[x19,#0x8b0]`
证实 `pi_lock` 已成功获取 ⇒ **内核确实进入了 PI boost walk，并把这个 `task` 当成活的被 boost 对象**。

## 关键推论：task 落在只读的 vmap 区

```
fault = 0xffffffeaeb909110
task  = fault - 0x38 = 0xffffffeaeb9090d8
```

对照 `src/core/kernel/target_constants.hpp`：

| 常量 | 值 |
|---|---|
| `kDirectMapBase/End` | `0xffffff8000000000` / `0xffffff9000000000` |
| `kVmemmapStart` | `0xfffffffe00000000` |

`0xffffffea…` 落在 direct map **之上**、vmemmap **之下** ⇒ vmalloc / vmap 动态映射区。
这一区未写时是 `PROT_READ`，与 `WnR = 1` + `level 3 permission fault` 完全一致。

而我们的 payload 载体（`kLockOffset = 0x0e80` 处的 fake lock、`kFakeTaskOffset = 0x1280`
处的 fake task）在 skbuf 页上，位于 direct map `0xffffff80…`（`rn-u3.log` 实测
`mm_struct leaked=0xffffff8062579c00`、喷页 `0xffffff801c008000`，都在 direct map 内）。

⇒ **被 PI boost walk 消费的 task 指针不是我们 stamp 的那个 fake task。**
内核手上是一个 vmap 地址，这个值只能来自 stamp 字节被当作指针解引用
（`util.cpp:373` 的 `put64(p, W0_OFF + 0x30, waiter_task)` 写的是 `slide_init_task()`，
若这一路径被错误解释就会产出非 direct-map 的值）。

## 与历史失败的区分

| 样本 | 崩溃点 | 含义 |
|---|---|---|
| 历史 `+0x1b0` | `waiter->lock == NULL` | 盖章线程被抢占改写，内核栈上悬垂 |
| 历史 soft lockup 1866 s | 二次 walk 已消费的锁 | 破坏性 walk 重复 |
| **rn-u3（本轮）** | `rt_mutex_adjust_pi+0x138`，`stxr` 到**只读 vmap 页** | PI walk **确实发生**，但 `task` 指针指向不可写的动态映射 |

这是第一次拿到"**PI walk 真的跑了**"的正面证据：此前 rn-u2 / rn-up2 止于 `heap spray done`、
从未进入 route，本轮已经走到了 PI boost 路径并在其中崩溃。

## 待验证（本轮按用户指示不再展开推导）

1. `x19` 的真实类型。推断 `task_struct *`，依据见上表下的说明。
   **待验证**：未对照 5.15 `include/linux/sched.h` 逐字段核对。
2. `task + 0x38` 的字段名。推断 `refcount_t usage`（被 `atomic_inc_not_zero` 处理
   ⇒ 引用计数语义 ⇒ `get_task_struct()`）。**待验证**。
3. `0xffffffeaeb9090d8` 这个 vmap 地址由谁产生。是
   (a) stamp 字节被当作指针解引用（`W0_OFF + 0x30` 处的 `waiter_task`），还是
   (b) 内核自己在 walk 中把某个 vmap 对象当作 task。
   **待验证**：需要 oops 的完整寄存器组（`x19/x21/x23` 的值）才能区分，
   而 `adb bugreport` 的 `LAST KMSG` 段未包含该段。**获取方式**：下次崩后立刻
   `adb shell cat /proc/sys/kernel/kptr_restrict` 确认，或改用能带出
   `panic_on_oops` 完整打印的路径。
4. `task + 0x884 = pi_lock` 的布局确认。**待验证**。

## 下一步（单变量）

按 1 负可继续的验收口径，第二发只改一件事：**让被 walk 消费的 `task` 落在一个内核可写的
vmap 对象上，而不是只读页**。这是本轮唯一被证据直接指出的可改点。

具体做法：在 stamp 里把 `W0_OFF + 0x30`（`waiter_task`）从 `slide_init_task()`
换成一个已确认**可写**的内核 vmap 地址（例如一个已知的 `mm_struct` 或 slab 对象），
其余全部不动，以便把「task 指针来源」这一个变量单独隔离出来。