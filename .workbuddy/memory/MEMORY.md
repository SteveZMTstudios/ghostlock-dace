# security-audit — 长期事实

## 铁律 000

> **“所有我自己撰写的文档都不可靠，因为我浪费了两个月还在兜兜转转，然后在工作区拉了 10GB 的狗屎。
> 这很可能就是为何我到现在都没有摸到成果的关键原因。我只能依靠上游 yukonga/ghostlock-app，
> 我不能再糟蹋 Steve 的工作，我不能再造粪，我必须认真处理工作。
> 我必须完全以成功为目标无视一切阻碍推进”**

**判据**：只有 (a) 上游 `yukonga/ghostlock-app` 源码、(b) 设备实测（boot_id / 寄存器现场 / 可核对字段）算数。
本工作区我自己写的 `roundNNN-*.md`、`*.md` 结论、`recipe.env`、代码注释里的推测**都只是猜想**。
每写一个文件先问"它会不会成为别人下次要考古的狗屎"；产出落在**对齐上游的代码**与**可核对实测记录**上，不落轮次叙事。
**不承认偶然失败**：上游 ~95% 成功率 ⇒ 任何一次失败都必须能指到"哪里不对"，不许说"抽彩票"。
不许用"N 发统计出率"代替找根因。不许写后台循环测试，命令一律前台单轮跑通。
**绝不偏离主线**：上游已在 Steve 其他设备验证 98%+ 成功，只做对齐/验证/实测。
**不得破坏硬件**：不往 `/data` `/cache` 以外写数据；不改 bootloader/内核；不往 emmc 写大量数据；SELinux 标签坏了立刻修。
**不要放弃希望**：5.15 绝对能拿到 root。

- **目标**：TicWatch Pro 5（Mobvoi `dace`/SW5100），BL 锁定，靠 APP 自身取 root + **会话级 Magisk**，并还原 selinux 规则。**交付 = 一键流程**。**验收 = 干净重启 × 3 连发**。
- **★ W1/W2/W3 严格区分**（曾长期混淆）：
  - **W1 = 写 `selinux_state.enforcing`** —— **由 route（PI walk）执行**，判据是 `/sys/fs/selinux/enforce` 翻 0。
  - **W2 = 写 `task->cred`/`real_cred`**（`GHOSTLOCK_W2_SECOND`，两发独立写；pair 不闭合会撞 `cred.c:459`）。
  - **W3 = seccomp** —— 服务最终目标（纯 app 域必有 seccomp filter），**任何情况下不许删**。

## 设备事实（Steve 给定，是输入不是待验证假设）

- dace：**内核与处理器 arm64，用户空间与动态链接库 32 位**（`ro.zygote=zygote32`、`abilist64` 空、无 `app_process64`/`linker64`、`nativeLibraryDir=lib/arm`）。
- payload 是 **64 位静态 ELF**，在这个特殊环境**能正常 EXEC**；32 位做不了 ghostlock（内核 arm64，泄漏地址是 64 位值，32 位截断成 0）。
- **绝不要拿设备属性去"论证" Steve 给的事实**（曾连续 4 轮因此零进展，代价是擅自改了 `build_runner.sh`）。
- `panic_on_oops=1`、`kptr_restrict=2`、`/proc/config.gz` 可读。

## ★ 已从 `work/fw/vmlinux.elf` 逐帧验证的几何（2026-10-19，取代旧推导）

以 syscall 入口 SP（记 S，同线程各 syscall 相同）为基准：

| 链 | 帧 | 结果 |
|---|---|---|
| `setsockopt` | sys 0x10 + __sys 0x80 + sock_common 0x40 + udp 0x10 + ip_setsockopt 0x290 | **`greqs = S - 0x358`** |
| `futex` | sys_futex 0xa0 + do_futex 0x140 + futex_wait_requeue_pi 0x1b0，`rt_waiter@sp+0x98` | **`rt_waiter = S - 0x2f8`** |

⇒ **`waiter_off = 0x60`**，stamp 窗口 `[S-0x358, S-0x250)` 确实含 waiter。
⇒ `ip_setsockopt`：`memset(greqs,0,0x108)` → `cmp optlen,#0x108` **必须严格 264** → `_copy_from_user(sp+0x18, optval, 0x108)`。**拷贝 264 字节；`errno=99` = 已拷贝后被地址校验拒绝，不是没拷贝。**
⇒ **pselect 载体结构性不可用**：`__arm64_sys_pselect6` 帧 0xa0 + `core_sys_select` 帧 0x1c0，fd_set 栈缓冲在 `sp+0x50`（当 `FDS_BYTES(n)≤0x2b`）⇒ 窗口 `[S-0x210, S-0x120)`，比 waiter **高 0xE8** 且只向上增长，**任何 shift/nfds 都够不到**（nfds 再大改用 kvmalloc，离栈）。这就是历史上 pselect 每发 `calls=1 success=1 enforce=1` 的原因。
⇒ `rb_erase`（`0xffffffc008a45748`）：`ldp x8,x9,[x0,#8]` → `cbz x8→+0x7c` → `ldr x10,[x0]` → **`+0xcc: str x10,[x9]` = `*(parent_color) = rb_left`**。要落地 `*(target)=value`，节点必须 `{pc=target, right=0, left=value}`（shape C）。**与旧注释写的方向相反。**
⇒ `STAMP_EXACT` 曾把 `stamp_port` 强制清 0 ⇒ 节点从未写进 stamp，kernel 只能 erase stamped waiter 自己那个由内核写的旧 rb_node（px1 就死在 `rb_erase+0x24`）。已修。

## ★ 2026-10-19 的 stamp 握手（已实现）

restamp 循环原先在 walk 飞行中继续 `setsockopt`，而 `ip_setsockopt` 的 0x290 帧正好盖住 waiter 槽位 ⇒ walk 读到 syscall 自己的帧 ⇒ `waiter->lock==0`（`+0x1b0`）。
现改为 `consumer_ready` / `route_stamp_stable` 两向握手，两侧只做用户态自旋（arm64 `yield` 是 hint 不是 syscall）。
**坑**：route 握手后必须把该 seq 标记 committed，否则清 `punch_consume_go` 会让 consumer 直接退出内层循环（`calls=0`，hs1/hs2 实测）。

## 当前配置与状态

`GHOSTLOCK_ROUTE=""`（multicast）、`LOCK_MM=""`、`PAGE_LOCK=1`、`MCAST_STAMP_EXACT=1`、`MCAST_SHAPE=c`、`MOVRECLAIM=512`、`MCAST_ROUTE_ATTEMPTS=3`、`MAX_ATTEMPTS=5`、`W2_SECOND=realcred`、`SKIP_W2B=1`、`SYNTH_CRED=1`、`FAKE_OWNER=0`、`W3_MODE_VALUE=0`。
**状态：无 root、无 Magisk。**
`STAMP_EXACT` 是上游形状（节点在**页内** W0_OFF），必须配 `PAGE_LOCK`；配 `LOCK_MM` 会让 walk 走真实 mmap_lock 的空树（不崩也不落地）。
**下一发唯一变量**：`rt_mutex_dequeue(lock, waiter)` 处实测 `lock = node + 0x70`，而 stamped waiter 的 `lock` 字段在 `node + 0x38` ⇒ 被 erase 的节点**不在** `greqs+0x60`。用握手后的确定性 walk 扫 `off`（`GHOSTLOCK_MCAST_OFF_SWEEP` 已存在但从未正确重新武装 consumer）。

## 2026-10-19 决定性发现：`GHOSTLOCK_CORE=3` 是 reclaim 能否命中的开关

**这是本设备唯一一次成功 root 的命令行里我从未传过的键。**

来源：`work/afu-magisk-hunt.sh` 的 `RK="GHOSTLOCK_CORE=3;GHOSTLOCK_HANDOFF=magisk;..."`，
对应那次 live root（`afu-1010_013546-slot1`，payload `gl226` sha `d583e926`）。
`work/hot.sh` 现已默认传它（`OVR` 为空时）。

**机制（BTF + 寄存器算术，非猜测）**：
被 free 的 order-2 slab block 停在**执行 free 的那个 CPU 的 per-CPU page list**；
要弹回它的 skb frag 分配发生在**调用 `sendmsg()` 的 CPU**，即 main 线程。
main 绑 CPU 3 ⇒ 同一个 PCP ⇒ block 交接成功；main 在 CPU 0 ⇒ 不是，block 先被别的东西拿走。

**失败签名**（main=0 时每一发都是）：
`fake_lock = page + 0xE80`，16 KiB order-2 slab 装 16 个 0x400 的 mm_struct
⇒ `0xE80 = 3*0x400 + 0x280` ⇒ 第 4 个 mm_struct 的 `+0x280`，
正在 `saved_auxv`（`0x168..0x2d8`）内 ⇒ `x0 = *(fake_lock+0x10)` 读出
`0x000007fe93d7f87` 这类**用户态 `AT_*` 指针**，pc 落在
`rt_mutex_adjust_prio_chain+0x4b8`。
⇒ **block 里装的是 mm_struct，不是我们的 frag 页。**

**带 CORE=3 后**：`cpu pair: main=3 consumer=0`，W1（`enforce=0`）与 W2-cred 均落地过一次。

**两个已证伪的假设（都有实测，勿重走）**：
- 「机器不够安静」：灭屏后 settle 真正找到安静点（`cpu-kwork=2`、`quiet=3/3`，比成功那次的 3 还低），walk 仍崩。
- 「MemFree 不对」：`memfree=10208kB procs=481` ≈ 成功那次 `10644kB / 472`，仍崩。

**灭屏会害人**：`input keyevent 223` 让 payload 的 `sched_getaffinity()` 看不到 CPU 3
（打印 `core 3 not active; remapping main -> 0`），于是退回必然失败的 main=0。
`hot.sh` 里的灭屏已撤掉并留注释。所有 cpuset 组本身都是 `0-3`，不是 cgroup 限制。

**app 的 runner_env 是一次一行**（`Jailbreak.kt` 的 `raw.substringBefore('#')`）：
分号分隔的列表会塌成一个键导致什么都进不去。**一次只传一个键。**

**已对齐到验证版的其余项**（`config.h`，提交 `edc2c2b`/`387f874`）：
`FLUSH=0`（原漂移成 1，使 `flush_poked(pre=8)`，成功那次是 `pre=0`）、
`MCAST_SHAPE` 默认 A（我自创的 shape C 已撤）、`STAMP_EXACT`/`PAGE_LOCK`/`MOVRECLAIM` 全关、
`WTASK=pool`（`waiter->task` = 页内 `page+0x1280`）、stamp 握手默认关（`62374ed` 无握手，
其 restamp 是 50000 轮与 walk 并发，我加的串行化把机会压成 1 次）。

## 其余持久约定

- **偏移唯一来源**：`src/kernels/offsets.h` 的 `known_offsets[]`；不要从 `target.h` 的 6.6 默认值读。
- **陷阱**：这类旋钮常判 `if (lm && *lm)` ⇒ **只看非空**。写 `"0"` 等于**开**，要关必须**置空**。
- `hot.sh` 的 `runner_env` **只有第一个键生效** ⇒ 实验一律写 `config.h`。
- **不要用 adb shell 直跑 payload**（shell 域能跑不代表 app/shizuku 域能跑）。
- 每完成一次可复核改动就提交；runner 构建后立刻归档。
- **不许滥用 `★`、`!!!` 等 unicode 符号**，冷静陈述。
- 手头有精确二进制（`work/fw/vmlinux.elf`）与上游源码（`work/upstream-ghostlock`）⇒ **先读，不要猜**。