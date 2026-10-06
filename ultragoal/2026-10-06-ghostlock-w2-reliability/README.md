# 2026-10-06 ghostlock-w2-reliability — 任务总览

**任务**：在 **锁定 bootloader** 的 TicWatch Pro 5（Mobvoi `dace` / SW5100）上，让 CVE-2026-43499（futex PI UAF）写入链在 **Shizuku/shell 路**上稳定跑通，使会话级 root 通道能起来；设备必须始终可用。

**当前结果（一句话）**：写入链已能跑完全程（`W1 ✓ → W2 cred ✓ → witness HIT → W2b repair ✓ → exploit complete`），但**成功率不够**，而**主导失败机制是回收 miss（`+0x4b8` + 用户 VA）**；
另有第二类失败（`+0x1b0` / `+0xe88`，"写成功但 PI 链后续遍历不自洽"）只在走得最远的两发上出现。

## 现状数字（可靠判据 `mcast route won seq=1 walk#N`）

| 路径 | payload | 发数 | W1 落地 | W2 落地 | 走到 W2b |
|---|---|---|---|---|---|
| adb | `241ccdd2` | 23 | 13 | ~1 | 0 |
| adb | `0b345df0`（含 cleanup 修复） | 10 | 9 | 2 | 1 |
| adb + `am kill-all` | `0b345df0` | 6 | 4 | 2 | 2 |
| **Shizuku（UI 默认入口）** | **`ae8c9d84`（当前）** | **6** | **3** | **1** | **1** |
| Shizuku（历史） | 缺 cleanup 修复的各种旧版 | 21 | 3 | 3 | 0 |

> ⚠️ 历史那 21 发是**跨 payload 版本**的，不能与上面比。"Shizuku 只有 14%" 已作废。

## 崩点分类（指令级已核实，详见 `research/crash-taxonomy.md`）

| pc | 实测 | 机制 | 出现范围 |
|---|---|---|---|
| `rt_mutex_adjust_prio_chain+0x4b8` | 故障地址 = **用户 VA**（`0000007f…fbf`） | **回收 miss**：页不是我们的，仍是陈旧 `mm_struct` | **主导**：Shizuku 本轮 6/6、历史多数 |
| `+0x1b0` | `addr=0`；`x28` 落在 **vmalloc/内核栈**（栈上真 waiter），`waiter->lock == 0` | **不是回收问题**：写成功但 PI 链后续遍历自相矛盾 | adb+TRIM 批的 a5/a6（走得最远的两发） |
| `+0xe88` | `brk #0x800`；`refcount_t: addition on 0; use-after-free` | `get_task_struct(owner)` 打在 `usage==0` 的对象上 | adb+TRIM 批的 a2 |

## 材料索引
- 详细交接：`../../work/HANDOFF-2026-10-06-why-W1-collapsed.md`（§1–§10）
- 逐日日志：`../../.workbuddy/memory/2026-10-06.md`；长期事实：`../../.workbuddy/memory/MEMORY.md`
- 离线反汇编工具：`fw/vmlinux.elf` + NDK `llvm-nm/llvm-objdump`（用法见 HANDOFF §10）
- 证据目录：`work/sweep-2026-10-06_*`（adb 路）、`work/bench-2026-10-06_*_hunt`（Shizuku 路）
- `research/`、`plan.md`、`decisions.md`、`reviews/`

## ★ 2026-10-07 02:5x —— D4 判定：**成立**，`GHOSTLOCK_PRESTEAL=2` 成为新基线
三臂交错实验（`ARMS="1 2 0"`，n=20，全部 `enforce=1` 起跑 ⇒ 判据统一为 `vmstat-pages/s`）：

| 臂 | n | W1 | W2 | W3 | repair_ok | HIT | 完整 | panic | 致命崩点类别 |
|---|---|---|---|---|---|---|---|---|---|
| 0（无池） | 5 | 2/5 | 2/5 | 2/5 | 1/5 | 2/5 | 1/5 | 4/5 | `+0x1b0`×4 |
| **1（历史默认）** | 9 | 9/9 | 2/9 | 2/9 | 2/9 | 2/9 | 2/9 | 7/9 | **`+0x4b8`×7（用户 VA = 回收 miss）** |
| **2（D4 提议）** | 6 | 5/6 | **4/6** | 4/6 | **3/6** | **4/6** | **3/6** | **3/6** | `+0x1b0`×2、`+0xe88`×1 |

**决定性证据是失败"类别"的变化**：`+0x4b8`+用户 VA（目标页不是我们的）只在 mode 1 出现（7/7），
mode 2 一次都没有 —— mode 2 的失败改成"页已经是我们的，伪造对象没活过 PI 链遍历"。
⇒ D4 的证伪条件（"mode 2 无变化"）**未触发**，D4 的机制成立。
详见 `deliverables/S3-presteal-mode-ab-result.md`。
下一步：① 以 mode 2 为基线；② 修 `+0x1b0`/`+0xe88`（伪造对象存活）；③ 最后一公里（两个 cred 指针，独立问题）。

## 状态
- 研究期：**已收敛**。`plan.md` v2（已过一轮独立审查，见 `reviews/plan-review-01.md`）。
- 裁决：A12 设备预算 30 次/会话、A13 先零构建扫旋钮、A14 建本地 git 仓库 —— 均已记入 `decisions.md`。
- **S0 已完成（验收 partial）**：单发墙钟 **7.2 → 3.5 min**（-49%）；目标是 N=3 ≤ 9 min，实测 **638 s（10.6 min）未达**，
  残余是"panic 后重启 + 等 boot_completed"，属本设备固有开销。提交见 git `fbfa841`。
  验收过程中又抓到并修掉两个仪器缺口（MSYS 路径导致 `crash: <no report>` 假阴性；崩点按**线程**归因）。
- ⚠️ **B4（23:41）的 `DOORS OPEN` 是假阳性，已于 23:5x 撤回**：根因是我自己新加的事件驱动循环**按行号**解析设备返回的 5 个裸值，
  adb 在前面插了一行错误 ⇒ 全部错位 ⇒ `doors` 拿到错误文本 ⇒ 宣布成功并终止了整轮。
  设备上**活的** native log 里 `grep -c "doors open"` = **0**，attempt-2 自己写着 `self uid=2000 euid=2000 (post-route)`。
  修法见提交 `c68630b`（设备端自带标签 + 主机按标签读 + 非数字就重试）。**B4' 已用修好的判定逻辑重跑同一配置。**
- **B4 的前提仍成立**（不是猜的）：`main.c:3029-3037` 记录 `commit_creds()` 有 `BUG_ON(task->cred != old)`（`old = real_cred`）
  ⇒ **两个 cred 指针必须相等**，只写一个会在下一次 cred commit 时 panic（实测 `commit_creds+0x47c` oops）。
- **S2a-B1 已完成（见 research/s2a-established-configs.md）**：`GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_MOVRECLAIM=512`，N=4（22:3x 启动）。
- 设备预算用量（本会话，上限 30）：S0 验收 3 次 + B1 至多 4 次。
- 阻塞：无硬阻塞。
