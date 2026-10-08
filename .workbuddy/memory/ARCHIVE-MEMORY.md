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

## ★★★★★ 交付前提 = **AFU**（Steve 2026-10-07 纠正）—— 别再拿 BFU 的数当交付数
- Shizuku 路**结构上不能跑 BFU**（BFU 下 `ShizukuProvider` 不实例化）⇒ 交付工况就是 **AFU**。
- 两 regime **不可比**：BFU 刚开机、安静、空闲池健康（~210 MB）；AFU 用户 app 全在
  （实测 procs **425–531**、MemFree **27–170 MB**）、**空闲内存碎片化**——而这正是 reclaim 接头变难的原因。
- ⚠️ **`presteal-sweep.sh` 曾只等 `sys.boot_completed=1`（BFU 也成立）⇒ 2026-10-07 之前的所有批次
  （含 03:53 里程碑、21:43 的 1/4）全是 BFU 数。**
- **设备上真判据**：`dumpsys user | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p'` = **`RUNNING_UNLOCKED`**
  （重锁屏仍保持，只有重启才回 `RUNNING_LOCKED`）。❌ **`sys.user.0.ce_available` 本机不存在**（返回空）——
  用它当闸门会"永远拒绝"而不是"测一个"。
- 解锁序列（实测 `RUNNING_LOCKED`→`RUNNING_UNLOCKED`，+11 s）：`input keyevent 224` → `82`
  → `wm dismiss-keyguard` → `input text <PIN>` → `66`。**PIN 不入库**，只经 `UNLOCK_PIN` 传。
- `presteal-sweep.sh` 现有 **AFU 闸门**（`AFU=1` 默认 / `UNLOCK_PIN=<pin>`；不满足 exit 7），
  并打印 `[regime]`。**跑任何"率"之前先看这一行。**

## ⚠️ 环境：主机现在挂着**两个** adb 设备
手表 `C101X36101815`（dace）+ 一台 `RMX6688` 手机 ⇒ **所有 adb 命令必须 `-s C101X36101815`**。
- Shizuku 可授予的权限名 = **`moe.shizuku.manager.permission.API_V23`**
  （manifest 里 uses 的 `moe.shizuku.privileged.api.permission.API_V23` 不能 `pm grant`）。
- 设备上原有两个 ghostlock：`io.github.ghostlock.dace`（在用）与 `com.stevezmt.glwear`
  （`work/ARCHIVE/wear-glwear-2026-09-30` 旧版）⇒ **glwear 已于 2026-10-07 卸载**。

## 运行域：shell vs app
- **W3（摘 seccomp）不是 exploit 要求，是 `untrusted_app` 域要求**；shell 域跑时 payload 自走 `skipping W3`。
- **adb 路 vs Shizuku 路身份逐项相同**（`uid=2000`/`u:r:shell:s0`/`Seccomp=0`/同 elf），差别只在**谁 fork 它**与喷洒前机器历史。⚠️ 分路 W1 率是**跨 payload 版本**的，**不要引用**。

## 配置 / 配方 / 构建
- **当前最佳**：`PRESTEAL=2` + `route=multicast` + `PAIRS=48` + `PRESTEAL_PAIRS=40` + `W2_SECOND=`空
  + `W2_SECOND_FRESH=1` + `KEEP_PERMISSIVE=1` + `MAX_ATTEMPTS=5`
  + **`MCAST_RESTAMP=50000`（保持 stamp 新鲜；=0 为旧行为，仅 A/B）**。交付工况（AFU）**尚未成功**。
- **payload sha 链**：`d42fa491`(BFU 里程碑) → `558917f1`(settle 仪器) → `77c10fd5`(CE 标签) →
  `a1e48d5c`(balloon release) → `63d09422`(restamp 首版，**有缺陷已弃**) → **`dfef1075`(2,399,968 B)**。
- 配方唯一规范源 `work/recipe/dace-5.15.144.env`；**app 的 asset 是从它生成的**：
  改完必须 `bash work/recipe/sync.sh` **再重建 APK**。
- ★★★★★ **2026-10-07 的真因：源配方长期是旧的**（`W2_SECOND=realcred` + `FRESH=0` = 本机确定性失效 6/6），
  而 `presteal-sweep.sh` 只在**它自己的副本**上 `sed -i` 覆盖成实测值 ⇒
  **"sweep 能成、app 不成"的差别就是这一处**。已修。判据：APK 内
  `assets/ghostlock/recipe.env` 有 `GHOSTLOCK_W2_SECOND_FRESH=1` 且**不含 `realcred`**。
- ★★★★★ **重装前必须比 payload sha**：APK/jniLibs 应是已验证的 **`d42fa491`（2,397,880 B）**；
  2026-10-07 设备上装的是旧的 `ae8c9d84`（2,396,416 B）⇒ app 路还缺那 5 个修复。
  判据 `unzip -p app-debug.apk lib/armeabi-v7a/libghostlock64.so | sha256sum`。
- `SETTLE_MAXMS` 默认 20000、`SETTLE_QUIET=3`、`SETTLE_WINDOW=5000`、`SETTLE_MINMS=3000`。
- env 白名单 63 键（`main.c:4549-4680`）：`DIAG` `PRESTEAL` `PRESTEAL_HOLD` `PRESTEAL_PAIRS` `MOVRECLAIM` `MCAST_SHAPE` `MCAST_TRIPLE_OFF` `W2_SECOND` `W2_SECOND_FRESH` `PAIR_WAIT` `SENDS` `SENDM` `CORE` `CONSUMER_CORE` `W2_TARGET` `W1_LEAF` `OWNER_POOL` `INIT_PARITY` `TICK_LOG`。
- **改了源码必须 `bash work/build_runner.sh --rebuild`**；构建后**一律比 sha256 与 APK 内大小**（AGP 会把 payload 从 2.4 MB 剥到 598,768 B；判据 `7z l app-debug.apk | grep libghostlock` = jniLibs 源大小）。
- 推送：`adb push … /data/local/tmp/glNNN` + `chmod 755` + `sha256sum` 核对。扫描器：adb 路 `work/presteal-sweep.sh`（支持 `EXTRA_KV`）、`work/presteal-mode-ab.sh`、Shizuku 路 `work/shizuku-hunt.sh`。配方推送必须**端到端判据**（比较两侧有效键数）。

## 五个"不许再用"的坏判据
1. `ls /data/app/*/<pkg>*` 无信息量；**只有 `pm path <pkg>` 算数**。
2. 经 root 通道（`u:r:kernel:s0`）跑 `pm path` 是**假阴性**。
3. "root 调用者的 `magisk su` 成功"证明不了 su 门通 ⇒ 必须用 **uid 2000** 测。
4. "app 私有日志 chmod `o+r` 让 `adb shell` 直读"是死路（挡的是 SELinux）；只走**宿主侧 tag 过滤的 `adb logcat`**。
5. **"native log 里有内容" ≠ "这一发跑过"**：先对 **mtime / payload pid / status**。

## 静默回退地雷（均实测）
1. `build_runner.sh` 默认 `PROVEN` ⇒ 改源码必须 `--rebuild`。4. AGP 会静默 strip payload。
2. 配方推送曾静默失败（`MSYS_NO_PATHCONV=1` + 暂存写宿主 `/tmp` + `>/dev/null` 吃错）。**MSYS 路径地雷已犯 4 次** ⇒ 跨宿主/设备的判据必须端到端。
3. `hunt.sh` 曾把 adb 抖动当 panic 并 break（已修）；`presteal-sweep.sh` poll 曾每 tick 3 次往返（已改单次+按标签）。
5. 判定字符串按位置拼接会伪造成功。
6. **配方/asset 漂移（2026-10-07 实际发生）**：源 `work/recipe/*.env` 与 app 内 asset 是**两份**，
   改了源不跑 `sync.sh`、不重建 APK ⇒ app 一直跑旧配置。**改配方后三件事缺一不可**：
   `sync.sh` → 重建 APK → 比 payload sha。

## 版本控制
- 工作区根**已是本地 git 仓库**（`.gitignore` 排除 `*.zip`/`*.img`/`fw/`/`build/`/`bench-*`/`sweep-*`）。子仓库：`work/tools/ghostlock-app`、`work/GhostLockApp`。提交一律 `-c commit.gpgsign=false`。
- 重装 APK 后需**重新授权**：`pm grant io.github.ghostlock.dace moe.shizuku.manager.permission.API_V23`。

## ★★★★★ AFU 下的**浅水区**成功（2026-10-08 13:15，同一个 `slot1`，但当时内存宽裕）
臂：`GHOSTLOCK_W2_SECOND=realcred` + `W2_SECOND_FRESH=0`（+ 已验证配方 `PRESTEAL=2`/`PAIRS=48`/gl223）。
载荷日志：`mcast route won` walk#1/#2/#3 各带 `write LANDED` → **`[GLROOT] payload: doors open` + `shell up`**
+ `W2b repair routed=1` + `beacon lead_uid=0` + `ORACLE child exit code=0`。
**四项独立硬判据**：① uid 2000 发起 `/data/local/tmp/su -c id` → `uid=0(root) context=u:r:kernel:s0`；
② file channel（app 那条路）`.glstate="v9 0"` / `.glout=uid=0…`；③ root 域可执行；
④ 设备健康（BT `crashed 0`、**BL 仍锁定**、可用）。工况 `procs=501 memfree=83 MB`（浅水区 AFU）。
对比臂 `fresh`（`W2_SECOND_FRESH=1`，另开新页）在深水区 `procs=429 memfree=13.9 MB` **W1/W2/W2b 全落地但
`second shot (fresh page) routed=0`**，5 次 `MISS(buddy)`（`flags=0x400`=KPF_BUDDY：目标块空闲在 buddy，
从没被取到）⇒ **AFU 的堵点 = "新页第二发"，`slot1` 绕开它**。
⚠️ **深水区（memfree ≈ 14–23 MB）下的 `slot1` 仍待测**（成功那发是 83 MB 的浅水区）。

## ★★★★★ 交付口径（Steve 2026-10-08 二次纠正）：**Shizuku 与 AFU 是 "and"，不是 "or"**
- Shizuku 路**完全可接受**；app 域全链自举是"**极好**"的加分项，不是门槛。
- ⇒ 当前唯一靶场 = **Shizuku（shell 域）** × **AFU**。这条至今 **0 成功**；先把这一步走通。
- 附带记录的 app 域障碍（不作为当前目标）：`AppZygote` + `libmagica` 那条路**缺库**
  （jniLibs 只有 `libghostlock64.so`）⇒ `System.loadLibrary("magica")` 必然失败，目前是死路。

## ★★★★★ app 侧的 root 通道（2026-10-07 打通，`RootChannel.kt`）
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。

## ★★★★★ 软重启（保留 root）—— 2026-10-07 实测通过
`(sleep 1; setprop ctl.restart zygote) >/dev/null 2>&1 &`（后台化：重启 zygote 会杀掉调用者自己）。
实测前后 `boot_id` **不变**、`uptime` 只 +68 s、`boot_completed=1`、`su -c id` 仍 `uid=0 context=u:r:magisk:s0`、
**三个 payload PID 原样存活**、BT `crashed 0`。⇒ **内核与 setsid 出去的 listener 不受 zygote 重启影响。**
app 内：Root 会话区"软重启（保留 root）"按钮 + "越狱后自动软重启"开关。

## 复现率：有限次跨启动自动重试（`Jailbreak.KEY_RETRY_BUDGET`，默认 0=关）
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。

## ⚠️ 环境：主机现在挂着**两个** adb 设备
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
