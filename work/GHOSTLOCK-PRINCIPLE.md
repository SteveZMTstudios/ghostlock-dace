# GhostLock / CVE-2026-43499 原理与逻辑（以 `origin/main @7114dca` 为准）

> 依据：`main.cpp:2`（`GhostLock — CVE-2026-43499 futex PI UAF exploit`）、
> `session/backend/cve_2026_43499_backend.cpp`、`race/threads.cpp`、`route/multicast_waiter_route.cpp`、
> `memory/payload_builder.{h,cpp}`、`memory/heap_context.h`、`session/victim_process.cpp`、
> `support/util.cpp:703-748`。凡标注「未逐行展开」的地方我没读到，不当结论用。

## 1. 一句话

**利用 futex PI（`FUTEX_LOCK_PI` / `FUTEX_WAIT_REQUEUE_PI` / `FUTEX_CMP_REQUEUE_PI`）里的竞态，
让内核在一条已经不被正确拥有的 PI 等待链上继续遍历（walk）；把"内核仍会解引用的那个节点"
所在的内存页用我们自己的数据回收，于是内核执行这棵树的一次 `rb_erase()` 时，
就替我们完成一次 `*(target) := value`。**

`main.cpp:4` 的上游自述把整条链写成四段：

```
W1: SELinux permissive -> W2: cred = init_cred -> W3: seccomp bypass -> 独立 root shell
```

## 2. 威胁模型与竞态（`race/threads.cpp`）

一次写入由**三根线程** + **两个 futex**（`wait_futex` / `target_futex`）组成：

| 线程 | 做什么 | 代码 |
|---|---|---|
| **owner** | 先 `FUTEX_LOCK_PI(target_futex)`（成为目标锁的属主），再去 `FUTEX_LOCK_PI(chain_futex)` 把自己挂进 chain | `threads.cpp:75-96` |
| **waiter** | 先 `FUTEX_LOCK_PI(chain_futex)`（被 owner 挡住 → 成为 chain 的等待者），然后 `FUTEX_WAIT_REQUEUE_PI(wait_futex, timeout, target_futex)`：等一个"把我从 wait_futex 搬去 target_futex"的 requeue | `threads.cpp:18-73` |
| **consumer** | 在另一个核上按 `consumer_go` 信号发起 requeue，并统计 `consumer_calls` / `consumer_success` | `threads.cpp:98+` |

* 判断一次 route 是否算"赢了"的判据是**计数**：`outcome_with_counters()` —— "Ok 但没有 consumer 调用/成功"不算赢（`pi_race.h:55-58`）。
* requeue 走的是 PI 路径：内核要把 waiter 的 `rt_mutex_waiter` 从 wait_futex 摘下来、重新插到
  target_futex 的 PI 等待链上（`pi_tree` / plist）——**这一步就是对那棵树做 `rb_erase()` + 重新插入**，
  也就是我们的写入时机。
* 竞态窗口的存在意味着：内核在做这棵树的操作时，**该节点所在的对象可能已经被释放**——
  这正是 CVE-2026-43499 的 UAF。上游把这条路的收尾写成"必须把幽灵摘干净"：
  > `remove_waiter()` left this thread's `pi_blocked_on` pointing at the reclaimed stack waiter.
  > Force one final slow-path removal while the stack frame is still alive … Without this,
  > thread exit leaves a walkable dangling ghost and the next mm_struct spray can panic the kernel.
  （`threads.cpp:56-67`）
  所以：**route 分 clean / disarmed 两个状态**，`kernel_disarmed` 表示内核侧已无悬挂引用。

## 3. 原语：一次 `rb_erase()` 怎么变成 `*(target) := value`

上游把公式直接写在编排里（`cve_2026_43499_backend.cpp:480-482`）：

```
Both transports write *(target) := value through the erase left-only relink:
waiter words are {pc = value, right = 0, left = target} and the node is RED
so no color fixup runs.  leaf=1 is the value=0 payload.
```

伪造节点就是一个 `rb_node` 的三元组 `{__rb_parent_color, rb_right, rb_left}`：

* `right = 0` ⇒ 走 `rb_erase()` 的**只有左孩子**分支（不需要后继替换）；
* `pc = value` ⇒ 内核从这个字段推出"父节点"；
* `left = target` ⇒ 被 relink 的那个孩子就是目标地址；
* 节点置**红** ⇒ 不触发 `____rb_erase_color()` 的再平衡（否则会额外写别的字段，不可控）。

载荷编码只有 0x30 字节（`kCompactWaiterBytes`，`payload_builder.h:50`），写到对象内的固定偏移：

```cpp
// payload_builder.cpp:35-47
if (layout.right) {            // 有 right：以 value 当“父”走另一臂
    store64(waiter, 0x18, layout.right);
    store64(waiter, 0x20, 0);
    store64(waiter, 0x28, request.target);
}
// 否则：{pc, right, left} 三字全部显式给出
```

值/目标由 `WriteMode` 决定（`payload_builder.cpp:56-76`）：

| 模式 | `right`（＝要写进去的值） | 效果 |
|---|---|---|
| `Zero`（W1） | `page_base + 0x100`（**我们那页的地址**） | `*(selinux_state.enforcing) = page+0x100`；页 16 KB 对齐 ⇒ 低字节 0x00 ⇒ **enforcing 被写成 0**（关掉 SELinux） |
| `Credential`（W2） | `init_cred_alias`（`init_cred` 的 direct-map 别名） | `*(child_task + task_cred_off()) = &init_cred` ⇒ 该进程 uid=0 |
| `leaf=1` | 值恒为 0 | 写 0 的载荷（`left` 布局也不同） |

`parent = request->target - 8` 是这一族的通用约定（`payload_builder.cpp:74`）。

## 4. 页从哪来：spray / leak / reclaim（`memory/heap_context.h` + 端口 `util.c`）

* 写入不是"直接写内核地址"，而是**先让一页内核内存变成我们的内容**，再让 PI walk 落到那一页上。
* `HeapContext` 持有：四个 mm 整形集合（`prepare/spray/pre/post`：子进程 + memfd 数组）、
  `skb_buffer`、`leak_child/leak_memfd`，以及三个 `PayloadPage`（`current / prebuilt / quarantine`）。
  页的释放是**显式**的（结构体故意没有析构函数：`heap_context.h:54-59`）——因为 fd 可能还被内核引用。
* 占位与回收用的是 **order-2（16 KB）slab 页**与 **AF_UNIX skb frag（GFP_KERNEL，MIGRATE_UNMOVABLE）**：
  先把 1040 个 frag block 占住，再在窗口内释放并在其中回收出目标页；`mm_struct leaked=… slab_base=…`
  就是"我们拿到的那一页"。
* **为什么"页"和"抖动"会决定成败**（端口 `util.c` 里那段 MOVABLE reclaim 注释讲得最细）：
  frag 是 UNMOVABLE，而目标页所在 pageblock 可能是 **MOVABLE**；`__rmqueue` 在 UNMOVABLE 列表
  没耗尽前不会去 MOVABLE 取页 ⇒ 出现"几何完美、target slab 被丢弃、第一次 walk 读到陈旧 mm_struct"
  的失败签名。所以：**空闲页池决定能不能把页拿到手；分配抖动决定这页在我们用它之前会不会被别人拿走。**
* 判据：**第一次 walk 只有在 `[node+0x10]` 是我们写的内容时才安全返回**，否则按陈旧指针解引用 → panic。

## 5. 三个阶段各自为什么存在

| 阶段 | 为什么必须做 | 代价 / 副作用 |
|---|---|---|
| **W1** 关 SELinux | enforcing 会拦住后面阶段的系统调用与写；而且 shell 域在 enforcing 下连 `enforce` 都读不了（`backend:388`） | 那 8 字节落在 `selinux_state` 的**相邻字段**上（`checkreqprot`、`initialized`、`policycap`），必须保证 byte2 为**奇数**（bit0 判据），收尾要重载策略修回 |
| **W2** cred = init_cred | 需要一个**我们可控的进程**变 root：victim 子进程（`prctl(PR_SET_NAME,"ghostleaf_…")`，`victim_process.cpp:33`） | 目标地址靠 `perf_find_task()` 泄漏其 `task_struct`，且**要求两次采样一致**才算真泄漏（`victim_process.cpp:36-46`） |
| **W3** 清 seccomp | root shell 必须在没有 seccomp 过滤器的环境里跑（模块加载等会被 filter 拦） | 清 `TIF_SECCOMP` + `seccomp.mode`；上游还有 `W3-0: leaf dir` 探针判断 leaf 方向（`backend:240+`）。adb/shell 流程常无过滤器 ⇒ 跳过 |

拿 root 之后：上游用 **KernelSU `ksud late-load`** 加载模块，**由模块的 `kernelsu_init` 自己 re-enforce**，
并轮询 `/proc/modules` + enforce（`attack/ops.cpp:306-410`）。

## 6. 日志 ↔ 机制对照（读日志时的翻译表）

| 日志 | 机制含义 |
|---|---|
| `[spray] geometry … order-2 pool: held 1040 frag blocks` | 占位规模（order-2 页 + frag 数） |
| `[spray] mm_struct leaked=… slab_base=…` | 我们回收到的目标页 |
| `payload waiter@… value=… target=…` | 伪造节点落在哪、要写的值/目标 |
| `tree_entry = {pc,right,left}` / `pi_tree = {…}` | 两个会被内核遍历的 rb_node 字段的实际取值 |
| `mcast route won seq=1` | walk 按预期路径走完并落地（route 赢） |
| `[ckpt] enforce=0 -- write LANDED` | W1 用"enforce 读回 0"作为写入确实发生的见证 |
| `first walk reading a stale mm_struct` / `Oops: Fatal exception` | 页没拿到手/被偷 ⇒ 崩 |

## 7. 上游 vs 我们端口（这次对照才发现的关键差异）

| | 上游 `origin/main@7114dca` | 我们的 dace 端口 |
|---|---|---|
| W2 | **一次** credential 写：`"W2: cred", child_task + task_cred_off(), 2`，布局里启用 `credential_fops` + `needs_credential_copy`（`payload_builder.cpp:70-73`；**未逐行展开**） | 写 cred **之后再加第二发** `real_cred`（日志 `same page, no respray`），并要求"cred pair 闭合"才提交 |
| `second write` 这个概念 | **不存在**（`git grep "second write" origin/main` = 空） | 端口自己加的 |
| 偏移 | 运行时从内核 profile 读（`kernel/runtime_struct_offsets.h:152` 的 `task_real_cred_off()`） | 编译期 `target.h` / `kernels/offsets.h` |
| 路由 | select-stack / tcp-zerocopy / multicast 三选一（含 fallback） | 主要 multicast |
| 收尾 | KernelSU 模块 init re-enforce | MagiskSU handoff + 脚本内 reload/restorecon |

**结论**：现在卡住的"第三发"（`second write routed=0`）**是端口自己的设计**，
上游的形态是"一次 credential 写 + 布局里的 credential 处理"。
要解决它，应当把上游 `payload_write_layout()` 的 credential 分支读通并照搬，
而不是在端口上继续给"第二发"打补丁。
