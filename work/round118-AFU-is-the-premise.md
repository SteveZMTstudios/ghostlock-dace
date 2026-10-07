# round118 —— 交付前提 AFU：把"复现率"这件事重新问一遍

日期：2026-10-07 22:3x–23:0x
触发：**Steve 指出我漏了 AFU 这个交付前提。**

---

## 0. 一句话结论

**在这台设备的交付工况（AFU）下，当前构建是 0/5，而且失败签名是单一的 `+0x4b8`。**
所以现在要解的不是"把命中率抬上去"——AFU 下的命中率是 **0**，它**已经完全不吃运气了，它每次都输**。
要解的是**为什么 AFU 下第一次写永远拿不到属于我们的页**。

---

## 1. 我犯的方法论错误（这是本轮最重要的一条）

`presteal-sweep.sh` 只等 `sys.boot_completed=1` —— **而这个条件 BFU 也成立**。
所以在此之前的**每一个批次都跑在 BFU**，我却把结果当成"复现率"报了出来。

设备上真实可用的工况判据（我一开始还写错了一个）：

| 判据 | 结果 |
|---|---|
| `sys.user.0.ce_available` | ❌ **本机根本没有这个属性**（`getprop` 返回空）⇒ 用它做闸门会"永远拒绝"，而不是"测一个批次" |
| `dumpsys user` → `State: RUNNING_UNLOCKED` | ✅ **就是这个**。重锁屏后仍保持，只有重启才回到 `RUNNING_LOCKED` —— 正是 AFU 的定义（`hunt.sh` 早就在用） |

解锁序列已实测可用（`RUNNING_LOCKED` → `RUNNING_UNLOCKED`，`Unlock time: +11 s`）：
`input keyevent 224` → `82` → `wm dismiss-keyguard` → `input text <PIN>` → `66`（PIN 只经 `UNLOCK_PIN` 传，不入库）。

### 用 `state` 行里的 MemFree 反查历史（决定性）

payload 每次都会打印 `state … procs=… memfree=… kB`：

| 批次 | payload | n | 结果 | MemFree |
|---|---|---|---|---|
| 03:53「里程碑」a5 | gl218 | 1 | **DOORS-OPEN** | **223,952 kB** |
| 21:43 | gl218 | 4 | 1 DOORS-OPEN | 182,072–240,472 kB |
| 22:17（加了 settle 改动） | gl219 | 4 | 0 | 175,636–188,152 kB |
| **22:36（AFU 闸门开启）** | **gl220** | **5** | **0** | **20,868–30,748 kB** |

⇒ **有记录以来所有成功都是 BFU**（≥175 MB 空闲）。AFU 是 20–31 MB。
两个 regime 差一个数量级，结论完全不可互换。

---

## 2. AFU 的实测结果：0/5，签名单一

`sweep-2026-10-07_223627/`（`AFU=1 UNLOCK_PIN=…`，`[regime] confirmed AFU (RUNNING_UNLOCKED) procs=421 MemFree:32264kB`）：

| # | 判定 | writes | route_won | settle | cap | pc |
|---|---|---|---|---|---|---|
| 1 | PANIC | 2 | 1 | 2 | 0 | `+0xe88` |
| 2 | PANIC | 0 | 0 | 4 | 0 | `+0x4b8` |
| 3 | PANIC | 2 | 1 | 26 | 0 | `+0x4b8` |
| 4 | PANIC | 2 | 1 | 6 | 0 | `+0x4b8` |
| 5 | PANIC | 0 | 0 | 4 | 1 | `+0x4b8` |

**4/5 死在同一个点**：`+0x4b8` = 走到了一个不属于我们的"锁"。这与 BFU 批次里 `+0x1b0`/`+0x4b8` 混杂的样子完全不同。

---

## 3. 我的 churn 假说：**已被自己的实验否证**

**假说**：`+0x4b8` 是"在 churn 里开火"——目标块在空闲链表头部，决定胜负的是 free 与第一次 frag
分配之间插进来多少 order-2 分配；而 settle 闸门**从来没有真的等到安静**。

**闸门确实坏了，这一条被证实**（gl218 真实归档）：

```
[settle] churn metric = vmstat-pages/s
+5.0s  vmstat-pages/s=1461 calm<=80 quiet=0/3
+10.0s vmstat-pages/s=1414 calm<=80 quiet=0/3
+15.0s vmstat-pages/s=217  calm<=80 quiet=0/3
+20.0s vmstat-pages/s=137  calm<=80 quiet=0/3
firing: vmstat-pages/s=137 (calm<=80) after 20000ms      ← 上限硬发
```

阈值 80 在这台机器上不可达（实测 137–2780）⇒ 每次都靠 20 s 上限硬发。

**修法**：判据改成**相对**（"当前样本在本次 settle 见过的最安静值 25% 以内"，自校准、无魔数），
并新增指标 `cpu-kwork-ji/s`（`/proc/stat` 的 per-CPU `system+irq+softirq`，**每个域都能读**，
而 `/proc/pressure/*` 在 shell 域被 DENIED）。

**然后 AFU 批次里 `cap=0`（4/5 真的等到了自己的安静判据），依旧 0/5。**
⇒ **churn 不是 AFU 失败的原因。假说否证。** 这个否证本身就是本轮的收获：
它把一个可疑变量从 AFU 的失败里**移除**了。

> 顺带记一个我自己犯的第二次同类错误：新指标第一版读到 **0**，因为
> `sscanf(line+3, …)` 会把 **CPU 序号**吃进 `v[0]`，我求和 `v[2]+v[5]+v[6]` 实际是
> **nice+iowait+irq**（三个几乎不动的字段）——**"永远安静"，正是要消除的失效模式**。
> 真机对照后正确的是 `v[3]+v[6]+v[7]`（空闲 ≈4/s）。而且我最初给它设的 `floor=20` **同样不可达**，
> 和第二版犯的是同一个错（拿绝对魔数当判据）。现已 floor=0，判据全部交给相对规则。

---

## 4. AFU 为什么必输（机制，来自 port 自己的账本）

AFU 下 **MemFree ≈ 32 MB 且碎片化**。reclaim 的接头要求：目标 slab 被释放的 4 页，
能被我们 **MIGRATE_UNMOVABLE 的 order-2 frag 分配**弹出来。

- 空闲池碎片化 ⇒ 我们的 order-2 UNMOVABLE 分配**只能走 `__rmqueue_fallback()`**；
- `steal_suitable_fallback()` 只有在 `free_pages + alike_pages >= pageblock_nr_pages/2`
  （1024 页里的 512 页）时才把偷来的 pageblock **改标成 UNMOVABLE**；
- **碎片化的 AFU 机器永远满足不了这个条件** ⇒ pageblock 的 migratetype 变成一个赌注，
  而被释放的目标页按**它所在 pageblock 的 migratetype** 归档 ⇒ 归档到我们弹不出来的那张表。

**这条 AFU 失效路径，port 的账本早就写下来了**（`util.c` D4 段）：
> "At AFU the free memory is fragmented (measured: only order 0..3 blocks of any size),
>  so that self-healing path is gone and a stolen pageblock is relabelled only if
>  free_pages + alike_pages >= 512 of its 1024 pages -- which a fragmented machine never satisfies."

**⇒ `GHOSTLOCK_PRESTEAL=2`（D4 的"seed"）在 AFU 下同样救不了**：它的"偷+改标"依赖的正是
那个在 AFU 满足不了的条件。它之所以在 10-07 的 A/B 里看起来有效，是因为**那批也是 BFU**。

---

## 5. 所以"不吃运气"该怎么做

不是调参，是**让 AFU 下的第一页变成可获得的**。候选方向（都带可证伪判据）：

1. **不要把 handoff 押在 fallback 的改标上**：在目标 free 之前，**自己造一个 UNMOVABLE 的
   order-2 块**并让它成为唯一候选。判据：`GHOSTLOCK_DIAG=2` 的 `[slab] target window`
   + 成功后的 kpageflags witness 报 HIT。
2. **反过来用 balloon**：账本里的 `GHOSTLOCK_BALLOON_MB` 是拿来**复现** AFU 的
   （持有匿名页 ⇒ 拿走大块 ⇒ 逼出碎片）。**反过来用**——AFU 下 MemFree 只有 32 MB，
   如果能把某一批 pageblock 弄**空**到 ≥512 页，fallback 的改标条件就重新成立。
   这是账本没试过的方向。
3. **换 handoff 的形状**：不再依赖 order-2 pcp/buddy 的 LIFO，而是瞄一个在 AFU 下
   我们能确定拿到的块形状。
4. **给 witness 找一个起飞前的 oracle** —— 目前**不可能**：`/proc/kpageflags` 与
   `/proc/pagetypeinfo` 都要 CAP_SYS_ADMIN，而 shell 域实测 `CapEff=0`、两者均 Permission denied。
   所以"起飞前知道页是不是我们的"这条路上，本设备没有可用的判据；
   witness 只能在 W2 之后工作（而 AFU 连 W2 都到不了）。

**唯一可以直接推进的实验**：先用**已经借到的 root**（BFU 成功那一发的 root 通道仍在时）
去读 kpageflags / pagetypeinfo，把 AFU 下的 pageblock 状况**量出来**，再决定上面 1/2/3 哪条。

---

## 6. 其它已落地的东西

- `presteal-sweep.sh`：**AFU 闸门**（`AFU=1` 默认 / `UNLOCK_PIN=…`；不满足 exit 7），
  并在 CSV 里新增 **`memfree_kb` / `procs` / `settle_metric` / `settle_cap`** ——
  "这一发是什么工况、settle 是真等到安静还是硬发"从此在归档里**可见**。
- `GHOSTLOCK_CE` **只是一句日志标签**（`util.c:1157` 仅用于 `ce=%s`），**不改几何**；
  但 app 里硬编码 `locked` 是**说谎的标签**（Shizuku 路结构上只能 AFU）⇒
  改为在 `Jailbreak.runnerEnv()` 里按真实 regime 推导。
- 同时清掉 `Jailbreak.RECIPE_FALLBACK` 这枚**静默回退地雷**：它还写着
  `W2_SECOND=realcred` / `FRESH=0` / `MAX_ATTEMPTS=3`，一旦 asset 读不出来就会**无声地**
  跑回那条必败路径。已同步成实测值。

## 7. 对 app 的连带结论

**app 的 Shizuku 路结构上就是 AFU**（BFU 下 `ShizukuProvider` 不实例化）。
⇒ **它从来没成功过**，而且原因不只是配方（配方是必要条件，不是充分条件）。
这解释了用户最初的观察："现在是越狱成功状态（BFU，由脚本拿到），app 却显示未越狱"——
两者根本不处在同一个工况里。
