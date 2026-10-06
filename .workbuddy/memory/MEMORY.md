# 安全审计工作区 — 长期事实（截至 2026-10-07 00:4x）

> 目标：TicWatch Pro 5（Mobvoi `dace` / SW5100）**锁定 bootloader** 下取 root，并铺会话级 root 通道。
> exploit：CVE-2026-43499（futex PI UAF），上游 `YuKongA/ghostlock-app`；载体 `work/GhostLockApp`，移植 `work/tools/ghostlock-app`（C，`main.c` ~5900 行 + `util.c`/`fops.c`）。
> **逐日细节见 `.workbuddy/memory/2026-10-0X.md`；被移出的段落原文在 `DETAIL-2026-10-06-full.md`；交接文档 `work/HANDOFF-2026-10-06-why-W1-collapsed.md`；任务记录 `ultragoal/2026-10-06-ghostlock-w2-reliability/`。**

## 硬约束（Steve，反复确认）
- bootloader **保持锁定**；解锁**仅应急**。不写 `persist`。设备必须仍可用。
- 审查/研究：只出意见与判据，先问"该不该做"再问"怎么做"。git 只为**本地快照/回滚**。
- 要他动手的事（输密码、硬重启等）用 **AskUserQuestion 选项卡片**，别用正文打断。
- **没取得实质进展前不要中断会话**；同一轮里尽量把"取证→改动→验证"走完。
- 设备预算：**每会话 30 次 panic 重启封顶**（2026-10-06 会话已用 19/30）。

## ★★★★★ 设备存活纪律（最高优先级）
1. **设备必须时刻可用**；每轮失败/重启后先确认 BT 正常（`dumpsys bluetooth_manager` = `state: ON` `crashed 0 times`）再继续。
2. **BL 锁定时，改动除 `/cache` `/data` 以外任何分区 ⇒ 永久变砖**（确定性、不可恢复）。
3. `blockdev --setro` 只是软闸门（有 root 即可 `--setrw`）。真闸门是**代码里根本不存在写 boot/init_boot/vbmeta/dtbo 的路径**。

## ★★★★★ 元规则（Steve）
- **不承认"偶然失败"**：上游 ghostlock 在众多设备上 ~95% ⇒ **任何一次失败都必须能指到"哪里不对"**，或证明设备不吃这套配置。**把失败记成"概率/彩票"是掩盖问题。**
- ⇒ **不要用"N 发统计出率"代替找根因**；**默认假设是"我方实现错了"**。
- ⇒ **率的结论必须先证明仪器可靠**（读错文件会把 3/6 读成 0/6）。**没有可靠仪器就没有率。**
- **先懂机制再实现**：实现前先搞懂攻击怎么运作再贴合它去改；与上游语义不同之处必须**说清为什么**。
- ⇒ **批次间漂移极大**（B1 3/4 vs B4' 0/4，同配置、只差一个与 W1 无关的键）⇒ **任何"单批次跨时间比较"都不可信；一律用交错配对设计（A/B 交替）。**
- 报数前**全量枚举**，不许抽样估算；用户说 GB 就是十进制 10^9。

## ★★★★★ permissive 是**受支持的正常状态**（Steve 纠正）
- **不要**把 `enforce=0` 当紧急状态、**不要**为它自动重启、不要在 payload 里加"必须立刻恢复"的硬逻辑（`shizuku-hunt.sh`/`presteal-sweep.sh` 的自动重启默认已关，`PERMISSIVE_REBOOT=1` 可开）。
- 真正危险的是 **`selinux_state.initialized` 的 bit0 = 0**（每次 SID 查找失败 ⇒ 新 inode 永久 `u:object_r:unlabeled:s0`，**与 permissive 无关**）⇒ 已在 write 原语层用 **parity 闸门**挡住。

## 设备
- 构建 `TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 `user`/release-keys。
- **32 位用户空间 + arm64 内核**：无 `linker64` ⇒ payload 必须 `-static`（APK 只把它当"库"运进去）。
- `MemTotal = 1816976 kB = 1774 MB`（标称 2048 MB 扣 carveout 后内核可见量，与 payload `dram=1774 MB` 一致）。
- `mm_struct` SLUB：`/proc/slabinfo` = `obj 1024 B / objs_per_slab 16 / pages/slab 4(order=2)`；offsets 条目 `.mm_struct_sz=0x400 .mm_slab_order=2`；payload 日志 `objs_per_slab=16 slab_order=2` ⇒ **三处一致，几何正确**。`MM_STRUCT_SZ 0x500` 是从未被用到的兜底默认。
  ⚠️ 走 `source=offsets` 时会**跳过** slabinfo 交叉校验（值对，防护没了）。
- `/proc/pressure/memory` 在 **enforcing 下对 shell 域不可读**（permissive 下可读）—— 影响 settle 判据（见下）。
- 内核命令行：`panic_on_warn=0`、`panic_on_oops=1`，**但实测内核 WARN 仍致死**（`Unexpected kernel BRK exception at EL1`）⇒ **"内核告警≈死"**。

## ★★★★★ 唯一有正向信号的判别量：**settle 闸门是否真的达标**（79 发）
1. `util.c:681-691` 判据选择是"**第一个可读来源胜出**"：先 `/proc/pressure/memory`(PSI)。83 发里
   **`enforce=0` 的 4 发 100% 用 `psi-full-stall-us/s`、`enforce=1` 的 79 发 100% 用 `vmstat-pages/s`**
   ⇒ enforcing 下 PSI 被 SELinux 挡掉 ⇒ **判据静默退化**成 `vmstat-pages/s <= 80`。
2. 该阈值在这台机器上基本**达不到**：fire 时实测 **10–2780**，多数是 **cap(20 s) 硬发**，机器仍在 400–2700 pages/s 抖动里。
3. | 闸门行为 | n | W1 落地 |
   |---|---|---|
   | **真的达标**（`at=15000`，3 个连续安静样本） | 7 | **6/7 = 86%** |
   | cap 超时硬发（`at=20000`） | 57 | 27/57 = **47%** |
   | fire 时 `val<=80` / `val>80` | 15 / 64 | 73% / 39% |
4. 与 `util.c` 自己的注释一致：*"churn in the free->reclaim window is what takes the block away from us."*
- **在跑的配对实验**：`GHOSTLOCK_SETTLE_MAXMS` 20000(臂A) vs 120000(臂B)，5×(A,B) 交错、各 1 发、adb 路、其余键不变（`work/.aab.log`）。判据 = 每发从**自己的日志**读 `cap 20000ms`/`cap 120000ms` 确认臂生效。

## ★★★★★ 回收（reclaim）机制 —— 失败签名就出在这一步
`util.c:174 presteal_pool()`、`2440-2630`：
1. presteal 池 = `presteal_pair_limit()` 对 socketpair（默认 40），每对 `SO_SNDBUF=1MB`、发 128 条 16384 B 消息 ⇒ 实测钉住 **1040 个 order-2 块**。
2. **一次性释放**这 1040 块 ⇒ 把该 CPU 的 `pcp->count` 推过 `high` ⇒ **紧接着那次 free（目标 slab 的 4 页）走 `free_pcppages_bulk()` 进 buddy**，而不是停在 per-CPU 链表上（注释：这是作者对"payload page 从没出现在 base"的修法）。
3. **reclaim** 再 `sendmmsg` 48 对 × 26 frag = **1248 个 order-2 块**（`pairs=48 used=48 queued_frag_pages=1248`），赌其中之一**就是刚释放的目标块**；随后 **mcast stamp** 把伪造 waiter 写进那个 frag。
4. ⇒ 若 frag 没拿到目标块，stamp 写到别处，目标地址仍是陈旧 `mm_struct` ⇒ **`+0x4b8` + 用户 VA**（= 失败签名）。
5. **最脆的一环 = 目标块的释放落在哪个 CPU / 哪条 pcp 链表**（PCP 是 per-CPU 的）。presteal 释放与 stamp 都在 main 线程（cpu 0），而目标 slab 的 `discard_slab` 可能由**子进程退出**触发（在子进程的 CPU 上）⇒ 块落到另一条链表 ⇒ **永远取不到**（正是那句 "A block parked on a **mismatched pcp pindex** is unreachable by any amount of extra allocation"）。
   观察：`consumer thread cpu=1/2/3` 与 W1 分层 **35% / 62% / 71%**（n=52/13/14，p≈0.04，但分组偏斜且与批次混杂）。
- **未测的零构建杠杆**：(a) **`GHOSTLOCK_PRESTEAL_HOLD=1`**（注释明说为"目标块落在 UNMOVABLE skb frag 取不到的 pindex"准备）；(b) `GHOSTLOCK_CORE` / `GHOSTLOCK_CONSUMER_CORE` 固定核；(c) 抬高 `SETTLE_MAXMS`（在跑）。
- **现成的"目标 slab 有没有被释放"外部见证**：`util.c:2453-2466`
  `[slab] target window: mm A->B slabs C->D -> "target slab discarded" / "TARGET SLAB NEVER FREED"`，
  **只在 `GHOSTLOCK_DIAG>=2` 打印**（它是一次 `/proc/slabinfo` 读，会从刚建立好顺序的 per-CPU 链表取对象，破坏 shaping free 的头 ⇒**会扰动的诊断**）。同处注释记着 2026-10-01 实测："geometry perfect（target slab discarded、reclaim 1248 frag pages、prepare ok attempt=1）而第一次 walk 仍解引用到陈旧 mm_struct" ⇒ **即使 slab 已丢弃也不够，问题在 frag 没拿到它**。

## ★★★★★ ★★ port 自己的"偏离账本"（`util.c:19-92`）+ **D4 预注册证伪测试**（2026-10-07 00:5x）
port 逐条记录了与上游的每一处偏离（WHAT/WHY/EVIDENCE/SWITCH/STATUS），**先读它，别自己重推**：
- **D1 `presteal_pool()`**（`GHOSTLOCK_PRESTEAL=1` 默认）：持住 ~1040 个 order-2 块，在目标 free 前一次性释放。
- **D2 `flush_pcp_burst()` pre-close**（`GHOSTLOCK_FLUSH` bit0=1）：`FLUSH=0` 在 BFU **可复现 panic** ⇒ **载重，不许简化掉**。
- **D3 同函数 post-close**（bit1=2）：**实测恒 `post=0`** ⇒ 在本机从未真正生效（故 FLUSH=1 与 =3 等价）。
- **D4**（`util.c:2078-2106`，写在 `int use_presteal = 1;` 上方）：**回收分配 order-2 MIGRATE_UNMOVABLE 的 skb frag，
  而被释放的页会被记到"它所在 pageblock 的 migratetype"的 per-CPU 链表上**（`free_unref_page_prepare() -> get_pfnblock_migratetype()`）
  ⇒ 交接只有在**目标 slab 页处于一个标为 UNMOVABLE 的 pageblock** 时才可能赢。slab **免费**拿到 UNMOVABLE pageblock 的条件
  = 它被 `free_list[UNMOVABLE][2]` 服务（那张表上任何东西的 pageblock 按构造即 UNMOVABLE）。只有走 `__rmqueue_fallback()` 时
  pageblock 才变成赌博（`steal_suitable_fallback()` 仅在 `free_pages+alike_pages >= pageblock_nr_pages/2` 时改标；AFU 机器做不到）。
  **Mode 1 在 AFU 上"严格更差"**：它刻意清空 `free_list[UNMOVABLE][2]`，把**泄漏子进程的 mm_struct slab 页（整轮都依赖的那页）逼进 fallback 赌博**；
  **Mode 2**＝先分配 burst（偷+改标 pageblock 为 UNMOVABLE）**再释放** ⇒ slab 遇到有货的 UNMOVABLE 表 ⇒ **确定性**拿到 UNMOVABLE pageblock。
  **原文的预注册证伪判据**：*"AFU + PRESTEAL=2 should root …, while AFU + PRESTEAL=1 keeps failing. **If PRESTEAL=2 changes nothing,
  the pageblock migratetype is not the deciding variable and this comment is wrong.**"*
- **两个硬事实**：① 配方无 `GHOSTLOCK_PRESTEAL` ⇒ **我们一直跑 mode 1**（D4 自称最差的模式）；
  ② **`presteal=2` 从未在任何归档日志里出现** ⇒ 预注册测试从未执行。`pageblock_order = 10`（**4 MB**，作者 root 读 `/proc/pagetypeinfo` 实测），
  故 `pageblock_order/2 = 5 > 我们的 order 2` ⇒ 反汇编 `find_suitable_fallback` 亦见 `cmp w1,#9` 一类常量比较。
- **统一（两条线索是同一个变量）**：settle"真的达到安静"（`at=15000`）⇒ W1 6/7；而 D4 说目标页必须在 UNMOVABLE pageblock。
  **安静 ⇒ 没人抢 `free_list[UNMOVABLE][2]` ⇒ slab 直接从 UNMOVABLE 被服务 ⇒ 目标页在 UNMOVABLE pageblock ⇒ 可达。**
  ⇒ 安静是**概率性**保证，`presteal=2` 是**确定性**保证。
- **口径更正**：W1 的"46%"是**跨所有批次/模式**的总数；**在已收敛的配置里 W1 ≈ 87%（13/15），真正的瓶颈是 W2 cred**（2/15）。
  D4 也解释 W2：第二个 prepare 又要拿新的 slab 页，此时 machine 已被自己的 spray 消耗过。
- ★★ **D4 已于 2026-10-07 02:5x 判定成立**（三臂交错 `ARMS="1 2 0"`，n=20，全部 `enforce=1` 起跑 ⇒ 判据统一）：

  | 臂 | n | W1 | W2 | W3 | repair_ok | HIT | **完整** | panic | 致命崩点 |
  |---|---|---|---|---|---|---|---|---|---|
  | 0（无池） | 5 | 2/5 | 2/5 | 2/5 | 1/5 | 2/5 | 1/5 | 4/5 | `+0x1b0`×4 |
  | **1（历史默认）** | 9 | **9/9** | **2/9** | 2/9 | 2/9 | 2/9 | **2/9** | 7/9 | **`+0x4b8`×7（全为用户 VA = 回收 miss）** |
  | **2（D4 提议）** | 6 | 5/6 | **4/6** | 4/6 | **3/6** | **4/6** | **3/6** | **3/6** | `+0x1b0`×2、`+0xe88`×1 |

  **最强证据是"类别"而非"率"**：`+0x4b8`+用户 VA（页不是我们的）**只出现在 mode 1（7/7）**，mode 2 **零次**；
  mode 2 的失败改成 `+0x1b0`/`+0xe88`（页已是我们的、**伪造对象没活过 PI 链遍历**）。
  ⇒ **mode 2（`GHOSTLOCK_PRESTEAL=2`）是新基线**；mode 0 不能替代（W1 仅 2/5）。
  ⇒ `lead_uid=0` 20/20 未出现 ⇒ **最后一公里（cred 两个指针）仍是独立的一道墙**。
  文档：`ultragoal/2026-10-06-ghostlock-w2-reliability/deliverables/S3-presteal-mode-ab-result.md`。

## ★★★★★ 根因（已找到并修复）：漏了 `cleanup_page_prepare_state()`
上游 `support/util.cpp:477 prepare_kernel_page()` 开头两行是 `close_reclaim_sockets(); cleanup_page_prepare_state();`，注释原话：*"Keeping the final post-spray memfd pinned leaked one mm_struct per stage and **progressively poisoned later sprays**."*
我们只调了第一句；`cleanup_page_prepare_state()`（真正关 ctx memfd 的）**只在失败路径**被调，而 `prepare_ctxs()` 直接 `calloc` 覆盖旧数组、**旧 memfd 从不关闭** ⇒ 每 stage 漏掉上一阶段钉住的 mm_struct（+`skb_buf`）⇒ 完美对应"**W1 落、W2 必 miss**"。
**修复实测**：W2 落地 **0/18 → 2/4**；首次出现 `witness … -> HIT`、`W2b repair routed=1`、`exploit complete`。快照 payload `d602d5c`。

## ★★★★★ 判据速查 / 仪器纪律
| 想回答 | 看什么 |
|---|---|
| W1 落没落 | `mcast route won seq=1 walk#1` |
| W2 cred / W2b | `… walk#2` / `W2b repair routed=1` + `witness … -> HIT`（`MISS(buddy)`=没落） |
| **写是否真的生效** | **独立见证**（`/proc/<pid>/status` 的 `Uid:`、`/proc/<pid>/comm` 读回）—— **`route won` ≠ store 落到 target** |
| store 落在 target 还是 target+0x10 | `child comm after W2 route` 的 hex（落 target+0x10 ⇒ comm 仍是 ASCII 原名） |
| 崩在哪个 stage | 最后一个 `=== <stage> ===` + 随后的 `walk#N` |
| 崩因 | pstore 的 `pc :` + 故障地址是否**用户 VA** |
| **这一发 panic 了没有** | **先比 `boot_id`**（未 panic 的发，pstore 仍是上一次记录）；`ro.boot.bootreason` |
| ~~某次写落没落~~ | **不要用 `write LANDED`**：W1 之后 `enforce` 恒 0，之后每次写的 ckpt 都会打印它 |
- 工具：`work/crash-parse.py`（**按线程**归因，同时报 initiating/terminal 两个 pc；目录扫描优先 ramoops；无报告就说"没有"，绝不借用邻发记录）。内核符号：`fw/vmlinux.elf` + NDK `llvm-nm/objdump`（`rt_mutex_adjust_prio_chain`=`0xffffffc0097376bc` 长 `0x14c0`；`rb_erase`=`0xffffffc008a45748`）。
- ⚠️ **pstore 第一条 `pc :` 不是致命项**：每发都先出现无关的 `WARNING … __alloc_pages_slowpath+0xa68`（`+0xa68` 就是 `brk #0x800` = `WARN_ON_ONCE_GFP`）。我曾据此把 Shizuku 6 发误判成"5/6 死在分配器"。
- ⚠️ **判定字符串绝不能"多命令设备往返 + 按行号取"**（23:5x 我因此**伪造了一个 `DOORS OPEN`**：adb 插一行错误 ⇒ 错位 ⇒ `doors` 拿到错误文本 ⇒ 宣布成功并终止整轮）。修法：设备端**自带标签**、主机**按标签**读、计数取**末尾数字**、解析不出就**重试不猜**（toybox `grep -c` 输出 `FILE:COUNT`；`$( … < $F )` 会静默返回空）。

## 崩溃签名（指令级核实）
| pc | 指令 | 语义 | 类别 |
|---|---|---|---|
| `+0x4b8` | `ldr x8,[x0,#0x38]`（`x0=[x27,#0x10]`） | 取"下一个 waiter"的 `->lock`；故障地址是**用户 VA** | **回收 miss**（页不是我们的，仍是陈旧 `mm_struct`） |
| `+0x1b0` | `ldar w8,[x27]`（`x27=[x28,#0x38]`=`waiter->lock`） | NULL 解引用；实测 `x28=fffffffc01b3dbb18` 落在 **vmalloc/内核栈** ⇒ 是**栈上的真 waiter**且 `lock==0` ⇒ 陈旧/已退役 waiter | **不是 miss** ⇒ 写成功但让 PI 链**后续遍历**自相矛盾 |
| `+0xe88` | `brk #0x800` | 内联 `refcount_inc()` 打在 `usage==0` 上（`lib/refcount.c:25`）⇒ `get_task_struct(owner)` 的 owner 已死 | 同上 |
⚠️ **两类要分开修**：`+0x4b8` 是回收；`+0x1b0`/`+0xe88` 是"写成功但留下不自洽的 PI 状态"。
`waiter` 布局（指令验证）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `ww_ctx`@0x48。
未验证的嫌疑：W1 的 `value = base+0x100` 落在**我们页内**，而 **W2 的 `value = data_addr(init_cred_image)` 落在 `.data`、页外** ⇒ 连带写/`rb_leftmost` 全落到页外。

## ★★★★★ 两个 cred 指针：**先看内核怎么读，再决定写哪里**（离线定案）
同一台内核上两个指针各被一半读端使用（`fw/vmlinux.elf` 反汇编）：
- `proc_pid_status` @ `0xffffffc00864c8f4` 用 **`task+0x790`（real_cred）** 打 `/proc/<pid>/status` 的 `Uid:`（整段没有 `#0x798`）。
- `__do_sys_getuid` @ `0xffffffc0081663c4` 用 **`task+0x798`（cred）**（`ldr x8,[x8,#0x798]` → `ldr w8,[x8,#0x4]`）。
- W2 默认只写 **0x798** ⇒ payload 的"强见证" `lead_uid_is_root()`（读 `/proc/status`）= 读**我们没写的那个指针** ⇒ **`beacon lead_uid=2000 -- NOT rooted` 不能证明 cred 写失败**。
- 三个常量互相矛盾（`target.h` 0x820 / runtime 兜底 0x900 / dace 条目 **0x798**）；dace 条目胜出 ⇒ **偏移是对的**。
- **`commit_creds()` 有 `BUG_ON(task->cred != old)`（`old=real_cred`）** ⇒ **两个指针必须相等**，只写一个会在下一次 cred commit 时 panic（实测 `[GLROOT] payload: doors open` 之后 `commit_creds+0x47c` oops）。payload 成功标记 = `main.c:3206` 的 `[GLROOT] payload: doors open`。
⇒ W2 必须**两个都写**（`GHOSTLOCK_W2_SECOND=realcred`，**且必须在 shape B 下**，因为 shape A 下那次第二枪会把 real_cred 写成 0）。

## 写入原语 / 偏移
★ **`GHOSTLOCK_MCAST_SHAPE` 决定"能不能写 cred"**（`fops.c:491-549`；`0x7c4`/`0x798` 臂见 `util.c:1426-1429`）。**以实测日志为准**（`mcast shape=B tri=0 pc=<value> right=0 left=<target>`）：
| shape | node | 主 store | 后果 |
|---|---|---|---|
| **A（默认）** | `{pc=(target-8)&~3, rb_right=value, rb_left=0}` | **条件写**（`if (*(target+8)==node) *(target+8)=value; else *(target)=value`） | comm(0x7A8) 能写（`comm[8..15]` 是 ASCII）；**cred(0x798) 写不进**（`*(0x7A0)`=`cached_requested_key` 不像我们的 node） |
| **B** | `{pc=value, rb_right=0, rb_left=target}` | **无条件** `*(target)=value`（`0x7c4` 臂） | round78 用它拿到 AFU 首次 0 panic；⚠️ `main.c:925-940` 说它 "WRONG and harmful"（理由却是 `0x798` 臂的行为）⇒ **两处注释互相矛盾** |
⚠️ 旧版另有 `{pc=V,right=0,left=T}` / `{pc=T-8,…}` 的一张表 —— 命名不一致，**已废弃勿引用**。
★ **`GHOSTLOCK_MOVRECLAIM=<n>`**（memfd，512）= MOVABLE reclaim 流，`util.c:1831-1887` 自述针对的正是我们的病：*"freed slab block whose pageblock still carries MIGRATE_MOVABLE … no amount of UNMOVABLE frag allocation can ever pop it"*。**单独开它无效（B2 实测 0/4）**。
★ **B1 实测（`shape=B`+`MOVRECLAIM=512`，Shizuku，N=4）**：a1 **第一次跑完整条链且设备未 panic**（`walk#1/#2/#3` 全 won → `W2b repair routed=0` → `NO root channel reachable` → `exploit complete`）。**❌ 但"shape B 让 miss 不崩"被推翻**（a2/a3/a4 在 shape B 下照样 `+0x4b8`+用户 VA）⇒ **shape B 只保证"命中时链能走完"，不制造命中**。
★ **`rb_leftmost` 硬伤**：`rt_mutex_dequeue(_pi)` 内联 `if (rb_leftmost==node) rb_leftmost = rb_next(node)`；我们的形状下 `rb_next(node)` = **`pc & ~3`**。
★ 偏址：`pi_waiters` 0x898 / `rb_leftmost` 0x8a0 / `pi_lock` 0x884 / `pi_top_task` 0x8a8 / `pi_blocked_on` 0x8b0 / `cred` 0x798 / `real_cred` 0x790 / `comm` 0x7a8 / `seccomp` 0x860 / `mcast_waiter_off` 0x60 / `mcast_buffer_size` 264。

## 运行域：shell vs app
- **W3（摘 seccomp）不是 exploit 要求，是 `untrusted_app` 域要求**。shell 域跑，payload 自走 `skipping W3`。
  镜像证据：三镜像均无 `adbd/shell/untrusted_app.policy`，`init.usb.rc` 的 `service adbd` 无 `seccomp_policy` ⇒ **adbd/shell 结构性无过滤器**；app 域 `Seccomp=2` 来自 zygote。
- 附着：A13 包的 `vendor.new.dat` **就是裸 ext4**（magic 在 `0x438`）⇒ 改名 `.img` 给 7-Zip 读。
- **adb 路 vs Shizuku 路：身份逐项相同**（`uid=2000`/`u:r:shell:s0`/`Seccomp=0`/`NoNewPrivs=0`/同一 elf 与 `build config` 行），差别只在**谁 fork 它**与喷洒前的机器历史：
  父 `adbd→sh -c→setsid` vs **`app_process`(ART) = Shizuku UserService**；会话 `setsid` 脱终端/stdout 追加 vs `ProcessBuilder` 同进程组；喷洒前**无清理** vs `am kill-all` 两次 + `force-stop`/`start`（ART 冷启动）。
- 分路 W1 落地：adb 27/39=69%、Shizuku 9/44=22% —— ⚠️ **跨 payload 版本，不要引用**（早期 Shizuku 那批缺 cleanup 修复）；已修 payload 的 Shizuku 重测是 3/6；**"Shizuku 只有 14%" 已作废**。

## 配置 / 配方 / 构建
- **当前最佳配置**：`route=multicast` + 配方默认 settle + **`GHOSTLOCK_PAIRS=48`** + **`GHOSTLOCK_W2_SECOND=` 清空**（否则第二枪挡死 repair）。
- 配方唯一规范源 `work/recipe/dace-5.15.144.env`（asset 只运输不许手改）。`GHOSTLOCK_SETTLE_MAXMS` 默认 20000、`SETTLE_QUIET=3`、`SETTLE_WINDOW=5000`、`SETTLE_MINMS=3000`。
- env **白名单 63 键**（`main.c:4549-4680`），关键可用键：`DIAG` `PRESTEAL_HOLD` `PRESTEAL_PAIRS` `MOVRECLAIM` `MCAST_SHAPE` `MCAST_TRIPLE_OFF` `PAIR_WAIT` `SENDS` `SENDM` `CORE` `CONSUMER_CORE` `W2_TARGET` `W1_LEAF` `OWNER_POOL` `INIT_PARITY` `TICK_LOG`。
- **改了源码必须 `bash work/build_runner.sh --rebuild`**（默认 `PROVEN` 模式发旧二进制 `gl_dace44`）；构建后**一律比 sha256 与 APK 内大小**（AGP 会把 payload 从 2.4 MB 剥到 598,768 B；判据 `7z l app-debug.apk | grep libghostlock`，必须 = jniLibs 源大小）。
- 推送 payload：`adb push … /data/local/tmp/glNNN` + `chmod 755` + `sha256sum` 核对（adb 路包装 `work/dev-run208.sh`，adb 路扫描器 `work/presteal-sweep.sh`，Shizuku 路 `work/shizuku-hunt.sh` 每发归档 `bench-*/attempt-N.{native.log,ramoops.txt,console.txt,summary.txt}` + `logcat.txt`）。
- **`hunt.sh` 写死 `GHOSTLOCK_PAIRS=8`**（已知坏值，8 对只撞运气、48 对才穷尽）；`GHOSTLOCK_PAIRS` 由 `core/util.c:96 reclaim_pair_count()` 读（**不在 main.c**）。
- 配方推送必须**端到端判据**（暂存 `$ROOT/...`、push 后比较**两侧有效键数**，不要拿 `grep -cE '.'` 比 `wc -l`）。

## 解锁 / BFU
- `input keyevent 224`(WAKEUP，**幂等**) → `82`(MENU) → `wm dismiss-keyguard` → `input text <PIN>` → `66`。⚠️**不要用 `26`(POWER)**：拨动开关，AOD/Doze 下会把表按进睡眠 ⇒ PIN 落不到键盘。**PIN 不入库**，只用 `UNLOCK_PIN` 传。
- **Shizuku 路必须 AFU**（BFU 下 `ShizukuProvider` 不实例化 ⇒ 服务端无从推 binder ⇒ payload 根本不起）。判据：`getprop sys.user.0.ce_available`=`true` 或 `dumpsys user` 的 `State: RUNNING_UNLOCKED`（`work/unlock-state.sh`）。
- 可全程 adb 起 + 授权：`adb shell <apk>/lib/arm/libshizuku.so`；`pm grant <包> moe.shizuku.manager.permission.API_V23`；**先授权再起服务端**；顺序 `pm grant → 起服务端 → am force-stop app → am start`。
- **UI 入口已接线**：主按钮与干跑入口都走 shell 分支，`MainActivity`/`RunActivity` autorun 默认 `route=shizuku`（`--es route app` 仍可达）。

## 四个"不许再用"的坏判据
1. `ls /data/app/*/<pkg>*` **毫无信息量**；**只有 `pm path <pkg>` 算数**。
2. 经 root 通道（`u:r:kernel:s0`）跑 `pm path` 是**假阴性**（kernel 域连不上 servicemanager）。
3. "root 调用者的 `magisk su` 成功"证明不了 su 门通（`get_su_info()` 对 uid 0 直接 allow）⇒ 必须用 **uid 2000** 测。
4. "app 私有日志 chmod `o+r` 让 `adb shell` 直读"是死路（挡的是 SELinux）；app 侧取证只走**宿主侧 tag 过滤的 `adb logcat`**。
5. **"native log 里有内容" ≠ "这一发跑过"**：只有真正 spawn 才 `writeText("")` 截断；读它之前先对 **mtime / payload pid / status**。**通则：任何"读设备文件得结论"的地方，先判该文件是否属于本次运行（mtime/banner/boot_id）。**

## 静默回退地雷（均实测）
1. `build_runner.sh` 默认 `PROVEN` 模式 ⇒ 改源码必须 `--rebuild`。
2. 配方推送曾静默失败（`MSYS_NO_PATHCONV=1` + 暂存写宿主 `/tmp` + `>/dev/null` 吃掉错误）。**MSYS 路径地雷已犯 4 次**（`adb push`、`/tmp` 暂存、`PUSH_ROOT`、python 参数），**通则：宿主→设备→宿主读的东西必须有端到端判据。**
3. `hunt.sh` 曾把 adb 抖动当 panic 并立刻 break（已修）；summary 曾读**活的** pstore（拿到上一发记录，已修）。
4. AGP 会静默 strip payload（见上）。
5. 判定字符串按位置拼接会伪造成功（见上）。

## 已否证 / 已作废（勿再引用）
`SETTLE_MAXMS=6000`（缩短）· `GHOSTLOCK_ROUTE=tcp` · `MCAST_STAMP=upstream` · 提高 `PRESTEAL_PAIRS`(80/160) ·
加宽 `GHOSTLOCK_PAIRS` · `am kill-all`（宿主侧 trim）· MOVRECLAIM 单独 · **"W1 只有 15%"（读错文件）** ·
**"adb 路 0/4 证明 launcher 无罪"（依据无效）** · **"Shizuku 只有 14%"（跨 payload 版本）** ·
**"2048 MB ⇒ 内存假设"**（payload 每发都看到 176–290 MB，MemFree 量级**不是**判别量） ·
**"slab 几何算错"**（三处一致）· **"起跑 permissive 利于 W2"** · **所有起跑状态量**（`boot_ms`/`procs`/`memavail`/`zone_free`/`pcp_sum`/`pcp_max`/`mm_struct` 数/`alloc_pages_per_s`/`retries`/futex 搜索耗时 —— 全部 |Δ|<40% 且不单调）。
**已证实有效**：补 `cleanup_page_prepare_state()` · `W2_SECOND=` 清空 · `hunt.sh`/`shizuku-hunt.sh` 的三处仪器修复 · 跳过 `keyevent 26`。

## 会话级 Magisk root：**已达成**（2026-10-05 21:47，Enforcing 下存活）
`work/glstage.sh` + `work/tools/magisk_from_app.sh` + `work/magisk-up.sh`；里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`。
**唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）；enforce 一恢复，payload 的 root 子进程（`u:r:kernel:s0`）连 `tr` 都 exec 不了。验收：`su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0`；`magiskd` 在 `u:r:magisk:s0`；蓝牙 `crashed 0`。详见里程碑文件与 DETAIL。

## 版本控制
- 工作区根**已是本地 git 仓库**（白名单 `.gitignore`：排除 `*.zip`/`*.img`/`fw/`/`build/`/`bench-*`/`sweep-*`，只收 `ultragoal/` + `work/*.sh` + `work/*.py` + 记录）。子仓库：`work/tools/ghostlock-app`、`work/GhostLockApp`。提交一律 `-c commit.gpgsign=false`（非交互 shell 里 pinentry 会超时，提交信息里注明）。
- 重装 APK 后需**重新授权**：`pm grant io.github.ghostlock.dace moe.shizuku.manager.permission.API_V23`。
