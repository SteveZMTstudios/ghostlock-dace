# S2a 输入：项目自己已经跑出过的 AFU 配置（此前研究轮的结论，当前循环没有使用）

写这份的目的：S2a 本来打算"从 63 个白名单键里挑没扫过的扫"。但翻旧记录发现，
**这些键里最关键的两个不是没扫过，而是扫过并得到过正面结果，只是当前 hunt 循环没有启用它们。**
先读旧结论，再决定扫什么，比从头扫便宜得多。

## 来源
- `work/round78-afu-first-panic-free.md`（2026-10-01 18:5x，二进制 gl139）
- `work/round77-movable-reclaim.md`
- `work/POC-GUIDE-dace.md` §6.5 / §7 / §8（含全部旋钮默认值表）

## round78 的配置与结果（原文摘）
配：quiet（关 wifi/BT + `am kill-all`）+ **`GHOSTLOCK_SETTLE=1`**（1 page/s 点火）
+ **`GHOSTLOCK_MCAST_SHAPE=b`** + **`GHOSTLOCK_MOVRECLAIM=512`**
+ `GHOSTLOCK_W2_TARGET=comm`（未设 `W2_SECOND`）+ `TASK_LEAK=1`。

| 项目 | 结果 |
|---|---|
| panic | **0**（bootid 全程未变，uptime 584 s） |
| walk 存活 | **3/3**（W1 + W2 两轮，全 `route won seq=1` / `success=1`） |
| W1 落地 | ✔ `store bytes: 00 41 6c` ⇒ `enforce=0` |
| 对照：前 8 次 AFU（shape A） | **8/9 panic** |

⇒ **AFU 上第一次跑出"多次 walk 全部存活"**。而我们现在的循环正是 AFU 上跑 shape A。

## round78 §3 自己提出的、必须分离的两个解释（**关键：它没被分离完**）
1. **shape B 是主角**：它的 node 结构让 walk 每次解引用都是合法地址 ——
   即使 reclaim 落空也**不 panic**，代价是"落空时静默失败"。
   佐证：`store bytes: 00 41 6c` 证明 shape B 的 store 确实是 `*(target)=value`、**无条件**；
   round76 反汇编里 shape B 把 `left` 置成 **target 本身（一个合法内核地址）**，
   于是 walk 的 `ldr x0,[x27+0x10]` → `ldr x8,[x0+0x38]` 读到映射内的内核内存，**不 translation fault**。
2. **MOVRECLAIM 是主角**：512 页 order-0 拆分真的把目标块接住了。
原文明确写："**分离实验（各一次，需解锁）**"。

## round79 把结论推向了"安静度"
`POC-GUIDE-dace.md` §7 末：窗口内耗时 pc:512 = 28.6 ms、memfd:512 = 4.2 ms（快 7 倍），
**但 4.2 ms 的窗口在有噪声时照样 miss**（`afu_b.log`：无 settle 直接点火 ⇒ W1 walk panic）；
而 28.6 ms 的窗口在安静时（1 page/s）三次 walk 全存活。
⇒ "选一个空闲窗口再点火"是结构性必需。

## 与当前循环的差异（4 个同时变量，必须逐个分离）
| 旋钮 | round78 | 当前 hunt 循环 | 备注 |
|---|---|---|---|
| `GHOSTLOCK_MCAST_SHAPE` | **`b`** | 默认 **A** | 旋钮表标"危险，勿用"；`main.c:930` 另有一处标 "That was WRONG and harmful" —— **两处说法与 round78 的正面结果矛盾，需要读清是针对哪个 target** |
| `GHOSTLOCK_MOVRECLAIM` | **`512`**（memfd） | **未设**（0=关） | `util.c:1885` 自称"OFF by default and NOT yet exercised on the device at AFU"，但 round78 正是 AFU 且用了它 ⇒ 注释可能早于 round78，**需要以 round78 为准** |
| `GHOSTLOCK_SETTLE` | **`1`** | 有 settle，日志见 `[settle] firing: vmstat-pages/s=13 (calm<=80)` ⇒ **已等价开启** | 不是差异 |
| quiet（wifi/BT off + kill-all） | 有 | 无（宿主 trim 刚被我改成默认关） | 与 A7/getenforce 无关，可单独 A/B |
| `GHOSTLOCK_W2_TARGET` / `W2_SECOND` | `comm` / 未设 | 默认推导 / 已清空 | 与 W2 落点有关，影响 `lead_uid` |

## 对 S2a 的可执行计划（修订）
**B1（先做，一次设备发数最省）**：跑 `GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_MOVRECLAIM=512`（其余保持当前最佳），N≥4。
判据：`+0x4b8` 是否归零 / 是否出现"落空但不 panic"（即 `success=0` 后设备存活）。
**B2**：若 B1 有效，二分它：只 `MOVRECLAIM=512`（shape 保持 A）vs 只 `SHAPE=b`（MOVRECLAIM 关）。
这是 round78 §3 从未做完的分离实验。
**B3**：读清"shape b 危险/有害"两处注释到底针对哪个 target；若与 W1 无关，则结论可以直接用于 W1。

**为什么这比"从头扫 63 个键"强**：round78 已经给出了一个**正面结果**，
而我们当前配置与它的差异只有 2 个真正未测的旋钮（SHAPE、MOVRECLAIM）。
按 A6（不承认偶然失败），当前 6/6 的 `+0x4b8` 更可能是"**我们用了一个已知更差的配置**"，
而不是"这台设备不吃这套攻击"。

---

## ★ 追加（22:2x）：我们自己的树里，对同一个原语有两份**互相矛盾**的描述

读清 fops.c:491-549 与 main.c:925-940 后：

### fops.c（`GHOSTLOCK_MCAST_SHAPE` 的定义处）
| shape | node | rb_erase 臂 | 主 store |
|---|---|---|---|
| **A（默认）** | `{pc=(target-8)&~3, rb_right=value, rb_left=0}` | A（`rb_left==0`） | **条件写**：`if (*(target+8)==node) *(target+8)=value; else *(target)=value;` |
| **B** | `{pc=value, rb_right=0, rb_left=target}` | B（`rb_right==0`，即 `0x7c4` 臂） | **无条件**：`*(rb_left)=pc` ⇒ `*(target)=value`，**对任何 target 都成立** |

fops.c 的原话（**这就是 cred 写不进去的原因**）：
> "+0x7A8 (comm) worked because comm[8..15] is ASCII; **+0x798 (cred) does not**, because
> `*(0x7A0)` (`cached_requested_key`) does not look like our node."

⇒ 与我们在 `beacon lead_uid=2000` 上量到的现象一致：W2 的 target 是 `child_task+0x798`。

### main.c:925-940（第二枪为何被回退）
同一棵树里，另一处说强制 shape B 是 **"WRONG and harmful"**，理由是：
> in shape B the node is `{pc=value, rb_right=0, rb_left=target}`, rb_erase() takes the
> "no right child" path, **where the parent comes from `pc & ~3`** — i.e. the store becomes
> `*(init_cred & ~3 + 8/0x10) = target`, writing a kernel ADDRESS into the GLOBAL init_cred …
> That is the most likely cause of the ~15:30 freeze (bootreason=reboot, no oops)…

**⇒ 两处对 shape B 的 mechanism 说法不一致**：fops.c 说主 store 是 `*(target)=value`（`0x7c4` 臂），
main.c 说父节点取自 `pc & ~3` 从而把地址写进全局 `init_cred`（`0x798` 臂的行为）。
按 `util.c:1426-1429` 自己的分派注释（`cbz x9, 0x798` = `rb_left==0`；`cbz x8, 0x7c4` = `rb_right==0`），
shape B 的 `rb_left = target ≠ 0`，**不应**走 `0x798` 臂 ⇒ fops.c 的说法与分派注释自洽，
main.c 那段需要重新核实（它可能描述的是另一种 node 或 target 为 0 的退化情形）。

### 这件事为什么必须单独记
1. 它直接决定 W2 cred 能不能落地（shape A 按 fops.c 就是**做不到**无条件写 cred 的）；
2. round78 的正面结果（0 panic、3/3 walk 存活）用的正是 shape B，而当前默认是 A；
3. 两处矛盾都在**我们自己的代码里**，属于 A8 要求"必须说清为什么与上游不同"的范畴；
4. 结论必须靠**受控实验**（B2：只切 SHAPE，MOVRECLAIM 关）来定，不能靠读注释 —— 注释已经互相矛盾。

---

## B1 实测结果（2026-10-06 22:34，`work/bench-2026-10-06_223446_hunt/`）

配置：`GHOSTLOCK_MCAST_SHAPE=b` + `GHOSTLOCK_MOVRECLAIM=512`（其余：`PAIRS=48`、`W2_SECOND=` 清空、默认 settle）。N=4。

**两个开关都确认生效**（这是判据，不是假设）：
```
[*] mcast shape=B tri=0 pc=ffffff804d45c100 right=0000000000000000 left=ffffff8002d240f8
[*] [mov] memfd stream armed: 512 pages (2048 KiB) in one write
```
`left = ffffff8002d240f8` = target = `selinux_state` ⇒ 按 round78 §2，shape B 让 walk 的
`ldr x0,[x27,#0x10]` 读到**合法内核地址**。

| 发 | 结果 | 写落地 | 最远 stage | 致命 pc |
|---|---|---|---|---|
| **a1** | **`timeout`（设备未重启 = 未 panic）** | **3** | **`W2b: repair init_cred+8`** | — |
| a2 | PANIC | 1 | W1 | `+0x1b0` + NULL |
| a3 | PANIC | 0 | W1 | `+0x4b8` + USER VA |
| a4 | PANIC | 0 | W1 | `+0x4b8` + USER VA |

### a1 是 Shizuku 路上第一次跑完整条链
```
mcast route won seq=1 walk#1   ← ✓
mcast route won seq=1 walk#2   ← ✓
mcast route won seq=1 walk#3   ← ✓   （三发 walk 全存活 = round78 的 3/3）
W2b repair routed=0
W2 witness: beacon lead_uid=2000 lead_seccomp=0 -- NOT rooted
restore agent: 60 s timeout, still permissive
NO root channel reachable (file channel rc=5, socket unreachable)
[T+146534ms] exploit complete
```
⇒ **整条链跑通、三次 walk 全存活、设备自己没崩**（a2 的 `[unlock] already AFU` 证明 a1 没重启）。
⇒ 剩下的唯一失败就是已知的最后一公里：`beacon lead_uid=2000 -- NOT rooted`（cred store 未生效），
以及 `W2b repair routed=0`（5 次重试都没接住 ⇒ `init_cred+8` 留着脏值）。

### 由此得到的两个结论（推翻一条、保留一条）
1. **❌ 推翻 round78 §3 的假设 1**：shape B **并不能**阻止 `+0x4b8` 那一类 —— a3/a4 在 shape B 下**照样**以 `+0x4b8` + 用户 VA 崩。
   与反汇编推理一致：`+0x4b8` 的故障来自 `x0=[x27,#0x10]`，若 `x27` 是**陈旧页上的 waiter**，读出来的就是用户 VA，
   跟我们自己页里 `left` 写成什么无关。⇒ shape B 的作用是"**当回收命中时**让链走完"，不是"让 miss 不崩"。
2. **✅ 保留 round78 §3 的假设 2**：MOVRECLAIM 才是**提高命中**的那一个（a1 的 3/3 walk 存活 + 3 次写落地，
   而 S0 基线（shape A + 无 mov）3 发 0 写、3/3 崩）—— 但 n 太小，必须靠 B2 分离。

### 本轮暴露的仪器问题（已修）
**a1 归档出来的 crash 是假的**：a1 没有 panic，而 `/sys/fs/pstore` 保留的是**上一次** panic 的记录，
于是 a1 的 `crash:` 显示成 `+0x4b8` —— 我差点把一个"跑完全程且设备存活"的发判成"崩在 W1"。
⇒ 已加 `panicked=$PANICKED`（`boot_id` 是否变化）并在未 panic 时把 crash 明确标成
`<none: this attempt did NOT panic; the pstore record belongs to an earlier boot>`。
**本地 amend 过的判据（务必沿用）：先问"这一发到底 panic 了没有"，再看崩点。**

### 成本
N=4 墙钟 **2697 s = 11.2 min/发**（S0 时是 3.5 min/发）。已加逐步计时（`[t] +Ns device up / AFU / server / archived`），
下一轮就能定位时间去哪了（怀疑是 panic 后 `wait_device` 等 `sys.boot_completed` 与解锁/server 重启的开销，而非 run 本身）。

---

## B2 结果（23:23，`bench-2026-10-06_232335_hunt/`）：**MOVRECLAIM 单独不够**

配置：**只** `GHOSTLOCK_MOVRECLAIM=512`（shape 回默认 A），N=4。生效判据：`mcast shape=A` + `[mov]` 存在 ✓。

| 发 | 写落地 | W1 | 致命 pc |
|---|---|---|---|
| a1 | 0 | ✗ | `+0x4b8` + USER VA |
| a2 | 0 | ✗ | `+0x4b8` + USER VA |
| a3 | 2 | ✓ | `+0x4b8` + USER VA |
| a4 | 0 | ✗ | `+0x1b0` + NULL |

**4/4 崩、0/4 跑完；崩点仍是 `+0x4b8`（3×用户 VA / 1×NULL）。**

### 三臂对照（都是 Shizuku 路、`PAIRS=48`、`W2_SECOND` 清空、N=4，除注明外）
| 配置 | 跑完整条链 | 写落地合计 | 崩点 |
|---|---|---|---|
| shape A，无 mov（S0 基线，N=3） | 0/3 | 0 | 3×`+0x4b8` |
| **shape A + mov（B2）** | **0/4** | 2 | 4×`+0x4b8`/`+0x1b0` |
| **shape B + mov（B1）** | **1/4** | 4 | 2×`+0x4b8`、1×`+0x1b0` |

⇒ **两个开关都不"消除" `+0x4b8`**：B1 的 a3/a4 在 shape B 下照样死于 `+0x4b8`。
⇒ B1 那 1 发跑完**不能**单独归因给 shape B 或 mov（n=4，且配置里两个都开了）。按 A6，**不许把它记成"shape B 有效"**。
⇒ 结论：`+0x4b8` 这一类仍未被解释 ⇒ S2 要么走 S2b（1 次 vs 2 次 prepare 的差异），要么走 S2c（每页自带 reclaim socketpair），
   或先补扫白名单里剩下的回收相关键（`MCAST_TRIPLE_OFF=0x18` 是**与上游的偏离**，按 A8 最该先对齐；另有 `PRESTEAL_HOLD` / `SENDM` / `PAIR_WAIT`）。

## ★ 计时分解：45 分钟到底花在哪（B2 的 `[t]` 实测）

```
attempt 1: +10s device up  +36s AFU  +52s server  →  verdict t=5s  →  +260s archived
attempt 2:  +8s            +38s      +54s         →  t=10s        →  +205s
attempt 3: +10s            +38s      +53s         →  t=15s        →  +211s
attempt 4:  +8s            +32s      +46s         →  t=10s        →  +170s
```

- **发射之前的全部准备只有 ~50 s**（起设备到 up 约 10 s、解锁到 AFU 约 28 s、起 Shizuku 服务端约 15 s）。
- **真正跑的那一段只有 5–15 s**（因为一崩就重启）。
- **每发的 150–200 s 全在"归档"那一段**：等 adb 从 panic 重启后回来 + 拉**两个各 ~300 KB** 的 pstore dump。
- N=4 总墙钟 **1038 s = 4.3 min/发** ⇒ B1 的 11.2 min/发是异常值（当时没有计时点，无法归因；可能那一段设备刚经历 3 次 panic、每次 boot 更慢）。

**⇒ 立即可削的开销（下一轮做，注意不能在脚本运行中改脚本）**：
不要每发把 600 KB 的 pstore 整段拉回宿主 —— **在设备上先抽出崩点相关的那几行**（`pc :` / `Unable to handle` / `Internal error` / `Call trace` 及其窗口），宿主只收几 KB。
预计把每发的 150–200 s 压到几十秒。



