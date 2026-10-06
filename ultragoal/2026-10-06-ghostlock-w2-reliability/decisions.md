# decisions.md — 待裁决 / 已裁决

## 已裁决（Steve）
| # | 问题 | 裁决 | 影响 |
|---|---|---|---|
| A1 | bootloader 状态 | **保持锁定**，解锁仅应急 | 永不写 boot/init_boot/vbmeta/dtbo/persist |
| A2 | 审查 vs 实现 | 审查只出意见；先问"该不该做"再问"怎么做" | 报告 = 根因 + 可证伪判据 |
| A3 | git | **只为本地快照/回滚** | 不 push、不发布 |
| A4 | 需要他动手时 | 用 AskUserQuestion 选项卡片，不要正文打断 | — |
| A5 | 没实质进展前不要中断会话 | 连做 | 只在破坏性操作/需人在场时停 |
| A6 | 失败方法论 | **不承认"偶然失败"**；禁止用"N 发统计率"代替找根因；默认假设"我方实现错了" | 一切"率"先证仪器可靠 |
| A7 | SELinux permissive | **是受支持的正常状态**，不作为紧急、不为此自动重启 | 只防 `initialized` bit0=0 |
| A8 | 实现前 | **先读懂上游机制再改**，与上游不同处要说清为什么 | — |
| A9 | 第二枪（`W2_SECOND`） | 并存做 A/B | 已实测：清空它才能让 repair 轮得到 |
| A10 | presteal 扫描 | 做扎实（已做完：默认 40 最优，80/160 更差） | 该旋钮关闭 |
| A11 | UI 入口 | 默认走 **shell(Shizuku) 分支** | 已接线并端到端验证 |
| **A12** | 设备预算（2026-10-06 22:0x） | **每会话 panic 重启上限 30 次**，到点停手报告、不擅自加 | S1/S2 的执行规模受此约束 |
| **A13** | S2 次序（2026-10-06 22:0x） | **先零构建扫旋钮**（S2a）；不够再考虑 prepare-diff(S2b) / 结构移植(S2c) | 先读代码定语义，再挑 ≤4 键单变量扫 |
| **A14** | 本地 git 仓库（2026-10-06 22:0x） | **建**，配 `.gitignore` 排除 `*.zip`/`*.img`/`fw/`/`build/` | 阶段提交有落点；仍不 push |

## 待裁决（本次一并提出）

### D1 — 设备预算上限
今天已耗 ~55 次 panic 重启（后续会按 HANDOFF §5 的口径重新点数）。S1/S2 每轮 N=6 ≈ 6 次重启。
- 选项：① 每会话上限 **30** 次、到点停手报告；② 上限 60 次；③ 不设上限。
- 推荐 ①：配 S0 降成本后，30 次重启能覆盖的发数从 ~30 提到 ~60+。
- 阻塞：S1/S2 的执行规模。

### D2 — S2 的次序（**已按审查重排为 S2a/S2b/S2c**）
主导失败已确认是 `+0x4b8` 回收 miss（本轮 Shizuku **6/6**，按顺序重解析 pstore 后确认）。
- **S2a（先做，最便宜）**：63 个白名单键里**从未扫过**的回收相关键（`MOVRECLAIM` / `PAIR_WAIT` / `PRESTEAL` / `PRESTEAL_HOLD` / `PSELECT_SHIFT` / `SENDS` / `SENDM` / `MCAST_SHAPE` / `MCAST_OFF` / `MCAST_TRIPLE_OFF` / `INIT_PARITY` / `TICK_LOG`）——先读代码定语义与默认值（零构建），再挑 ≤4 个做单变量扫描。
- **S2b（诊断）**：第 1 次 vs 第 2 次 prepare 的差异。
- **S2c（结构，最后）**：移植上游"每页自带 reclaim socketpair"（三套 heap context）。
- ❌ 原"先验证再点燃"设想**删除**：witness 需要已 root 的子进程读 `/proc/kpageflags`，而 W2 的目的就是 root 它 ⇒ **W1/W2 结构上不可先验后发**。
- 需你确认的只是：**是否同意"先零构建扫旋钮，不够再上结构移植"**；若你认为结构性缺口已很明显、不值得再扫，我直接进 S2c。
- 阻塞：S2 的执行规模与设备预算。

### D3 — ~~页内 init_cred 副本的 security 阻塞~~ **已由证据解除，无需裁决**
`GHOSTLOCK_INIT_CRED_COPY=1` 已在页 `+0x100` 写 init_cred 副本，并把 `cred->security(+0x78)` 指向页内
**合成 blob**（`+0x200`，osid=sid=1），注释明确"permissive 下合成 SID 足够"（`util.c:1587-1604`）。
⇒ 原"页内副本会因 `security==NULL` 死掉"的问题**已有现成解法**，S1 因此变成纯 env 的零构建 A/B。

### D4 — 是否给工作区建 git 仓库
`E:/Users/Documents/Agent Workspace/security-audit` **当前不是 git 仓库**（子目录 `work/tools/ghostlock-app`、`work/GhostLockApp` 各自是）。按 A3，阶段提交需要一个本地仓库。
- 选项：① 在任务根建仓库，配 `.gitignore` 排除 `*.zip` / `*.img` / `fw/` / `GhostLockApp/build/`，只提交 `ultragoal/` + `work/*.sh` + `work/tools/ghostlock-app` 的源码改动；② 不建，用文件快照取代阶段提交。
- 推荐 ①，但这属于"跨范围/根级"改动，按你的要求必须先问。
- 阻塞：S0 之后的"阶段提交"动作。

---

## 2026-10-07 00:5x —— **D4 定向实验（本条是当前主线）**

### 依据
`util.c:19-92` 的 **PORT DEVIATION LEDGER**（D1/D2/D3）+ `util.c:2078-2106` 的 **D4**：
- 回收分配 **order-2 MIGRATE_UNMOVABLE** skb frag；被释放的页会记到**它所在 pageblock 的 migratetype** 的 per-CPU 链表上
  ⇒ 交接只有在**目标 slab 页处于 UNMOVABLE pageblock** 时才可能赢；免费拿到这种 pageblock 的唯一条件是
  slab 被 `free_list[UNMOVABLE][2]` 服务。
- **mode 1（当前默认，= 所有历史运行）在 AFU 上"严格更差"**：它刻意清空 `free_list[UNMOVABLE][2]`，
  把泄漏子进程那一页逼进 `__rmqueue_fallback()` 赌博。
- **mode 2**：先分配 burst（偷+改标）再释放 ⇒ slab 遇到有货的 UNMOVABLE 表 ⇒ 确定性拿到 UNMOVABLE pageblock。
- 作者**预注册的证伪判据**（原文）：*"If PRESTEAL=2 changes nothing, the pageblock migratetype is not the deciding
  variable and this comment is wrong."* ⇒ **无论结果如何都可判定**（这正是 A6 要的形式）。

### 事实核查
- 配方无 `GHOSTLOCK_PRESTEAL` ⇒ 默认 1；`grep -rl "presteat=2"` 空 ⇒ **该臂从未跑过**。
- `pageblock_order = 10`（4 MB，作者 root 读 `/proc/pagetypeinfo` 实测）⇒ `pageblock_order/2 = 5 > order 2`。
  （想用反汇编独立复核 `steal_suitable_fallback`/pindex 公式，但本 vmlinux 符号表不含分配器内部函数——已内联；
  以实验为准，不再花时间。）

### 设计
`work/presteal-mode-ab.sh`：`ARMS="1 2 0" ROUNDS=5`，**交错**、每次 1 发、单变量、其余键固定（PAIRS=48/PRESTEAL_PAIRS=40/W2_SECOND=空）。
选 3 臂而非 2 臂：mode 0（纯 LIFO，最接近上游）用 5 发换一条独立的机制信息，值得。
**臂验证只看每发自己的日志**（`presteal=1` 的 pool 行 / `presteal=2` 的 UNMOVABLE seed 行 / mode 0 两者皆无）。
分析器 `work/presteal-mode-report.py`；panic 判定取该批 `sweep.csv` 的 `verdict`。

### 判据（事先写死）
1. mode 2 的 **W1 落地率显著高于 mode 1**，且 `witness -> HIT` 比例上升 ⇒ D4 成立，继续沿此方向（下一步 polish mode 2 的 seed 量 / 与 settle 组合）。
2. mode 2 ≈ mode 1 ⇒ **pageblock migratetype 不是决定变量**，D4 注释作废；回到"第二个 prepare 少做了什么"的结构性排查。
3. mode 0 明显好 ⇒ 上游纯 LIFO 路径在本机可用，应考虑把 D1 默认关掉（并复核 D2 是否仍必要）。

### 观察到的**两个独立终点**（别混）
D4 实验第 1 发（mode 1）就给了完整形态：`walk#1 ✓ → walk#2 ✓ → walk#3 ✓ → exploit complete`，
**三个 walk 全部 won**，但 `NO root channel reachable (file channel rc=5, socket unreachable)` ⇒ 设备留在 permissive。
⇒ 说明终点的失败有两个互不相同的层：
1. **回收可靠性**（D4 / settle 管的就是它）—— 决定 walk 能不能 won；
2. **cred store 是否真的落到 target** —— 决定 root 子进程能不能变 uid 0。
   离线已证：`/proc/<pid>/status` 的 `Uid:` 读 **real_cred（0x790）**，`getuid()` 读 **cred（0x798）**，
   而 W2 默认只写 0x798 ⇒ `beacon lead_uid=2000` **不能单独证明 store 失败**；
   而且 `commit_creds()` 有 `BUG_ON(cred != real_cred)` ⇒ **两个指针都必须写**。
   ⇒ 只有 **shape B**（无条件 `*(target)=value`）**且** `W2_SECOND=realcred`（补写 0x790）才可能同时满足。

### 排队中的下一步（等 D4 结果）
- 若 **mode 2 有效**（W1/W2 稳定落地）⇒ 立刻做「**mode2 + shape B + `W2_SECOND=realcred`**」，
  **两个见证分开记**：`/proc/<pid>/status` 的 `Uid:`（=real_cred）与子进程自己的 `getuid()`（=cred）。
  判据：`getuid()==0`；`Uid:` 与 `getuid()` 都是 0 ⇒ 最后一公里打开。
- 若 **mode 2 无效** ⇒ 按 D4 的预注册判据宣布"pageblock migratetype 不是决定变量"，
  转向 **`GHOSTLOCK_PRESTEAL_HOLD=1`（需先推 gl214）** 与 **`GHOSTLOCK_PRESTEAL=0`** 的解释，
  并回到"第 2 次 prepare 少做了什么"的结构性排查。

### 本轮已知的混淆（分析时必须处理）
设备在"跑完但不 panic"之后会被留在 **permissive**（A7：不自动重启），于是**下一发**的 settle 判据会变成 PSI
（`/proc/pressure/memory` 在 enforcing 下被 SELinux 挡掉）⇒ **臂与判据可能相关**。
报告器已带 `enf`/`cm`（churn metric）两列，并**按判据分层**输出，禁止把两种判据混在一起汇总。
