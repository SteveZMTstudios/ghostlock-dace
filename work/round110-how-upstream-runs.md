# round110 — 上游是怎么跑起来的（以及与我们的差异清单）

日期：2026-10-03 17:14–17:25。来源：`work/upstream/repo/ghostlock-app-main/`（`src/core/`，C++）。

## 1. 上游本身就是一个 app

`src/core/main.cpp` 的入口只有两个模式：

```
--ghostlock-app-call              ← ★ 由 app 调用，profile 从 stdin 以 .glk1 帧传入
--load-prebuilt-profile <bin>     ← 预编译 profile
```

`profile_entry::read_glk1_frame_stdin()` / `read_glk1_file()` 把 profile 解成一个 `profile::kernel_offsets` +
`component_ids`。**也就是说：上游 = app 外壳 + C++ core，一切设备相关的常量（偏移、路由、布局）都由 profile 供给。**
它的 `docs/kernel_profiles/` 里有 `PROFILE_SCHEMA.md`、`SUPPORTED_DEVICES.md`、`defaults.md`、`templates/`。

⇒ **上游不是"一套硬编码"，而是"一套引擎 + 每机型一份 profile"。** 我们端口是把这些散在 `target.h` /
`runtime_struct_offsets.h` 里 + 运行时猜，缺了 profile 这层纪律。

## 2. 路由（middleware tactic）是**数据选出来的**

`route/route_policy.hpp` / `component_catalog.hpp` 定义三种 tactic：

| RouteKind | 实现文件 | 说明 |
|---|---|---|
| `TcpZerocopy` | `tcp_zerocopy_route.cpp` | TCP zerocopy 路径 |
| `SelectStack` | `select_stack_route.cpp` | `select()` 栈上结构 |
| **`MulticastWaiter`** | **`multicast_waiter_route.cpp`** | 我们端口只实现了这一条 |

`route_policy.hpp:240` 有 `profile.fallback_route()` —— **Auto 选择 + 每机型 fallback**。
我们端口没有这套选择，直接写死走 mcast。

## 3. 竞态：`PiRace` 三线程

`race/pi_race.cpp`：`waiter` / `owner` / `consumer` 三个线程（`start_threads` 按 consumer→owner→waiter 顺序起），
`wait_futex` / `target_futex` / `chain_futex` 三个 futex 词，计数器 `consumer_calls` / `consumer_success`；
`outcome_with_counters()` 明确规定：**`ROUTE_OK` 但 `calls==0 || success==0` ⇒ 降级为 `ROUTE_RETRYABLE`**。
（我们端口对应的就是 `main.c` 的 `consumer_thread` + `sched_setattr` 那一套。）

## 4. payload / waiter 的**真实形状**（`memory/payload_builder.cpp`）

两块要分开：

**(a) `encode_compact_waiter()`（写进 payload 的 32 字节紧凑 waiter）**

```cpp
if (layout.right) {                       // preserve-child（W1/W2 用）
    waiter+0x18 = layout.right;  waiter+0x20 = 0;  waiter+0x28 = request.target;
} else {
    waiter+0x18 = layout.parent;             // parent = target - 8
    waiter+0x20 = layout.right;  waiter+0x28 = layout.left;
}
```
三元**一律在 `waiter+0x18/0x20/0x28`**（即 `pi_tree_entry`），而且缓冲是**零初始化**的
（`std::array<unsigned char, kCompactWaiterBytes> current{}`）。

**(b) `multicast_waiter_stamp` 的栈上形状** —— 我们端口的 `fops.c:540-548` 已经把它抄下来写在注释里：

```
waiter+0x00 = (target - 8) & ~3     ; RED，逼 rb_erase_cached 直落 __rb_change_child()
waiter+0x08 = value                 ; 被挂进去的 child
waiter+0x10..0x2f = 0               ; ★★★ 上游【特意留零的 24 字节】
waiter+0x30 = fake_task
waiter+0x38 = fake_lock
```

并且注释明确写了：

> **The crafted rb_node is NOT in the stamp: it lives in the payload page
> （`payload_builder` writes `{pc=value,right=0,left=target}` there），
> and the walk reaches it through `lock->waiters.rb_leftmost`, which is also page content.
> Writing a triple here instead clobbers 24 bytes upstream deliberately leaves zero.**

## 5. 与我们的差异（这是问题所在）

| 维度 | 上游 | 我们端口 |
|---|---|---|
| 设备常量 | 每机型一份 `.glk1` profile | 散在 `target.h`/`runtime_struct_offsets.h` + 运行时解析 |
| 路由 | 三种 + profile 选 + fallback | 只有 mcast，写死 |
| waiter 节点位置 | **在 payload page 里**（`{pc=value,right=0,left=target}`），通过 `lock->waiters.rb_leftmost` 到达 | 默认把三元写进 **stamp**（`GHOSTLOCK_MCAST_STAMP=port`），`=upstream` 才走上游变体 |
| stamp `+0x10..0x2f` | **恒为 0** | 默认（tri=0, shape A）也保持 0；但 **shape B 会写 `+0x10 = target`** ⇒ 直接违反 round76 的生存条件 |
| W1 奇偶守卫 | `payload_write_layout_accepts_page()`（`payload_builder.cpp:99-103`） | `GHOSTLOCK_INIT_PARITY`（我们曾写错，坏过蓝牙） |

**两条立刻可用的结论：**

1. **`GHOSTLOCK_MCAST_SHAPE=b` 不要跑**：它会把 `+0x10` 写成 `target`（非零），**从设计上就违反**
   round76 的生存条件 `*(x27+0x10)==0`。我上一轮把它列为"下一个单变量"，**现在撤回**——那是错的。
2. **`GHOSTLOCK_MCAST_STAMP=upstream`** 是端口里现成的、**从未跑过**的开关：
   它让 stamp 只写 `task/lock` 两个词（`stamp+8 = AF_UNSPEC`），把节点交回 payload page
   —— 也就是**上游的真实做法**。注释说它"kept for A/B, NOT for use"，但那条判断是 9 月底在本机
   page 布局下得出的，而我们现在已知默认路径会在 walk 里读到 `+0x10 ≠ 0`。**这才是下一个该跑的变量。**

## 6. 对当前崩点的重述（修正后）

round76 的生存条件 `*(x27+0x10)==0` 现在有了上游侧的对应物：**上游保证那 24 字节是 0 的唯一原因，是它
根本不往那里写节点**（节点在 page 里，stamp 里只放 task/lock）。我们端口默认往 stamp 里写节点三元 ——
这恰好覆盖/嫁接了上游留零的区域。**所以下一步不是调 `tri`，而是把节点搬回 page（`MCAST_STAMP=upstream`）
或确认 page 里那个节点的 `+0x10` 是 0。**
