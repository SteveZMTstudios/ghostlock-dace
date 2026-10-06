# round112 — 为什么我们一直在追赶自己的进度（根因审查）

**触发**：用户问「我们进度应当加速了，怎么一直在追赶我们先前的进度？」
**性质**：这是审查，不是施工。以下只给根因、判据与结构性修法，**本轮不改代码**。

---

## 1. 症状：可以点数出来的"重新发现"

今天被判为"新发现"的条目里，至少 **4 条**在 09-30 就已经解决过：

| 今天的"新发现" | 09-30 的原始出处 |
|---|---|
| `W2_SECOND=realcred` 可用（run12 才"发现"） | `work/ARCHIVE/wear-…/GlRunner.kt:110` **早就写着** |
| `LEAKS` 必须 6、否则撞上 `init_task` 那一格 | 同上 `:136`，并附注释说明 W2 两次 + W3 一次各需一个 owner |
| settle 门（等设备安静再打） | 同上 `:98-102` |
| `rt_mutex_adjust_prio_chain+0xfa8` = owner 被复用 | 同上，注释原文 |

**⇒ 今天花掉的多个点火回合，主要买回的是 09-30 已付费的东西。**

## 2. 根因（三层，从近到远）

### 2.1 直接原因：重写 app 时**只搬了代码，没搬配方**
`work/wear`（`com.stevezmt.glwear`）→ `work/GhostLockApp`（`io.github.ghostlock.dace`）是一次重写。
代码搬过来了，**运行配方没有**。而配方此前唯一的存放处，就是被归档那个 app 的**源码文件**。

具体差异（我逐条核过）：

| env | 09-30 wear | 今天 GhostLockApp | 判定 |
|---|---|---|---|
| **`GHOSTLOCK_W2_SECOND`** | **`realcred`** | **缺**（且改用 `W2_SECOND_FRESH=1`） | ★ **真回归** |
| `GHOSTLOCK_LEAKS` | 6 | 6 | 今天才补 |
| `GHOSTLOCK_SETTLE*` | 全套 | 全套 | 今天才补 |
| `GHOSTLOCK_MAX_ATTEMPTS` | 3 | **1** | 刻意改（避重试 panic），但**没有记录为偏离** |
| `GHOSTLOCK_FLUSH` | `1` | 缺 ⇒ 取默认 `3` | **差异**（方向相反），未复跑验证 |
| `GHOSTLOCK_PAIRS` | 48 | 缺 ⇒ 默认就是 48 | 无害 |
| `GHOSTLOCK_CHILD_EXIT_SECS` | 45 | 60 | 差异，未验证 |
| `GHOSTLOCK_NO_COLOR` | 1 | 缺 | 无害 |

**`W2_SECOND` 这一条的杀伤力最大**：payload 的默认（两者都不设）是"只写一发"；
`W2_SECOND_FRESH=1` 把第二发变成**另开一个完整 stage（新 spray + 新页周转）**；
`W2_SECOND=realcred` 才是"同一页的 slot 1"（= 上游 `stash_prebuilt_page()/activate_prebuilt_page()`
的等价物，port 注释自己写的）。**今天的 run12 用后者拿到了 `doors open`；run13 用前者死在
"cred pair never closed"。** 也就是说，我们不是发现了新东西，是**把旧配置换成了更差的配置**，
再用一次点火把它换回来。

### 2.2 为什么配方没被搬：**它不是一个独立产物**
配方散落在 app 的 Kotlin 源码里 —— 没有 schema、没有默认值表、没有"基线配方"文件、
没有任何东西在编译期或运行期检查它。**换一个 app 壳子，它就消失了，而且没人会收到通知。**

### 2.3 为什么每次都只能"重新发现"：**knob 不可发现**
payload 源码里 `GHOSTLOCK_*` 的引用有 **82 处**（约 20+ 个不同的 knob），而：

- `--help` 只登记了 **2 个**（`GHOSTLOCK_W1_TARGET`、`GHOSTLOCK_W1_LEAF`）；
- `docs/` 里 **0 个**；
- 语义说明散在 C 注释里（写得很好，但**只有读源码才看得见**）——例如
  `GHOSTLOCK_FLUSH` bit0 的注释写着 *"FLUSH=0 panics at BFU, reproducibly … bit0 IS load-bearing,
  do not 'simplify' it away without re-running FLUSH=0"*，而任何只看 app 的人都看不到这句话。

**⇒ 调参面是"部落知识"，所以每个会话都要从源码里重新考古一遍。**

## 3. 三个放大器（让同样的错误反复发生）

1. **二进制 provenance 漂移**：APK 里打包的 `.so` 曾经**既不是** `build_runner.sh` 的 PROVEN
   **也不是**当前源码产物（今天才发现，差 73,840 B）。修法是"判据"（`strings | grep -c GHOSTLOCK_INIT_PARITY ≥1`），
   但**机制没修** —— 下次重建仍可能漂移。
2. **结论以散文存在**：结论写进 `round*.md`（叙事）与 `memory/*.md`（摘要），
   **不是"一条命令 = 一次基准回归"**。所以"09-30 达到过什么深度"只能靠人读报告回忆。
3. **记忆系统本身有损**：`MEMORY.md` 今天被压缩重写 **8 次以上**（14.9 KB → 10.7 → 12.5 …），
   每次压缩都在删内容。**这个机制本身就在制造"追赶自己"。**

## 4. 可证伪判据（一次点火就能验）

> **若根因是"配方丢失"，则把 09-30 的配方逐条搬回来（尤其 `W2_SECOND=realcred`、
> `LEAKS=6`、settle 全套、`MAX_ATTEMPTS` 恢复为 3 或明确记录偏离），应当立刻复现
> 09-30 的深度（W3 走完 / 拿到 root）。**

- 若复现 ⇒ 根因成立，且我们**不该再逐 knob 探索**，而应先把配方对齐再谈新变量。
- 若仍停在 W3 之前 ⇒ 根因不成立，差异在**二进制本身**（我们今天的 gl173–gl176 是在
  一个与 09-30 不同的基线上改的），此时应做的是"用 09-30 那一版二进制 + 09-30 的配方"
  跑一次，把变量真正分离出来。

## 5. 让进度单调（ratchet）的四件事

1. **配方外置 + 单一真相源**：`work/recipe/<kernel>-<device>.env`（key=value），
   app 只做"搬运"不做"发明"；payload 也读同一份（`GHOSTLOCK_RECIPE=<path>`）。
   **重写 app 不再能丢配方。**
2. **knob 可发现**：把全部 env 登记进 `--help`，并加 `--env-dump`（打印**生效值 + 来源**：
   payload 默认 / recipe / app overlay）。这一步会把"部落知识"变成"可查询事实"。
3. **基准 harness**：`work/bench.sh <recipe> <n>` → 输出**通过率**与**每次的 stage 深度**。
   用户的"95%"必须由它承载，而不是靠人工数。
4. **记忆纪律**：`MEMORY.md` 改为**只追加 + 索引**，不再压缩重写；历史细节留在 round 报告。
   （今天我已经违反这条 8 次。）

## 6. 我自己的责任

本会话早些时候我**读过**归档的 `wear/GlRunner.kt`（为了 W3/owner 语义），但**只抄走了 `LEAKS=6`**，
漏掉了同一份文件里就写着的 `W2_SECOND=realcred`。今天又把它当成"新发现的单变量"跑了两轮点火。
**这正是用户指出的那个模式，而我是它的执行者。**
