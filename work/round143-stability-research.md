# round143 — 稳定性研究：盲写盘点、W1 的真身、以及 Magisk 的确定性缺口

> 触发：Steve「不能一直靠崩到中；要稳定触发」。**本文全部为 host 侧取证/源码分析，未打设备。**
> 目标设备 dace，`5.15.144-android13-8`，BL `locked=1`；交付口径 = AFU + Shizuku/shell(uid 2000, Seccomp 0)。

## 1. 先把"盲写"盘点清楚（稳定性只跟这个量有关）

| 笔 | 作用 | 见证 | 真因 |
|---|---|---|---|
| **W1** | 写 `selinux_enforcing` → permissive | **无**（`witness[W1]: no worker yet (child not rooted) -- page … unverified`） | miss ⇒ walk 解引用非我方页 ⇒ oops ⇒ `panic_on_oops=1` ⇒ **重启** |
| **W2-first** | 写 `task->cred` | **无** | 同上 |
| W2-second | 同页（`target-8`/realcred） | 同页，**不回收** | 不是新的盲写 |
| W2b | 修 `init_cred+8/+4` | 有 witness gate | **合成凭据下已删除** |
| W3 | 清 `TIF_SECCOMP` | 有 witness gate | shell 域不跑 |

⇒ **每发 = 2 次"盲回收"**。（`route won` ≠ 落地，日志已反复证实。）

## 2. ★ W1 的真身：**非必需 + 结构性太早**（port 自己的注释，`main.c:5185`）

> "W1 always fires **~300 ms** into the process, W2 always **~10 s** in, after the child fork +
> `perf_find_task` + a second spray. **Skipping W1 puts the cred write on the timing that is known
> to work. W2 needs no permissive state**: it rewrites the child's cred directly and there is no LSM
> hook on that path."

两条硬结论：
1. **W1 可以被跳过**（W2 不需要 permissive）⇒ **盲写 2 → 1**，这是唯一"结构性地"降低失败面的量。
   （§5 的率模型 `p ≈ qⁿ`，n 从 2 降到 1 是唯一能把 ~20% 抬到 ~45% 的动作。）
2. **W1 的失败带有"太早"的成分**：它在进程启动后 ~300 ms 就开火，早于 child fork / perf 泄漏 / 第二次 spray；
   而 W2 在 ~10 s、准备充分时开火。⇒ W1 比 W2 更差不是玄学，是**时序**。

**而且 SKIP_W1 从未被有效证伪**：memory 里那条"`SKIP1` 0/3 vs A0 0/3 ⇒ p² 模型否证"是**欠功效**的
（~20% 基线下 3 发本来就常 0）——**0/3 vs 0/3 不能否证任何东西**。它是一个**待做的、有机制预测的**实验。

## 3. ★★ Magisk 的缺口是**确定性的**，不是彩票 —— 这才是"稳定"该拿下的地方

combo 那发的日志（doors-open，`work/afu-1011_171738-slot1/gl.log`）：

```
[-] file channel: cannot open /data/local/tmp/.gl{req,out,state}: Permission denied   (line 182)
[GLROOT] payload: doors open                                                         (183)
[GLROOT] shell up ; uid=0(root) ... context=u:r:kernel:s0                            (184-185)
enforce=Permissive                                                                   (186)   ★ 当时是 permissive！
srw-rw-rw- 1 root root 0 2026-10-10 03:22 /data/local/tmp/glroot.sock                (187)   ★ 10-10 的陈旧 socket
```

- **根已到手**（`uid=0 ... u:r:kernel:s0`），**当时 SELinux 已是 Permissive**；
- 但**文件通道创建立刻 `EACCES`**（`gl_start_file_channel` 的 `open(.glreq/.glout/.glstate, O_CREAT)` 失败）⇒ 通道没起来；
- 结果 `/data/local/tmp/su` **从未发布**（`su` 由**父进程** `main.c:3212` 写入，前提是它走到了那一步且没失败）；
- 另有 **10-10 遗留的 root-owned `glroot.sock`**，shell `rm` 它 = `Permission denied`（socket≠普通文件），跨重启残留。

⇒ **每一个 doors-open 都白拿**：root 有了，但"门"没建起来。**这是确定性的工程缺口，不是概率问题。**
按 `android-root-channel-lifetime` 技能：文件类通道（`req/out/state` + `flock` 存活）才是 enforcing 下唯一可用的形状，
且**发布前必须 purge / 不能被残留污染**；我们的实测正是这两条同时踩中。

**待钉的一个点**：permissive 下 `open(O_CREAT)` 为何仍 EACCES（同为 shell 域、目录 `drwxrwx--x shell`、`.glreq` 是 0666）。
候选：发布该块的进程**不是** shell 域（可能是 rooted child / 另一 mount ns），或存在 root-owned 的 `.glout/.glstate`
（此前未见，需下一次 doors-open 时 `ls -laZ` 现场确认）。⇒ **一个 doors-open 的现场就够定位。**

## 4. 本轮新增的运行时事实（bugreport + config，均已落地取证）

- `KASAN` **运行时 OFF**（编译 HW_TAGS，dmesg 无 init 行，cmdline 无 `kasan.mode=on`；SW5100 非 MTE）
- `slub_debug=-`（SLUB 运行时调试全关）
- `CONFIG_PANIC_ON_OOPS=y/=1` ⇒ **任何 oops 必重启**（这是"miss 必致命"的根源）
- `init_on_alloc` **开**；`DEBUG_LIST=y`；`BUG_ON_DATA_CORRUPTION=y`；`SLAB_FREELIST_HARDENED/RANDOM=y`；`CFI_CLANG=y`
- `RANDOM_KMALLOC_CACHES` 未设；`SLAB_MERGE_DEFAULT=n`；`PREEMPT=y`；`irqaffinity=0-2`（CPU3 无 IRQ）
- shell 读 `/proc/cmdline`、`dmesg` 均 DENIED ⇒ **用 `bugreport_dace_pre_w1.zip` 取证**

## 5. 率的模型（为什么只有"减笔"能动它）

`p_shot ≈ q^n`，q = 单笔盲回收命中率，**n = 盲写笔数 = 2**。实测 p≈0.20 ⇒ q≈0.45。
- 调旋钮：**~20 个全部验证无效**（settle / balloon / PRESTEAL 1&2 / 排空量 / MOVRECLAIM / CORE / 加宽…）⇒ q 动不了。
- **动 n 是唯一有机制的动作**：n: 2 → 1 ⇒ p ≈ 0.45。再配合"每次 miss 重启 + app 重武装"的有界重试
  （已有 `KEY_RETRY_BUDGET`），15 发内 ≈ 1-(0.55)^15 ≈ 99.99%。
- **但重试本身不算"稳定触发"**（Steve 明确否掉）；真正的"稳定"必须先把 §3 的**确定性缺口**关掉。

## 6. 稳定性研究计划（按"是否确定性"排序，均有可证伪预测）

| # | 动作 | 性质 | 预测 / 判据 |
|---|---|---|---|
| **L1** | **修通 root 通道发布**（§3）：先 purge 残留清单、把 home 指到干净目录（已做）、并在 doors-open 现场 `ls -laZ` 钉死 EACCES 来源 | **确定性** | **下一次 doors-open 必能产出可用 `su`**；`su -c id` 通 ⇒ 立刻可驱动 Magisk |
| **L2** | **正式 A/B `SKIP_W1`**（`SKIP_W1=1` + `FORCE_W1=0`，臂校验必须确认日志里**没有** `=== W1`），n≥6/臂 | 结构性（减笔） | 若 n 真的 2→1，doors 率应从 ~20% 抬到 ~45%（同 n 下可显著区分） |
| **L3** | 若 L2 成立，再评估 `W2-first` 能否也变成"有见证"（例如把 W2 的回收改为可被 `mm_slab_probe` 观测的小对象） | 研究级 | 需要新证据；先不做 |

**明确不做**：继续"跑到崩到中"的重试统计（不产稳定）；再调 settle/balloon 等已否证旋钮。

## 7. 诚实边界
- **单发近一致（3/3）在本原语 + dace 的 order-2 几何下仍不可达**（两种实现同墙，q 已到顶 0.45）。
- 因此"稳定"的现实路径是：**L1 把交付链的确定性缺口关掉**（root→Magisk 变成必成），
  再用 **L2 减半盲写**把单发率抬到 ~45%，最后用**有界重试**兜底 —— 三者叠加才是可交付的"稳定"。

## 8. ★★ 实测判决（18:2x–19:0x，`work/afu-magisk-l1l2.sh 4` → `work/l1l2-1011_182707`）

一个设备预算里同时跑 L2（A/B）与 L1（现场）。**结果：8 发 0 doors。**

| round | base (W1 跑) | skip (`SKIP_W1=1`+`FORCE_W1=0`) |
|---|---|---|
| 1 | PANIC walk_won=0 | PANIC walk_won=0 |
| 2 | PANIC walk_won=0 | PANIC **walk_won=2 write_landed=0** |
| 3 | PANIC walk_won=0 | PANIC **walk_won=2 write_landed=0** |
| 4 | PANIC walk_won=3 **write_landed=3** doors=0 | PANIC walk_won=0 |

**臂完整性已证**：skip 两发的 gl.log 里 `=== W1` 出现次数 = **0**（确实跳过了 W1）。

### ★ L2 判决：**NEGATIVE，且有机制** —— 减笔那条路**死**
skip 臂（`afu-1011_183940-slot1`）全程 `[ckpt] enforce=1`（无宽容窗口）、`mcast route won … walk#2`，
但**没有任何 `[ckpt] enforce=0 -- write LANDED`** ⇒ **纯 shell 域 + enforcing 下，write 根本落不了地**。
即：**W1 不是"多余的一笔"，它是"让写能落地"的前提**（port 注释里"W2 needs no permissive state"在本机不成立）。
⇒ **`n: 2→1` 不可得**；盲写笔数**减不下去**；`p≈q²`（q≈0.45）是本原语的硬底。

### L1 判决：未能在本轮验证（8 发没拿到 doors）
最后 14 发（combo2 6 + l1l2 8）**0 doors**；本 session 合计 ~27 发里仅 3 次 doors（**~11%**，且**批次间波动极大**：
`abfinal` 1/2、`combo` 1/5、`streak` 1/6、`combo2` 0/6、`l1l2` 0/8）⇒ **不只是"单发率低"，率本身也不稳**。
设备终态安全：Enforcing、BL `locked=1`、74%、`stay_on=0`、无 stray；`/data/local/tmp/glh/` 有新家产物
（`.ghostlock_root.sh` + `uid_beacon`）⇒ **新家机制有效**。

### 结论（诚实）
1. **"稳定触发"（单发近一致）在本原语 + dace 上不可达**：q 已到顶、且**唯一的结构减笔（skip W1）实测为负**。
2. **可稳定的只剩确定性缺口**：root→Magisk 的通道发布（§3）——但它需要一个 doors-open 才能验证，
   而本 session 已到 panic 预算边缘（~24/30），**停止开火**（Steve 明确要求不要一直崩）。
