# 安全审计工作区 — 长期事实（截至 2026-10-07 03:1x）

> **★★★ 2026-10-07 03:53：锁定 bootloader 下已取到 root。** 配置 = `GHOSTLOCK_PRESTEAL=2` +
> **`GHOSTLOCK_W2_SECOND_FRESH=1`** + `PAIRS=48` + `PRESTEAL_PAIRS=40` + `W2_SECOND=`空 + `KEEP_PERMISSIVE=1`
> + `MAX_ATTEMPTS=5`；payload **sha `d42fa491`（2,397,880 B）= `/data/local/tmp/gl218`**。
> 四重见证：归属判据（`gl.out` 首行 boot_id 与本发一致）→ `real_cred store verified: child real_cred uid 2000 -> 0`
> → `W2 witness: beacon lead_uid=0` → `[GLROOT] shell up` + `uid=0(root)` → **`/data/local/tmp/su -c id`
> 以 uid 2000 发起得 `uid=0 context=u:r:magisk:s0`**（file channel，enforcing 下同样可用）。
> 文档 `work/MILESTONE-2026-10-07-root.md`；证据 `work/MILESTONE-2026-10-07-root/` + `work/sweep-2026-10-07_034245/`。
> 残余崩点 `+0x1b0`／`+0x4b8` 未除 ⇒ **复现率约 1/5–1/3 每发**（靠重试拿到；sweep 命中会自动停）。
>
> 目标：TicWatch Pro 5（Mobvoi `dace` / SW5100）**锁定 bootloader** 下取 root，并铺会话级 root 通道。
> exploit：CVE-2026-43499（futex PI UAF），上游 `YuKongA/ghostlock-app`；载体 `work/GhostLockApp`，移植 `work/tools/ghostlock-app`（C，`main.c` ~5900 行 + `util.c`/`fops.c`）。
> **逐日细节见 `.workbuddy/memory/2026-10-0X.md`；被移出的段落原文在 `DETAIL-2026-10-06-full.md`；交接文档 `work/HANDOFF-2026-10-06-why-W1-collapsed.md`；任务记录 `ultragoal/2026-10-06-ghostlock-w2-reliability/`。**

## 硬约束（Steve，反复确认）
- bootloader **保持锁定**；解锁**仅应急**。不写 `persist`。设备必须仍可用。
- 审查/研究：只出意见与判据，先问"该不该做"再问"怎么做"。git 只为**本地快照/回滚**。
- 要他动手的事（输密码、硬重启等）用 **AskUserQuestion 选项卡片**，别用正文打断。
- **没取得实质进展前不要中断会话**；同一轮里尽量把"取证→改动→验证"走完。
- 设备预算：**每会话 30 次 panic 封顶**；用户 2026-10-07 说**本轮重置**（可用 ~60）。

## ★★★★★ 设备存活纪律（最高优先级）
1. **设备必须时刻可用**；每轮失败/重启后先确认 BT 正常（`dumpsys bluetooth_manager` = `state: ON` `crashed 0 times`）再继续。
2. **BL 锁定时，改动除 `/cache` `/data` 以外任何分区 ⇒ 永久变砖**（确定性、不可恢复）。
3. `blockdev --setro` 只是软闸门。真闸门是**代码里根本不存在写 boot/init_boot/vbmeta/dtbo 的路径**。

## ★★★★★ 元规则（Steve）
- **不承认"偶然失败"**：上游 ghostlock 在众多设备上 ~95% ⇒ **任何一次失败都必须能指到"哪里不对"**，或证明设备不吃这套配置。**把失败记成"概率/彩票"是掩盖问题。**
- ⇒ **不要用"N 发统计出率"代替找根因**；**默认假设是"我方实现错了"**。
- ⇒ **率的结论必须先证明仪器可靠**（读错文件会把 3/6 读成 0/6）。**没有可靠仪器就没有率。**
- **先懂机制再实现**；与上游语义不同之处必须**说清为什么**。
- ⇒ **批次间漂移极大** ⇒ **任何"单批次跨时间比较"都不可信；一律交错配对设计（A/B 交替）。**
- 报数前**全量枚举**，不许抽样估算。

## ★★★★★ permissive 是**受支持的正常状态**（Steve 纠正）
- **不要**把 `enforce=0` 当紧急、**不要**为它自动重启（`PERMISSIVE_REBOOT=1` 可开）。
- 真正危险的是 **`selinux_state.initialized` 的 bit0 = 0**（每次 SID 查找失败 ⇒ 新 inode 永久 `u:object_r:unlabeled:s0`，**与 permissive 无关**）⇒ 已用 **parity 闸门**挡住。

## 设备
- 构建 `TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 `user`/release-keys。
- **32 位用户空间 + arm64 内核**：无 `linker64` ⇒ payload 必须 `-static`。
- `MemTotal = 1816976 kB = 1774 MB`（标称 2048 扣 carveout；与 payload `dram=1774 MB` 一致）。
- `mm_struct` SLUB：`slabinfo` = `obj 1024 / objs_per_slab 16 / pages 4(order=2)`；offsets `.mm_struct_sz=0x400 .mm_slab_order=2`；payload 日志 `objs_per_slab=16 slab_order=2` ⇒ **三处一致，几何正确**。（`MM_STRUCT_SZ 0x500` 是从未被用到的兜底。）
- `/proc/pressure/memory` 在 **enforcing 下对 shell 域不可读** ⇒ 影响 settle 判据（见下）。
- `panic_on_warn=0`、`panic_on_oops=1`，**但实测内核 WARN 仍致死**（`Unexpected kernel BRK exception at EL1`）⇒ **"内核告警≈死"**。

## ★★★★★ settle 闸门：**唯一有正向信号的判别量**
- `util.c:681-691` 判据选择是"第一个可读来源胜出"（先 PSI）⇒ **enforcing 下 PSI 被挡，静默退化成 `vmstat-pages/s<=80`**（83 发里 `enforce=0` 的 4 发 100% 用 PSI、`enforce=1` 的 79 发 100% 用 vmstat）。
- 该阈值基本达不到（fire 时实测 10–2780）⇒ 多数是 **cap(20 s) 硬发**。
- 结果：**真的达标**（`at=15000`）⇒ W1 **6/7=86%**；cap 超时硬发 ⇒ 27/57=47%；`val<=80` ⇒ 73% vs `>80` ⇒ 39%。
- 与代码注释一致：*"churn in the free->reclaim window is what takes the block away from us."*

## ★★★★★ 回收机制（失败签名的来源）
`util.c:174 presteal_pool()` + `2440-2630`：① presteal 池持住 **1040 个 order-2 块**；② **一次性释放**它们把 `pcp->count` 推过 `high`，使紧接着那次 free（目标 slab 的 4 页）走 `free_pcppages_bulk()` **进 buddy**；③ reclaim 再 `sendmmsg` 48 对 × 26 frag = **1248 个 order-2 块**（`pairs=48 used=48 queued_frag_pages=1248`），赌其中之一就是目标块；④ 随后 **mcast stamp** 写入伪造 waiter。**frag 没拿到 ⇒ `+0x4b8` + 用户 VA**。
- 最脆处 = **目标块落在哪个 CPU / 哪条 pcp 链表**（PCP 是 per-CPU；`discard_slab` 可能在子进程的 CPU 上）。"A block parked on a **mismatched pcp pindex** is unreachable by any amount of extra allocation."
- `GHOSTLOCK_PAIRS` 加宽**无用**（原话："…which is why widening `SKB_RECLAIM_PAIRS` alone was never going to fix this"）。
- 现成的"目标 slab 是否被释放"见证：`util.c:2453-2466` 的 `[slab] target window … -> "target slab discarded"/"TARGET SLAB NEVER FREED"`，**只在 `GHOSTLOCK_DIAG>=2`** 打印（那次 slabinfo 读本身会扰动 shaping free 的头）。

## ★★★★★ port 自己的"偏离账本"（`util.c:19-92`）+ **D4（已判定成立）**
- **D1 `presteal_pool()`**（`GHOSTLOCK_PRESTEAL=1` 默认）；**D2 `flush_pcp_burst()` pre-close**（`FLUSH=0` 在 BFU 可复现 panic ⇒ **载重**）；**D3 同函数 post-close**（实测恒 `post=0` ⇒ 无效）。
- **D4**（`util.c:2078-2106`）：回收分配 order-2 **UNMOVABLE** frag，而释放的页按**它所在 pageblock 的 migratetype** 归档（`free_unref_page_prepare()->get_pfnblock_migratetype()`）⇒ 交接只在**目标 slab 页处于 UNMOVABLE pageblock** 时才可能赢；免费拿到它的唯一条件是 slab 被 `free_list[UNMOVABLE][2]` 服务。
  **mode 1（历史默认）在 AFU 上"严格更差"**（清空那张表 ⇒ 把泄漏子进程那页逼进 `__rmqueue_fallback()` 赌博）；**mode 2** 先分配 burst（偷+改标）再释放 ⇒ 确定性拿到。预注册判据原文：*"If PRESTEAL=2 changes nothing, the pageblock migratetype is not the deciding variable and this comment is wrong."*
- **统一**：settle"真的安静"⇒ 没人抢那张表 ⇒ 同一变量（**概率性**保证）；`presteal=2` 是**确定性**保证。`pageblock_order=10`(4 MB) ⇒ `10/2=5 > order 2`。
- ★★ **判定：D4 成立**（2026-10-07 02:5x，`ARMS="1 2 0"` 交错，n=20，全部 `enforce=1` ⇒ 判据统一）：
  | 臂 | n | W1 | W2 | 完整 | panic | 致命崩点 |
  |---|---|---|---|---|---|---|
  | 0（无池） | 5 | 2/5 | 2/5 | 1/5 | 4/5 | `+0x1b0`×4 |
  | **1（历史默认）** | 9 | 9/9 | 2/9 | 2/9 | 7/9 | **`+0x4b8`×7（全用户 VA）** |
  | **2（新基线）** | 6 | 5/6 | **4/6** | **3/6** | **3/6** | `+0x1b0`×2、`+0xe88`×1 |
  **判据是"类别"不是"率"**：`+0x4b8`+用户 VA **只在 mode 1 出现（7/7）**，mode 2 **零次**；mode 2 的失败改成"页是我们的、伪造对象没活过 PI 链遍历"。mode 0 不能替代（W1 仅 2/5）。
  文档 `ultragoal/…/deliverables/S3-presteal-mode-ab-result.md`。
- **口径**：W1 的"46%"是跨所有批次/模式的总数；**已收敛配置里 W1 ≈ 87%（13/15），瓶颈是 W2**。

## ★★★★★ 已修的根因：漏了 `cleanup_page_prepare_state()`
上游 `support/util.cpp:477 prepare_kernel_page()` 开头是 `close_reclaim_sockets(); cleanup_page_prepare_state();`，注释：*"Keeping the final post-spray memfd pinned leaked one mm_struct per stage and **progressively poisoned later sprays**."* 我们只调了第一句（第二句只在失败路径）⇒ 每 stage 漏掉上一阶段的 mm_struct。**修复实测：W2 落地 0/18 → 2/4**，首次 `witness HIT`/`W2b routed=1`/`exploit complete`。

## ★★★★★ 判据速查 / 仪器纪律
| 想回答 | 看什么 |
|---|---|
| W1 落没落 | `mcast route won seq=1 walk#1` |
| W2 cred / W2b | `… walk#2` / `W2b repair routed=1` + `witness … -> HIT`（`MISS(buddy)`=没落） |
| **写是否真的生效** | **独立见证**（`/proc/<pid>/status` 的 `Uid:`、`getuid()`）—— **`route won` ≠ store 落到 target** |
| **cred 写落没落** | `getuid()` 出现 **`0xFFFFFF80`** 就是**已落地**（见下）；`cred pair never closed (cred=… real=…)` 给出两侧真值 |
| 崩在哪个 stage | 最后一个 `=== <stage> ===` + 随后的 `walk#N` |
| 崩因 | pstore 的 `pc :` + 故障地址是否**用户 VA** |
| **这一发 panic 了没有** | **先比 `boot_id`**；`ro.boot.bootreason` |
| ~~某次写落没落~~ | **不要用 `write LANDED`**（W1 之后 `enforce` 恒 0，之后每次写的 ckpt 都会打印它） |
- 工具：`work/crash-parse.py`（**按线程**归因，报 initiating/terminal 两个 pc；目录扫描优先 ramoops；无报告就说"没有"）。内核符号：`fw/vmlinux.elf` + NDK `llvm-nm/objdump`（`rt_mutex_adjust_prio_chain`=`0xffffffc0097376bc` 长 `0x14c0`；`rb_erase`=`0xffffffc008a45748`；`init_cred`=`ffffffc00ab7cab8`；`init_task`=`ffffffc00abc26c0`；`selinux_state`=`ffffffc00ad240f8`）。
- ⚠️ **pstore 第一条 `pc :` 不是致命项**：每发都先出现无关的 `WARNING … __alloc_pages_slowpath+0xa68`（= `brk #0x800` = `WARN_ON_ONCE_GFP`）。我曾据此把 6 发误判成"死在分配器"。
- ⚠️ **判定字符串绝不能"多命令设备往返 + 按行号取"**（曾因此**伪造了一个 `DOORS OPEN`**）。修法：设备端**自带标签**、主机**按标签**读、计数取**末尾数字**、解析不出**重试不猜**（toybox `grep -c` 输出 `FILE:COUNT`；`$( … < $F )` 会静默返回空）。
- ⚠️ **先问"这一发 panic 了没有"（`boot_id`），再看崩点**；未 panic 的发 pstore 仍是上一 boot 的记录。

## 崩溃签名（指令级核实）
| pc | 指令 | 语义 | 类别 |
|---|---|---|---|
| `+0x4b8` | `ldr x8,[x0,#0x38]`（`x0=[x27,#0x10]`） | 取"下一个 waiter"的 `->lock`；故障地址是**用户 VA** | **回收 miss** |
| `+0x1b0` | `ldar w8,[x27]`（`x27=[x28,#0x38]`=`waiter->lock`） | NULL 解引用；实测 `x28=fffffffc01b3dbb18` 落在 **vmalloc/内核栈** ⇒ 栈上的真 waiter 且 `lock==0` | **不是 miss** ⇒ 写成功但 PI 链**后续遍历**不自洽 |
| `+0xe88` | `brk #0x800` | 内联 `refcount_inc()` 打在 `usage==0`（`lib/refcount.c:25`）⇒ `get_task_struct(owner)` 的 owner 已死 | 同上 |
**★ `+0xe88`/`+0x13fc` 的根因已找到并修掉（2026-10-07）**：**`task_struct.usage` 在 `+0x38`，而 `target.h` 的
`FAKE_TASK_USAGE_OFF` 写的是 0x40**（那是 6.6 的默认值，且它是那段常量块里**唯一没有 runtime 覆盖**的一个）。
反汇编证据（设备自己的内核）：`get_task_struct` @ `ffffffffc00813c258` → `add x8,x0,#0x38` + `ldadd w9,w9,[x8]`；
`put_task_struct` @ `…c318` → 同偏移。⇒ 页内 fake task 的 `usage` 读到 0 ⇒ 走链时
`get_task_struct(waiter->task)` 触发 `refcount_t: addition on 0`（→`+0xe88`）与 `underflow`（→`+0x13fc`）。
**改 0x38 后这两类 WARN 归零**（B5 2/5 → B6 0/3）。**通则：fake 对象里每个被解引用的字段都必须逐条对着内核反汇编核。**
⚠️ **更正**：**WARN 不是必定致死**（`panic_on_warn=0` 时 `brk #0x800` 打印后继续；实测 WARN 与随后的 Oops 相隔 23 s）。
`waiter` 布局（指令验证）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `ww_ctx`@0x48。
**HackTricks 的判据（外部来源）**：*"validate every dereferenced fake field because **a malformed waiter normally crashes before the useful erase operation**"* ⇒ `+0x1b0`/`+0xe88` 的正解方向 = 让伪造对象**活过整条 PI 链**。

## ★★★★★ 两个 cred 指针：先看内核怎么读，再决定写哪里（离线定案）
- `proc_pid_status` @ `0xffffffc00864c8f4` 用 **`task+0x790`（real_cred）** 打 `/proc/<pid>/status` 的 `Uid:`（整段无 `#0x798`）。
- `__do_sys_getuid` @ `0xffffffc0081663c4` 用 **`task+0x798`（cred）**。
- 三个常量互相矛盾（`target.h` 0x820 / runtime 兜底 0x900 / dace 条目 **0x798**）；dace 条目胜出 ⇒ **偏移正确**。
- **`commit_creds()` 有 `BUG_ON(task->cred != old)`（`old=real_cred`）** ⇒ **两个指针必须相等**（实测 `commit_creds+0x47c` oops）。payload 成功标记 = `main.c:3206` 的 `[GLROOT] payload: doors open`。

## ★★★★★（2026-10-07 03:53 —— **已打通**）最后一公里 = `real_cred` 从未被写
**打通那一发**：`work/sweep-2026-10-07_034245/` attempt 5（gl218）⇒ `DOORS-OPEN`，
`real_cred store verified: child real_cred uid 2000 -> 0`、`second shot (fresh page) routed=1 (verified=1)`、
`W2 witness: beacon lead_uid=0`、`[GLROOT] shell up` + `uid=0(root)`、
**`/data/local/tmp/su -c id` 以 uid 2000 发起得 `uid=0 … context=u:r:magisk:s0`**。
`waited 10900ms for the cred pair` ⇒ **11 s 闭合**。文档 `work/MILESTONE-2026-10-07-root.md`。

**同一条链上还修掉两个"伪造成功/重复劳动"缺陷（都必须记住）**：
- **`stage_verify_ok(NULL,…)` 曾乐观返回 1** ⇒ `retry_write_stage` 的**预检查**会在 attempt 2 **不写就返回成功**
  （B5-a2 日志：`attempt 2/5` 之后无 banner、无 `mcast route enter`、无 `route won`，却打印 `routed=1`）。
  已改为返回 **`g_last_write_routed`**（"无见证 ⇒ 本次 route 的结果就是结果"）。
- **`verify_w2_stage` 的"管道无答案"曾被当成失败** ⇒ `W2: cred` **重复写 5 次**
  （B7-a2 出现 3 次 `=== W2: cred ===`）⇒ walk×5、init_cred 连带损伤×5、并把 real_cred 拖过子进程 45 s 预算。
  已改为回落**父侧 `CapEff`** 判据（`verify_cred_swap_stage()`：shell cred 的 CapEff=0，init_cred 为满）。
- `proc_status_of()` **成功返回 1（不是 0）** —— 写调用方时别写反。
证据 `work/sweep-2026-10-07_011804/presteal40-a1.log`（mode 2，**走完整条链**）：
```
[*] witness[W2b: repair init_cred+8]: page=… -> HIT      ← 页确实是我们的（mode 2 生效）
[*] W2b repair routed=1
[-] cred pair never closed (cred=4294967168 real=2000) -- refusing to commit credentials
[-] NO root channel reachable (file channel rc=5, socket unreachable)
[*] [T+114043ms] exploit complete
```
`4294967168 = 0xFFFFFF80`，而 `main.c:4054-4066` 写明 *"a SUCCESSFUL swap makes the child's getuid() return the high half of a kernel pointer: **0xFFFFFF80**"* ⇒ **W2 cred 那次写已经落地**（W2b 修复也落地、页也确认是我们的）。缺的是 `task->real_cred`(+0x790)。子进程对此是**硬失败**（`main.c:2969-2971`：`cred pair never closed … _exit(3)`）⇒ 不闭合 ⇒ doors 永不开。
- **正解 = `GHOSTLOCK_W2_SECOND_FRESH=1`**（`main.c:5419`）：把 `real_cred` 作为**独立 stage** `retry_write_stage("W2: real_cred (fresh page)", child_task+0x790, 2, 15, …)` 写（自己的新页 + 15 次重试）。
  ⚠️ **不要**用 `GHOSTLOCK_W2_SECOND=realcred`（`do_one_write` 内部的同页第二枪）—— `main.c:5375-5389` 记为**本机确定性失效 6/6**（consumer op 从不运行）。`GHOSTLOCK_W2_SECOND` 保持**空**。
- 键在 env 白名单：`GHOSTLOCK_W2_SECOND_FRESH`(4599) + `GHOSTLOCK_PAIR_WAIT`(4570，默认 450 = 45 s)。
- **判据**：`root channel USABLE` / `[GLROOT] payload: doors open`；不再出现 `cred pair never closed`。
- **Plan B（若 cred 门仍打不开）**：HackTricks 的终点方案 = 伪造 `work_struct`/`subprocess_info` 让已有 worker 执行 `call_usermodehelper_exec_work`，**helper 继承内核/init 凭据、不改 cred 对象**（三星 DEFEX/hypervisor 场景）。
- **独立移植对照** `JoinChang/ghostlock-oneplus`：只写 2 次（`enforcing=0` + `task->cred=init_cred`），**不写 real_cred** —— 因为它的 root 路径是 `ksud late-load` 而非 self-commit。**我们走 self-commit（`setresuid`），所以必须两个都写。**

## ★★★★★ 上游 W2 语义（逐行读完，与我方**逐项一致** ⇒ 页内容/形状不是病根）
`memory/payload_builder.cpp`：值写（`preserve_child`）**恒用** `{pc=value, rb_right=0, rb_left=target}`（= shape B）；`Credential` ⇒ `fops = payload_base + CRED_COPY_OFF` + `needs_credential_copy`（填 cred 副本）；`parent = target-8`。
上游注释（`support/util.cpp:383-386`）：*"**The relink's second write lands in `*(value+8)`: cred image on W2**, page rb_root at 0."* ⇒ **W2b 修 `init_cred+8` 就是修这个连带写。**
我方：`util.c:1366-1419` 的 `fake_dst/fake_right/fake_fops/fake_parent` 与之**逐项相同**，`util.c:1537 upstream_shape = 1` 默认。
**地址核对（ELF 符号）**：`init_cred`/`selinux_state` 与日志逐字节一致（本 boot slide=0）⇒ **地址正确，排除**。
⇒ 由此**否证**三条假设："页内容/shape 与上游不同""`init_cred` 地址错""`mcast_waiter_off=0x60` 错"（后者另有 `MCAST_PROBE` 的 DEAD 标记法实测 `x27=0xdead0013 ⇒ off=8*19-0x38=0x60`）。

## 写入原语 / 偏移
- **值写**（leaf=0）node = `{pc=value, rb_right=0, rb_left=target}`（shape B）；**零写**（leaf=1）node = `{pc=target-8, right=0, left=0}` ⇒ `*(target)=0`。
- `GHOSTLOCK_MCAST_SHAPE` 只控制 **stamp** 里的三元组形状（`fops.c:550-555`）；**页内** pi_tree_entry 由 `util.c:1537 upstream_shape=1` 决定，默认已是 shape B。
- 连带写：shape B ⇒ `*(value+8) = target`；shape A ⇒ `*(value) = target-8`。**W1 的 value=`base+0x100` 在页内（无害）；W2 的 value=`init_cred` 在 `.data`（有害，靠 W2b 修）。**
- `GHOSTLOCK_MOVRECLAIM=512` 单独开**无效**（B2 实测 0/4）。
- 偏址：`pi_waiters` 0x898 / `rb_leftmost` 0x8a0 / `pi_lock` 0x884 / `pi_top_task` 0x8a8 / `pi_blocked_on` 0x8b0 / `cred` 0x798 / `real_cred` 0x790 / `comm` 0x7a8 / `seccomp` 0x860 / `mcast_waiter_off` 0x60 / `mcast_buffer_size` 264。

## 运行域：shell vs app
- **W3（摘 seccomp）不是 exploit 要求，是 `untrusted_app` 域要求**；shell 域跑时 payload 自走 `skipping W3`（adbd/shell 结构性无过滤器）。
- **adb 路 vs Shizuku 路：身份逐项相同**（`uid=2000`/`u:r:shell:s0`/`Seccomp=0`/同一 elf 与 `build config` 行），差别只在**谁 fork 它**与喷洒前的机器历史（`adbd→setsid` vs `app_process`(ART)；无清理 vs `am kill-all`/ART 冷启动）。
- ⚠️ 分路的 W1 率是**跨 payload 版本**的，**不要引用**。

## 配置 / 配方 / 构建
- **当前最佳**：`GHOSTLOCK_PRESTEAL=2`（新基线）+ `route=multicast` + `GHOSTLOCK_PAIRS=48` + `GHOSTLOCK_W2_SECOND=` **空**。
- 配方唯一规范源 `work/recipe/dace-5.15.144.env`（asset 只运输不许手改）。`SETTLE_MAXMS` 默认 20000、`SETTLE_QUIET=3`、`SETTLE_WINDOW=5000`、`SETTLE_MINMS=3000`。
- env **白名单 63 键**（`main.c:4549-4680`）：`DIAG` `PRESTEAL` `PRESTEAL_HOLD` `PRESTEAL_PAIRS` `MOVRECLAIM` `MCAST_SHAPE` `MCAST_TRIPLE_OFF` `W2_SECOND` `W2_SECOND_FRESH` `PAIR_WAIT` `SENDS` `SENDM` `CORE` `CONSUMER_CORE` `W2_TARGET` `W1_LEAF` `OWNER_POOL` `INIT_PARITY` `TICK_LOG`。
- **改了源码必须 `bash work/build_runner.sh --rebuild`**；构建后**一律比 sha256 与 APK 内大小**（AGP 会把 payload 从 2.4 MB 剥到 598,768 B；判据 `7z l app-debug.apk | grep libghostlock` 必须 = jniLibs 源大小）。
- 推送：`adb push … /data/local/tmp/glNNN` + `chmod 755` + `sha256sum` 核对。扫描器：adb 路 `work/presteal-sweep.sh`（支持 `EXTRA_KV`）、`work/presteal-mode-ab.sh`（交错多臂）、Shizuku 路 `work/shizuku-hunt.sh`。
- 配方推送必须**端到端判据**（比较**两侧有效键数**，不要拿 `grep -cE '.'` 比 `wc -l`）。

## 解锁 / BFU
- `input keyevent 224`(WAKEUP，**幂等**) → `82`(MENU) → `wm dismiss-keyguard` → `input text <PIN>` → `66`。⚠️**不要用 `26`(POWER)**（拨动开关，AOD/Doze 下把表按进睡眠）。**PIN 不入库**，只用 `UNLOCK_PIN` 传。
- **Shizuku 路必须 AFU**（BFU 下 `ShizukuProvider` 不实例化）。判据 `sys.user.0.ce_available=true` 或 `State: RUNNING_UNLOCKED`。
- 全程 adb 起 + 授权：`adb shell <apk>/lib/arm/libshizuku.so`；`pm grant <包> moe.shizuku.manager.permission.API_V23`（**先授权再起服务端**）。
- **UI 入口已接线**：主按钮与干跑入口都走 shell 分支，autorun 默认 `route=shizuku`（`--es route app` 仍可达）。

## 四个"不许再用"的坏判据
1. `ls /data/app/*/<pkg>*` 毫无信息量；**只有 `pm path <pkg>` 算数**。
2. 经 root 通道（`u:r:kernel:s0`）跑 `pm path` 是**假阴性**。
3. "root 调用者的 `magisk su` 成功"证明不了 su 门通 ⇒ 必须用 **uid 2000** 测。
4. "app 私有日志 chmod `o+r` 让 `adb shell` 直读"是死路（挡的是 SELinux）；只走**宿主侧 tag 过滤的 `adb logcat`**。
5. **"native log 里有内容" ≠ "这一发跑过"**：先对 **mtime / payload pid / status**。

## 静默回退地雷（均实测）
1. `build_runner.sh` 默认 `PROVEN` ⇒ 改源码必须 `--rebuild`。
2. 配方推送曾静默失败（`MSYS_NO_PATHCONV=1` + 暂存写宿主 `/tmp` + `>/dev/null` 吃掉错误）。**MSYS 路径地雷已犯 4 次**（`adb push`、`/tmp`、`PUSH_ROOT`、python 参数）⇒ **宿主→设备→宿主读的东西必须有端到端判据。**
3. `hunt.sh` 曾把 adb 抖动当 panic 并立刻 break（已修）；`presteal-sweep.sh` 的 poll 曾每 tick 3 次 adb 往返（已改单次+按标签）。
4. AGP 会静默 strip payload。
5. 判定字符串按位置拼接会伪造成功。

## 已否证 / 已作废（勿再引用）
`SETTLE_MAXMS=6000` · `GHOSTLOCK_ROUTE=tcp` · `MCAST_STAMP=upstream` · 提高 `PRESTEAL_PAIRS`(80/160) · 加宽 `GHOSTLOCK_PAIRS` · `am kill-all`（宿主侧 trim）· MOVRECLAIM 单独 · **"W1 只有 15%"（读错文件）** · **"adb 路 0/4 证明 launcher 无罪"（依据无效）** · **"Shizuku 只有 14%"（跨 payload 版本）** · **"2048 MB ⇒ 内存假设"**（payload 每发都看到 176–290 MB ⇒ MemFree 量级**不是**判别量） · **"slab 几何算错"** · **"起跑 permissive 利于 W2"** · **所有起跑状态量**（`boot_ms`/`procs`/`memavail`/`zone_free`/`pcp_*`/`mm_struct` 数/`alloc_pages_per_s`/`retries`/futex 耗时 —— 全部 |Δ|<40% 且不单调） · **"shape B 让 miss 不崩"**。
**已证实有效**：补 `cleanup_page_prepare_state()` · `W2_SECOND=` 清空 · `GHOSTLOCK_PRESTEAL=2` · `hunt.sh`/`shizuku-hunt.sh`/`presteal-sweep.sh` 的仪器修复 · 跳过 `keyevent 26`。

## 会话级 Magisk root：**已达成**（2026-10-05 21:47，Enforcing 下存活）
`work/glstage.sh` + `work/tools/magisk_from_app.sh` + `work/magisk-up.sh`；里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`。
**唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）。验收：`su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0`；蓝牙 `crashed 0`。

## 版本控制
- 工作区根**已是本地 git 仓库**（白名单 `.gitignore`：排除 `*.zip`/`*.img`/`fw/`/`build/`/`bench-*`/`sweep-*`）。子仓库：`work/tools/ghostlock-app`、`work/GhostLockApp`。提交一律 `-c commit.gpgsign=false`（非交互 shell 里 pinentry 超时）。
- 重装 APK 后需**重新授权**：`pm grant io.github.ghostlock.dace moe.shizuku.manager.permission.API_V23`。
