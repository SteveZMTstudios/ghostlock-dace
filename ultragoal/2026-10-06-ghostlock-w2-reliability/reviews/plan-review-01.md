# plan.md 第 1 轮审查（独立子代理，2026-10-06 22:0x）

审查者不是计划作者。审查对象：`plan.md` v1。结论：**计划方向对，但 4 处必须改**，已全部采纳并落到 v2。

| # | 级别 | 发现 | 我的核实 | 处置 |
|---|---|---|---|---|
| 1 | **MUST FIX** | S0#3 只去掉宿主 `am kill-all`，却留下真正跑在 Shizuku 路上的 app 侧 `trimMemory()`；而 §9.1 否证的是**宿主** TRIM | 自查 `ShizukuUserService.kt:132,180-193`：确实**无** env 开关，且注释自称有效 | 改：S0 增加 `GHOSTLOCK_UITRIM` 开关做 A/B；"已证无用"的措辞收回 |
| 2 | **MUST FIX** | S1 把 `+0x1b0`/`+0xe88` 也归因于 value 位置，与自己的分类法冲突（`+0xe88` = owner 已死；`+0x1b0` 的 x28 在 vmalloc/栈） | 与 `research/crash-taxonomy.md` 一致 | 改：S1 验收拆成三条独立判据；新增 S1b 专攻 owner 来源 |
| 3 | **MUST FIX** | S1 有**现成**更便宜杠杆：`GHOSTLOCK_W2_MODE=1` 已把 W2 value 设为页内；`GHOSTLOCK_INIT_CRED_COPY=1` 已写带**合成 security blob** 的页内 cred 副本 | **亲自核实**：`util.c:1375-1380` + `main.c:5262-5268` + `util.c:1587-1604`，三处均存在且语义如述 | 改：S1 变成**零构建** 2×2 A/B；D3 的 security 阻塞随之解除 |
| 4 | **MUST FIX** | S2b（"先验证再点燃"）覆盖不到主导失败：witness 需已 root 的子进程，而 W2 的目的就是 root 它；且漏了 §8.3 候选② | HANDOFF §8.3 原文确认 | 改：删除该设想，S2 重排为 S2a 旋钮扫描 → S2b prepare-diff → S2c 结构移植 |
| 5 | optional | S2 前提可能是小样本假象；应先补一个**可比**的 Shizuku N≥6 基线 | 本轮 Shizuku N=6 已跑（W1 3/6、W2 1/6），但当时 S0 未做 | 采纳为 S2 的前置：S0 完成后重测基线 |
| 6 | optional | 判据太松（"N≥6 ≥2 发" ≈33%；permissive 豁免让留 permissive 的一发也过关） | — | 采纳：改为 ≥4/6 且每个失败发必须可归因；permissive 记未达标、不豁免（仍按 A7 不作紧急处理） |
| 7 | optional | 事实漂移：重启次数、`am kill-all` 结论强度、`rb_leftmost` 措辞 | — | 采纳并修正措辞 |
| — | 阶段取舍建议 | S0 保留（非过程戏）；S1 降级为与 S2 同批的诊断项；S3 并入 S2 | 与 S1 三条独立判据的改法一致 | 采纳 |

**审查者未覆盖、由我补上的两点**：① 本轮"Shizuku 6/6 死在 `+0x4b8`"是我按**顺序**重解析 pstore 后才得到的，审查时我给的摘要里还带着"5/6 死在分配器"的错误（把无关 WARN 当致命项）——已在 `research/crash-taxonomy.md` 更正；② `gl_build_owner_pool()` **默认禁用**（未设 `GHOSTLOCK_OWNER_POOL` 即 return），所以审查 #2 里"owner 来自 owner pool"的表述需修正为"来自 `g_leaked_current` / `SLIDE_INIT_TASK`"。
