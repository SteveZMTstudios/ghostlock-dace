# round133 — 率的**硬上限**、开火闸门的实证、以及两条免重编杠杆

日期：2026-10-09 20:3x–21:4x ｜ 设备 `C101X36101815`（dace / TicWatch Pro 5，BL 始终 `locked=1`）
本轮不改 payload（仍 `d252add5`）；只写 `/data` 与 `/cache`。

---

## 0. 一句话

**把今天全部归档按"开火安静度"重排，得到一条硬分界；再把整条链按"哪几笔写是盲写"重排，得到一条硬上限 ——
两者都指向同一件事：率的瓶颈既不是运气也不是设备状态量，而是 ① 配方里的 settle 门**在默认参数下开火落在解锁洪峰里**（一半以上的发数直接死在这一格），
② 整条链有**恰好两笔"盲写"（无见证）**，而每笔盲写的回收命中率约 0.5 ⇒ `P ≈ p²`。
本轮把 ① 用**免重编配方修正**钉死（已写入 canonical 配方 + asset）；② 用 `GHOSTLOCK_SKIP_W1=1`（免重编）把盲写从 2 笔压到 1 笔，正在认证测试。**

---

## 1. ★★★★★ 硬分界：开火安静度（判据 = payload 自己的 `[settle] firing:` 值）

对 `work/afu-1009_*` **全部交付配置**（`FLUSH=0`/`PRESTEAL=0`，**剔除** `FAKE_SECCOMP=1` 等特殊臂）逐发取
`[settle] firing: cpu-kwork-ji/s=N`（**载荷自己打印的、开火时刻的实测值**）与 `doors open`：

| 开火 kwork | n | doors |
|---|---|---|
| **≥ 116** | **28** | **0** |
| 50–115 | 0 | — |
| **≤ 49** | **23** | **6**（26%） |

⇒ **分布是双峰的：没有一发落在 50–115；洪峰一侧 0/28，安静一侧 6/23。**
而这 28 发洪峰枪里，**绝大多数是因为配方默认的 settle 参数（`MINMS=3000` / `MAXMS=20000`）吃上限开火**（`[CAP -- never found a quiet moment]`）。
⇒ **默认配置把一大半的发数花在了 0/28 那一格上。**

> ⚠️ 诚实边界（纪律）：这不是"物理定律"。同一天 `afu-1009_160512-slot1`（**`FAKE_SECCOMP=1` 特殊臂**）在 **fire=166** 上走到了
> `doors open` ⇒ 洪峰**允许**成功，只是交付配置里从未发生（0/28）。所以正确表述是**强经验闸门**，不是绝对不可能。

### 机理（`util.c:869-898` 逐字）
门的判据是**相对**的（"当前样本 ≤ 本次历史最优 × 1.25"），而 `settle_calm()` 对 `cpu-kwork-ji/s` **故意返回 0**（无绝对下限）
⇒ 在一台"一直 128"的机器上，门**满意地在 128 开火**；`SETTLE_MAXMS=20000` 只够 4 个样本 ⇒ 等不到安静窗就吃上限开火。
（这条与本项目 round79 的旧记录一致：安静 > 窗口长度。）

### 免重编修法（本轮已落地）
`work/recipe/dace-5.15.144.env` + asset：
```
GHOSTLOCK_SETTLE_MINMS=90000     # was 3000
GHOSTLOCK_SETTLE_MAXMS=180000    # was 20000
```
90 s 的地板越过解锁洪峰；门随后在"本次最安静的样本"开火。实测该批开火值 **6–20**（0/28 → 全部落在安静侧）。
代价：每发 +90–180 s 静默。**这是不要抽到死签的价钱。**

---

## 2. ★★★★★ 硬上限：整条链只有**两笔盲写**

把 shell(uid 2000)/AFU 交付臂（`slot1` = `W2_SECOND=realcred; FRESH=0`）逐笔写拆开：

| # | 写 | 目标 | 回收（新页）？ | 有见证？ | miss 后果 |
|---|---|---|---|---|---|
| 1 | W1: SELinux | `selinux_state.enforcing` | **是**（页 A） | ❌ **无** | **panic** |
| 2 | W2: cred | `child_task+0x798` | **是**（页 B） | ❌ **无** | **panic** |
| 2b | W2 second | `child_task+0x790` | 否（**同页 slot 1**） | ❌ | — |
| 3 | W2b: repair | `init_cred+8` | 是（页 C） | ✅（child 已 root，worker 读 kpageflags） | 拒绝点火 + 重喷 |
| 4 | W3: seccomp | `child_task+0x860` | 是 | ✅ | 同上（**shell 域直接 skip**） |

⇒ **只有 W1 与 W2-first 是"盲写"：miss 一定 panic，且没有任何见证能救。**
`W2b`/`W3` 的 miss 由 witness gate 变成"重喷"，**不致命**。

于是 `P(doors) ≈ p_W1 × p_W2first × P(W2b 最终命中)`。观测：
- `p`（见证过的后期回收，`hit/miss`）：**HIT 2 / MISS 9 ≈ 0.18**（来自 3 发深链）；
- 静默开火时 W1 落地率：**7/11 ≈ 0.64**；
- 实测 doors 率：**4/34 ≈ 0.12**，静默子集 **4/17 ≈ 0.24**。

⇒ 模型自洽：**`P ≈ p²`，`p ≈ 0.45–0.55`。** 这也解释了为什么"再多旋钮"都只在 ±1 发的噪声里 ——
任何单笔 `p` 的改善都被"另一笔盲写仍是 ~0.5"稀释。

### 论文式结论（本轮最重要的一条）
> **链路对"回收命中率 p"的敏感度是 p²（对 2 笔盲写）。要 90% 端到端，单笔 p 必须 ~0.95 ——
> 而本项目已穷尽约 20 个免重编回收旋钮，全部落在 p≈0.5。⇒ "把它固定下来"在**不减少盲写笔数**的前提下不可能达成。**

> ⚠️ **本轮结尾自我修正（见 §3 与 §3c）**：这条"p² 硬上限"叙述**已被否证**。
> 修正后的 `SKIP_W1=1`（盲写 2→1）实测 **0/3 vs 0/3**，与 A0 无差别；而本 session 的失败签名分布在
> **至少三面墙**（回收 `+0x4b8`、owner 池 `+0xfa8`、stamp `+0x1b0`）上。
> ⇒ 正确的表述不是"p²"，而是"**多个 ~0.5–0.8 的独立关卡相乘**"；减少盲写笔数只动了其中一面。
> 保留 §2 的原始推理与数据（它是真实的），但**结论以此修正为准**。

---

## 3. 免重编杠杆：把盲写从 **2 笔压到 1 笔** —— `GHOSTLOCK_SKIP_W1=1`

**机理**：shell/AFU 域里 **task discovery 在 W1 之前就能跑**（认证归档 `afu-1009_184931-slot1/gl.log` 第 50–74 行：
`perf task: … (908/1024 votes)` ×7 → `owner pool: 7 tasks`，全部发生在第 81 行 `=== W1 ===` **之前**）。
payload 源码也明说（`main.c:5103-5111`）：
> "W1 always fires ~300 ms into the process, W2 always ~10 s in … **Skipping W1 puts the cred write on the
>  timing that is known to work.**  **W2 needs no permissive state**: it rewrites the child's cred directly
>  and there is no LSM hook on that path."

⇒ `SKIP_W1=1` 后，**W2 成为整条链唯一的盲写**（cred + realcred 共用同页 slot 0/1）。
`P(SKIP1) ≈ p × P(W2b) ≈ 0.5 × 0.8 ≈ 0.40` —— 约为交付臂的两倍。

### 事先判据（写死在 `work/afu-early.sh` 头）
- 若"盲写笔数是决定变量"，则 SKIP1 臂的 `walk_won` / 到达深度 / doors 应**系统性高于** A0；
- 若 SKIP1 与 A0 同率 ⇒ "笔数"不是变量（那 p 的成因要回炉）。

### ★★★★ 仪器缺陷（本轮第二次自伤，留档）：`GHOSTLOCK_FORCE_W1=1` **盖掉了** `SKIP_W1=1`
`core/main.c:5112-5135` 的求值顺序是 **先 SKIP、后 FORCE**：
```c
if (SW) { selinux_ok = 1; }        // SKIP_W1=1 -> 跳过 W1
if (FW) { selinux_ok = 0; }        // FORCE_W1=1 -> 强制 W1   ← 后执行的赢
```
而 canonical 配方**本来就带 `GHOSTLOCK_FORCE_W1=1`** ⇒ **20:38 / 21:04 两批的 "SKIP1" 臂实际都跑了 W1**
（归档逐字：`[-] GHOSTLOCK_SKIP_W1=1 -> going straight to W2` 紧接 `[-] GHOSTLOCK_FORCE_W1=1 -> running W1` 与 `=== W1: SELinux ===`）。
⇒ **那两批里的 "SKIP1" 与 "A0" 是同一个配置，差别是纯噪声。** 修法：SKIP1 臂必须带 **`GHOSTLOCK_FORCE_W1=0`**；
并且**臂校验**要查 `=== W1` 是否真的没出现（只 grep "going straight" 不够 —— 我上一轮就栽在这）。

### 两批小样本（**已作废的 SKIP1**，仅留 A0/MAXA1 有效）
| 臂 | 发 | fire | won | landed | doors | oops |
|---|---|---|---|---|---|---|
| A0（交付；含名义 SKIP1 的 4 发） | 8 | 10–41 | 0,0,0,0,0,0,0,**2** | 0,0,0,0,0,0,0,**2** | **1** | `+0x4b8`×5 / `+0x1b0`×2 |
| MAXA1（有效） | 2 | 13 / 17 | **3** / 1 | **3** / 0 | **1** / 0 | `+0x13fc` / `+0x5a4` |

⇒ 诚实结论：**本轮静默开火 8 发只出 1 次 doors（12%），远低于档案的 6/23（26%）。**
这本身就是一条材料：**率带"时间/设备累积状态"分量**（本 session 已连打 ~14 发、每次都 panic 重启）。

### ★★★★★ 修正臂的最终判决（`afu-early-1009_213943.log`，臂校验列 `skip=`/`w1=` 已生效）

| r | 臂 | fire | skip/w1 | won | landed | doors | oops |
|---|---|---|---|---|---|---|---|
| 1 | A0 | 15 | 0/1 | 3 | 4 | 0 | `+0xfa8` |
| 1 | SKIP1 | 15 | **1/0** | 1 | 0 | 0 | `+0xfa8` |
| 2 | A0 | 15 | 0/1 | 0 | 0 | 0 | `+0x4b8` |
| 2 | SKIP1 | 7 | **1/0** | 0 | 0 | 0 | `+0x4b8` |
| 3 | A0 | 11 | 0/2 | 1 | 0 | 0 | `+0x4b8` |
| 3 | SKIP1 | 8 | **1/0** | 2 | 0 | 0 | `+0x4b8` |

⇒ **`SKIP_W1=1`（盲写 2→1）没有改善：0/3 vs 0/3。**
**⇒ "盲写笔数 = 决定变量" 这条假说（§2 的 p² 模型）被否证。** 两臂的失败签名同分布（各 1 次 `+0xfa8`、2 次 `+0x4b8`）。
公平地说：n=3/臂太小，只能说"**没有可见的、值得据此改交付配置的效应**"。

---

## 3b. ★★★★ 修正臂一出，墙就**换了**：从"回收 miss"移到 **`+0xfa8`（owner 复用/池重建）**

修正后第一批（`afu-early-1009_213943.log`，臂校验列 `skip=`/`w1=` 已生效）：

| 发 | 臂 | fire | skip/w1 | won | landed | doors | hit/miss | oops |
|---|---|---|---|---|---|---|---|---|
| r1 | A0 | 15 | 0 / **1** | 3 | 4 | 0 | 1/3 | **`+0xfa8`** |
| r1 | SKIP1 | 15 | **1 / 0** | 1 | 0 | 0 | 0/0 | **`+0xfa8`** |

⇒ **两臂都停在 `rt_mutex_adjust_prio_chain+0xfa8`** —— 这是本项目最老的签名：**同一个 owner task 被走查两次**
（`g_owner_pool[g_walk_seq % g_owner_count]` 复用），而 `util.c` 的 OWNER POOL 注释逐字说第二步会追第一条留下的 stale waiter。

`main.c:882` 的护栏是 `if (g_owner_count >= 2 && g_walk_seq + 2 > g_owner_count) gl_build_owner_pool();`
（池 6、`GL_OWNER_LEAKS_MAX=6` 硬上限）。**一次 run 需要的 walk 数**：
`W1(1) + W2(cred, 每次尝试 2) + W2b(1) + …` —— **`MAX_ATTEMPTS=5` 时任何一次重试都会把 walk 数推过 6 ⇒ 触发池重建**。
这正是 `MAX_ATTEMPTS=1` 那两发（`204604` 命中 doors、`205816` 未走远）的共同背景：
**把 walk 数压在池容量之下 ⇒ 不触发重建 ⇒ 跨过 `+0xfa8`。**

⇒ **新假说 H2（可检验）**：`GHOSTLOCK_MAX_ATTEMPTS=1`（或 2）通过"不触发 owner 池重建"提高端到端率，
与回收无关。**这与旧记录（app 域 §13："MAX_ATTEMPTS=1 把 walk 数压到 4 < 池 6 ⇒ 不触发池重建"）自洽。**
判据：修正批次里 `MAX_ATTEMPTS` ∈ {1,5} 的 `+0xfa8` 出现率。

**H2 现状（未定）**：有效样本里 `MAXA1` = **1/2 doors**（`204604` 命中，`205816` 未走远），`A0` = **0/8**（本 session）。
n 太小；**H2 只有"提示性"支持**。`+0xfa8` 在修正批里出现 2/6（都在 r1）⇒ 它确实是真墙之一，但不是唯一。

---

## 3c. 本轮"墙"的全貌（本 session 14 发的 oops 分布，静默开火）
| 签名 | 含义 | 计数 |
|---|---|---|
| `+0x4b8` | 回收 miss（页不是我们的） | **8** |
| `+0xfa8` | owner 复用 / 池重建（stale PI link） | **3** |
| `+0x1b0` | mcast stamp 未送达（`x27==0`） | **2** |
| `+0x670` / `+0x13fc` / `+0x5a4` | 其它（relink / refcount / value-as-pointer） | **3**（注：部分发被重复计数，逐发看日志） |

⇒ **"率的瓶颈"不是一个墙，而是至少三面墙（回收 / owner 池 / stamp）**，每面都 ~独立地以 ~0.5–0.8 的概率挡住一发。
端到端 ≈ 三者之积。**这也解释了为什么任何单旋钮只动 ±1 发。**

---

## 4. 本轮排除 / 修正的旧说法

1. **"低 kwork ⇒ 必胜"不成立**。本批两发在 kwork=6 / 13 开火仍 panic（`+0x4b8` / `+0x13fc`）。
   ⇒ 安静**只是清掉 ≥116 那一格**（0/23），**不提高 p 本身**。
2. **"后期回收更差是因为 run age / 子进程 churn" 尚无有效样本**：本想说 `SKIP_W1=1` 让 W2 成为第一笔回收来检验它，
   但那条臂被 `FORCE_W1=1` 盖掉（见 §3）⇒ **该假说仍开放**，修正臂正在跑。
3. **"n=2 的 A/B 能定旋钮" 不成立**：本轮 3 臂 ×2 的方差完全淹没效应。**任何旋钮判决都要 n≥10/臂。**

---

## 5. 器件与产物
- 新增：`work/afu-early.sh`（AFU 早回收/少盲写 A/B，带强 settle 门 + 逐发 regime + 根残留即停不重启）。
- 改动：`work/recipe/dace-5.15.144.env`（settle 门 90000/180000）+ `assets/ghostlock/recipe.env`（sync）。
- 归档：`work/afu-1009_2038*`…`2058*-slot1/`（6 发）、`work/afu-early-1009_203818.log`。
- 设备：全程 **BL `locked=1`**，只写 `/data`、`/cache`。

## 6. 下一步（按成本）
1. **把 settle 门修正去重编入 APK**（asset 已同步，需 `assembleDebug` + `adb install -r`）——这是 App 实际成功率的 2× 级改动。
2. **SKIP1 的 8 发认证判决**（本轮已在跑）。若成立 ⇒ 交付臂改 `SKIP_W1=1` + 强门。
3. **payload 级（须点头，改哈希）**：在 frag 页里加**第三个 slot**（页尾 `0x3600` 起仍有 ~2.7 KB，slot ≈ 2.5 KB），
   让 **W1 + W2 的 cred/realcred 三笔共处一页** ⇒ 盲写 2→1。判据：单臂 n≥10 认证样本 `doors ≥ 5`。
4. **交付层**：App 已有**有界跨启动重试预算**（`Jailbreak.KEY_RETRY_BUDGET`，默认 **0=关**）。
   对"p² 彩票"，这是工程师能给的确定性答案；是否开启由 Steve 定（会多耗启动次数）。

---

## 7. ★★★★★ Steve（21:5x）「手动操作完全不能取得 magisk」—— 卡点定位：**Shizuku 服务端的生命周期**

### 7.1 先厘清"手动"走哪条路（读码，不猜）
- **UI 主按钮** `onRunNow`（`MainActivity.kt:108-117`）→ **`runViaShizuku(dryRun)`**，即 **shizuku 路（shell 域 uid 2000）**。
  旁边那个 `onRunApp`（`MainActivity.kt:153-158`，注释写明"旧分支，仅当 Shizuku 不可用时"）才走 **app 域**。
  ⇒ **手动主按钮本来就是对的（shell 域）**；它失败不是因为选错域。

### 7.2 设备实测：**服务端没在跑**
```
$ pm list packages | grep shizuku        → package:moe.shizuku.privileged.api     （管理器在）
$ ps -A | grep shizuku_server            → （空 —— 服务端不在）
$ ps -A | grep moe.shizuku               → 2756 u0_a125 moe.shizuku.privileged.api （只是管理器 UI 进程）
```
`ShizukuJailbreak.status()`（`ShizukuJailbreak.kt:257-263`）在三件事上判 `NOT_RUNNING`，其中就是
`!Shizuku.pingBinder()`。**服务端不在 ⇒ 主按钮 `runViaShizuku` 连 UserService 都 bind 不上 ⇒ 手动跑等于什么都没发生。**

### 7.3 为什么服务端不在 —— 这是**结构性的**，源码自己写了
`ShizukuJailbreak.kt:126-137` 逐字：
> "…`libshizuku.so`：executed as uid 2000 … starts the server … **So the app cannot start it
> (it is untrusted_app and cannot exec as [shell])** … no token, no broadcast and no exported activity involved."

而服务端**只在两种情况下存在**：
1. 有人以 **uid 2000** 执行管理器的 `libshizuku.so`（adb / "通过 ADB 启动"）；
2. （Shizuku 的无线调试模式配对后，管理器可自行拉起）。
**内核 reboot 会把 uid-2000 服务端带走**（它 PPid=1 但仍在同一内核里）；而 exploit 的**每一次失败都是 panic ⇒ reboot**。
⇒ **失败不仅花掉这一发，还连带把唯一能跑通的路由（shell 域）一起毁掉**。这就是"完全不能"的算术：
`P(手动成功) = P(服务端在) × P(本发命中)`，而第一项在第一次 panic 之后就归零。

### 7.4 本轮实测（修复 + 端到端验证）
1. **重启服务端**：`work/shizuku-start.sh` ⇒ `shizuku_server pid 5291 uid shell`（reparent PPid=1）。
2. **验证 app 能 bind**（用 app 自己的 dry-run，零内核写）：
   ```
   route=shizuku status=READY
   GL| <s> ping=true uid=2000 version=13 selinux=u:r:shell:s0
   GL| <b> Shizuku UserService connected
   GL| <s> Shizuku ready: uid=2000 Seccomp=0 context=u:r:shell:s0
   GL| <b> exec .../lib/arm/libghostlock64.so --dry-run
   [+] [settle] firing: cpu-kwork-ji/s=7 (best=7) after 95000ms, 19 samples     ← 新配方门生效
   [+] dry-run: target recognised; no kernel writes attempted
   ```
   ⇒ **手动路由本身是好的**；新 settle 门也确实进了 APK。

### 7.5 结论：卡点是**「shell 域的入口会死于 panic」**，不是 exloit 本身
- 想把手动做成"可靠"，只有两条路：
  **(A) 让服务端活过 reboot**：Shizuku 的**无线调试模式**（在表上开 Wireless debugging + 与管理器配对，
  **不需要 PC**）会让管理器在每次开机自起服务端；配一次即可。**这需要 Steve 在表上点几下**（我会给卡片）。
  **(B) 彻底不要 shell 域**：把 **app 域（route=app）路**修通 —— 那是唯一"纯自身"的路，墙是
  **孩子继承的 seccomp 过滤器**（`setresgid/setgroups` 被 trap ⇒ gid 垃圾 ⇒ 无 root 通道），修法 = **W3**。
  W3 的已知两处未决：① 零写落 `target-8` 的瞄准偏移（旋钮 `GHOSTLOCK_W3_AIM_DELTA=+8` 未在 app 路干净测过）；
  ② app 路 pair 闭合（`W2_SECOND_FRESH=1` 曾在 BFU 首次闭合）。
- **(A) 是当务之急**（让用户现在就能用）；**(B) 是"纯自身"的真答案**（多会话工程）。

### 7.6 新门下的实跑（22:15，`work/afu-magisk-hunt.sh 5`）
- **第 1 发**：`walk_won=0` ⇒ panic（回收 miss）。
- **第 2 发 = DOORS-OPEN**：`walk_won=4 write_landed=4 beacon lead_uid=0 hits=1 miss=0`，
  `[GLROOT] payload: doors open` + `root channel USABLE` + `no app seccomp filter (adb/shell flow); skipping W3` +
  `[T+29300ms] exploit complete`。
  ⇒ **新 settle 门（90000/180000）在本轮小样本里 1/2 命中**（此前同类 1/8）。n 太小，只能说"方向对"。
- **但这一发没有留下可用的 Magisk**，两个原因（都被日志钉住）：
  1. **payload 的 post-root 脚本没跑** ⇒ `/data/local/tmp/su`、`glroot.info` **都不存在**（`ls` 报 No such file），
     `glroot.sock` 是**上一个 boot 的陈旧物**。⇒ **没有 `su`、没有 handoff**（`gl.log` 里 0 条 `handoff|magisk|ksud` 行）。
     这与里程碑 §四的结论逐字一致：`execl("/system/bin/sh",…)`（`main.c:3613`）在 kernel 域子进程里没跑成。
  2. **随后内核 panic**：ramoops 签名 `rt_mutex_adjust_prio_chain+0xe88`（refcount 打在 0），
     `Comm: gl225` **和 `Comm: irq/205-qcom-sl`**（一个 IRQ 线程也被波及）⇒ 设备 reboot，root 随内核消失。
- ⇒ **现状小结**：**"拿到 root（doors open）" 与 "载入 Magisk" 之间还差一环** ——
  就是里程碑 §四写的那个落点：**由 app 自己在 root 通道上跑 shim**（`RootChannel.exec`）。
  而且这一环还必须在"payload 退出 ⇒ 通道消失"之前的窗口内完成。

### 7.7 已实施：app 自载 Magisk 的那一环（`ExploitService.runHandoffViaChannel()`）
- 依据：payload 的 handoff 在**它自己生成的 root 脚本**里（`main.c:1487-1510`）：`MAGISK_BIN="$HOME_DIR/magisk"`
  → `--daemon` → 轮询 `-V`；而该脚本在这台机器上**从不执行**（见 7.6①）。
- 实现（`ExploitService.kt`）：成功（`ok`）且非 dry 时，**在软重启之前**用 **`RootChannel.exec`** 跑同一条链：
  ```
  export GHOSTLOCK_HANDOFF=magisk GHOSTLOCK_HOME=<app files dir>
         GHOSTLOCK_MAGISK_HOME=/data/adb/magisk
         GHOSTLOCK_MAGISK_ASSEMBLER=<home>/magisk_from_app.sh
         GHOSTLOCK_MAGISK_ENABLE=<home>/magisk-enable.sh
         GHOSTLOCK_MAGISK_APPLY_POLICY=1 GHOSTLOCK_MAGISK_PROTECT_BOOT=<pb>
         GHOSTLOCK_MAGISK_FROM_APP=<installed pkg>
  ; ( <home>/magisk --daemon ; 轮询 <home>/magisk -V ) > <home>/magisk-handoff.log 2>&1 ; <home>/magisk -V
  ```
  环境**逐个镜像 `prepareEnv()` 交给 payload 的那份**（shim 只读这些键）；**best-effort、非致命**
  （handoff 失败不许把一次活的 root 会话报成失败）；转写落 `<home>/magisk-handoff.log` 便于 app 内日志查看。
- 构建/安装：`BUILD SUCCESSFUL`；APK 内 **payload 仍 `d252add5`**；dex 含 `app-handoff`/`magisk-handoff`；`adb install -r` 成功。
- **未验证**：要等一次 `ok`（doors open）才会触发 —— 本轮那一次 app 真跑（22:46，shizuku 路、AFU）**panic 重启**了
  （boot_id 变、`bootreason=kernel_panic`），所以**这条新路径尚未被实跑验证**。

### 7.8 另一个实测坑：**重装 APK 后 app 会丢 Shizuku binder**
`install -r` 重启进程后，`route=shizuku status=NOT_RUNNING`（即便服务端在）；**`am force-stop` + 重开**后恢复
（`Shizuku UserService connected / uid=2000`）。⇒ 部署新 APK 后必须 force-stop 一次。
另：**BFU 下 Shizuku 路必然 NOT_RUNNING**（binder 靠进程转前台才推；BFU 无 activity）——**必须先解锁**。
