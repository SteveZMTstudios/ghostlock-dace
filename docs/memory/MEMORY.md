> **【复原入口】2026-10-26 00:45**：项目交接/复原说明 = `work/HANDOFF-2026-10-26-recovery.md`
> （已证明二进制 gl268 `cc06729b`、当前候选 gl276 `8f1243d5`、构建判据 `run_exploit` 尺寸 0x5978/0x597c、
>  三个未解决问题按优先级排序、今晚踩过的坑、已被数据排除的假设）。先读它，再读 2026-10-25.md 时间线。

# security-audit — 长期事实（2026-10-25 压缩版）

**目标**：TicWatch Pro 5（dace/SW5100，BL 锁定）取得会话级 Magisk（`su -c id`=`u:r:magisk:s0`）。
**验收**：干净重启 ×3 连发数局（1 负继续，2 负停手回滚，不许开第三发）。

## 判据纪律（最高优先级）

- **严格模式（Steve 2026-10-27 明确要求，因观察到"衰退"）**：目标一旦从困难项降级为容易项，
  我的结论质量会断崖式下降（app 域拿不到 ⇒ 转 shizuku ⇒ 成功率随即崩）。下列六条是硬约束，
  违反其中任何一条，该结论作废而不是"再打几发看看"：
  1. **先写判据再跑**：任何结论必须附一条可机器检查的否证条件，跑完只允许判"命中/未命中"。
  2. **每发数据必须自带身份**：`dex=` + `payload=` + `boot_id`，缺一不算数据（2026-10-27 血的教训：
     hot.sh 装的是本地构建，整晚"回滚到 s33"根本没发生）。
  3. **n<10 不出速率结论**；只允许出"某机制存在/不存在"。单发只用于取现场，不用于证明。
  4. **设备不是编译器**：改代码先过静态闸门（`sh -n` / 编译 / `work/lint-handoff-cmd.py`），
     不允许把语法错、拼装错的成本转嫁给一次重启。
  5. **声称"新发现/根因"前必须检索** 本目录 + `work/*.md`（原则 0.5）。
  6. **交付必须带"下一步否证点"**，否则视为未完成。

- 判据只有两个来源：**上游 `YuKongA/ghostlock-app` 源码**、**设备实测**。本区自写文档不可靠。
- **不承认偶然失败**：上游 ~95% 成功率 ⇒ 每次失败必须指到"哪里不对"。禁止用"N 发出率"代替根因。
- W1=写 `selinux_state.enforcing`（判据 `/sys/fs/selinux/enforce` 翻 0）；
  W2=`task->cred`/`real_cred`（判据 **cred pair 闭合**）；W3=seccomp，永不删。
- `route won`/`clean=1/1`/`success=1`/`write LANDED` **都不等于写落地**。
- **禁止这类推理**：「寄存器 X == 日志 Y ⇒ 内核读到我们的 stamp」；「route success ⇒ 写应落地」。
  现有唯一真判据见下节「W1 落地」。
- vmlinux 定位函数用 `llvm-nm -n` 定界，**不要用字节序列搜索**（`atomic_inc_not_zero` 序列出现 588 次）。
- 触发前只清一次 logcat，之后 append 式抓取（反复 `logcat -c` 会丢现场）。

## W1 落地值 = `target-8`（字节算术结案）

- mcast 臂落到 `*(target)` 的是节点 `__rb_parent_color` = **`target-8`**；
  闸门（`prepare_good_kernel_page` byte2 奇偶）验的是 pselect 臂的 `fake_right` ⇒ **对 mcast 完全无效**。
- `selinux_state=ffffff8002d240f8` ⇒ 落地字 `…40f0` ⇒ enforcing=0、checkreqprot=0、**initialized=0**。
- ⇒ mcast W1 **每次**清零 `initialized`（概率 100%）。唯一修复：`restore_selinux_through_root()` 里的 `load_policy`。
- `initialized=0` 签名：`/proc/2/attr/current`→`kernel` 成功、其余 `EINVAL`；dmesg
  `security_sid_to_context_core: called before initial load_policy`。后果：属性写全拒 → system_server FATAL →
  zygote 退出 → **`adb reboot` 变空操作**；污染期新建 inode 落盘无 xattr（需 root `restorecon -R`）。
- 健康判据：`cat /proc/self/attr/current`（好=`u:r:shell:s0`）、`setprop debug.xxx 1`（好=rc0）。
  `checkreqprot` 前后都是 0，**不能当判据**。
- **permissive 是受支持的正常状态**（Steve 2026-10-06 明确纠正），不要当紧急态、不要为它自动重启。

## 当前战况（截至 2026-10-25）

- **shizuku（shell）域唯一验证到 magisk 的二进制 = `gl268`**（PATCHES 0001–0014，无 0015；
  sha256 `cc06729bc47f195a`，2487392 B）。s6/s7 + res287 全套判据满足。
  ⇒ 0015 之后的补丁**从未在 shizuku 域验证**；动共享配方前先跑一发 shizuku 当闸门。
- **app 域从未成功**。最好成绩 = `doors open`，`magisk:s0` 计数 0。另一台手机（RMX6688）上上游原生
  app 域（`Seccomp=2`）全链通 ⇒ **app 域不需要 shizuku**，问题在本 fork 的 mcast 路径。
- **单一二进制铁律（Steve 连批三次）**：shell 域与 app 域唯一差别是 seccomp ⇒ 只允许一个 runner。
  域差异只能在 payload 内按 `Seccomp==0` 跳过 W3，**禁止 APK 层分叉/按域换二进制**。
  已删：`libglup64.so`、`dace.bin`、`use_upstream`、`ensureUpstreamProfile`。
- UI 主按钮已接 shizuku（`ShizukuJailbreak.launch`），app 域降为「备用（实验）」。
  `ShizukuStatus.NOT_INSTALLED` + `isInstalled()`。magisk 用设备已有的真 manager（过滤 `versionCode<=100` 的 stub）。
- 交付形态 **release 唯一**；debug APK 只用于 A/B。

## 机制核心

- **一次 PI walk 是破坏性的**（`rt_mutex_dequeue/enqueue` 就地改写 `rb_node`/`rb_leftmost`）⇒
  一把锁只能 walk 一次。对已消费锁再 walk ⇒ 内核在损坏的 rt_mutex 树上死循环（曾 soft lockup 1866 s，设备 31 分钟不可用）。
- `CMP_REQUEUE_PI errno=35`（EDEADLK）是**必需路径**：正是这次被中止的 proxy-lock 回滚把 rt_waiter
  悬垂在 waiter 内核栈上（= CVE 本体）。
- vmlinux 几何：`greqs=S-0x358`、`rt_waiter=S-0x2f8`、`waiter_off=0x60`、`optlen` 严格 264。
- dace 只能走 **multicast**（pselect 的 fd_set 窗口比 waiter 高 0xE8，已逐帧否掉）；
  multicast route **完全不用 `request->target`**（`(void)request;`），stamp 只写 `fake_task`/`fake_lock`。
- dev 有 4 核同频无大核（cpu0/cpu3 max 均 1708800 kHz）⇒ `main=3/consumer=0` 无拓扑收益。

## 构建纪律

- **必须 NDK 27.0.12077973**（28.x 产物小 82 KB、函数尺寸全不同）。复现前读 `work/build_gl.log` 的 `-- CC:` 行。
- 判据 = 行为指纹 + **逐函数尺寸**；不能用 sha256（`gl_logcat` 被内联）。
- `GL226-PROVENANCE/` 只读；`work/build_payload.sh` 是唯一构建入口；断言含 `*` 的行必须 `grep -qF`。
- 补丁 0006/0007/0008 停用。**更宽/更强的守卫不等于更安全。**
- profile 二进制是派生产物（上游 exporter 生成），**手改字节 = 未验证改动**。
  execution 默认值来自 `execution-tuning.conf`（`cpus.main=0/consumer=1`、`prepare_max_attempts=4`、`w1_attempts=15`）。
- `hot.sh` 的 `runner_env` 只有第一个键生效 ⇒ 关键旋钮写进 `config.h` 编译进 payload。
- 不用 adb shell 直跑 payload；push 要 `MSYS_NO_PATHCONV=1`；hot.sh 前台单轮。

## 设备 / 红线

- 内核 arm64、用户空间纯 32 位（`abilist=armeabi-v7a,armeabi`），payload 是 64 位静态 ELF。
- `panic_on_oops=1`、`kptr_restrict=2`、`/proc/config.gz` 可读；`5.15.144`，`task_real_cred=0x790`/`task_cred=0x798`。
- **屏幕非活跃时绝不许常亮**（不 `svc power stayon true`、不调大 timeout、不点屏绕）。
- 卡开机第二屏与 exploit 无关（PAL 音频 HAL `loadHwModule() error -19`），`adb reboot` 约 40 s 恢复。
- 记录 pstore 前核时间戳（可能是上一发残留）；pstore 用 `cat /sys/fs/pstore/dmesg-ramoops-N`，**不要先 `ls`**。
- 不得破坏硬件：不往 `/data`/`/cache` 外写、不改 bootloader/内核、SELinux 标签坏了立刻修。
- **不许 SIGTERM 驱动进程**（它同时是 logcat 搬运工和 restore agent 宿主）。

## 操作纪律 / 协作

- **原则 0**：每取得实质进展（新判据/新补丁/新读数/新工具）立刻 `git add -A && git commit`。
- **原则 0.5（Steve 2026-10-27 要求）**：回答"新发现/根因"之前，**必须先检索本目录 + `work/*.md`**，
  确认这条是否已被一个月的研究覆盖。已覆盖就引用，不许重新推导一遍当新结论。
  **补充（2026-10-27）**：引用"某实验未执行/未做"之前，必须先打开一手 EXP 文件确认它没有附带裁决
  （例：`2026-10-23.md:656` 写"EXP-1 未执行"，一手 `work/diag-2026-10-23/EXP-2026-10-24.md` 写的是
  "未执行，**已被源码自证否掉**"）。压缩记忆的单行摘要会丢掉裁决，导致同一死方向被反复重提。
  反例（当日发生 4 次）：把 10-13 `ANALYSIS-wtask-fix.md` 里的 `+0x1364 brk #0x800` 反汇编
  重新"发现"一遍；把 10-25 `GL-WL-WITNESS.md` 里的 `REFUSING to ignite` 当成新类别；
  把 `restamp=50000`（默认开）误判成"从未运行"。
- 不许吞 stderr；改源码用 Edit 精确匹配，不用 python 猜行号；不改用户 `DIAGNOSIS.md`。
- `work/` 白名单维护是本 agent 的活（`/work/*` 规则来自 codex，非 Steve）；新建目录必须补白名单。
- 需要 Steve 动手的动作（长按电源键、插拔线）→ 用选项卡片问，不打断正文。
- **没取得实质进展前不要中断会话**；同一轮里尽量把"取证→改动→验证"走完。
- 判"有没有日志"先 md5 比对；payload survivable log 需按最后一个 `exploit start` 切段。

## 已知的四类崩点（并存，非单一原因）

1. W1 写不落地（`route won`+`success=1` 但 `enforce=1`）→ 重试崩；
2. W2 前 perf 崩塌（`936 candidates discarded` / `57 votes`）；
3. W2 悬垂 waiter（pstore `+0x1364`，锁既非 W1 也非 W2 的）；
4. **settle 期间崩溃（无 `firing` 行）** ← 补丁 0029 正在处理，未验证。

## 分工（2026-10-27 16:35，Steve 决定）

- **CVE-2026-98260 已转交给另一个会话**：交接文件 `work/HANDOFF-98260-to-other-session.md`
  （触发已打通、偏移已实测、卡在 transfer、下一步=让 worker 自建计时器用满 5908 配额）。
  **本会话不再碰 98260**，专心 43499 的最后一米。
- **CVE-2026-43499 = GhostLock 本体**（`rtmutex: remove_waiter()` 用 `current` 而非 `waiter::task`，
  2.6.39–7.0.4 全中，CWE-416 栈 UAF）。我们折腾一个月的 futex PI 引擎就是它。

## 设备成本预算（2026-10-27 22:2x，Steve：电池健康已出现严重衰减）

手表是**不可替换的耗材**，本月的高频上机（每天几十发、连发、每发强制冷启 + 崩了再重启）
已经造成电池健康明显衰减。以下为硬约束，优先级等同判据纪律：

1. **每发前必须读电池**：`/sys/class/power_supply/battery/{capacity,cycle_count,charge_full,charge_full_design}`。
   低于 **40%** 不跑（先充）。每发把 `cycle_count` 记进日志。
2. **单次会话 ≤ 3 发**，禁止 `for i in 1 2 3` 这种连发；两发之间必须人工确认上一条结论。
3. **能离线回答的问题禁止上机**：反汇编、源码核对、日志复读、独立探针（不重启的那种）优先。
4. **每发必须绑定一个可机器判别的判据**；写不出判据就不发。
5. 上机产生的每一发都要计入 `work/FAILURE-FAMILIES.md` 的"最近一次"与当日成本记录。
