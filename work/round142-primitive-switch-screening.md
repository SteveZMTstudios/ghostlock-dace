# round142 — 换原语：候选筛查（host 侧，零设备成本）

> 目标设备 dace：`5.15.144-android13-8-gc8ae98590581-ab151`，编译 **2024-06-13**，SPL **2024-11-01**，
> BL `locked=1`，userspace 32 位 / arm64 内核，4 核，`panic_on_oops=1`。
> 我们的域：**shell**（uid 2000, Seccomp 0, CapEff 0）与 **untrusted_app**（app 自身）。
> 目的：找**替代 futex PI UAF** 的写原语 —— 重点是**不依赖 order-2 buddy 回收竞态**的那类。

## 1. 筛查判据（4 条）
1. 是**内核 LPE**（不是 framework/RCE 需要网络/物理）；
2. 从 shell 或 untrusted_app **可达**（不需要 CAP_*、不需要 userns、不需要物理 USB）；
3. 在 **5.15.144 未修**（修复落在 >5.15.144 / 2024-11 之后）；
4. 最好有**公开 PoC**。

## 2. 候选与判决

| CVE | 子系统 / 类型 | 可达性 | dace 判决 |
|---|---|---|---|
| **CVE-2025-38352**（"Chronomaly"） | POSIX CPU timers **UAF/race** → root | ptrace 自家子进程 + `timer_create`/`signalfd`/`epoll`/线程 —— **app 可达** ✓ | **★ 漏洞前提存在**（见 §3）；**但 PoC 假设不符**（见 §4） |
| CVE-2024-46852 | dma-buf **CMA heap** off-by-one OOB write | 需 `/dev/dma_heap/*` | **出局**：dace `CONFIG_DMABUF_HEAPS_CMA is not set`（`..._SYSTEM` 亦 not set） |
| CVE-2024-53104 / 53150 / 53197 | UVC / ALSA USB 驱动 OOB | 需**物理 USB 设备** | **出局**（app-only 路径够不到） |
| CVE-2025-0102 / 2025-0088(mremap) / 2025-0121 / 2025-0131 | MM / mremap / fs / scheduler EoP | 待查 | 保留（公开细节少，优先级低于 §3） |

## 3. ★ 头条候选：CVE-2025-38352 —— 漏洞前提**在 dace 上存在**

上游修复提交的原文（决定性）：

> "If an exiting non-autoreaping task has already passed `exit_notify()` and calls
> `handle_posix_cpu_timers()` **from IRQ**, it can be reaped by its parent or debugger right after
> `unlock_task_sighand()` … **This fix is not needed if `CONFIG_POSIX_CPU_TIMERS_TASK_WORK=y`**,
> because `exit_task_work()` is called before `exit_notify()`."

实测 dace 的 `/proc/config.gz`（已存 `work/dace-kernel.config`，6947 行）：

| 判据 | 需要 | dace 实测 | |
|---|---|---|---|
| `CONFIG_POSIX_CPU_TIMERS_TASK_WORK` | 不存在/=n（**漏洞前提**） | **符号完全不存在**（grep count = 0） | ✓ **脆弱** |
| 内核版本 | < 5.15.186（修复版） | **5.15.144** | ✓ |
| 触发可达性 | 本地、低权限 | app 可 `ptrace` 自家子进程 + POSIX CPU timer | ✓ |

⇒ **这是一个真实的、CISA KEV 在野利用的、app 可达的内核 UAF —— dace 在版本与配置两个维度都落在脆弱侧。**

**它比现原语好在哪**：UAF 的目标是 **`struct sigqueue`（小 kmalloc cache）**，靠 **cross-cache** 搬到 pipe buffer；
**不碰 order-2 buddy 回收** —— 小对象 slab 是 **per-CPU LIFO**，可控性远高于我们现在的墙。
公开 PoC `github.com/farazsth98/chronomaly`，作者明言 **"不需要任何内核 text 偏移"**（跨版本可移植），
目标 5.10.x，需要 2+ CPU（dace 有 4 核）。

## 4. ⚠ 但 PoC **不是 drop-in**：dace 的硬化集恰好是它排除的那些

Chronomaly README 列出的必需 config（其余与 dace 实测逐条对比）：

| 判据 | PoC 需要 | dace 实测 | |
|---|---|---|---|
| `CONFIG_PREEMPT` | =y | `=y` | ✓ |
| `CONFIG_SLAB_MERGE_DEFAULT` | =n | `is not set` | ✓ |
| `CONFIG_LIST_HARDENED` | =n | 不存在 | ✓ |
| **`CONFIG_DEBUG_LIST`** | **=n** | **`=y`** | ✗ |
| **`CONFIG_BUG_ON_DATA_CORRUPTION`** | **=n** | **`=y`** | ✗ |
| `CONFIG_INIT_ON_ALLOC_DEFAULT_ON` | off | **`=y`** | ✗ |
| `CONFIG_SLAB_FREELIST_HARDENED` | off | **`=y`** | ✗ |
| `CONFIG_SLAB_FREELIST_RANDOM` | off | **`=y`** | ✗ |
| `CONFIG_CFI_CLANG` / `SHADOW_CALL_STACK` | off | **`=y`** | ✗ |
| `CONFIG_KASAN` | 非 KASAN 行为 | 编译 `=y`（HW_TAGS），**运行时 OFF**（见 §4b） | ✓ |

**后果**：`DEBUG_LIST=y` + `BUG_ON_DATA_CORRUPTION=y` 会把"堆破坏"直接变成**立即 BUG/panic**
（dace 又 `panic_on_oops=1`，见 §4b）⇒ **Chronomaly 原样跑会在 corruption 步就 panic**，拿不到 root。
`INIT_ON_ALLOC` 会清零新分配（破坏 cross-cache 的"未初始化内容"假设）；`SLAB_FREELIST_HARDENED/RANDOM` 与 CFI 进一步挡路。

## 4b. ★ boot 命令行 + dmesg（从 `bugreport_dace_pre_w1.zip` 取得，shell 读不到）

shell 读 `/proc/cmdline` 与 `dmesg` 都被 DENIED；但 `bugreport_dace_pre_w1.zip`
（主 txt 25 MB，含 `------ KERNEL LOG (dmesg) ------` 段）里有**完整 boot 命令行与内核日志**。原文：

```
Kernel command line: stack_depot_disable=on kasan.stacktrace=off kvm-arm.mode=protected
  cgroup_disable=pressure console=ttyMSM0,115200n8 loglevel=6 log_buf_len=256K kpti=off
  kernel.panic_on_rcu_stall=1 rcupdate.rcu_expedited=1 rcu_nocbs=0-3 ftrace_dump_on_oops
  fw_devlink.strict=1 printk.console_no_auto_verbose=1 irqaffinity=0-2
  cpufreq.default_governor=performance slub_debug=- lpm_levels.sleep_disabled=1
  swiotlb=noforce cgroup.memory=nokmem,nosocket ... buildvariant=user
```

据此**修正/确认**了运行时状态（这几点 shell 侧拿不到）：

| 项 | 结论 | 依据 |
|---|---|---|
| **KASAN** | **运行时 OFF**（对我方有利） | 编译 `CONFIG_KASAN_HW_TAGS=y`（MTE 型），但 **dmesg 无任何 `KernelAddressSanitizer`/`kasan:` 初始化行**；cmdline `stack_depot_disable=on` + `kasan.stacktrace=off` + **无 `kasan.mode=on`** ⇒ GKI 生产启动关闭（SW5100 非 MTE 核，HW_TAGS 无硬件支持） |
| **SLUB 调试** | **全关** | cmdline `slub_debug=-` |
| **panic_on_oops** | **=1（任何 oops 必重启）** | 编译 `CONFIG_PANIC_ON_OOPS=y` / `VALUE=1`；cmdline 另有 `kernel.panic_on_rcu_stall=1` |
| **init_on_alloc** | **开（不利于我方）** | 编译 `CONFIG_INIT_ON_ALLOC_DEFAULT_ON=y`，且 **cmdline 无 `init_on_alloc=0`** ⇒ 新分配被清零 |
| IRQ 亲和 | CPU3 无 IRQ | cmdline `irqaffinity=0-2`（与旧记录一致） |

⇒ **净效果**：坏消息（`DEBUG_LIST`/`BUG_ON_DATA_CORRUPTION`/`INIT_ON_ALLOC`/freelist-hardening/CFI）仍在；
但 **KASAN 与 slub_debug 都被运行时关掉**，堆操作不再被插桩 —— 这比"KASAN 开着"好得多，
**要重写的面比 §4 首版估计窄了一层**。challenge 仍是 `DEBUG_LIST`/`BUG_ON_DATA_CORRUPTION`：
它们把 corruption 变成立即 BUG，而 `panic_on_oops=1` ⇒ 直接把 miss 变成重启。

⇒ **"有公开 PoC" ≠ "在 dace 上能跑"。** 要落地需要为**硬化堆**重新设计（或确认这些开关在 boot 时被关掉 —— 运行时无法从 shell 确认，`/proc/cmdline` 与 `dmesg` 对 shell 都是 DENIED）。

## 5. 诚实结论

1. **换原语在原理上成立，而且我找到了一个真实候选**：CVE-2025-38352 的**漏洞前提在 dace 上确定存在**（版本 + 配置双侧命中），且它是**在野利用、app 可达**的那一类 —— 这比现在这台机器上的 futex 原语更接近"可靠"。
2. **但它不是即插即用**：dace 的硬化集（KASAN / CFI / INIT_ON_ALLOC / DEBUG_LIST / BUG_ON_DATA_CORRUPTION / freelist hardening）正是 PoC 明确要求**关闭**的那些。移植 = 针对硬化堆重新设计利用，**数周量级**，且作者自己注明 cross-cache 在"内核很忙"时会失败（又是一类环境敏感性）。
3. 因此"换原语"**不是一天能交付的**，但它有**明确的、可执行的下一步**，不是空谈。

## 6. 建议的下一步（按性价比）
1. ~~确认运行时硬化状态~~ **已完成（§4b）**：KASAN 与 slub_debug 运行时关闭；`panic_on_oops=1`；
   `init_on_alloc` 开着；`DEBUG_LIST`/`BUG_ON_DATA_CORRUPTION` 开着。
2. **取回 Chronomaly 源码 + 三篇博客**（`github.com/farazsth98/chronomaly`），把它对堆的每条前提
   逐条映射到 dace（尤其：它的 corruption 是否落在 **list** 上 —— 若是，`DEBUG_LIST=y` 就是硬墙；
   若否，`DEBUG_LIST` 不影响），量化"要改多少"。
3. 评估是否值得投入（vs 接受"有界重试"）。**注意**：Chronomaly 的作者自己注明 cross-cache 在
   "内核很忙 / 已有 sigqueue 页在 partial 表"时会失败 —— 与现原语同类环境敏感性，别把"换原语"
   当成"自动获得确定性"。

## 7. ★ Chronomaly 源码判定（已 clone `work/chronomaly/exploit.c`，1473 行）

**机制**（4 阶段）：① POSIX CPU timer 竞态触发 `struct sigqueue` UAF；② 把 UAF sigqueue 的 slab 页
**cross-cache 成 pipe buffer 数据页**，靠**改写 `sigqueue->list.next/prev`** + `collect_signal()` 里的
`list_del_init()` 泄漏堆地址；③ 再把另一个 sigqueue slab 页 cross-cache 成 `struct cred` 页（1000 进程 spray）；
④ 把 `sigqueue->user` 指到 `target_cred+EUID_off-8` ⇒ **任意递减**原语 ⇒ 把 EUID 减到 0 = root。

**关键 blocker 判定**：
- 源码里 **`list` 操作是核心**（`SIGQUEUE_list_next_offset=0/prev_offset=8`，多处 `list_del_init` 依赖），
  且作者在 README 明确把 **`DEBUG_LIST=n` / `BUG_ON_DATA_CORRUPTION=n`** 列为必需。
- dace 实测：**`CONFIG_DEBUG_LIST=y`**、**`CONFIG_BUG_ON_DATA_CORRUPTION=y`**（`CHECK_DATA_CORRUPTION`
  在 `CONFIG_BUG_ON_DATA_CORRUPTION=y` 下走 **`BUG()`** 而非 `WARN()`）⇒ 列表不一致时**立即 panic**
  （且 dace `panic_on_oops=1`）。作者还要求 `LIST_HARDENED=n`（dace：**不存在** ✓）。
- 其余匹配：`POSIX_CPU_TIMERS_TASK_WORK` 不存在 ✓、`PREEMPT=y` ✓、`SLAB_MERGE_DEFAULT=n` ✓、
  `KASAN` 运行时关 ✓、`slub_debug=-` ✓。
- **另有工程量**：偏移全为 5.10.157 写的（`SIGQUEUE_obj_size=80` 等），5.15.144 需重新推导；
  作者自注 cross-cache 在"内核很忙 / 已有 sigqueue 页在 partial 表"时会失败。

**判决：Chronomaly 不能原样移植到 dace。** 它的**核心技巧就建立在"能自由玩弄 list 指针"之上**，
而 dace 的 `DEBUG_LIST=y`+`BUG_ON_DATA_CORRUPTION=y` 恰好把这一点变成"立即 BUG→重启"。
要落地 = **重写它的泄漏/整形阶段（绕开 list 操作）**，属研究级工作量，不是改偏移。

⇒ **"换原语"这条路：漏洞前提成立（真便宜），但现成 PoC 与 dace 的硬化集正面冲突。** 可行性下降；
在投入前应先评估"能否用不碰 list 的方式利用同一 UAF"（那是原创研究）。
