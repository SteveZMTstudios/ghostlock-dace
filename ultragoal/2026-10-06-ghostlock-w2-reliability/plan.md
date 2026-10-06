# 总体计划 — ghostlock 写入链可靠性（v2，已过一轮审查）

## 交付物
Shizuku（shell 域，app 的**默认入口**）路上，写入链**可重复**跑通到会话级 root 通道：
`W1 → W2 cred → W2b repair → exploit complete → su -c id = uid 0 (u:r:magisk:s0)`。

**验收判据（缺一不算过）**
1. `doors open` 出现，且 `su -c id` 从 **uid 2000** 出发返回 `uid=0 context=u:r:magisk:s0`；
2. **N≥6 连发里 ≥4 发**达成判据 1，**其余每一发都能指到已知崩点类**（"不承认偶然失败"）；北极星是上游的 ~95%；
3. 轮末 `Enforcing` + BT `crashed 0` + 无 `su`/`.gllive` 残留；若留在 permissive，该轮**记为未达标**并按 A7 不作紧急处理，但必须单独记录、不得豁免通过；
4. 全轮**不写 boot/init_boot/vbmeta/dtbo/persist**（硬约束，永不变）；
5. **成本**：单发墙钟 ≤ ~3 min（现状 ~7.2 min）。

## 使用场景 / 边界
单设备、单用户（Steve）；目标是"可重复的手动越狱"，不是量产；无人值守不是目标（panic 后需解锁）。
不改 bootloader 状态；不写 `persist`。

## 阶段

### S0 —— 降成本 + 修仪器（无设备风险，**先做**）
本轮 6 发花了 43 min（≈7.2 min/发），其中大部分是"等"；同时踩到 3 个仪器地雷。
1. 新增 `work/crash-parse.py`：**按顺序**解析每发 pstore，输出致命 `pc` + 故障地址 + 是否用户 VA；
   判据 = **最后一条** `pc :`（或 `Internal error:` 之后那条），**不是第一条**（第一条常是无关的
   `WARNING … mm/page_alloc.c:5255 __alloc_pages_slowpath+0xa68`）；无 panic 的发**禁止**沿用陈旧记录。
2. `shizuku-hunt.sh` 轮询改为**事件驱动**：盯 payload 日志的最后 `=== <stage> ===` 与进程存活，出现终止态即收尾；保留兜底上限。
3. 去掉宿主侧 `am kill-all`；**并给 app 侧 `trimMemory()` 加 `GHOSTLOCK_UITRIM` 开关**（§9.1 否证的是**宿主** TRIM，跑在 Shizuku 路上的 app 侧 trim 尚未被否证 —— 审查指出这是原计划的事实错误）。
4. summary 的 `panicsite` 改读**本发归档**，不读设备上的活 pstore（会拿到上一发的记录）。
**验收**：同批 N=3 墙钟 ≤ ~9 min，且致命 pc 判定与人工逐发核对一致。

### S1 —— 零构建 A/B：让 W2 的 value 落在自己的页内（**无需改代码**）
已核实现成开关：
- `GHOSTLOCK_W2_MODE=1` ⇒ `fake_right = base + 0x100`（**页内**）；`=2`（默认）⇒ `data_addr(init_cred_image)`（`.data`、**页外**）。见 `util.c:1375-1380`、`main.c:5262-5268`。
- `GHOSTLOCK_INIT_CRED_COPY=1` ⇒ 页 `+0x100` 写 init_cred 副本，并把 `cred->security(+0x78)` 指向页内**合成 blob**（`+0x200`，osid=sid=1）；注释明确"permissive 下合成 SID 足够"。见 `util.c:1587-1604`。⇒ 直接解掉原 D3 的 security 阻塞。
**做什么**：2×2（mode 2/1 × copy off/on），每格 N≥4。
**验收（三条独立判据，不得捆绑）**：① `+0x1b0` / `+0xe88` 是否消失；② `beacon lead_uid`；③ W2 落地率。
**可证伪**：若 mode=1 后 `+0x1b0`/`+0xe88` 不归零 ⇒ **value 的位置不是这两类的原因**（审查指出 `+0xe88` 更可能来自 owner 选择，见 S1b）。
**风险**：`INIT_CRED_COPY` 的注释记录过"无条件写这 192 B 曾让 W1 从 ~8/9 掉到 0/3" ⇒ 只允许 W2 运行时开。

### S1b —— `+0xe88` 的真实来源：owner 选择
`+0xe88` = `get_task_struct(owner)` 打在 `usage==0` 的对象上。owner 取自 `main.c` 1496 附近的
`g_route_owner[0]` / `g_owner_pool`（**默认禁用**，`gl_build_owner_pool()` 直接 return）/ `g_leaked_current` / `SLIDE_INIT_TASK`。
**做什么**：`GHOSTLOCK_TASK_LEAK` 与 `GHOSTLOCK_OWNER_POOL` 的单变量 A/B；确认 `usage==0` 是否绑定 `g_leaked_current`（"leaked、仍 running" 的任务一旦退出就会 `usage==0`）。
**验收**：`+0xe88` 归零，或能指名道姓地说出是哪一个对象。

### S2 —— 主导机制：`+0x4b8` 回收 miss（本轮 Shizuku 6/6）
**已否证**：`PAIRS` 加宽 / `PRESTEAL_PAIRS` 调值 / `MCAST_STAMP=upstream` / `am kill-all` / MemFree 量级 / 起跑 enforce / `SETTLE_MAXMS` / `ROUTE=tcp`。
- **S2a（先做，最便宜）★ 已有具体落点** —— 见 `research/s2a-established-configs.md`：
  `work/round78-afu-first-panic-free.md` 记录过**AFU 上首次 0 panic、3/3 walk 全存活**，配置是
  `GHOSTLOCK_SETTLE=1` + **`GHOSTLOCK_MCAST_SHAPE=b`** + **`GHOSTLOCK_MOVRECLAIM=512`**；
  对照"前 8 次 AFU（shape A）= 8/9 panic"。而**当前循环跑的是 shape A + MOVRECLAIM 关**，
  与那个正面结果的差异**只有这 2 个未测旋钮**（SETTLE 已等价开启）。
  - **B1 ✅ 已做（22:34，N=4）**：`SHAPE=b MOVRECLAIM=512`。**a1 是 Shizuku 路上第一次跑完整条链**
    （walk#1/#2/#3 全存活、3 次写落地、`exploit complete`、设备未 panic），失败只剩 `beacon lead_uid=2000`。
    a2/a3/a4 仍在 W1 崩（1×`+0x1b0`、2×`+0x4b8`）。
    ⇒ **推翻**"shape B 让 miss 不崩"；**保留**"MOVRECLAIM 才是提高命中的那个"（待分离）。
  - **B2 ✅ 已做（23:23，N=4）**：**只 `MOVRECLAIM=512`（shape A）⇒ 0/4 跑完、4/4 崩在 `+0x4b8`**。
    ⇒ **MOVRECLAIM 单独不够**；三臂对照见 `research/s2a-established-configs.md`。
    ⇒ **两个开关都不消除 `+0x4b8`** ⇒ 那一类仍未解释，S2 需往下走（S2b/S2c）或先补扫 `MCAST_TRIPLE_OFF=0x18`（与上游的偏离，A8 最该先对齐）。
  - **S2a 剩余候选**：`MCAST_TRIPLE_OFF=0x18`（**上游放置 vs 本移植的 0**，零构建）· `PRESTEAL_HOLD` · `SENDM` · `PAIR_WAIT`。
  - **S2b（诊断）**：第 1 次 vs 第 2 次 prepare 的差异（HANDOFF §8.3 候选②）。清理层已与上游逐行对齐。
  - **S2c（结构，最后手段）**：移植上游"每页自带 reclaim socketpair"（`heap.current/prebuilt/quarantine`）。

### S0b —— 砍掉归档开销（**新发现，成本的正解**）
B2 的计时实测：发射前准备只有 ~50 s、真正跑 5–15 s，**每发 150–200 s 全在"归档"**（等 adb 从 panic 重启回来 + 拉两个各 ~300 KB 的 pstore）。
**做什么**：改为在**设备上**先抽崩点相关的那几行（`pc :` / `Unable to handle` / `Internal error` / `Call trace` 及窗口），宿主只收几 KB。
**验收**：单发墙钟再降 ≥50%；且 `crash-parse.py` 在本发归档上的判定与"整段拉回"时一致。
**注意**：**不能**在 `shizuku-hunt.sh` 运行中改它（shell 按偏移续读）。

### S1/末段（B4，进行中）
**S1 判据已按离线发现重写**（见下）：W2 写 `cred`(0x798) 而 `/proc/status` 读 `real_cred`(0x790) ⇒
原"`lead_uid=2000` = 没 root"的判据**作废**，必须**两个见证分开记**。
- **B4（23:4x 起，N=4）**：`SHAPE=b + MOVRECLAIM=512 + W2_SECOND=realcred`（= B1 配置 + 写 real_cred）。
  判据：`/proc/status` 的 Uid（real_cred）与子进程自己的 `getuid()`（cred）**分开记**；
  `getuid()==0` 而 `lead_uid=2000` ⇒ 证实见证读错字段、cred 写早已生效。
  - 备选：白名单里其余未扫的回收相关键（`PRESTEAL_HOLD` / `PAIR_WAIT` / `SENDM` / `MCAST_TRIPLE_OFF` …）。
    `GHOSTLOCK_PSELECT_SHIFT` 在白名单里但**代码中无处读取 ⇒ 死键，排除**。
- **S2b（诊断）**：第 1 次 vs 第 2 次 prepare 的差异（HANDOFF §8.3 候选②）。清理层已与上游逐行对齐。
- **S2c（结构，最后手段）**：移植上游"每页自带 reclaim socketpair"（`heap.current/prebuilt/quarantine`）。
- ❌ **原 S2b「先验证再点燃」删除**：witness 需要**已 root 的子进程**读 `/proc/kpageflags`，而 W2 的目的就是 root 它 ⇒ **W1/W2 结构上无法先验后发**（HANDOFF §8.3）。

### S3 —— 最后一公里（并入 S1 判据②，**不再独立成阶段**）
`beacon lead_uid=0` → `su -c id` 从 uid 2000 → `uid=0 u:r:magisk:s0`。
若 `route won` 而 `lead_uid` 仍 2000 ⇒ 回到 shape A 的条件写（`*(target+8)==node`，`cred+8`=0x7A0 是 `cached_requested_key`）。

## 依赖 / 顺序
S0 → S1（零构建，最便宜）→ S1b → S2a → S2b → S2c。
S1/S1b 只改 env，可与 S0 的脚本改动并行准备；**同一设备串行**。
S2c 是唯一需要大改代码的阶段，只有在 S2a/S2b 都指向"结构性缺口"时才投入。

## 主要风险
1. **设备预算**：每发失败 = 一次 panic 重启，今天已耗 ~55 次（见 decisions D1）。
2. **假归因**：今天已多次因仪器问题得出反向结论 ⇒ S0 是所有后续结论的前置。
3. `+0x1b0` 的 `x28` 在 vmalloc（栈上 waiter），**现有任何"页是不是我们的"见证都覆盖不到**。
4. 与上游语义不同处必须写清为什么（A8）。

## 已知假设
- 上游在本设备同类内核上 ~95% 成功 ⇒ 任何失败在我方实现里都有对应物。
- `/data/local/tmp` 是唯一 `DEFAULT_WORKDIR`（payload 硬编码 `glstage.sh`）。
