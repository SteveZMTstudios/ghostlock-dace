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
