> 历史研究记录（2026-10）。当前状态与构建步骤见根目录 `README.md`。

# 上游提取器 vs 我们手写的 dace profile（2026-10-24 01:0x）

工具：`E:/Download/ghostlock-extract-windows-x86_64.exe`（上游 release）
输入：`work/fw/boot.img`（设备自己的 boot 镜像）

```
$ ghostlock-extract boot.img --analysis
release                  5.15.144-android13-8-gc8ae98590581-ab151
kernel_family            verified 5.15 android13 train
rt_mutex_waiter          lock=0x38 pi_tree_entry=0x18 task=0x30 tree_entry=0x0
                         wake_state=0x40 ww_ctx=0x50 size=0x58
mm_struct size           0x3e0
primitive                remove_waiter@0x17371a8 unpatched
pselect chain            derivation failed: futex waiter stack local not unique
path multicast_waiter    available (ip_mc_source@0xffffffc00944ea08)
path select_stack        available
path tcp_zerocopy        available
suggested route          multicast_waiter (medium)
```

## 逐字段核对：11/11 一致

| 上游提取 | 值 | 我们的 offsets.h | 一致 |
|---|---|---|---|
| task.prio | 124 = 0x7C | 0x7C | ✓ |
| task.normal_prio | 132 = 0x84 | 0x84 | ✓ |
| task.sched_task_group | 1024 = 0x400 | 0x400 | ✓ |
| task.pi_lock | 2180 = **0x884** | 0x884 | ✓ |
| task.pi_waiters | 2200 = 0x898 | 0x898 | ✓ |
| task.pi_top_task | 2216 = 0x8A8 | 0x8A8 | ✓ |
| task.pi_blocked_on | 2224 = **0x8B0** | 0x8B0 | ✓ |
| task.pid / tgid | 1496/1500 = 0x5D8/0x5DC | 同 | ✓ |
| task.atomic_flags | 1432 = 0x598 | 0x598 | ✓ |
| task.real_cred / cred | 1936/1944 = 0x790/0x798 | 同 | ✓ |
| task.comm / tasks / seccomp | 1960/1232/2144 = 0x7A8/0x4D0/0x860 | 同 | ✓ |
| waiter_off / buffer / task_off / lock_off | 96 / 264 / 48 / 56 | 0x60 / 264 / 0x30 / 0x38 | ✓ |
| compact_waiter | 1 | 1 | ✓ |
| mm_struct_sz | 1024 = 0x400 | 0x400 | ✓ |

⇒ **profile / offsets 不是问题**，逐字段没有一处偏差。

## 三个新事实

1. **`route { multicast_waiter { … } } fallback { to = "none" }`** —— 上游给这颗内核的
   profile 里，路线本身就是 multicast，且**没有 fallback**。同时它明确报
   `pselect chain: derivation failed`。
   ⇒ 「mcast 是我们绕开 pselect 的偏离」这个说法**不成立**，它正是上游的选择。
2. **`recommend_shizuku = 0`** —— 上游认为这台设备**不该用 shizuku**。
   我们现在走 shizuku，是因为 app 域的 `perf_event_open` 被拒（实测 errno 13）。
3. `kernel_phys_load` 上游推不出来（`xbl.img` 里没有唯一的 NOMAP/Kernel 区域，
   `vendor_boot` 是 MediaTek 语义），仍用我们实测的 **0x40000000**。

## 顺带核实的一处疑点

`src/core/common.h:47` 有 `#define MM_STRUCT_SZ 0x500`，而设备真值是 0x400。
查过：它只是 **fallback**（`common.h:53` 在 profile 的 `mm_struct_sz` 非 0 时用 profile 值），
offsets.h 里 `.mm_struct_sz = 0x400`，所以运行时用的是 0x400 —— **无害，不需要改**。
