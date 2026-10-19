# round146 — Adreno/KGSL 路线（CVE-2025-21479）在 dace 上的**决定性否证**

日期：2026-10-11 19:2x–19:4x（自主模式）
性质：**NEGATIVE，但为高价值立即否证**（省下数周武器化工作）
设备未受影响：Enforcing、BL `locked=1`、无重启、无残留。

---

## 0. 结论（一句话）

**dace 的 Adreno 702 是 A6xx 代 GPU，CVE-2025-21479 不适用。**
三条相互独立的证据全部指向同一结论：① mesa freedreno 设备表明确写 `CHIP.A6XX, # NOT a mistake!`；
② 在 dace 上实跑参考利用（已按 dace 常量适配），`CP_SMMU_TABLE_UPDATE` 被固件拒绝
（GPU fault 里 TTBR0 仍是 **kgsl 的真实页表**，不是我们注入的值）；③ 该 GPU 的 SQE 固件
`a702_sqe.fw` 是这批固件里**最小的**（20 KB，而 a630 32 KB / a660 43 KB），属 A6xx 血统。

---

## 1. 做了什么（可复现）

1. **适配**：把公开利用（`work/adreno-exploit/cve-2025-21479_iqooneo8`）移植到 dace：
   - `KERNEL_PHYS_BASE=0x40000000`（dace 内核物理基址，来自 GhostLock dace profile 的 `kernel_phys_load`）。
   - `init_task` 镜像偏移 `0x2bc26c0`、`selinux_enforcing` 镜像偏移 `0x2d240f8`（同上 profile），
     改成**绝对物理地址** `KERNEL_PHYS_BASE + off`（不再依赖 idmap 相对偏移）。
   - `NPBUFS` 256→32（喷涌 512 MB，适配 dace 的 ~1 GB MemAvailable，避免上次的 OOM）。
   - `gPhyAddrs[]` 换成 64 个 dace RAM 区间候选（`0x4a000000..0xbf000000`，见 §3 RAM 图）。
   - 输出改无缓冲（`setvbuf`），并新增 `CHEESE_STAGE1_ONLY` 门（跑到 GPU R/W + stabilize 即停，**不写内核**）。
   源码：`work/adreno-exploit/dace/cheese.c`；二进制 `cheese_dace`（arm64 static，2.26 MB）。

2. **跑**：先单候选、再全 64 候选自动重试（`maybe_retry`）。
   结果：**64 发全部 `can't find target`**，0 命中，设备不崩、不重启。

3. **取证**（决定性）：跑一发后立刻 `adb bugreport`，取内核 dmesg：
   ```
   kgsl kgsl-3d0: GPU PAGE FAULT: addr = 40403004 pid=... name=cheese_dace ...
   kgsl kgsl-3d0: context=gfx3d_user TTBR0=0x752d9000 (read translation fault)
   kgsl kgsl-3d0: FAULTING BLOCK: CP
   ```

## 2. 为什么这就是判决

`DoWrite()`（`cheese.c`）在 draw state 里发的第一条命令是：
```c
*drawstate_cmds++ = cp_type7_packet(CP_SMMU_TABLE_UPDATE, 4);
drawstate_cmds += cp_gpuaddr(drawstate_cmds, phyaddr);   // ← TTBR0 := phyaddr（我们给的值）
```
即 **`CP_SMMU_TABLE_UPDATE` 直接把 TTBR0 设成我们传入的 `phyaddr`**。

- 在**脆弱**设备上（参考 README 的 Quest3 输出）：fault 行是
  `TTBR0=0x1234567841414141` —— 攻击者控制的值 ⇒ 覆写**生效**。
- 在 **dace** 上：fault 行是 `TTBR0=0x752d9000`，这是 **kgsl 该 context 的真实 TTBR0**
  （且不是我们任何候选值——候选都是 16 MB 对齐、以 `00000` 结尾，0x752d9000 不是）
  ⇒ **覆写根本没发生**，`CP_SMMU_TABLE_UPDATE` 被固件按 IB-level 检查拦下了。

同时 fault 的地址 `40403004` = `kFakeGpuAddr(0x40403000)+4`，说明**命令缓冲确实执行了**
（GPU 真的去读我们指定的 fake GPU 地址），只是 SMMU 表更新被拒。⇒
**不是"我们的实现没跑到"，而是"这代 GPU 不吃这个 bug"。**

## 3. 三条独立证据

| # | 证据 | 内容 |
|---|---|---|
| 1 | **mesa freedreno 设备表**（`src/freedreno/common/freedreno_devices.py:702`） | `GPUId(702) … ], A6xxGPUInfo( CHIP.A6XX, # NOT a mistake! …)` —— 明确 A6xx；注释就是为"702 这个名字容易误判成 A7xx"而写 |
| 2 | **实跑行为** | TTBR0 未被改写（§2） |
| 3 | **固件血统** | `a702_sqe.fw` 20 KB（a630 32 KB / a660 43 KB）；A7xx 新增 IB3（SDS 变 level 4）是 2022+ 旗舰线的事，A702 是 2021 年 11 nm 低端件 |

补充事实（设备实测）：`chip_id=0x07000201`、`gpu_model=Adreno702v2`、GLES 报 `Adreno (TM) 702`、
内核加载 `a702_sqe.fw` / `a702_zap.*`。**注意**：`chip_id` 高字节 07 是 kgsl 的"family"编号，
不代表微架构代次——mesa 明确按 A6xx 处理。

## 4. dace 内存布局（本次顺带测出，后续复用）

- `/proc/zoneinfo`（shell 可读）：仅 `DMA32`，`start_pfn=262144` ⇒ RAM 基址 **0x40000000**；
  `present=519680` 页 ⇒ RAM 顶 **≈0xBF600000**（present 2.03 GB / managed 1.73 GB）。
- `MemTotal 1.816 GB`、`MemAvailable ≈1.0 GB`、`SwapTotal 1.5 GB`（zram）。
- **`/proc/self/pagemap` 的 PFN 被抑制**（实测 `raw=0x8100000000000000`，present=1 但 pfn=0）
  ⇒ 用户态拿不到自己页的物理地址（这条路堵死，故只能候选猜测）。

## 5. 意义 / 下一步

- **收益**：在动手武器化之前就把这条线掐掉。若不查，会因为"有公开 PoC + 官方受影响名单含 SW5100"
  而投入数周，最后撞在"这代 GPU 根本没有 IB3/SDS=4"上。
  **教训**：Qualcomm 的受影响名单按 *SoC* 列，而 bug 在 *GPU 代次*；`SW5100` 在名单上 ≠ `Adreno 702` 适用。
- **关闭**：本路线作废（在 dace 上）。
- **若还要走 kgsl**：只能找 **A6xx 系**的 kgsl 漏洞（历史上确实有一批），但面对
  kernel 5.15.144 + vendor SPL 2024-11-01，需要逐个核对补丁状态。
