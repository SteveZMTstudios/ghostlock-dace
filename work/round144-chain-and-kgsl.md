# round144 — "链式利用"评估：Copy Fail 出局，但 kgsl 是一条**独立**的、今天就能碰的路

> 触发：Steve「5.15 不安全，应该能找到很多链法；如果能关掉 SELinux，理论上可以配 copy-fail」。
> 本轮为 host-side + 只读设备探测（试开设备节点、读 config/sysfs），**未开火**。

## 1. Copy Fail（CVE-2026-31431）—— **在 dace 上出局（硬证据）**

- Copy Fail = `AF_ALG(algif_aead) + splice()` 的**确定性 4 字节页缓存写** ⇒ 篡改 SUID 二进制内存镜像 ⇒ root；
  **无竞态、无偏移**（正合"稳定"的胃口），2026-04 公开，影响 2017 年后的内核。
- 但 dace 的 `/proc/config.gz`（已存 `work/dace-kernel.config`）：
  `# CONFIG_CRYPTO_USER is not set`、`# CONFIG_CRYPTO_USER_API_AEAD is not set`（HASH/SKCIPHER/RNG 同样 not set）
  ⇒ **AF_ALG 这个接口在本机内核里根本不存在** ⇒ **触发面不存在，与 SELinux 无关**。
- ⇒ **Copy Fail 一票否决**。（这也解释了"Android 上普通应用用不了 algif_aead"——不只是 SELinux，多数 Android 内核压根没编 `CONFIG_CRYPTO_USER`。）

## 2. 但"关掉 SELinux 解锁更多面"这个**原理是对的** —— 实测到具体清单

以 **shell（enforcing）** 身份试开（只做短暂 `O_RDWR` open，无副作用）：

| 节点 | 现在 | |
|---|---|---|
| `/dev/kgsl-3d0`（Adreno GPU） | **OPEN_OK** | 不需要 permissive |
| `/dev/uhid`、`/dev/uinput`、`/dev/binder` | **OPEN_OK** | 不需要 permissive |
| **`/dev/ashmem`** | **DENIED** | **permissive 才解锁** |
| **`/dev/dma_heap/*`（全部 9 个：`system`、`qcom,system`、`qcom,display`、`qcom,qseecom(-ta)`、`qcom,secure-*`、`qcom,user-contig`）** | **DENIED** | **permissive 才解锁** |
| `/dev/tun`、`/dev/ppp`、`/dev/vhost-vsock` | DENIED | permissive 才解锁 |

⇒ **W1（把 SELinux 设成 permissive）能确定性地解锁 `dma_heap` 全家 + `ashmem`** ——
而 2026 年那条"**OEM 通用内核利用**"（untrusted_app→root、跨 Samsung/Xiaomi/Oppo）走的正是
**shared-memory / DMA-buffer heap 节点**这一类。**你的直觉方向是对的。**

## 3. ★ 更好的发现：**kgsl 根本不需要 permissive** —— 我们今天就够得着

- dace：`/dev/kgsl-3d0` = `crw-rw-rw-`（0666），`ls /sys/class/kgsl/.../gpu_model` = **`Adreno702v2`**；
  SoC = **`monaco`**（Snapdragon W5 Gen 1 / SW5100），**vendor SPL = `2024-11-01`**。
- 这是 Android 上最经典的 LPE 面之一，且**有公开的完整研究**：
  - **CVE-2024-23380**（KGSL GPU 内存破坏 → Android root）—— **Google Android Offensive Security 的技术长文**（BlackHat USA 2024），含从"零权限 app"到 root 的完整路径；
  - **CVE-2024-38399**（KGSL faults 子系统 UAF，竞态）—— 有公开 PoC 与补丁分析的博客；
  - **CVE-2024-21471**（kgsl IOMMU unmap UAF）；
  - **CVE-2025-27038**（Adreno/kgsl UAF，**CISA KEV 在野利用**，2025-06 修复）⇒ **dace 的 2024-11 SPL 肯定没修**。
- **含义**：kgsl 这条路**与我们的 futex 原语完全独立** —— 不需要 W1、不需要 permissive、不需要 Shizuku 之外任何东西，
  **只要一个能在 shell 域跑的 kgsl 利用**。这可能是比"把 futex 成功率从 20% 抬到 45%"更有前途的方向。

## 4. 诚实评估

**"我们能搞成吗？"**
1. **只靠现有 futex 原语**：不行（单发近一致不可达；q 到顶；减笔实测为负）。
2. **Copy Fail**：出局（AF_ALG 不存在）。
3. **permissive + dma_heap/ashmem 链**：原理成立、面已实测到清单；但需要**第二个漏洞**（dma_heap/ashmem 类），
   且必须先把 W1 打中（~45%）——仍是两步、第一步是彩票。
4. **kgsl 链（最有前途）**：**不需要彩票**（不依赖 W1），面已可达，且有公开研究可循。
   代价：GPU 驱动的武器化是**实打实的大工程**（命令提交/ringbuffer/内存对象），且要确认 monaco/Adreno702 的适配性。

## 5. 建议的下一步（按性价比，都能 host 侧先行）
1. **取回 kgsl 的三份公开材料**（CVE-2024-23380 的 Google 长文、CVE-2024-38399 博客+PoC、CVE-2025-27038 的 Qualcomm 公告），
   判定哪一条**未被 dace（2024-11 SPL）修复**、且适配 monaco/Adreno702。
2. **确认 kgsl 是否真的可达**：写一个最小程序（open + `IOCTL_KGSL_GPUOBJ_ALLOC`），在 shell 域跑一次（**只读/无破坏**）
   —— 这一步就能证明"零成本第二级入口"成立。
3. 若 (1)(2) 都过 ⇒ **把 kgsl 当主攻**，futex 原语降级为可选前置（或彻底不用）。
