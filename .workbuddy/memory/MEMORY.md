# 安全审计工作区 — 长期事实

> 目标：TicWatch Pro 5（Mobvoi `dace`/SW5100）**锁定 bootloader** 下取 root + 会话级 root 通道。
> exploit = CVE-2026-43499（futex PI UAF）；上游 `YuKongA/ghostlock-app`；载体 `work/GhostLockApp`；
> 移植 `work/tools/ghostlock-app`（C，`main.c` ~5900 行 + `util.c`/`fops.c`）。
> 逐日细节 `.workbuddy/memory/2026-10-0X.md`；10-06 全文 `DETAIL-2026-10-06-full.md`；
> 交接 `work/HANDOFF-2026-10-06-why-W1-collapsed.md`；任务 `ultragoal/2026-10-06-ghostlock-w2-reliability/`。

## ★★★ 里程碑：锁定 BL 下已取到 root（2026-10-07 03:53）—— **⚠️ 该发是 BFU 工况**
> 事后用 `state` 行核实：`memfree=223952 kB` = BFU。**交付工况（AFU）从未成功过**，
> 见下面「AFU 实测」。这条里程碑**不能当成交付证据**。
- 配置 = `GHOSTLOCK_PRESTEAL=2` + `GHOSTLOCK_W2_SECOND_FRESH=1` + `PAIRS=48` + `PRESTEAL_PAIRS=40`
  + `W2_SECOND=`空 + `KEEP_PERMISSIVE=1` + `MAX_ATTEMPTS=5`；payload **sha `d42fa491`（2,397,880 B）= `/data/local/tmp/gl218`**。
- 四重独立见证：①`gl.out` 首行 boot_id 与本发一致 ②`real_cred store verified: child real_cred uid 2000 -> 0`
  ③`W2 witness: beacon lead_uid=0` ④`[GLROOT] shell up`+`uid=0(root)`，且 **`/data/local/tmp/su -c id`
  以 uid 2000 发起得 `uid=0 context=u:r:magisk:s0`**。`waited 10900ms` ⇒ 11 s 闭合。
- 文档 `work/MILESTONE-2026-10-07-root.md`；证据 `work/MILESTONE-2026-10-07-root/` + `work/sweep-2026-10-07_034245/`。
- 残余崩点 `+0x1b0`/`+0x4b8` 未除 ⇒ **单发复现率约 1/5–1/3**（靠 `MAX_ATTEMPTS=5` 重试；sweep 命中自动停）。

## ★★★★★ 交付前提 = **AFU**（Steve 2026-10-07 纠正）—— 别再拿 BFU 的数当交付数
- Shizuku 路**结构上不能跑 BFU**（BFU 下 `ShizukuProvider` 不实例化）⇒ 交付工况就是 **AFU**。
- 两 regime **不可比**：BFU 刚开机、安静、空闲池健康（~210 MB）；AFU 用户 app 全在
  （实测 procs **425–531**、MemFree **27–170 MB**）、**空闲内存碎片化**——而这正是 reclaim 接头变难的原因。
- ⚠️ **`presteal-sweep.sh` 曾只等 `sys.boot_completed=1`（BFU 也成立）⇒ 2026-10-07 之前的所有批次
  （含 03:53 里程碑、21:43 的 1/4）全是 BFU 数。**
- **设备上真判据**：`dumpsys user | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p'` = **`RUNNING_UNLOCKED`**
  （重锁屏仍保持，只有重启才回 `RUNNING_LOCKED`）。❌ **`sys.user.0.ce_available` 本机不存在**（返回空）——
  用它当闸门会"永远拒绝"而不是"测一个"。
- 解锁序列（实测 `RUNNING_LOCKED`→`RUNNING_UNLOCKED`，+11 s）：`input keyevent 224` → `82`
  → `wm dismiss-keyguard` → `input text <PIN>` → `66`。**PIN 不入库**，只经 `UNLOCK_PIN` 传。
- `presteal-sweep.sh` 现有 **AFU 闸门**（`AFU=1` 默认 / `UNLOCK_PIN=<pin>`；不满足 exit 7），
  并打印 `[regime]`。**跑任何"率"之前先看这一行。**

## ★★★★★ settle 闸门确证是缺陷（2026-10-07），已改为**相对**判据
- 旧判据 = 绝对阈值（PSI 在 shell 域 DENIED ⇒ 退化成 `vmstat-pages/s<=80`）。真实归档读数
  **1461 / 1414 / 217 / 137** ⇒ **阈值不可达 ⇒ 每次靠 20 s 上限硬发 ⇒ 在 churn 里开火**。
  与既有记录吻合：**真达标 ⇒ 首次 walk 6/7；上限硬发 ⇒ 27/57**。
- 新判据 = **相对**（"当前样本在本次 settle 见过的最安静值 25% 以内"，floor=0，自校准无魔数）；
  新增指标 **`cpu-kwork-ji/s`** = `/proc/stat` per-CPU `system+irq+softirq`（**每个域都可读**）。
- ⚠️ **`sscanf(line+3, …)` 会把 CPU 序号吃进 v[0]**（正确是 `v[3]+v[6]+v[7]`）。
  第一版求和 `v[2]+v[5]+v[6]` = nice+iowait+irq ⇒ 读到 0 ⇒ **"永远安静"**（正是要消除的失效模式）。
  **通则：解析 `/proc` 行先确认第一个 token 是不是索引；绝对阈值换机器/换指标后必须重新验证可达性。**

## ★★★★★ AFU 实测：**0/5，签名单一 `+0x4b8`**（2026-10-07 22:36，`sweep-2026-10-07_223627`）
- `[regime] confirmed AFU (RUNNING_UNLOCKED) procs=421 MemFree:32264kB`。
  5 发全 PANIC：**4×`+0x4b8`**、1×`+0xe88`（BFU 批次是 `+0x1b0`/`+0x4b8` 混杂）。
- **有记录以来所有成功都是 BFU**：03:53 里程碑 `memfree=223952 kB`、21:43 成功发 `183128 kB`。
  AFU = **20 868–30 748 kB**。⇒ **里程碑是 BFU 里程碑；交付工况从未成功过。**
- **机制（AFU 必输）**：碎片化 ⇒ 我们的 order-2 UNMOVABLE 分配只能走 `__rmqueue_fallback()`；
  而 `steal_suitable_fallback()` 只在 `free_pages+alike_pages >= 512/1024` 时才改标 pageblock，
  **碎片化的 AFU 永远不满足** ⇒ 目标被释放的 4 页归档到我们弹不出的表。
  账本 D4 段**早就写了这条**。⇒ **`PRESTEAL=2` 在 AFU 同样救不了**（它依赖的正是这个条件）；
  10-07 的 D4 A/B **也是 BFU**，所以它的"有效"结论**不适用于交付工况**。
- ⇒ **"复现率"在 AFU 不是概率问题，是 0，是确定性失败。** 要解的是"AFU 下第一页为什么拿不到"。
- **DIAG=2 已排除一个机制**：`[slab] target window ... -> target slab discarded` ⇒ **目标 slab 确实被回收**，
  且 `reclaim: pairs=48 used=48 queued_frag_pages=1248 last_errno=0`。**不是"slab 没释放"**。
- ★ **数值上的决定差别**：AFU `zone_free` = **5217–7687 页**（BFU 45 518–60 118）；
  而 payload 自身需求 = reclaim 1248 块 = **4992 页** + presteal seed 1040 块 = **4160 页**
  ≈ **9152 页 > 整机空闲池**。`mm_struct` 种群两边相当（**不是**判别量）。
- **机制**：`steal_suitable_fallback()` 只在 `free_pages+alike_pages >= 512/1024` 时改标 pageblock；
  AFU 碎片化 ⇒ 永不满足 ⇒ 目标 slab 的 pageblock 是别的 migratetype ⇒ 它被 discard 的 4 页
  归档到我们 UNMOVABLE frag **弹不出的表** ⇒ 7/7 必输且确定。`PRESTEAL=2` 依赖同一条件 ⇒ 也救不了。
- **正在试的修法**：`GHOSTLOCK_BALLOON_RELEASE=1`（配 `BALLOON_MB`）——早分配、**在 mm_struct slab
  分配之前 munmap**，现场造出"近乎空"的 MOVABLE pageblock，让 fallback 的 `>=512` 重新成立。
  **判据：AFU 下 `+0x4b8` 不再 7/7；若崩点纹丝不动 ⇒ pageblock migratetype 不是 AFU 的决定变量。**
- ⚠️ **起飞前无法验证页归属**：`/proc/buddyinfo`、`/proc/pagetypeinfo`、`/proc/kpageflags`
  在 shell 域**全部 DENIED**；可读的只有 `/proc/zoneinfo`、`/proc/vmstat`、`/proc/slabinfo`。
- ⚠️ 本机 **没有 BTF**（`/sys/kernel/btf/*` 也是 Permission denied），vmlinux **无 DWARF**（只有 `.symtab`）。

## ★★★★★ AFU 实测：**0/13，且基线是"确定性输"**（2026-10-07 22:36–24:0x）
| 臂 | n | `+0x4b8` | `+0x1b0` | 成功 |
|---|---|---|---|---|
| **基线 `PRESTEAL=2`** (gl220) | **7** | **7** | **0** | 0 |
| balloon 12MB+release | 3 | 1 | 2 | 0 |
| balloon 4MB+release | 3 | 2 | 1 | 0 |
| `PRESTEAL=0` | 3 | 2 | 1 | 0 |
- `+0x4b8` = 页**不是**我们的（`x0=[x27+0x10]=0x0000007f…ff0` 用户栈地址，`x27` 每发不同）；
  `+0x1b0` = **写落地了**、页是我们的、但伪造对象没活过 PI 链。
- ⇒ **基线的 7/7 同一签名是配置特异现象**：动一下内存整形 `+0x1b0` 就出现（非基线 9 发里 4 发）。
- **已排除**：slab 没释放 ✗（`-> target slab discarded`）；churn ✗（settle 真等到安静 `cap=0` 结果不变）；
  **pageblock migratetype ✗（本轮按事先判据否掉**：12MB 臂看似有效，但 4MB 臂（不打破分配）
  `+0x4b8` 回到 2/3 —— 12MB 是"把钱花光"不是修好）；起飞前验证页归属 ✗（shell 域无 oracle）。
- **仍指向**：payload 工作集（≈9152 页 = reclaim 4992 + seed 4160）**> AFU 整机空闲池（5217–7687 页）**
  ⇒ **尺寸问题**，而所有尺寸旋钮都是在 BFU 下调的、从没按 AFU 重新推导。`[diag]` 佐证 `unrecl` +4880 页。
- **纪律**：不拿有利的那一臂当结论；否证要按事先写下的判据执行。

## 硬约束（Steve，反复确认）
- bootloader **保持锁定**；解锁**仅应急**；不写 `persist`；设备必须仍可用。
- 审查/研究：只出意见与判据，先问"该不该做"再问"怎么做"。git 只为**本地快照/回滚**。
- 要他动手的事（输密码、硬重启等）用 **AskUserQuestion 选项卡片**，别用正文打断。
- **没取得实质进展前不要中断会话**；同一轮里尽量走完"取证→改动→验证"。
- panic 预算每会话 30 封顶（本轮已重置）。

## ★★★★★ 设备存活纪律（最高优先级）
1. 设备必须时刻可用；每轮失败/重启后先确认 BT 正常（`dumpsys bluetooth_manager` = `state: ON` `crashed 0 times`）。
2. **BL 锁定时，改动除 `/cache` `/data` 以外任何分区 ⇒ 永久变砖**。
3. `blockdev --setro` 只是软闸门；真闸门 = **代码里根本不存在写 boot/init_boot/vbmeta/dtbo 的路径**。

## ★★★★★ 元规则（Steve）
- **不承认"偶然失败"**：上游 ~95% ⇒ 任何一次失败必须能指到"哪里不对"。**记成"概率/彩票"= 掩盖问题。**
- 不用"N 发统计出率"代替找根因；**默认假设是"我方实现错了"**；**率的结论必须先证明仪器可靠**。
- **先懂机制再实现**；与上游语义不同之处必须说清为什么。
- 批次漂移极大 ⇒ **一律交错配对设计（A/B 交替）**。报数前**全量枚举**，不许抽样估算。

## permissive 是受支持的正常状态（Steve 纠正）
- **不要**把 `enforce=0` 当紧急、**不要**为它自动重启（`PERMISSIVE_REBOOT=1` 可开）。
- 真正危险 = **`selinux_state.initialized` 的 bit0=0** ⇒ 新 inode 永久 `u:object_r:unlabeled:s0` ⇒ 已有 **parity 闸门**挡住。

## ★★★★★ app 侧的 root 通道（2026-10-07 打通，`RootChannel.kt`）
- **app 不能 exec `su`**：`run-as <pkg> /data/local/tmp/su -c id` → Permission denied（untrusted_app 不许 exec shell_data_file）。
- **但 app 能驱动 file channel**（`main.c:2448-2525`，纯文件 I/O ⇒ SELinux 只查 FILE 类）：
  写 `<nonce>\n<cmd>\n` 到 `<home>/.glreq`(0666) → payload `pread` 轮询、`sh -c` 执行、
  stdout/stderr → `.glout` → `.glstate = "<nonce> <rc>"`。**实测从 app 域**：`sn2 0` + `uid=0 … u:r:kernel:s0` ✓
- homes = `[Jailbreak.deviceFilesDir(ctx), /data/local/tmp]`（app 路 vs sweep/发布路，`GHOSTLOCK_PUBLISH_DIR`）。
- `RootProbe` 三级证据阶梯（**不要用自报 token 当唯一判据**）：
  **LIVE**（实跑 `id`，最硬）> **BEACON**（`uid_beacon` 的 `lead_uid=0`）> **STAGE**（自报）。
- ⚠️ **stage token 曾两边不一致**：Shizuku 路写 `ready`、app 域路写 `done`，而 `MainActivity` 比 `ready`、
  `JailbreakUiState` 比 `done` ⇒ 两个屏各自只认一条路。已统一 `TERMINAL_TOKENS`。
- ⚠️ 旧 beacon 文件可能是垃圾字节且**遮蔽**另一 home 的好 beacon ⇒ 解析不出字段就跳过该文件；
  LIVE 判据 TTL 12 s（> 7 s 轮询间隔）否则状态在"已越狱/未越狱"之间振荡。
- 验收：`adb -s <watch> logcat -s GhostLock | grep root-probe` →
  `ROOTED -- beacon(tmp): lead_uid=0` 与 `-- live: uid=0(root) … context=u:r:kernel:s0`。

## ★★★★★ 软重启（保留 root）—— 2026-10-07 实测通过
`(sleep 1; setprop ctl.restart zygote) >/dev/null 2>&1 &`（后台化：重启 zygote 会杀掉调用者自己）。
实测前后 `boot_id` **不变**、`uptime` 只 +68 s、`boot_completed=1`、`su -c id` 仍 `uid=0 context=u:r:magisk:s0`、
**三个 payload PID 原样存活**、BT `crashed 0`。⇒ **内核与 setsid 出去的 listener 不受 zygote 重启影响。**
app 内：Root 会话区"软重启（保留 root）"按钮 + "越狱后自动软重启"开关。

## 复现率：有限次跨启动自动重试（`Jailbreak.KEY_RETRY_BUDGET`，默认 0=关）
残余失败 = kernel panic ⇒ **重启前无法上报** ⇒ "上一 boot 的 stage 非终结"本身就是失败报告。
BootReceiver 只在此时消耗一次预算并重新 arm（成功即清零）。上限 3，**严防**变成无限重启环
（见 BootReceiver 里 2026-10-03 的 permissive 自杀环注释）。

## ⚠️ 环境：主机现在挂着**两个** adb 设备
手表 `C101X36101815`（dace）+ 一台 `RMX6688` 手机 ⇒ **所有 adb 命令必须 `-s C101X36101815`**。
- Shizuku 可授予的权限名 = **`moe.shizuku.manager.permission.API_V23`**
  （manifest 里 uses 的 `moe.shizuku.privileged.api.permission.API_V23` 不能 `pm grant`）。
- 设备上原有两个 ghostlock：`io.github.ghostlock.dace`（在用）与 `com.stevezmt.glwear`
  （`work/ARCHIVE/wear-glwear-2026-09-30` 旧版）⇒ **glwear 已于 2026-10-07 卸载**。

## 设备
- 构建 `TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 `user`/release-keys。
- **32 位用户空间 + arm64 内核**：无 `linker64` ⇒ payload 必须 `-static`。
- `MemTotal=1816976 kB=1774 MB`；`mm_struct` SLUB `obj 1024 / 16 per slab / order 2`（与 payload 日志一致）。
- `/proc/pressure/memory` 在 **enforcing 下对 shell 域不可读** ⇒ 影响 settle 判据。
- `panic_on_warn=0`/`panic_on_oops=1`；⚠️ WARN **不**必定致死（`brk #0x800` 常继续）。

## ★★★★★ settle 闸门
`util.c:681-691` 判据选择=“第一个可读来源胜出”（先 PSI）⇒ enforcing 下 PSI 被挡，静默退化成 `vmstat-pages/s<=80`；该阈值基本达不到 ⇒ 多数是 **cap(20 s) 硬发**。真达标 ⇒ W1 6/7；cap 硬发 27/57。

## ★★★★★ 回收机制（失败签名来源）
`util.c:174 presteal_pool()` + `2440-2630`：① 池持 **1040 个 order-2 块**；② **一次性释放**推 `pcp->count` 过 `high`，使紧接着的 free（目标 slab 4 页）走 `free_pcppages_bulk()` **进 buddy**；③ `sendmmsg` 48 对×26 frag = **1248 块**，赌其一是目标块；④ mcast stamp 写伪造 waiter。**frag 没拿到 ⇒ `+0x4b8`+用户 VA**。
- 最脆处 = **目标块落在哪个 CPU/哪条 pcp 链表**（PCP per-CPU；`discard_slab` 可能在子进程 CPU）。
- `GHOSTLOCK_PAIRS` 加宽**无用**。目标 slab 释放见证 `[slab] target window …` **只在 `GHOSTLOCK_DIAG>=2`** 打印。

## ★★★★★ 偏离账本（`util.c:19-92`）+ D4（已判定成立）
- D1 `presteal_pool()`（默认 1）；D2 `flush_pcp_burst()` pre-close（`FLUSH=0` 在 BFU 可复现 panic ⇒ **载重**）；D3 同函数 post-close（恒 `post=0` ⇒ 无效）。
- **D4**（`util.c:2078-2106`）：回收分配 order-2 **UNMOVABLE** frag，而释放的页按**所在 pageblock 的 migratetype** 归档 ⇒ 只在目标 slab 页处 UNMOVABLE pageblock 时才可能赢。**mode 1（历史默认）在 AFU 上"严格更差"**；**mode 2** 先分配 burst（偷+改标）再释放 ⇒ 确定性拿到。
- **判定：D4 成立**（`ARMS="1 2 0"` 交错，n=20，全 `enforce=1`）：mode 0 W1 2/5；mode 1 W1 9/9 但 `+0x4b8`×7（全用户 VA）；**mode 2 W1 5/6、W2 4/6、完整 3/6、panic 3/6**，`+0x4b8` 零次。文档 `ultragoal/…/deliverables/S3-presteal-mode-ab-result.md`。
- 口径：W1"46%"是跨所有批次/模式总数；**已收敛配置 W1 ≈ 87%（13/15），瓶颈是 W2**。

## 已修的 5 个真缺陷（本轮分水岭）
| # | 缺陷 | 证据 / 修法 | 效果 |
|---|---|---|---|
| 1 | 漏 `cleanup_page_prepare_state()` | 上游 `support/util.cpp:477` 开头两句都要调 | W2 落地 0/18→2/4 |
| 2 | `FAKE_TASK_USAGE_OFF` 0x40 应为 **0x38** | `get_task_struct`/`put_task_struct` 反汇编 `add x8,x0,#0x38` | `+0xe88`/`+0x13fc` 归零 |
| 3 | `stage_verify_ok(NULL)` 乐观返回 1 ⇒ 预检查伪造成功 | 改为返回 `g_last_write_routed` | real_cred stage 真的会重试 |
| 4 | `verify_w2_stage` 的"管道无答案"当失败 ⇒ `W2: cred` 重复写 5 次 | 回落父侧 **`CapEff`**（shell=0、init_cred=满） | 消除重复写、不再拖过 45 s 预算 |
| 5 | `real_cred`(+0x790) 从未被真写 | 启用 **`GHOSTLOCK_W2_SECOND_FRESH=1`**（独立 stage，`main.c:5419`） | cred 对闭合 ⇒ doors open |
- **通则：fake 对象里每个被解引用的字段都必须逐条对着内核反汇编核**（HackTricks 判据："a malformed waiter normally crashes before the useful erase operation"）。

## ★★★★★ 判据速查 / 仪器纪律
| 想回答 | 看什么 |
|---|---|
| W1 落没落 | `mcast route won seq=1 walk#1` |
| W2 cred / W2b | `… walk#2` / `W2b repair routed=1` + `witness … -> HIT`（`MISS(buddy)`=没落） |
| **写是否真生效** | **独立见证**（`/proc/<pid>/status` 的 `Uid:`、`getuid()`）—— `route won` ≠ store 落到 target |
| **cred 写落没落** | `getuid()` 出现 **`0xFFFFFF80`** = 已落地；`cred pair never closed (cred=… real=…)` 给两侧真值 |
| 崩在哪个 stage | 最后一个 `=== <stage> ===` + 随后 `walk#N` |
| 崩因 | pstore `pc :` + 故障地址是否**用户 VA** |
| **这一发 panic 没有** | **先比 `boot_id`**；`ro.boot.bootreason` |
- 符号：`rt_mutex_adjust_prio_chain`=`0xffffffc0097376bc` 长 `0x14c0`；`rb_erase`=`0xffffffc008a45748`；`init_cred`=`ffffffc00ab7cab8`；`init_task`=`ffffffc00abc26c0`；`selinux_state`=`ffffffc00ad240f8`。工具 `work/crash-parse.py`（**按线程**归因，报 initiating/terminal 两 pc）。
- ⚠️ pstore 第一条 `pc :` 不是致命项（每发先出现无关 `WARNING … __alloc_pages_slowpath+0xa68` = `WARN_ON_ONCE_GFP`）。
- ⚠️ **判定字符串绝不能"多命令往返+按行号取"**（曾伪造 `DOORS OPEN`）。设备端**自带标签**、主机**按标签**读、计数取**末尾数字**、解析不出**重试不猜**。
- ⚠️ **先问"这一发 panic 没有"（`boot_id`），再看崩点**。

## 崩溃签名（指令级核实）
| pc | 指令 | 语义 | 类别 |
|---|---|---|---|
| `+0x4b8` | `ldr x8,[x0,#0x38]`（`x0=[x27,#0x10]`） | 取"下一个 waiter"的 `->lock`；故障地址是**用户 VA** | **回收 miss** |
| `+0x1b0` | `ldar w8,[x27]`（`x27=[x28,#0x38]`） | NULL 解引用；`x28` 在 vmalloc/内核栈 ⇒ 栈上真 waiter 且 `lock==0` | **不是 miss** ⇒ 写成功但 PI 链后续遍历不自洽 |
| `+0xe88` | `brk #0x800` | `refcount_inc()` 打在 `usage==0` ⇒ `get_task_struct(owner)` 的 owner 已死 | 同上 |
`waiter` 布局（指令验证）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `ww_ctx`@0x48。

## ★★★★★ 两个 cred 指针（离线定案）
- `proc_pid_status` @ `0xffffffc00864c8f4` 用 **`task+0x790`（real_cred）** 打 `/proc/<pid>/status` 的 `Uid:`。
- `__do_sys_getuid` @ `0xffffffc0081663c4` 用 **`task+0x798`（cred）**。常量冲突：`target.h` 0x820 / runtime 兜底 0x900 / **dace 条目 0x798（胜出）**。
- **`commit_creds()` 有 `BUG_ON(task->cred != old)`（`old=real_cred`）⇒ 两个指针必须相等**（实测 `commit_creds+0x47c` oops）。成功标记 = `main.c:3206` `[GLROOT] payload: doors open`。

## ★★★★★ 最后一公里 = `real_cred` 从未被写
- 修好前：`cred pair never closed (cred=4294967168 real=2000)`（`0xFFFFFF80` 是 `main.c:4054-4066` 的"cred 换成功"签名 ⇒ cred 落地、`real_cred`(+0x790) 未写）；子进程硬失败（`main.c:2969-2971` `_exit(3)`）。
- **正解 = `GHOSTLOCK_W2_SECOND_FRESH=1`**（独立新页 + 重试）。⚠️ **不要**用 `W2_SECOND=realcred`（同页第二枪，`main.c:5375-5389` 记为本机确定性失效 6/6）。`W2_SECOND` 保持**空**。`PAIR_WAIT`(4570，默认 450=45 s)。
- **Plan B（若 cred 门再关）**：HackTricks 终点 = 伪造 `work_struct`/`subprocess_info` 让已有 worker 执行 `call_usermodehelper_exec_work`，helper 继承内核/init 凭据、**不改 cred 对象**。
- 对照 `JoinChang/ghostlock-oneplus`：只写 2 次（`enforcing=0`+`task->cred`），**不写 real_cred**（它走 `ksud late-load`）。**我们走 self-commit，必须两个都写。**
- `proc_status_of()` **成功返回 1（不是 0）** —— 调用方别写反。

## 上游 W2 语义（与我方**逐项一致** ⇒ 页内容/形状不是病根）
`memory/payload_builder.cpp`：值写（`preserve_child`）恒用 `{pc=value, rb_right=0, rb_left=target}`（shape B）；`Credential` ⇒ `fops = payload_base+CRED_COPY_OFF` + 填 cred 副本；`parent = target-8`。上游注释："The relink's second write lands in `*(value+8)`: cred image on W2, page rb_root at 0." ⇒ **W2b 修 `init_cred+8` 就是修这个连带写。** 我方 `util.c:1366-1419` 与之逐项相同，`util.c:1537 upstream_shape=1` 默认。地址与日志逐字节一致（本 boot slide=0）⇒ **排除**：页内容/shape 不同、`init_cred` 地址错、`mcast_waiter_off=0x60` 错。

## 写入原语 / 偏移
- **值写**（leaf=0）node=`{pc=value, rb_right=0, rb_left=target}`；**零写**（leaf=1）node=`{pc=target-8,0,0}` ⇒ `*(target)=0`。
- 连带写：shape B ⇒ `*(value+8)=target`；shape A ⇒ `*(value)=target-8`。W1 value=`base+0x100`（页内，无害）；W2 value=`init_cred`（`.data`，有害，靠 W2b 修）。
- 偏址：`pi_waiters` 0x898 / `rb_leftmost` 0x8a0 / `pi_lock` 0x884 / `pi_top_task` 0x8a8 / `pi_blocked_on` 0x8b0 / `cred` 0x798 / `real_cred` 0x790 / `comm` 0x7a8 / `seccomp` 0x860 / `mcast_waiter_off` 0x60 / `mcast_buffer_size` 264。
- `GHOSTLOCK_MCAST_SHAPE` 只控制 **stamp** 三元组形状（`fops.c:550-555`）；页内 pi_tree_entry 由 `util.c:1537` 决定。`GHOSTLOCK_MOVRECLAIM=512` 单独开**无效**（0/4）。

## 运行域：shell vs app
- **W3（摘 seccomp）不是 exploit 要求，是 `untrusted_app` 域要求**；shell 域跑时 payload 自走 `skipping W3`。
- **adb 路 vs Shizuku 路身份逐项相同**（`uid=2000`/`u:r:shell:s0`/`Seccomp=0`/同 elf），差别只在**谁 fork 它**与喷洒前机器历史。⚠️ 分路 W1 率是**跨 payload 版本**的，**不要引用**。

## 配置 / 配方 / 构建
- **当前最佳**：`PRESTEAL=2` + `route=multicast` + `PAIRS=48` + `PRESTEAL_PAIRS=40` + `W2_SECOND=`空
  + `W2_SECOND_FRESH=1` + `KEEP_PERMISSIVE=1` + `MAX_ATTEMPTS=5`。
- 配方唯一规范源 `work/recipe/dace-5.15.144.env`；**app 的 asset 是从它生成的**：
  改完必须 `bash work/recipe/sync.sh` **再重建 APK**。
- ★★★★★ **2026-10-07 的真因：源配方长期是旧的**（`W2_SECOND=realcred` + `FRESH=0` = 本机确定性失效 6/6），
  而 `presteal-sweep.sh` 只在**它自己的副本**上 `sed -i` 覆盖成实测值 ⇒
  **"sweep 能成、app 不成"的差别就是这一处**。已修。判据：APK 内
  `assets/ghostlock/recipe.env` 有 `GHOSTLOCK_W2_SECOND_FRESH=1` 且**不含 `realcred`**。
- ★★★★★ **重装前必须比 payload sha**：APK/jniLibs 应是已验证的 **`d42fa491`（2,397,880 B）**；
  2026-10-07 设备上装的是旧的 `ae8c9d84`（2,396,416 B）⇒ app 路还缺那 5 个修复。
  判据 `unzip -p app-debug.apk lib/armeabi-v7a/libghostlock64.so | sha256sum`。
- `SETTLE_MAXMS` 默认 20000、`SETTLE_QUIET=3`、`SETTLE_WINDOW=5000`、`SETTLE_MINMS=3000`。
- env 白名单 63 键（`main.c:4549-4680`）：`DIAG` `PRESTEAL` `PRESTEAL_HOLD` `PRESTEAL_PAIRS` `MOVRECLAIM` `MCAST_SHAPE` `MCAST_TRIPLE_OFF` `W2_SECOND` `W2_SECOND_FRESH` `PAIR_WAIT` `SENDS` `SENDM` `CORE` `CONSUMER_CORE` `W2_TARGET` `W1_LEAF` `OWNER_POOL` `INIT_PARITY` `TICK_LOG`。
- **改了源码必须 `bash work/build_runner.sh --rebuild`**；构建后**一律比 sha256 与 APK 内大小**（AGP 会把 payload 从 2.4 MB 剥到 598,768 B；判据 `7z l app-debug.apk | grep libghostlock` = jniLibs 源大小）。
- 推送：`adb push … /data/local/tmp/glNNN` + `chmod 755` + `sha256sum` 核对。扫描器：adb 路 `work/presteal-sweep.sh`（支持 `EXTRA_KV`）、`work/presteal-mode-ab.sh`、Shizuku 路 `work/shizuku-hunt.sh`。配方推送必须**端到端判据**（比较两侧有效键数）。

## 解锁 / BFU
- `input keyevent 224`(WAKEUP，幂等) → `82`(MENU) → `wm dismiss-keyguard` → `input text <PIN>` → `66`。⚠️**不要用 `26`(POWER)**。**PIN 不入库**，只用 `UNLOCK_PIN` 传。
- **Shizuku 路必须 AFU**（BFU 下 `ShizukuProvider` 不实例化）。判据 `sys.user.0.ce_available=true`。
- 起服务：`adb shell <apk>/lib/arm/libshizuku.so`；`pm grant <包> moe.shizuku.manager.permission.API_V23`（**先授权再起服务端**）。
- **UI 入口已接线**：主按钮与干跑入口都走 shell 分支，autorun 默认 `route=shizuku`（`--es route app` 仍可达）。

## 五个"不许再用"的坏判据
1. `ls /data/app/*/<pkg>*` 无信息量；**只有 `pm path <pkg>` 算数**。
2. 经 root 通道（`u:r:kernel:s0`）跑 `pm path` 是**假阴性**。
3. "root 调用者的 `magisk su` 成功"证明不了 su 门通 ⇒ 必须用 **uid 2000** 测。
4. "app 私有日志 chmod `o+r` 让 `adb shell` 直读"是死路（挡的是 SELinux）；只走**宿主侧 tag 过滤的 `adb logcat`**。
5. **"native log 里有内容" ≠ "这一发跑过"**：先对 **mtime / payload pid / status**。

## 静默回退地雷（均实测）
1. `build_runner.sh` 默认 `PROVEN` ⇒ 改源码必须 `--rebuild`。4. AGP 会静默 strip payload。
2. 配方推送曾静默失败（`MSYS_NO_PATHCONV=1` + 暂存写宿主 `/tmp` + `>/dev/null` 吃错）。**MSYS 路径地雷已犯 4 次** ⇒ 跨宿主/设备的判据必须端到端。
3. `hunt.sh` 曾把 adb 抖动当 panic 并 break（已修）；`presteal-sweep.sh` poll 曾每 tick 3 次往返（已改单次+按标签）。
5. 判定字符串按位置拼接会伪造成功。
6. **配方/asset 漂移（2026-10-07 实际发生）**：源 `work/recipe/*.env` 与 app 内 asset 是**两份**，
   改了源不跑 `sync.sh`、不重建 APK ⇒ app 一直跑旧配置。**改配方后三件事缺一不可**：
   `sync.sh` → 重建 APK → 比 payload sha。

## 已否证 / 已作废（勿再引用）
`SETTLE_MAXMS=6000` · `ROUTE=tcp` · `MCAST_STAMP=upstream` · 提高 `PRESTEAL_PAIRS`(80/160) · 加宽 `PAIRS` · `am kill-all` · MOVRECLAIM 单独 · **"W1 只有 15%"（读错文件）** · **"adb 路 0/4 证明 launcher 无罪"（依据无效）** · **"Shizuku 只有 14%"（跨 payload 版本）** · **"2048 MB ⇒ 内存假设"**（每发都见 176–290 MB ⇒ MemFree 量级**不是**判别量）· **"slab 几何算错"** · **"起跑 permissive 利于 W2"** · **所有起跑状态量**（`boot_ms`/`procs`/`memavail`/`zone_free`/`pcp_*`/`mm_struct` 数/`alloc_pages_per_s`/`retries`/futex 耗时 —— 全部 |Δ|<40% 且不单调）· **"shape B 让 miss 不崩"**。
**已证实有效**：补 `cleanup_page_prepare_state()` · `W2_SECOND=` 清空 · `W2_SECOND_FRESH=1` · `PRESTEAL=2` · 三个扫描器的仪器修复 · 跳过 `keyevent 26`。

## 会话级 Magisk root（2026-10-05 21:47，Enforcing 下存活）
`work/glstage.sh` + `work/tools/magisk_from_app.sh` + `work/magisk-up.sh`；里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`。
**唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）。验收：`su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0`；蓝牙 `crashed 0`。

## 版本控制
- 工作区根**已是本地 git 仓库**（`.gitignore` 排除 `*.zip`/`*.img`/`fw/`/`build/`/`bench-*`/`sweep-*`）。子仓库：`work/tools/ghostlock-app`、`work/GhostLockApp`。提交一律 `-c commit.gpgsign=false`。
- 重装 APK 后需**重新授权**：`pm grant io.github.ghostlock.dace moe.shizuku.manager.permission.API_V23`。
