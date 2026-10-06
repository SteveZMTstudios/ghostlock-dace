# HANDOFF 2026-10-06 — 为什么今天 W1 崩掉，以及修了什么

## 一句话

**今天的 W1 不落地是「回收没命中」（reclaim miss），与 launcher 无关、与配方无关、与 payload 路径无关；
唯一能左右它的是机器状态，而代码只给出一个相关旋钮 `GHOSTLOCK_PRESTEAL_PAIRS`。**

同时修掉了一个真缺陷（W2b repair 只有一次机会）和一个仪器缺陷（hunt.sh 把 adb 抖动当 panic）。

---

## 1. 根因（可证伪判据）

### 判据：`+0x4b8` 的故障地址是**用户 VA**

```
Unable to handle kernel read from unreadable memory at virtual address 0000007fd16cafbf
user pgtable: 4k pages, 39-bit VAs
pc : rt_mutex_adjust_prio_chain+0x4b8/0x14c0
```

`+0x4b8` 是 `ldr x8,[x0,#0x38]`，而 `x0` 来自伪造 lock 的 `waiters.rb_leftmost`。
**用户 VA 出现在这个寄存器里，只能说明那张物理页里仍是旧的 `mm_struct` slab 数据
⇒ 页没有被 payload 回收。** 不是地址算错，不是形状不对。

### 三条路同一签名（所以不是入口的问题）

| 路径 | 证据 | 签名 |
|---|---|---|
| Shizuku（app→UserService） | `bench-2026-10-06_153636_hunt/attempt-1.ramoops.txt` | `0000007fd16cafbf` + `+0x4b8` |
| **adb（无 app、无 Shizuku）** | 直读 `/sys/fs/pstore/dmesg-ramoops-0`，`Comm: gl212` | `0000007fd92b1028` + `+0x4b8` |
| 归档（2026-10-04） | `bench-2026-10-04_223748` | `0000007fc18b5fbf` + `+0x4b8` |

另一类是 `addr=0` + `+0x1b0`（`waiter->lock == 0`）。

### 代码自己写明这件事不可救

> `prepare_kernel_page ok` … does NOT verify that the reclaim actually got `base` back
> -- the payload page has no witness anywhere in the chain.
> **A miss therefore always ends in a panic.**

（`src/core/util.c` 的注释，紧挨着 `prepare_good_kernel_page()` 的说明。）

---

## 2. 率（**本节已于 18:0x 更正**）

> ⚠️ 初版写的"今天 W1 只有 15%"是**测量错误**。用可靠仪器（payload 直写日志能存活 panic）重测：
> **adb 路 W1 落地 3/6（presteal 40）～5/6（presteal 80）**，与归档 67% 同量级。
> 低值来自**读错文件/读错时机**（adb 路的 `gl.out` 每发被删；Shizuku 路的 `.ghostlock_native.log` 不含同样的行）。
>
> 另一条同等重要的仪器教训：**`write LANDED` 不是"这次写落地"的判据** ——
> W1 之后 `enforce` 恒为 0，所以之后**每一次**写的 ckpt 都会打印它。真判据是 `mcast route won ... walk#N`。

**presteal 扫描（adb 路，`pairs=48`，第二枪关闭，每值 6 发）**

| presteal | W1 落地 | W2 落地 | 跑完（无 panic） | 主要崩点 |
|---|---|---|---|---|
| **40（默认）** | **3/6** | **1/6** | **1/6** | `W2: cred` 的 walk：`+0x4b8` + **用户 VA** |
| 80 | 5/6 | 0/6 | 0/6 | 同上（5/6 死在 W2 cred） |
| 160 | 0/6 | 0/6 | 0/6 | W1 就崩（`+0x1b0` / `+0x4b8`） |

⇒ **默认值 40 已经是三者最优，调高只会更差。这个旋钮不是救命稻草。**

**已被否证的两个候选**：

* `GHOSTLOCK_SETTLE_MAXMS=6000`（我今天为了压缩发射链加的）：恢复配方默认 20000 后仍 0/2。
* `GHOSTLOCK_ROUTE=tcp`：3 发 `route won`=0、`write LANDED`=0，比 multicast 更差。

**几何逐字节相同**（成功发 vs 今天失败发）：

```
reclaim: pairs=48 used=48 queued_frag_pages=1248 attempts=48 last_errno=0
         flush_poked(pre=8 post=8) pool(held=1040 seed=0 rel_pairs=40) mov_pages=0
geometry slab_order=2 slab=16384 objs_per_slab=16 frag=16384 send=20096 (pre/post=32 spray=272 prepare=256)
mcast shape=A tri=0 pc=ffffff8002d240f0 right=<page+0x100> left=0
startup limits NoNewPrivs=0 Seccomp=0 Seccomp_filters=0
```

⇒ payload 路径无罪；差别纯在机器状态。

---

## 3. 唯一相关的旋钮（代码指明的）

* **加 `GHOSTLOCK_PAIRS` 无用** —— 注释原话：
  > A block parked on a mismatched pcp pindex is unreachable by any amount of extra
  > allocation, **which is why widening `SKB_RECLAIM_PAIRS` alone was never going to fix this.**
* **真旋钮 = `GHOSTLOCK_PRESTEAL_PAIRS`**（default `SKB_PRESTEAL_PAIRS=40`，max `256`）：
  > 它决定 slab 分配是**直接从 UNMOVABLE pageblock 得到服务（by construction）**，
  > 还是得赌 `__rmqueue_fallback()` 去改标一个偷来的 pageblock。

  扫描 56 / 80 / 120 三发**无救援迹象**（用修好之前的 hunt.sh，所以"t=10s"不可信，但"确实 panic"由 pstore 证实）。
  在 15% 基线下 3 发证明力有限；要下结论需按值各跑 N≥6。

---

## 4. 今天修掉的东西

### 4.1 真缺陷：W2b repair 只有一次机会（已修，效果待验证）

* `main.c:5340` 的 repair 用的是裸 `do_one_write` = **一次机会**；W1/W2/W3 全走 `retry_write_stage`（15 次重新 spray）。
* 实测（`bench-2026-10-06_144005_hunt/attempt-3`）：一次 `witness MISS(buddy)` ⇒ `REFUSING to ignite` ⇒
  `W2b repair routed=0` ⇒ **repair 被静默放弃** ⇒ `init_cred+8` 的垃圾 gid 留着 ⇒ root 通道起不来
  ⇒ restore agent 60 s 超时 ⇒ **设备被留在 permissive**。
* **已改成** `retry_write_stage("W2b: repair init_cred+8", rep, 1, 15, 100000, NULL, NULL, 1)`，
  并改报 `g_last_write_routed`（`verify==NULL` 时返回值乐观）。
* 重建 sha `241ccdd2…`（旧 `0a7f8245…`），APK 内 payload 未被 strip（2,396,992 B）。

**★ 已在现场验证生效**（`work/sweep-2026-10-06_172125/presteal40-a5.log`）：

```
[*] W2b: repairing init_cred+8 (the cred swap's collateral)
[*] W2b: repair init_cred+8 attempt 1/5                    ← 以前没有这行（一次性 do_one_write）
[-] witness[...]: page ... is NOT ours -- REFUSING to ignite on it (retry_write_stage will respray)
[-] W2b: repair init_cred+8 attempt 1 route failed; backing off
[*] W2b: repair init_cred+8 attempt 2/5                    ← ★ 现在会重试
[*] W2b repair routed=0
```

⇒ 行为从"一次 MISS 就静默放弃"变成"重试"（**修复成立**）；但那几发**每次都 MISS** ⇒ 仍 `routed=0`。
⇒ 这一发没有 panic，跑完全程（`[T+117902ms] exploit complete`），失败点只剩 `NO root channel reachable`，
而它的上游原因正是 `init_cred+8` 没被修复（垃圾 gid）。

### 4.2 顺序缺陷：配方默认的第二枪挡死 repair（尚未改配方，只用环境变量绕开）

`recipe/dace-5.15.144.env:44` 的 `GHOSTLOCK_W2_SECOND=realcred` 让"同页第二枪写 real_cred"
跑在 `do_one_write` **内部**，而 repair 在 `retry_write_stage` **返回之后** ⇒ **第二枪先 panic，repair 永远轮不到**。

**关掉它（`GHOSTLOCK_W2_SECOND=`）后，第一次跑完了整个 exploit 路径**：

```
write LANDED = 2
[*] [T+118871ms] exploit complete
[-] restore agent: 60 s timeout, still permissive
[-] SELinux restore through root FAILED (enforce=0 checkreqprot=1)
[-] NO root channel reachable (file channel rc=5, socket unreachable); withdrawing su
[-] SELinux left permissive ...
```

⇒ 剩下的失败点只有"root 通道没起来"，而它的上游原因正是 4.1 那个被放弃的 repair。

### 4.3 仪器缺陷（2 个，1 个已修）

* **`hunt.sh` 写死 `GHOSTLOCK_PAIRS=8`**（已知"只撞运气"值）⇒ 走它必须显式传 `GHOSTLOCK_PAIRS=48` 压回。
* **已修**：第一个轮询读到不可解析的 `boot_id` 就立刻判 `PANIC ((adb lost))` 并 break。
  实测是**假阳性**：那一刻 payload 的 spray 正压着设备，adb 抖了一下；pstore 显示真 panic 在 uptime 231 s。
  修法：重读一次，仍失败就看 `sys.boot_completed`，设备还活着就 `continue`。
* 附带：adb 路的 `gl.out` 会被 panic 吞掉（块缓冲），**看现场必须读 pstore**。

---

## 5. 设备状态

* 今天约 40 次 panic 重启，**每次自愈**：现 `Enforcing` / `locked=1` / BT `state: ON crashed 0` / 无 `su`、`.gllive` 残留。
* 一次真事故：v33 那发跑完但 root 通道没起，**把设备留在 permissive ~15 分钟**（audit 洪水 / watchdog / unlabeled inode 风险）。
  已 `adb reboot` 恢复。`echo 1 > /sys/fs/selinux/enforce` 在 shell 域被 SELinux 拒，只能重启。
* `shizuku-hunt.sh` 已加"permissive 自动纠正"：每发结束查 `getenforce`，非 Enforcing 就自动重启。

---

## 6. 未决 / 下一步选项（**18:0x 已更新**）

1. ~~presteal 扫描~~ —— **已做完，结论是否定的**（默认 40 最优，见 §2）。**不要再花设备预算在这上面。**
2. **主嫌疑：`trimMemory()`（`am kill-all`）**。证据：adb 路**带** kill-all 的那批 W1 落地 **0/4**，
   **不带**的那批（本次扫描）**3/6–5/6**；而 Shizuku 路（我给它加了 `trimMemory()`）**0/21、全死在 W1**。
   ⇒ 最便宜的决定性 A/B：给 `trimMemory()` 加 `GHOSTLOCK_UITRIM=0` 开关（读 `envBlob`，约 3 行 Kotlin），
   同一 Shizuku 路对比 N≥6。**这条同时回答你开场那个"为什么现在要重走 elf 路线"的问题。**
3. **改配方**：把 `GHOSTLOCK_W2_SECOND=realcred` 从默认里去掉（或让 repair 插到第二枪**之前**）。
4. **重新审视 reclaim / 自检**：W1、W2 cred、W2b repair **都无法自检**（witness 需要已 root 的子进程读
   `/proc/kpageflags`）⇒ 每次 miss 只能换页重来。任何能"先验证再点燃"的思路，价值都大于调旋钮。

## 7. 20:0x–20:4x 追加：app 入口改线 + 三个假设的取证 + 阻塞再收敛

### 8.1 app 界面入口已接到 shell 分支（已构建/安装/端到端验证）
- 主按钮 `onRunNow` → `runViaShizuku()`；**干跑入口 `runDryNow()` 也改**（它原先在 autorun 之前 `return`，
  会让 `--ez dryrun true` 静默测到 App 域 —— 我第一次验证就栽在这）。
- `MainActivity`/`RunActivity` 的 autorun 默认路由 `"app"` → **`"shizuku"`**（显式 `--es route app` 仍可用）。
- 原 "Shizuku 运行" 按钮改为 "App 域运行 (旧分支)" 次级按钮。
- 验证（**不带 route 参数**）：`route=shizuku status=READY` → `Shizuku ready: uid=2000 Seccomp=0 u:r:shell:s0`
  → `exec …libghostlock64.so --dry-run` → `dry-run: target recognised` → `rc=0`，**无 `ExploitService` 行**。

### 8.2 三个假设的取证（逐条，含否证）
| 假设 | 证据 | 结论 |
|---|---|---|
| 2048MB 内存 ⇒ W1 失败未必与状态有关 | `MemTotal=1816976 kB=**1774 MB**`，payload `dram=1774 MB` 一致 | **排除**（2048 是标称容量，carveout 后内核只见 1774） |
| direct-map end `0xddcc8000` 可疑 | `IDENTITY_START + 2*dram`，注释带 2026-09-30 实测（1× 放进 26.7 GiB 假碰撞） | **故意为之，非 bug** |
| slab 几何 / "取址算错" | `/proc/slabinfo`: `mm_struct obj=1024 objs/slab=16 pages/slab=4(order=2)`；offsets `.mm_struct_sz=0x400` `.mm_slab_order=2`；日志 `objs_per_slab=16` | **三处一致 ⇒ 几何正确，排除**。发现仅"走 offsets 时跳过 slabinfo 交叉校验"的**防护缺口**（值本身是对的） |
| "动态取址"该做 | payload **已有**：beacon `leaf dir probe` 用 `lead_comm` 长度判 `[target]` vs `[target+8]` | **机制存在但从未触发过** ⇒ 真缺口（见 8.3） |
| 起跑 permissive 是否影响 W2 | enforce=0 组 W2 落 1/2；enforce=1 组 1/2 | **无相关，排除** |

### 8.3 ★★★★★ 阻塞再收敛：墙在"**第 2 次 prepare**"
`EXTRA_KV="GHOSTLOCK_W2_TARGET=off:7a8"` N=6（诊断靶已生效：`W2_TARGET override -> …a8 (NOT the child's cred)`）：
- **5/6 发 W1 落地**（`route won seq=1 walk#1`）；
- **4/4 有日志的发全部死在 `walk#2` 的 `seq=1`**（`mcast route seq=1 walk#2 … calls=0 success=0` → 崩）
  ⇒ **W2 那张新页回收 miss，store 根本没轮到**，所以"写 comm 并回读"的诊断**始终没被执行到**。
- 结构性原因：**W2 阶段没有可用见证**——witness 要子进程已 root，而 W2 的目的就是让子进程 root
  （`witness[W2: cred]: no worker yet (child not rooted) -- page … unverified`）
  ⇒ **W2 一旦拿到不是我们的页，就无法拒发**，只能崩。
- 清理层已与上游对齐（`close_reclaim_sockets` + `cleanup_page_prepare_state`），**所以不是清理缺口**。
- 剩余候选：① 移植上游"**每页自带 reclaim socketpair**"（`PayloadPage.reclaim`）；② 找出第 1 次与第 2 次 prepare 的剩余差异。

### 8.4 工具（已修，防我反复踩的坑）
`hunt.sh`：每发归档 `hunt-evidence/aN.gl.out` + `aN.ramoops.txt` 并打印该发 banner；
打印**全量**设备配方（`grep '^GHOSTLOCK_'`）。`presteal-sweep.sh`：新增 `EXTRA_KV`（分号分隔任意覆盖键）。
**通则：任何"读设备文件得结论"前，先判该文件是否属于本次运行（mtime/banner/boot_id）。**

## 8. 快照

```
work/tools/ghostlock-app  4975316  (payload: main.c 的 repair 改动; GPG 签名显式关闭, pinentry 超时)
work/GhostLockApp         5fc0c34  (app: Shizuku 接线 + UserService trimMemory + UI)
```

---

## 9. 21:0x 追加：一个假设被否证，一处对比被证明是混淆

### 9.1 `am kill-all` 假设：**否证**（`sweep-2026-10-06_205534/`）

`presteal-sweep.sh` 新增 `TRIM=1`（adb 路 + **发射前** `am kill-all`），gl213、presteal=40、N=6，发射前 MemFree 218–245 MB：

| 发 | W1 | W2 | witness HIT | 走到 | 崩点 |
|---|---|---|---|---|---|
| a1 | ✓ | ✗ | – | W2 cred | `+0x4b8` |
| a2 | ✓ | ✗ | – | W2 cred | `+0xe88` |
| a3 | ✓ | ✗ | – | W2 cred | `+0x4b8` |
| a4 | ✗ | ✗ | – | W1 | （无 pc） |
| a5 | ✓ | ✓ | **1** | **W2b repair —— 走完全链** | `+0x1b0` |
| a6 | ✓ | ✓ | **3** | W2 cred 重试 | `+0x1b0` |

⇒ **W1 4/6、W2 2/6**，与无 trim 基线（9/10、2/10）同量级；a5/a6 还是至今走得最远的两发（`route_won=3/4`、witness `HIT` 出现 1/3 次）。
⇒ "kill-all 一次释放所有 cached 进程的 `mm_struct` ⇒ SLUB 空闲对象暴增 ⇒ 回收 miss" 这条机制假设**不成立**。
⇒ 顺带发现：**当前主导崩点已从 `+0x4b8` 转到 `+0x1b0`（`waiter->lock==0`），而且发生在 W2 cred 自己的 walk 上，不是 W1。**

### 9.2 ★ 之前那张"adb 67% vs Shizuku 14%"的表是**跨 payload 版本**的比较 —— 不成立

逐批核对 Shizuku 的 21 发用的是哪份 payload：

| 批次 | 时间 | payload | 依据 |
|---|---|---|---|
| 130343 / 131318 / 140101 / 144005 | 13:03–14:42 | 旧版（`0a7f8245`） | 144005 的 W2b 段只有 `=== W2b: repair init_cred+8 ===`，**没有** `attempt 1/5` ⇒ 还是一次性 `do_one_write` |
| 151115 / 152424 | 15:11 / 15:24 | `241ccdd2` | 有 W2b-retry，**仍无** `cleanup_page_prepare_state()` 修复 |

**含 cleanup 修复的 payload（`0b345df0` / `ae8c9d84`）从未走过 Shizuku 路。**
⇒ 唯一同二进制的数据点只有 `241ccdd2`：adb **13/23** vs Shizuku **0/6**（n=6，落不出结论）。

### 9.3 因此正在做的重测

Shizuku 路 ∩ 当前 payload `ae8c9d84` ∩ `GHOSTLOCK_PAIRS=48` ∩ `GHOSTLOCK_W2_SECOND=` 清空，N=6。
判据 `mcast route won seq=1 walk#1`；结果出来前**不得**再引用 14% 这个数字。

### 9.4 本日被否证的完整清单（别再重跑）

`SETTLE_MAXMS=6000` · `GHOSTLOCK_ROUTE=tcp` · 提高 `PRESTEAL_PAIRS`(80/160) · 加宽 `GHOSTLOCK_PAIRS` · **`am kill-all` 毒化喷雾** · "2048 MB ⇒ 内存假设" · "`mm_struct` slab 几何算错" · "起跑 permissive 利于 W2"。

**已证实有效**：补 `cleanup_page_prepare_state()`（W2 落地 0/18 → 2/4；首次 `witness HIT` / `W2b routed=1` / `exploit complete`）· `W2_SECOND=` 清空（否则第二枪挡死 repair）· `hunt.sh` 的假 panic 与写死 `pairs=8` 两处工具缺陷。

---

## 10. 21:3x–21:4x 追加：崩点在指令级钉死 —— **两类崩点是两种机制**

离线反汇编（项目里已有符号化内核，**以后直接用**）：

```bash
NDK=/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/windows-x86_64/bin
"$NDK/llvm-nm" fw/vmlinux.elf | grep -w rt_mutex_adjust_prio_chain     # ffffffc0097376bc, 长 0x14c0
"$NDK/llvm-objdump" -d --start-address=0xffffffc0097376bc --stop-address=0xffffffc009738580 fw/vmlinux.elf
```

`rb_erase` = `0xffffffc008a45748` ⇒ ELF 与设备内核同源。

| pc | 指令 | 故障地址（实测） | 机制 |
|---|---|---|---|
| `+0x4b8` | `f9401c08 ldr x8,[x0,#0x38]`，`x0=[x27,#0x10]` | `0000007ffbf2b028`、`0000007fe5490028`（**用户 VA**） | **回收 miss** —— `x0` 是用户栈地址 ⇒ 那一页不是我们的，仍是陈旧 `mm_struct` |
| `+0x1b0` | `88dfff68 ldar w8,[x27]`，`x27=[x28,#0x38]`=`waiter->lock` | `0000000000000000` | `waiter->lock == 0` 的 **NULL 解引用**。寄存器：**`x28 = ffffffffc01b3dbb18` = vmalloc/内核栈**，`x27 = 0`，`x26=ffffff8041ce3600`、`x21=x26+0x10`、`x19=x0=x5=ffffff8040d93600` |
| `+0xe88` | `d4210000 brk #0x800`（`BUG_BRK_IMM`） | WARN，非 fault | 内联 `refcount_inc()` 打在 `usage==0` 的对象上（`+0xe04 ldxr w9,[x8]` → `+0xe24 cbnz w9` → `+0xe28 str #REFCOUNT_SATURATED` → `__warn_printk` → `brk`）；报文 `refcount_t: addition on 0; use-after-free` / `lib/refcount.c:25` ⇒ `get_task_struct(owner)` 的 owner 已死 |

`waiter` 布局（指令验证，非猜测）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `ww_ctx`@0x48（`+0x150` 读 `[x28+0x44]` 做 prio 比较、`+0x178` 读 `[x28+0x48]` 与 `[x19+0x358]` 比较）。

### 结论（形态已经变了，别再按老形态找）
- **`+0x4b8` 与 `+0x1b0` 要分开修**：前者是回收；后者**不是回收问题** —— `x28` 落在 vmalloc（内核栈），是某个任务的**栈上真 waiter**（`rt_mutex_slowlock` 的 `struct rt_mutex_waiter`），真 waiter 的 `lock` 恒非 0 ⇒ 它是**已经退役却仍被 PI 链引用**的 waiter。任何"我们那一页"的检查都抓不到它。
- 佐证：a6 同一发里 `witness … -> HIT` 出现 **3 次**（页确实是我们的）却仍死在 `+0x1b0`。
- 所以现在最远的两发（a5/a6）都是 `W1 ✓ → W2 ✓ → witness HIT → W2b` 之后才死 ⇒ **不是"写不进去"，是"写进去之后 PI 状态不自洽"**。

### 设备侧新事实
`panic_on_warn=0`、`panic_on_oops=1`，**但 a2 的那个 WARN 仍然把设备打死了**（`Unexpected kernel BRK exception at EL1` → `Internal error: BRK handler`）。⇒ **在这台机器上"内核告警≈死"**。构造伪造对象必须让它**活过 PI 链的后续遍历**（`get_task_struct(owner)`/`put_task_struct`/`wake_up_state`），不只是让 store 落地。

### 可证伪的下一步（未做）
W1 的 `value = base+0x100` 落在**我们页内**（port 注释明说 relink store 落回自己页是设计前提），而 **W2 的 `value = data_addr(init_cred_image)` 落在 `.data`、页外** ⇒ `*(value+8)=target` 的连带写与 `rb_leftmost = pc & ~3` 全部落到页外。
**测法**：让 W2 的 value 指向页内的 init_cred 副本（`payload_base + CRED_COPY_OFF`，`fill_init_cred_copy()` 已经在填），看 `+0x1b0`/`+0xe88` 是否在 N≥6 里归零。
**判据**：这两类崩点归零 **且** `beacon lead_uid=0`。

### Shizuku 路重测（可比数字，进行中）
`bench-2026-10-06_211236_hunt/`（当前 payload + `pairs=48` + `W2_SECOND=`）：前 3 发 **W1 2/3、W2 1/3**，attempt-3 走到 `W2b: repair`。
⇒ **"Shizuku 只有 14%" 作废**：那是跨 payload 版本比的假象。另外 `am kill-all` 这次把 MemFree 从 18.6 MB **压到** 10.1 MB（无可杀进程时 `am` 自己的 ART 进程反而吃内存）⇒ **MemFree 量级也不是判据**。
