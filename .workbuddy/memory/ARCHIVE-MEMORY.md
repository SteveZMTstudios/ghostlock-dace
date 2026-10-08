# ARCHIVE-MEMORY —— 历史记录（从 MEMORY.md 搬出，内容未删）

## ★★★ 里程碑：锁定 BL 下已取到 root（2026-10-07 03:53）—— **⚠️ 该发是 BFU 工况**
> 事后用 `state` 行核实：`memfree=223952 kB` = BFU。**交付工况（AFU）从未成功过**，
> 见下面「AFU 实测」。这条里程碑**不能当成交付证据**。
- 配置 = `GHOSTLOCK_PRESTEAL=2` + `GHOSTLOCK_W2_SECOND_FRESH=1` + `PAIRS=48` + `PRESTEAL_PAIRS=40`
  + `W2_SECOND=`空 + `KEEP_PERMISSIVE=1` + `MAX_ATTEMPTS=5`；payload **sha `d42fa491`（2,397,880 B）= `/data/local/tmp/gl218`**。
- 四重独立见证：①`gl.out` 首行 boot_id 与本发一致 ②`real_cred store verified: child real_cred uid 2000 -> 0`
  ③`W2 witness: beacon lead_uid=0` ④`[GLROOT] shell up`+`uid=0(root)`，且 **`/data/local/tmp/su -c id`
  以 uid 2000 发起得 `uid=0 context=u:r:magisk:s0`**。`waited 10900ms` ⇒ 11 s 闭合。
- 文档 `work/MILESTONE-2026-10-07-root.md`；证据 `work/MILESTONE-2026-10-07-root/` + `work/sweep-2026-10-07_034245/`。
- 残余崩点 `+0x1b0`/`+0x4b8` 未除 ⇒ **单发复现率约 1/5–1/3**（靠 `MAX_ATTEMPTS=5` 重试；sweep 命中自动停）。

## 会话级 Magisk root（2026-10-05 21:47，Enforcing 下存活）
`work/glstage.sh` + `work/tools/magisk_from_app.sh` + `work/magisk-up.sh`；里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`。
**唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）。验收：`su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0`；蓝牙 `crashed 0`。

## ★★★★★ 最后一公里 = `real_cred` 从未被写
- 修好前：`cred pair never closed (cred=4294967168 real=2000)`（`0xFFFFFF80` 是 `main.c:4054-4066` 的"cred 换成功"签名 ⇒ cred 落地、`real_cred`(+0x790) 未写）；子进程硬失败（`main.c:2969-2971` `_exit(3)`）。
- **正解 = `GHOSTLOCK_W2_SECOND_FRESH=1`**（独立新页 + 重试）。⚠️ **不要**用 `W2_SECOND=realcred`（同页第二枪，`main.c:5375-5389` 记为本机确定性失效 6/6）。`W2_SECOND` 保持**空**。`PAIR_WAIT`(4570，默认 450=45 s)。
- **Plan B（若 cred 门再关）**：HackTricks 终点 = 伪造 `work_struct`/`subprocess_info` 让已有 worker 执行 `call_usermodehelper_exec_work`，helper 继承内核/init 凭据、**不改 cred 对象**。
- 对照 `JoinChang/ghostlock-oneplus`：只写 2 次（`enforcing=0`+`task->cred`），**不写 real_cred**（它走 `ksud late-load`）。**我们走 self-commit，必须两个都写。**
- `proc_status_of()` **成功返回 1（不是 0）** —— 调用方别写反。

## ★★★ 里程碑：锁定 BL 下已取到 root（2026-10-07 03:53）—— **⚠️ 该发是 BFU 工况**
→ 全文已移入 `ARCHIVE-MEMORY.md`（历史记录，非操作事实）。

## ★★★★★ settle 闸门确证是缺陷（2026-10-07），已改为**相对**判据
- 旧判据 = 绝对阈值（PSI 在 shell 域 DENIED ⇒ 退化成 `vmstat-pages/s<=80`）。真实归档读数
  **1461 / 1414 / 217 / 137** ⇒ **阈值不可达 ⇒ 每次靠 20 s 上限硬发 ⇒ 在 churn 里开火**。
  与既有记录吻合：**真达标 ⇒ 首次 walk 6/7；上限硬发 ⇒ 27/57**。
- 新判据 = **相对**（"当前样本在本次 settle 见过的最安静值 25% 以内"，floor=0，自校准无魔数）；
  新增指标 **`cpu-kwork-ji/s`** = `/proc/stat` per-CPU `system+irq+softirq`（**每个域都可读**）。
- ⚠️ **`sscanf(line+3, …)` 会把 CPU 序号吃进 v[0]**（正确是 `v[3]+v[6]+v[7]`）。
  第一版求和 `v[2]+v[5]+v[6]` = nice+iowait+irq ⇒ 读到 0 ⇒ **"永远安静"**（正是要消除的失效模式）。
  **通则：解析 `/proc` 行先确认第一个 token 是不是索引；绝对阈值换机器/换指标后必须重新验证可达性。**

## ★★★★★ app 侧的 root 通道（2026-10-07 打通，`RootChannel.kt`）
- **app 不能 exec `su`**：`run-as <pkg> /data/local/tmp/su -c id` → Permission denied（untrusted_app 不许 exec shell_data_file）。
- **但 app 能驱动 file channel**（`main.c:2448-2525`，纯文件 I/O ⇒ SELinux 只查 FILE 类）：
  写 `<nonce>\n<cmd>\n` 到 `<home>/.glreq`(0666) → payload `pread` 轮询、`sh -c` 执行、
  stdout/stderr → `.glout` → `.glstate = "<nonce> <rc>"`。**实测从 app 域**：`sn2 0` + `uid=0 … u:r:kernel:s0` ✓
- homes = `[Jailbreak.deviceFilesDir(ctx), /data/local/tmp]`（app 路 vs sweep/发布路，`GHOSTLOCK_PUBLISH_DIR`）。
- `RootProbe` 三级证据阶梯（**不要用自报 token 当唯一判据**）：
  **LIVE**（实跑 `id`，最硬）> **BEACON**（`uid_beacon` 的 `lead_uid=0`）> **STAGE**（自报）。
- ⚠️ **stage token 曾两边不一致**：Shizuku 路写 `ready`、app 域路写 `done`，而 `MainActivity` 比 `ready`、
  `JailbreakUiState` 比 `done` ⇒ 两个屏各自只认一条路。已统一 `TERMINAL_TOKENS`。
- ⚠️ 旧 beacon 文件可能是垃圾字节且**遮蔽**另一 home 的好 beacon ⇒ 解析不出字段就跳过该文件；
  LIVE 判据 TTL 12 s（> 7 s 轮询间隔）否则状态在"已越狱/未越狱"之间振荡。
- 验收：`adb -s <watch> logcat -s GhostLock | grep root-probe` →
  `ROOTED -- beacon(tmp): lead_uid=0` 与 `-- live: uid=0(root) … context=u:r:kernel:s0`。

## 复现率：有限次跨启动自动重试（`Jailbreak.KEY_RETRY_BUDGET`，默认 0=关）
残余失败 = kernel panic ⇒ **重启前无法上报** ⇒ "上一 boot 的 stage 非终结"本身就是失败报告。
BootReceiver 只在此时消耗一次预算并重新 arm（成功即清零）。上限 3，**严防**变成无限重启环
（见 BootReceiver 里 2026-10-03 的 permissive 自杀环注释）。

## 已修的 5 个真缺陷（本轮分水岭）
| # | 缺陷 | 证据 / 修法 | 效果 |
|---|---|---|---|
| 1 | 漏 `cleanup_page_prepare_state()` | 上游 `support/util.cpp:477` 开头两句都要调 | W2 落地 0/18→2/4 |
| 2 | `FAKE_TASK_USAGE_OFF` 0x40 应为 **0x38** | `get_task_struct`/`put_task_struct` 反汇编 `add x8,x0,#0x38` | `+0xe88`/`+0x13fc` 归零 |
| 3 | `stage_verify_ok(NULL)` 乐观返回 1 ⇒ 预检查伪造成功 | 改为返回 `g_last_write_routed` | real_cred stage 真的会重试 |
| 4 | `verify_w2_stage` 的"管道无答案"当失败 ⇒ `W2: cred` 重复写 5 次 | 回落父侧 **`CapEff`**（shell=0、init_cred=满） | 消除重复写、不再拖过 45 s 预算 |
| 5 | `real_cred`(+0x790) 从未被真写 | 启用 **`GHOSTLOCK_W2_SECOND_FRESH=1`**（独立 stage，`main.c:5419`） | cred 对闭合 ⇒ doors open |
- **通则：fake 对象里每个被解引用的字段都必须逐条对着内核反汇编核**（HackTricks 判据："a malformed waiter normally crashes before the useful erase operation"）。

## ★★★★★ 两个 cred 指针（离线定案）
- `proc_pid_status` @ `0xffffffc00864c8f4` 用 **`task+0x790`（real_cred）** 打 `/proc/<pid>/status` 的 `Uid:`。
- `__do_sys_getuid` @ `0xffffffc0081663c4` 用 **`task+0x798`（cred）**。常量冲突：`target.h` 0x820 / runtime 兜底 0x900 / **dace 条目 0x798（胜出）**。
- **`commit_creds()` 有 `BUG_ON(task->cred != old)`（`old=real_cred`）⇒ 两个指针必须相等**（实测 `commit_creds+0x47c` oops）。成功标记 = `main.c:3206` `[GLROOT] payload: doors open`。

## 上游 W2 语义（与我方**逐项一致** ⇒ 页内容/形状不是病根）
`memory/payload_builder.cpp`：值写（`preserve_child`）恒用 `{pc=value, rb_right=0, rb_left=target}`（shape B）；`Credential` ⇒ `fops = payload_base+CRED_COPY_OFF` + 填 cred 副本；`parent = target-8`。上游注释："The relink's second write lands in `*(value+8)`: cred image on W2, page rb_root at 0." ⇒ **W2b 修 `init_cred+8` 就是修这个连带写。** 我方 `util.c:1366-1419` 与之逐项相同，`util.c:1537 upstream_shape=1` 默认。地址与日志逐字节一致（本 boot slide=0）⇒ **排除**：页内容/shape 不同、`init_cred` 地址错、`mcast_waiter_off=0x60` 错。

## 会话级 Magisk root（2026-10-05 21:47，Enforcing 下存活）
→ 全文已移入 `ARCHIVE-MEMORY.md`（历史记录，非操作事实）。

## ★★★★★ W3 = app 域的墙（Steve：上一任研究员卡 5 天）
- W3 = 用写原语把子任务的 **`seccomp.mode` 清 0**（必要时清 `TIF_SECCOMP`），否则 root 子进程仍被
  app 过滤器约束（`ksud` late-load / `finit_module` 被 `SECCOMP_RET_TRAP`）。
- **墙（两条指令级性质，2026-10-08 实测定案，都推翻了旧说法）**：
  1. **非零值这条路是死路**：`*(target)=value` 的 arm 里 **`value` 是被当指针用的**。
     实测 arm B（`W3_MODE_VALUE=0x100000000`）→ `rb_erase+0x140` 报
     `WRITE to read-only memory at virtual address 0000000100000000`：**故障地址就是那个 value**。
     W1 安全只因为 `value = base+0x100` **指向我们自己喷洒的页**。⇒ **"低 4 字节为 0 的非零值"作废**
     （不是不落地，是把内核写崩）。
  2. **零写也不落在 nominal**：arm A（nominal `child+0x8e8`）与 arm C（`AIM_DELTA=+8` → nominal `child+0x8f0`）
     **两边都 `witness HIT`、两边 `lead_seccomp=2`** ⇒ "瞄偏 8 字节"也被否掉。
- **★ 领先假设：写对地址、写错 task。** `seccomp.mode`/`TIF_SECCOMP` 都是 **per-task**，`fork()` 复制父线程的
  seccomp；payload 写 **`child_task`**、beacon 量 **leader**、真正 fork+exec root shell 的是**执行者线程**
  （payload 1911-1920 行本来就在问这件事）。
  **下一格**：W3 目标换成 leader / 换成正 fork shell 的线程；或让 root shell 由被清的那个 task 自己 fork。
- **仪器 `GHOSTLOCK_FAKE_SECCOMP=1`**（已实现）：payload 自装 `SECCOMP_RET_ALLOW` 过滤器（什么都不挡，
  但 `Seccomp: 2` 且孩子继承）⇒ `process_has_seccomp()` 真 ⇒ **W3 真的执行**（本树首次）。
  判据 = 孩子 beacon 的 `lead_seccomp`。**W3 失败不 panic**（两发都跑完 `doors open`+`shell up`）⇒ 可廉价迭代。
  新开关 `GHOSTLOCK_W3_MODE_ONLY=1` / `GHOSTLOCK_W3_AIM_DELTA=±8`（payload `gl224`/`af8b585b`）。
- **证据状态（全量枚举）**：归档 `W3_MODE_VALUE` = **`=0`×65 / `=0x100000000`×1**；**app 配方至今是 0**；
  所有归档日志 = `no app seccomp filter (adb/shell flow); skipping W3` ⇒ W3 过去**从未被真正执行过**。
- **★ 绕开而非撞它**：AOSP `SetUpSeccompFilter()` 在 `!gIsSecurityEnforced` 时**直接不装过滤器**，
  而 `gIsSecurityEnforced = security_getenforce()` **只在 zygote 启动时采样一次**
  （"Initialize and cache the value before zygote forks"）。⇒ **趁 `enforce==0` 重启 zygote** ⇒
  **app 进程再也没有过滤器** ⇒ W3 从关键路径消失。这个"重启 zygote"就是本项目的**软重启**（10-07 已实测保 root）。
  流程：(1) app 域只跑 W1+W2（不需要被挡的 syscall）→ permissive；(2) 软重启；(3) 新 app 进程无过滤器 → 全链。
- **否掉的替代**：`prctl(PR_SET_SECCOMP, SECCOMP_MODE_DISABLED)` 在 5.15 上返回 **EINVAL**
  ⇒ seccomp 过滤器**从用户态不可撤销** ⇒ 只有上面两条路。
