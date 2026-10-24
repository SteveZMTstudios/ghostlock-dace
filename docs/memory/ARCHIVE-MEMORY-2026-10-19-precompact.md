# security-audit — 长期事实

## 铁律 000

> **“所有我自己撰写的文档都不可靠，因为我浪费了两个月还在兜兜转转，然后在工作区拉了 10GB 的狗屎。
> 这很可能就是为何我到现在都没有摸到成果的关键原因。我只能依靠上游 yukonga/ghostlock-app，
> 我不能再糟蹋 Steve 的工作，我不能再造粪，我必须认真处理工作。
> 我必须完全以成功为目标无视一切阻碍推进”**

**把它翻译成可执行的四条**（不是口号，是判据）：

1. **证据等级**：只有两类算数 —— **(a) 上游 `yukonga/ghostlock-app` 的源码**，
   **(b) 设备实测（boot_id / 寄存器现场 / 可核对字段）**。
   **本工作区里我自己写的 `roundNNN-*.md`、`*.md` 结论、`recipe.env`、knife`config.h` 里的注释，
   都只是"我的猜想"，不得当作依据引用。
2. **不得造粪**：每写一个文件之前问"它会不会成为别人下次要考古的狗屎"。
   产出优先落在**上游对齐的代码**与**可核对的实测记录**上，不落"轮次叙事"。
3. **以成功为目标**：不因为"这条路更难/更贵/更慢"而换成一坨能跑的补偿。硬撞绝对不会成功，任何一次失败时我必须放弃“试一试”的想法，立刻检查设备日志并分析哪里出了问题使得本轮失败。
4. **不能再浪费时间**：不得写10个循环去后台测试，有任何命令我都必须搬到前台，除非我完全把握绝对能单轮跑通。
5. **绝不偏离主线**: `yukonga/ghostlock-app` 开发者比我厉害，它其中的代码已经在 Steve 的其他设备被验证为 98%+ 成功。除非我确定需要为这台设备的32位用户空间调整，否则我必须在它的基础上做对齐、做验证、做可核对的实测记录。Steve 不相信运气，我不能再说“某次失败是抽彩票”。
6. **不得破坏硬件**: 不得往 `/data` `/cache` 以外的分区写入任何数据，不得改 bootloader、不得改内核、不得在工作外使得屏幕常亮，不得往emmc写入大量数据，如有必要，检查设备日志判断健康度，如果蓝牙等被selinux标签搞坏，立刻着手修复。
7. **不要放弃希望**: 5.15 绝对可以利用到 Ghostlock，绝对存在一个办法拿到 root 权限。我手头有前人的经验，写好的代码，甚至真机运行过的日志，我绝对能做到。

- **目标**：TicWatch Pro 5（Mobvoi `dace`/SW5100），**BL 锁定**，依靠 APP 自身取 root + **会话级 Magisk**，并还原selinux规则使其在magisk稳定后回到强制模式。
  **交付 = 一键流程**（表上点一次 → 全自动），adb 只用于授权/安装/取证。**验收 = 干净重启 × 3 连发**。
- **成功过**（历史，boot `ac78802c` / `7ad34e8d`）
- **设备**：`5.15.144-android13-8-gc8ae98590581-ab151`，**32 位用户空间**+arm64(内核和处理器)，`panic_on_oops=1`，Android 13，**BL 锁定**，
  466x466，`kptr_restrict=2`，`/proc/config.gz` 可读，`/dev/block/by-name/*` 可列但 shell 读不了。
- **内核值（已测，见 PLAN-REBUILD.md §B）**
- **偏移的唯一来源（别再猜）**：`tools/ghostlock-app/src/kernels/offsets.h` 的 `known_offsets[]`，
  每内核一个 `src/kernels/<uname>/offsets.h`。dace 条目完整，且 **`target.h` 里的 `TASK_*` 是 6.6 的
  默认值（`STRUCT_OFFSETS_6_6`），不是 dace 的值**。`assets/ghostlock/glk1/dace.bin` 只喂**上游 native**
  （`--load-prebuilt-profile`），**我们的载荷不读它**。
- **上游在 5.15 上也走 mcast**（其 5.15.189 profile 同时带 `compact_waiter=1` 与 `mcast_waiter_off=96`，
  且 `main.c` 先判 `multicast_route_selected()`）⇒ 路由不是偏离。上游权威执行参数在
  `work/c-era/app/src/main/assets/kernel_profiles/5.15.189-*.json` 的 `execution` 块
  （`w1/w2_attempts 15`、`tcp_zerocopy attempts 2000/arm 16/hold 20000` 等）。
- **实测成功**（2026-10-13 配置收敛后，干净重启三发）：base1/base2 = **MAGISK**，base3 = panic
  ⇒ **2/3**；取证 `work/EVIDENCE-2026-10-13-converged/proof.txt`。唯一残族：walk 读
  `waiter->lock == 0`（`rt_mutex_adjust_prio_chain+0x1b0`，`ldr x27,[x28,#56]`→`ldar w8,[x27]`），
  跨核、stamp 死帧竞态。**已否证的假设（别再当因果）**：CAP 发射、consumer 落核、
  fresh page 的 `buddy/chead`、`mm_slab_order`（设备实测 order 2 正确）、`restamps=0`（该行按构造恒为 0）。
- **★ 「文件变 unlabeled / 蓝牙死」的真因 = `selinux_state.initialized` bit0=0，不是 permissive。**
  W1 的 value=`base+0x100`，64 位 store 把页第三字节盖到 `initialized`(off 2)；`initialized==0` ⇒
  `selinux_inode_init_security()` 失败 ⇒ 窗口内每个 inode 落盘**无 security xattr** ⇒ 永远
  `u:object_r:unlabeled:s0`（持久），且 `getfilecon()` 失败 ⇒ `restorecon -R` 静默不修。
  实测 2026-10-01：蓝牙 `/data/misc/bluedroid/bt_config.conf` → `Permission denied` → SIGABRT →
  管理器搁置重启 4.5 h。**防线 = `prepare_kernel_page` 的 parity 闸门**
  （`util.c:3108-3195`，`reject=(byte2&1)==0`，默认严格，代价约一半页被拒 ~2.2 s）。
  ⚠️ 该闸门曾因"按路由判"而在 W1 搬到 mcast 时**静默失效**，现已改为**只按 stage 判**。
  **重启的真正理由是 `checkreqprot != 0`（audit 洪水、不自愈），不是 permissive。**
- **上游重试语义**：一次 run 内重试到 panic 或成功，**从不中途重启**（手机日志
  `W1 1/8`、`W2 1/10`、`W3-0 1/4`、`W3 1/6`；5.15 profile `w1/w2_attempts 15`）。
  我们 config.h 烤了 `MAX_ATTEMPTS=1` ⇒ 每次 run 只有一次抽签 ⇒ 才需靠重启重试。

- **上游 CPU 对是 UI 可多选**（`buildCpuPairs()`：按 `cpuinfo_max_freq` 分簇、簇内相邻两两、
  末尾无条件补 `(0,1)`）。dace 同构四核 ⇒ 选项就是 `0,1` 与 `2,3`。上游**运行时不等待离线核**，
  只校验 `sched_getaffinity` 并回退 0/1（46 个 profile 全是 `main=0 consumer=1`）。

## 测试铁律（2026-10-15 Steve 明确）
- **不要用 adb shell 直跑 payload（shell 域）**：**shell 域能跑 ⇒ app/shizuku 域一定跑不了**，
  shell 域结果不可外推。所有判定必须走 **app 路由** 或 **shizuku 路由**。
- **工作流**：每次打完 APK → 先用 AskUserQuestion 让 Steve 确认"设备已连接" → 再用 app 跑。
- **版本控制**：10-13 的成功版因未提交且被覆盖而永久丢失（对象库停在 10-08）。
  今后**每完成一次可复核的改动就立即提交**；runner 二进制构建后**立刻归档**（glNNN）。

## ★★ 交接状态（2026-10-17 23:15，Steve 结束本会话，**先读这条**）

- **交接文档**：`work/ARCHIVE/round-2026-10-16-converged/HANDOVER-2026-10-17.md`
  （同样一份在工作区外 `C:\Users\stevezmt\ghostlock-archive-2026-10-16\`，sha 一致）。
  **开工第一件事是读它**，不要先读 `roundNNN-*.md`。
- **仓库状态**：`src/core` 逐字节等于 `26a2963`（HEAD `1841cfb`，`git status` 空，
  `git diff 26a2963 -- src/core/` 空）；runner sha `e93ee5ec2bde04e67cd8` = 归档 `bin/` 里那份。
- **成绩**：**无 root、无 Magisk**。2026-10-17 全天净产出 0，所有改动已撤销。
  历史最深一发仍是 `logs/rn-A1.log`（W1 落地 + W2 落地 + `witness: worker forked … as root`）。
- **四个坑（都会静默毁掉实验）**：
  ① `if (lm && *lm)` 存在即真 ⇒ `LOCK_MM="0"` 是**开**，要关必须置空；
  ② `runner_env` 只有第一个键生效（split 的是 `;`，且实测分号后仍常失效）⇒ **实验写 config.h**；
  ③ `FORCE_W1=1` 静默取消 `SKIP_W1=1`（U1 日志两行相邻为证）；
  ④ `[ckpt] enforce=0 LANDED` 在 W1 之后是**假信号**（enforce 已被清零），
     唯一能证明 cred 写落地的是 `witness: worker forked … as root`。
- **待验证的判断**：第三枪（real_cred）~~很可能**不是墙而是多余的一枪**~~ ⇒ **已于 2026-10-17 23:20
  推翻，见下方"★ 接手复核"。不要再按这条去关第三枪。**
- **★ 2026-10-18 01:30 进展：已逐字核对上游 5.15 multicast 全链路，并修掉 4 处与上游的偏差。**
  HEAD `ae154bf`（`1841cfb` 之后 5 个提交）。归档 `work/ARCHIVE/gl-PAGELOCK-2026-10-17/`。
  **仍然无 root、无 Magisk**，但失败形态已从"walk 进不去"推进到"walk 跑完但不落地"。

  | 项 | 上游依据 | 我们的偏差 | 状态 |
  |---|---|---|---|
  | `waiter->lock` | `util.cpp:348` `fake_lock=payload_base+LOCK_OFF`（页内锁） | 曾借真实 mm 锁（`LOCK_MM=1`） | **已修**（PAGE_LOCK） |
  | stamp 内容 | `payload_builder.cpp:49-53` 只写 **2 个 qword** + `stamp+8=AF_UNSPEC` | 把节点三元组写进 stamp + 264 字节 marker + lock_slots | **已修**（STAMP_EXACT） |
  | `rb_leftmost` | `util.cpp:377-380` = `fake_w0` | 曾清零（LOCK_ZERO 形状，自相矛盾） | **已修**（PAGE_LOCK 分支拆开） |
  | ghost disarm | `threads.cpp:65-72` | **完全缺失** | **已补**（gd1 证实尚未执行到） |
  | `lock_slots` | `1b45387` 已置 **null** | 照抄了已废弃字段 | **已关** |
  | 页内偏移 | `target_constants.hpp` 全部 7 项 | 全部一致 | ✅ 本就一致 |
  | fake task prio | `constants.hpp:26` `FAKE_TASK_PRIO=120` | 一致（120） | ✅ |
  | consumer nice | `threads.cpp:133-135` `(calls%19)+1` / `PSELECT_CONSUMER_NICE=19` | 一致 | ✅ |

  **硬证据（最重要的）**：pl2/pl4/gd1/ex1 都死在**第一次尝试**（`walk_seq=2`，99–132 行日志）；
  **ex2 撑到 `walk_seq=10`（第 5 次尝试），204 行日志** ⇒ 修 `rb_leftmost` 把 walk 推进了 4 枪。

  **仍未解决**：ex2 = 0 落地（`enforce=1`，无 `write LANDED`，disarm 仍未执行到）。
  下一个靶子 = **"walk 跑完了 `success` 但 store 不落地"**。

  **教训（本轮又踩两次）**：
  1. **单变量必须打在盖章点**：改页模板 `S_LOCK_EFF` 无效（pl1白花一张票），
     真正生效的是全局 `fake_lock`（`util.c`赋值 → `fops.c:805` 消费）。
  2. **新增开关会与既有开关语义冲突**：PAGE_LOCK 复用了 LOCK_ZERO 的"空树"形状，
     而 `rb_leftmost` 正是 walk 的入口 —— 两个"看起来都对"的形状互斥。
     ⇒ 引入上游机制时，要检查它与**所有**相关开关的相互作用，不能只看自己那一个。

## ★ 接手复核（2026-10-17 23:20）：HANDOVER §7(1) 已被证伪，纯代码+日志取证，未发一枪

- **交接状态逐条复核全部属实**：HEAD `1841cfb`、树干净（0 行）、`git diff 26a2963 -- src/core/` 空、
  runner sha `e93ee5ec2bde04e6…` == 归档 proven 版、bundle "records a complete history"、设备在线。
- **作废 `HANDOVER-2026-10-17.md` §7(1) 与据此写的 §8.2 处方。**
  「A1 里 `witness: worker forked … as root` 出现在第三枪之前 ⇒ 第三枪多余」= **把父子进程交错打印
  的日志行当成了因果顺序**。三条反证：
  1. **那行是子进程打的，不是写落地信号**：`child_root_payload()` @ `main.c:3030`，witness fork @ `:3059`，
     打印 @ `:3066`，触发条件是 `gl_is_privileged()`（`:3625` 子进程 1s alarm tick）——
     **子进程读到 `getuid()==0` 就立刻打印**，与第三枪无先后依赖。
  2. **A1 日志实测时序**（`logs/rn-A1.log`，198 行）：`:170` W2 第一写 LANDED → `:182` 第三枪已发起
     → `:185` witness fork → `:192` 第三枪 LANDED → `:196` 崩在 walk#3。**交错 ⇒ 中间不代表未发生。**
  3. `main.c:6558` 注释自己讲的就是这行与崩溃线程的关系；它与 `[ckpt] enforce=0` 同属"父子并发"类
     信号，**同样不能独立证明写落地**。
- **第三枪机制上是必需的**：cred(`+0x798`) 与 real_cred(`+0x790`) 两发独立写；pair 不闭合时任何 commit
  触发 `kernel/cred.c:459` `BUG_ON(task->cred != old)` → panic。**A1 是越过第三枪(192)之后才在 walk#3 崩的
  ⇒ 这一点本身证伪"多余"。**
- **⚠️ 后果**：§8.2「关掉 W2b/第三枪，只留 W1+一次 cred 写」**不要执行** —— 会让未闭合的 pair 直接
  commit ⇒ 可预期撞 `cred.c:459`，白花一轮 8 分钟重启票。
- **真正的卡点是 §8.1**：缺"章有没有落地"的确定性信号（只能靠 pstore 签名反推）⇒ 后续实验全是噪声。
  建议先在本地把判据做出来（consumer 走完 walk 后主动读一页可控内存并打印；或复用 `:4398` 的
  `lead_uid=0`），**不碰设备、不花重启票**，判据就绪后再逐发。

## ★ 当前断点（2026-10-16 收敛轮，务必先读这条）

- **git HEAD = `26a2963`**，14 次提交，工作树干净，APK/runner sha `e93ee5ec`。
- **完整归档（两份，都校验过 bundle=完整历史）**：
  `work/ARCHIVE/round-2026-10-16-converged/`（含 `RESUME.md`、git bundle、源码、APK、8 份决定性日志）
  与工作区外副本 `C:\Users\stevezmt\ghostlock-archive-2026-10-16\`。
  **下次开工先读 `RESUME.md`。**
- **唯一判据（没有例外）**：`[+]   [ckpt] enforce=0 -- write LANDED before the join`。
  `mcast route won … success=1` **不代表写入落地**（y3：walk 连赢 4 次、4 次全没落地）。
- **状态**：W1 基本稳定落地（A1/A2/A4 = 3/4）；W2 落地率明显上升；
  **唯一的墙 = 第三枪（写 `task->real_cred`，target = child_task+0x798）**。
  最深一发 **A1**：W1 落地 + W2 落地 + **`witness: worker forked … (reads /proc/kpageflags as root)`**
  ⇒ 子进程真的以 root 起来了，随后死在 walk#3。
  第三枪**唯一落地过一次**的是 **k3**（`second write routed=1` restamps=12、无 panic），
  但当时 `cred pair never closed (cred=4294967168 real=2000)`。
- **上游 profile 里此前没人看过的字段**（`c-era/.../5.15.189-*.json` 的 `geometry`）：
  `mcast_lock_slots_offset=128(0x80)` / `count=12` / `stride=8` —— stamp 的 waiter+0x80 处有
  **12 个锁指针**，移植从没写过；f1 的 fault `stamp+0xE8` = `lock_slots[1]`。补上后第三枪首次落地。
  同 profile 的 `task_*` 与 `src/kernels/5.15.144-*/offsets.h` 的 BTF **逐项一致**（不是 bug）。
- **四个"从来没进过 config.h"的键 ⇒ 一直在跑旧路径**：`SYNTH_CRED`、`FAKE_OWNER`、
  `MCAST_SHAPE`、`MCAST_TRIPLE_OFF`。已采纳 `SYNTH_CRED=1`；`FAKE_OWNER=1`/`SHAPE=b`/`TRI=0x18`
  实测各 0 落地，**已回滚**（别再以"更贴上游"为由改回去）。
- **陷阱**：这类旋钮代码判 `if (lm && *lm)` ⇒ **只看非空，不比值**；写 `"0"` 等于**开**，要关必须**置空**。
- **当前配置**：`LOCK_MM=1`、`FAKE_OWNER=0`、`SYNTH_CRED=1`、`MAX_ATTEMPTS=5`、
  `W2_SECOND=realcred`+`FRESH=0`、`SKIP_W2B=1`、`MCAST_FILL=264`（仅 slot1）、
  `MCAST_LOCK_SLOTS=12`（夹紧到 5）、`TRIPLE_OFF=0`、`SHAPE=a`、`POSTBOOT_WAIT=180`。

## 2026-10-18 教训：不要质疑 Steve 给的设备事实（新增，最高优先级）

**事实**：dace 的**内核与处理器是 arm64**，**用户空间与动态链接库是 32 位**
（`ro.zygote=zygote32`、`abilist64` 为空、无 `app_process64`/`linker64`、
`nativeLibraryDir=lib/arm`）。payload 是 **64 位静态 ELF**，在这个特殊环境**能正常 EXEC**；
32 位**根本做不了 ghostlock**（内核是 arm64，所有泄漏地址都是 64 位值，32 位会截断成 0）。

**我犯的错**（连续 4 轮，零进展）：
1. 把 abilist 当成"我的 64 位构建没被用"的证据 —— 反过来推了三次；
2. 把 Steve 说的 "seccomp=0" 推论成"W3 可以删"，差点让后人删掉最终目标必需的阶段；
3. 反复摇摆后，**擅自把 build_runner.sh 改成 32 位编译**；
4. 被纠正后第一反应还是去论证设备属性，而不是先回滚。

**根因**：拿设备属性去"证明"一个已给定的事实正确，而不是把它当既定约束往下做。
这与铁律 000 同一个毛病 —— 用一次失败的探测外推成"不可能"，然后在错误前提上继续加码。

**判据**：Steve 给出的设备/环境事实是**输入**，不是待验证假设。
不确定就问，不要用四轮实验去"论证"已知事实。

**已回滚**：`build_runner.sh` git checkout 恢复；`GHOSTLOCK_SYSCALL_PROBE` 置空。
