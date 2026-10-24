# PATCHES — 打给 gl226 还原源码的补丁

`GL226-PROVENANCE/` 是**只读**的，任何改动都不许写进去（它已被 Steve 指定为不可动）。
本目录只放补丁：每条补丁以 `GL226-PROVENANCE/src-gl226-reconstructed/` 为基线，
可用 `patch -p1` 重放，重放结果逐字节可校验。

基线完整性随时可复核：

    cd GL226-PROVENANCE && sha256sum -c SHA256SUMS.txt

## 0001-wake-before-remap.patch

对象：`src/core/main.c`，96 行 diff。
作用：**请求的核只是被 park 时，先唤醒再重采样，四次都失败才允许 remap。**
来源：实测 shot b1（2026-10-20 01:12，**未经改动的 gl226** + 成功那次的配方）：

    [-] core 3 not active; remapping main -> 0
    [*] cpu pair: main=0 consumer=2

`core 3 not active` 这行只有 `g_core_main == 3` 才可达 ⇒ 配方通道确实送达
（配方 8/8，`--es runner_env` 只有 2/9）。CPU 3 当时被 park，
而 gl226 的 `ensure_active_cpus()` 判据是 `na >= 2`，空闲掩码恰好两个核 ⇒ 它
early-out、一次突发都不跑，于是 main 被静默降到 0，配上 consumer=2。
`main=0 + consumer=2` 是实测中从不落地的一对。

`work/probe-affinity` 在 payload 真正的域（uid 2000 / `u:r:shell:s0`）实测：

    t0 initial:     allowed=[0,1] count=2
    t1 after-burst: allowed=[0,1,2,3] count=4

改动把 `ensure_active_cpus()` 里的 250 ms 四线程突发**原样抽出**成
`wake_spin_burst()`，那个函数的行为因此逐字节不变；新代码只多一个调用点。

### 验收（已在改动上跑过）

- 行为指纹 **170/170**，零缺失零多余（对 `STRINGS-behaviour.txt`）
- 13 个自有函数里 **9 个编译尺寸与 gl226 逐字节相同**，且**不含**本补丁改动的
  `init_cpu_config` / `ensure_active_cpus`
- 掩码**只在 payload 进程内自愈**，绝不靠点亮屏幕（Steve 的设备红线）
### 实测（shot c10，2026-10-20 09:31）

    [*] cpu pair: main=3 consumer=0
    [*] prepare_kernel_page ok attempt=1

`remapping main -> 0` 消失，`requested core N parked` 未打印 ⇒ 首次采样 CPU3 就在
掩码里，wake 循环直接 break。**第一次由 payload 自主选到 main=3。**
⇒ 「main 必须是 3」这条已解决，它不是当前的墙。

## 0002-open-the-crash-survivable-log.patch

对象：`src/core/util.c`，34 行 diff。
作用：`GHOSTLOCK_PAYLOAD_LOG` 未设时退回 `/data/local/tmp/.ghostlock_survive.log`，
激活一直空转的崩溃可存活日志。
来源：该 env 从未被设置 ⇒ `g_log_path[0]==0` ⇒ `gl_log_write()` 直接 return，
即机制自诞生起就是死的。pstore / dev/kmsg / dropbox 三条通道全被 SELinux 挡死
（且之前能读 pstore 是因为 enforce=0，而 enforce=0 只在 W1 落地那一瞬成立，
⇒ 「panic 后现场」与「W1 成功」互斥）。payload 在自己域里写的文件是唯一通道。

## 0003-lock-mm-from-leaked-mm-struct.patch

对象：`src/core/util.c`，125 行 diff / 96 行新增。
作用：**把伪造 waiter 的 `lock` 从「页内 `page + LOCK_OFF`」改成
「泄漏的 mm_struct + 0x330」，`task` 改成真实 owner-pool task。**

### 为什么这是唯一的变量（这是本项目目前最重要的一条实测结论）

**c9 的 pstore不是模板 bug：**

    pc : rt_mutex_adjust_prio_chain+0x4b8
    x27: ffffff806c090e80x0 : 0000007fe3108f87

- `SKB_DATA_DELTA = -0xe80`（`common.h:46`）、`LOCK_OFF = 0x0E80`（`target.h:136`）
  ⇒ `payload_base + LOCK_OFF == base`（页对齐）；
- 但 `main.c:815` 设 `page_base = base`后，`util.c:357 select_route_slot()`
  又**重算** `fake_lock = page_base + LOCK_OFF = base + 0xE80`；
- `x27` 的页内偏移正是 **0xE80**，而 `0xE80 = 3*0x400 + 0x280`
  = 16 KiB order-2 slab 里**第 4 个 mm_struct** 的 `saved_auxv` 区（`0x168..0x2d8`）
  ⇒ `x0` 读出的正是 `AT_*` 用户指针。

**⇒ 页模板是对的；错的是那一页没被 reclaim 抢回来。**
这就是 round150 说的「~20% 的墙」，round151/152 已定性为 reclaim miss。

**唯一那次 live root 用的就是这个配置。** `logs/rn-base1-app.log`
（2026-10-13 21:20，`u:r:magisk:s0` 实测到手）里有两行 **gl226 树里根本不存在**
的输出（`grep -c "lock_mm\|LOCK_MM"` = 0，`GHOSTLOCK_LOCK_SRC` 全树零命中）：

    [-] lock override: fake_lock=ffffff8049fb4330 (= leaked mm + 0x330)
    [-] task override: fake_task=ffffff805e310000 fake_task2=... (real pool tasks)

其余可观测项与 gl226 **逐行相同**：`route=multicast`、`mcast_off=96`、
`waiter=base+0x1180`、`value=base+0x100`、`target=ffffff8002d240f8`、
`consumer cpu=2`、`main cpu=0`。⇒ **唯一差异就是锁与 task 的来源。**

实现要点：
- `lock_mm_addr()` 默认 `last_mm_struct + 0x330`（`mm_struct +0x330 core_state`、
  `+0x338 ioctx_lock -> waiters.rb_node`、`+0x340 ioctx_table -> rb_leftmost`、
  `+0x348 owner`），是一个**地址已知、自洽、且不依赖 reclaim** 的 rt_mutex_base。
  `rt_mutex_top_waiter()` 的成功条件是 `*(lock+0x10) == 0`（rb_leftmost），
  泄漏来的 mm 若目标进程没开AIO 就天然满足。
- **slot 1 必须保留页内 `LOCK2_OFF`**：一次 walk 是破坏性的
  （`rt_mutex_dequeue/enqueue` 会重写 `rb_node`/`rb_leftmost`，erase 消费条目），
  两发共用同一把锁会撞 `rtmutex_common.h:118` 的 `BUG_ON(w->lock != lock)`
  （2026-10-15 wq2/wq3 实测）。
- **无条件编译进去，不走 env**：app 的 `runner_env` 一次只吃第一个键
  （`Jailbreak.kt` 的 `raw.substringBefore('#')`），实测送达 2/9。
- **FLUSH 不动**：live root 的 `flush_poked(pre=8)` 是效果计数不是配置，
  gl226 的 `GHOSTLOCK_FLUSH bit0=1` 本就默认开，且 FLUSH=0 可复现 panic
  （2026-10-01 gl101/gl122/gl123）。

### 验收（gl231，2485904 字节）

- 行为指纹 **170/170 零缺失**；唯一 extra 是本补丁的判据串 `GHOSTLOCK_LOCK_SRC`
- 逐函数尺寸 **1727 个逐字节相同**，8 个有差异且全部是三个补丁涉及的函数：
  `select_route_slot +204`(0003)、`ensure_active_cpus +212`(0001)、
  `prepare_kernel_page +192`(0002)、`run_exploit +700`(三者内联)、`main +24`，
  外加已知工具链项 `__futex_wake_ex ±12` 互换、`uid_beacon -140`

### 实测（shot c11，2026-10-20 09:45）：W1 与 W2 都首次落地，但 override 挂错了函数

**好的一面** —— 这是本项目第一次在 payload 路线上看到写真的落地：

    [*] mcast route won seq=1 walk#1 lock=ffffff804209ce80
    [+]   [ckpt] enforce=0 -- write LANDED before the join      <- W1
    [-] W2 mode=2 (2 = value is live init_cred)
    [+]   [ckpt] enforce=0 -- write LANDED before the join      <- W2

`enforce=0` 读自 `/sys/fs/selinux/enforce`，是硬判据。此前每一发都在 walk 里就崩了。

**坏的一面** —— `lock override` 一行都没打：

    grep -c "lock override" rn-c11.log  ->  0
    grep -c "route slot="  rn-c11.log    ->  0
    grep -c "task override" rn-c11.log  ->  4     <- 只有这个生效

**根因（纯调用图，与设备和页模板无关）**：`select_route_slot()` 在本树里
**只有一个调用点**，且是 **slot 1**（`main.c:949`）。**slot 0 从不经过它**——
slot 0 的 `fake_lock` 是 `prepare_skb_payload()`（`util.c:1475`）直接算的
`payload_base + LOCK_OFF`。所以把 override 挂在 `select_route_slot()` 上，
对 slot 0 是**死代码**。

**⇒ 纪律：改任何 override / 旋钮之前，先 `grep -rn "<函数名>" src/core/`
数清调用点，不要凭函数名想当然它在哪条路径上。**

修法（本补丁已改）：override 移到 `prepare_skb_payload()` 里
`fake_lock = payload_base + LOCK_OFF` 那一行；`select_route_slot()` 改为
`if (slot) { ...LOCK2_OFF... }`，只服务 slot 1。

### 记账：一处 0xE80 不自洽（尚未修）

页模板把 lock 写在**页内偏移** `S_LOCK = LOCK_OFF = 0xE80`，
而同一函数里 `payload_base = base + SKB_DATA_DELTA = base - 0xE80`
⇒ `S_LOCKP = payload_base + LOCK_OFF = base`。**同一页内，lock 的字节位置
（+0xE80）与其自称的地址（+0x0）相差 0xE80。**

这与实测吻合：c9/c11 崩溃时 `x27` 恒为 `base + 0xE80` —— 内核确实走到了
`+0xE80`，那正是模板真的写 lock 的地方，而自称的 `base` 从未被用上。

0003 把 slot 0 的锁搬到 mm_struct 后，slot 0 不再触碰页内 lock，此不自洽暂时无害；
**但 slot 1 仍用页内锁，所以这条要记账，不能忘。**
