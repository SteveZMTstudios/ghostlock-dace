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

## 状态
- 研究期：**已收敛**。`plan.md` v2（已过一轮独立审查，见 `reviews/plan-review-01.md`）。
- 裁决：A12 设备预算 30 次/会话、A13 先零构建扫旋钮、A14 建本地 git 仓库 —— 均已记入 `decisions.md`。
- **S0 已完成（验收 partial）**：单发墙钟 **7.2 → 3.5 min**（-49%）；目标是 N=3 ≤ 9 min，实测 **638 s（10.6 min）未达**，
  残余是"panic 后重启 + 等 boot_completed"，属本设备固有开销。提交见 git `fbfa841`。
  验收过程中又抓到并修掉两个仪器缺口（MSYS 路径导致 `crash: <no report>` 假阴性；崩点按**线程**归因）。
- ★ **B4（23:51）出现 `DOORS OPEN`** —— Shizuku 路第一次命中成功标记，配置 = B1 + `GHOSTLOCK_W2_SECOND=realcred`（写两个 cred 指针）。
  证据 `work/bench-2026-10-06_234121_hunt/`；脚本在 attempt 2 主动停下以便使用 permissive 窗口。**恢复后第一件事是复核它**（见 `.workbuddy/memory/2026-10-06.md` 的 RESUME-HERE）。
- **S2a-B1 已完成（见 research/s2a-established-configs.md）**：`GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_MOVRECLAIM=512`，N=4（22:3x 启动）。
- 设备预算用量（本会话，上限 30）：S0 验收 3 次 + B1 至多 4 次。
- 阻塞：无硬阻塞。
