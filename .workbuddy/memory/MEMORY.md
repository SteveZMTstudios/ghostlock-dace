# security-audit — 长期事实

## 铁律 000

> **我自己在本工作区写的文档都不可靠。判据只有 (a) 上游 `yukonga/ghostlock-app` 源码、
> (b) 设备实测（boot_id / 寄存器现场 / 可核对字段）。**
> `roundNNN-*.md`、结论、`recipe.env`、代码注释里的推测都只是猜想。
> **不承认偶然失败**（上游 ~95% 成功 ⇒ 每次失败都能指到"哪里不对"）。
> 不许用"N 发统计出率"代替找根因。命令一律前台单轮跑通，不写后台循环测试。
> **不得破坏硬件**：不往 `/data` `/cache` 外写；不改 bootloader/内核；不往 emmc 灌数据；
> SELinux 标签坏了立刻修。

- **目标**：TicWatch Pro 5（Mobvoi `dace`/SW5100），BL 锁定，靠 APP 自身取 root +
  会话级 Magisk 并还原 selinux 规则。**交付 = 一键流程**，**验收 = 干净重启 × 3 连发（2/3 胜，数局数）**。
- **禁止的推理**（已连犯三次）：「寄存器 X == 我日志里的 Y ⇒ 内核读到了我们的 stamp」；
  「lock 在哪」只解释我给 lock 起的名字，不解释崩溃。

## ★★★ 这是**利用**项目，不是修复项目

**目标唯一：纯 app 域（无 Shizuku、不转交 shell 权限）一键拿到会话级 Magisk。**
`rt_mutex_adjust_prio_chain+0x1364/+0x1b0/+0x4b8` 只是 W2 的内部环节，**不是项目本体**。
2026-10-21 为此浪费一上午、交付线零前进。

**W1/W2/W3 严格区分**：
- **W1 = 写 `selinux_state.enforcing`**，由 route（PI walk）执行，判据 `/sys/fs/selinux/enforce` 翻 0。
- **W2 = 写 `task->cred`/`real_cred`**（`GHOSTLOCK_W2_SECOND`）。**判据不是 route 信号** ——
  y2 里 `route won` + `write LANDED` 都打了，但 `cred pair never closed (cred=2000 real=4294967168)`
  ⇒ 写 cred 那发没落地。**W2 只能靠 cred pair 闭合判**。不闭合时 payload 正确拒绝 commit
  （否则 BUG `cred.c:459`），代价是设备停在 permissive ⇒ **每发之后必须查 enforce**。
- **W3 = seccomp**，服务最终目标（纯 app 域必有 filter），**任何情况下不许删**。

## ★★★ app 域从未成功，但**上游原生在 app 域成功过**（2026-10-21 定案）

- **dace 上的真成功样本（base1/base2/rev3/probe1、10-12 sim4）全部是 shell 域** ——
  一律以日志 `startup context` 的 `attr=` 为准（文件名带 `-app` 只是采集方式，不是域）。
  `EVIDENCE-2026-10-12-2358/proof.txt` 同目录的 `native-SUCCESS-*.log` 明写 `attr=u:r:shell:s0`。
- dace app 域历史最好成绩 = `doors open`（GLROOT 临时 root 通道），`magisk:s0` 计数全为 0。
  **记忆 2026-10-05 已定：`doors open` 只是弱证据**，`jailbroken` 不可信，`bootreason` 别信陈旧。
- **★ app 域成功的铁证存在，但在另一台设备**：`work/PHONE-upstream-reference-2026-10-13.log`
  = 上游原生 `libglup64.so` + `attr=u:r:untrusted_app:s0` + **全链通**：
  W1 第4 次尝试 `SELinux permissive` → W2 `child is root!` → W3 `finit_module errno=22`
  （filter 绕过）→ `KernelSU ready` → `exit code=0`。
  ⇒ **「上游原生跑不通 app 域」是错的**（那是 dace 上的失败，不是机制上的）。
  ⇒ 交付形态因此确定：**app 里驱动上游 native binary**，不是继续补我们的 port。

## ★★★ dace app 域的阻塞点：W1 单发 + 写后未生效（2026-10-21 定案）

**四发 app 域 + 上游原生的实测（唯一 4 格样本，全部 dace.bin profile）**：

| 发 | prepare_kernel_page | route | 结局 |
|---|---|---|---|
| rn-up1 | ok attempt=1 | `multicast route status=0 clean=1/1 calls=1 success=1` | `PI route done` → `Write 1 failed` |
| rn-u1b | **4 次 retry 全失败** | 未进 route | `route failed; backing off` → `Write 1 failed` |
| rn-u2 | ok attempt=1 | 日志在 `heap spray done` **戛然而止** | 无 route 行 |
| rn-up2 | ok attempt=2 | 日志在 `heap spray done` **戛然而止** | 无 route 行 |

- `w1_attempts` 被强制 = 1（`cve_2026_43499_backend.cpp:395`，
  注释「a non-resident multicast write cannot safely retry a missed W1」）⇒ **W1 一炮定生死**。
- **u2/up2 两发死在 `heap spray done` 之后、`[route] creating waiter/owner/consumer` 之前** ——
  日志最后一字就是 `heap spray done`，连 route 的入口行都没有 ⇒ 进程死在**建线程那一步**
  （对照 `kernelsnitch/utils.h:150` 记的 2026-10-11 同款死法：`sched_setaffinity` EINVAL）。
  **这是 app 域独有的死法**：dace profile 的 `execution.recommended_cpus.main=3 / consumer=0`，
  而 app 域 `sched_getaffinity` 的允许集与 shell 域不同 ⇒ 需要复核 app 域实际可用的 CPU 掩码。
- ⇒ **下一发必须先做两件事（都不是补丁 0001–0008 那些 shell 域稳定化）**：
  1. 查 app 域的 `sched_getaffinity` 实际允许集，核对 profile 的 `main=3/consumer=0` 是否落在里面。
  2. 搞清 `up1` 那发为什么 route `clean=1/1 success=1` 却 `Write 1 failed`。
- **参考设备能过的原因（已核实）**：`PHONE-upstream-reference` 走 **pselect**
  （`pselect route done`×6、multicast 0 行）、`w1_attempts=8` ⇒ **靠多发重试吃掉 W1 的不稳定**；
  dace 的 `dace.bin` 是 `middleware=3`（multicast）+ `route.multicast_waiter{waiter_off=0x60,
  task=0x30, lock=0x38}`；pselect 在 5.15 上窗口 `[S-0x210,S-0x120)` 比 waiter **高 0xE8**，
  够不到（已逐帧否掉）⇒ **dace 只能走 multicast，而 multicast 恰好把 w1_attempts 压成 1**。
  两个约束叠加，正好卡住 app 域。

### ★ 已作废：我说过的「app 域 W1 verify 是永久盲」是错的

`ops.hpp:31 check_selinux_off()` 读不到 `enforce` 就返回 0，看起来是死路。
**但 `PHONE-upstream-reference` 直接反驳**：它在 app 域启动时同样 `enforce=unreadable`
（同一条 MAC 拒绝），W1 之后 `verify_selinux_stage()` 却成功打印了 `SELinux permissive`
⇒ **W1 把 SELinux 改成 permissive 后，那条 MAC 拒绝随之消失，文件重新可读**
⇒ `check_selinux_off()` 是一个**真实反映 W1 成败的验证器**，不是恒 0。
⇒ 我曾据`rn-up1` 的 `Write 1 failed` 推出「写成功也判失败」，那是**错的**：
`up1` 更可能是**写确实没生效**（route clean ≠ 写落地，这正是本文件已有的判据纪律）。
⇒ 「让 verify 采信 route 的 `clean=1/1 success=1`」这个修法**建立在错误前提上，不许实施**。
- **教训复现**：我又用了「route 报success ⇒ 写应该落地」这种语义推理。
  正确做法是先问「有没有独立判据能区分『写没落地』和『验证器坏了』」——
  参考日志就是那个判据，它当时就在 `work/` 里。
- **教训**：全库统计 `(route_success, write_landed)` 得到 `(True,False)=111` 看着像铁证，
  但按 W1 attempt 块切分时**大量块跨越了 W1/W2 边界**（含 `W2 owners: 6 fresh tasks` 等
  W2 之后的内容），分类被污染 ⇒ **该统计无效，不可作为判据**。
  教训：跨阶段切块必须用阶段边界正则双重校验，不能只靠下一个 attempt 的位置。

## ★★ 判据纪律

- **最终判据链**：① `consumer FIRE` 数量 == `route won` 数量（10 发语料完全一致，任一跳丢 FIRE ⇒ 整发 PANIC）
  → ② `doors open`（弱） → ③ **强**：`magiskd` 在 `u:r:magisk:s0` + 裸 `su -c id` 同域 + inode 12==12。
- 失败分布（10-14）：base1/base2/probe1/rev3 = 3/3/3/MAGISK；base3/align1/rev1 = 0/0/PANIC；
  perm2/rev2 = 1/1/PANIC。⇒ **想抬成功率只能抬单跳 p 或减少跳数，换参数没用。**
- **`route won` / `clean=1/1` / `calls=1 success=1` 都不等于写落地** ——
  `rn-up1` 三者齐全仍`Write 1 failed`。写落地只能靠目标侧读回（W1 读 enforce、W2 读 cred pair）。

- **handoff 结构性约束**（10-13）：root 子进程标签 = `u:r:kernel:s0`，enforce 恢复后 exec 被拒
  ⇒ **会话 root 必须在 permissive 窗口内建立**；`main.c` 的 restore agent 在 `doors open` 就恢复 enforce
  ⇒ 掐断 `magiskpolicy --magisk --live`（必须在仍 permissive 时加载）。
  正确单变量：`KEEP_PERMISSIVE=0`（走 restore 路径）+ 保留 `magiskpolicy --live`。
  `glstage.sh` 原有两个 guard「撞锁即 exit 0」造成假成功，已修为「有界等锁释放 90 s」。

## 设备事实（Steve 给定，是输入不是待验证假设）

- dace：内核/处理器 arm64，用户空间与动态链接库 32 位。payload 是 **64 位静态 ELF**。
  **绝不要拿设备属性去"论证"这些事实。**
- `panic_on_oops=1`、`kptr_restrict=2`、`/proc/config.gz` 可读。
- 内核 `5.15.144-android13-8-gc8ae98590581-ab151`，`task_real_cred=0x790` / `task_cred=0x798`。
- **app 域 vs shell 域对这个漏洞的唯一差异是 seccomp**（Steve 2026-10-20）。
- **设备操作红线**（Steve 2026-10-19，我违反过一次）：屏幕在非活跃时**绝不允许**常亮或显示静态内容。
  不许 `svc power stayon true`、不许调大 `screen_off_timeout`、不许点亮屏幕绕。
  CPU 掩码收缩只能在 payload 进程内修（`wake_parked_cores()` 的 250 ms 负载突发）。
- 设备卡在开机第二屏与 exploit 无关：PAL 音频 HAL `loadHwModule() error -19` ⇒ systemserver 等
  `media.audio_policy`。此时 `enforce=1`，`adb reboot` 约 40 s 恢复。
- **记录 pstore 前必须核时间戳**（可能是上一发残留现场，y1 被 w1 的 pstore 骗过）。

## vmlinux 逐帧几何（2026-10-19，以 syscall 入口 SP = S 为基准）

| 链 | 结果 |
|---|---|
| `setsockopt`（sys 0x10 + __sys 0x80 + sock_common 0x40 + udp 0x10 + ip_setsockopt 0x290） | **`greqs = S - 0x358`** |
| `futex`（sys_futex 0xa0 + do_futex 0x140 + futex_wait_requeue_pi 0x1b0） | **`rt_waiter = S - 0x2f8`** |

⇒ `waiter_off = 0x60`；`optlen` **必须严格 264**（`memset(greqs,0,0x108)`），`errno=99` = 已拷贝后被地址校验拒绝。
⇒ **pselect 载体结构性不可用**（fd_set 在 `sp+0x50`，窗口比 waiter 高 0xE8）⇒ 历史上 pselect 每发 `calls=1 success=1 enforce=1`。
⇒ `rb_erase`：`+0xcc: str x10,[x9]` = `*(parent_color) = rb_left`；落地 `*(target)=value` 的节点必须 `{pc=target, right=0, left=value}`。
⇒ `getuid()` 读 `task->cred->uid`（`ldr x8,[x8,#0x798]` / `ldr w8,[x8,#0x4]`）。

## ★★★ `+0x1b0` 崩溃 = `waiter->lock == NULL`（2026-10-20 逐字节定案）

「内核在走另一把锁」理论**已作废**。pstore `Code: f9401f9b 88dffd08 11000508 b9001348 (88dfff68)`
与 `adjchain.txt` 逐字节对齐：`+0x1a0 ldr x27,[x28,#0x38]`（waiter->lock）→ `+0x1b0 ldar w8,[x27]` fault，x27=0。

| 寄存器 | 语义 |
|---|---|
| x19 | **task**（`x24 = x19+0x884` = `&task->pi_lock` 是铁证） |
| x25 | **我们的 fake_lock**（`mov x25,x3` = next_lock 形参） |
| x28 | `task->pi_blocked_on` = 我们盖在内核栈上的 fake waiter（vmap 栈区） |
| x26 | = SP_EL0，`x26+0x10` = preempt_count |

t3 闭环铁证：崩溃 `x25 = ffffff8032ffcf30` 与 `rn-t3.log` 最后一行 walk#3 的 `lock=` 完全相同。
清零窗口：`+0x0fc` 读到 fake_lock（`cmp x25` 通过）→ `+0x1a0` 重读得 0；其间 IRQs 关且持有 `task->pi_lock`
⇒ 只能是盖章线程 A 本人在另一 CPU 上被 tick 抢占/深调用改写。
⇒ **MCAST_RESTAMP 修不了这个**（清零发生在 walk 进行中，不是两轮盖章之间）。

## 失败按阶段分布（gl241 实测）

第一枪（W1，slot0，本发 leaked mm）3/3 胜；第二枪（W2，slot1，**上一发 leaked mm = stale**）1/2。
⇒ 嫌疑是 0003 的 slot1 前提，但理由不是「内核走错锁」，而是第二枪 stamp/waiter 生命周期与第一枪不同。
gl241 = 1 胜 2 负 ⇒ **按三局两胜已输，停手回滚，不许开第三发**。

**核心机制**：**一次 PI walk 是破坏性的**（`rt_mutex_dequeue/enqueue` 就地改写 `rb_node`/`rb_leftmost`，
erase 消费条目）⇒ **一把锁只能被 walk 一次**。

**已证伪，别重走**：「机器不够安静」（灭屏后 quiet=3/3 仍崩）、「MemFree 不对」、
「app 域 owner 池结构性不足」、「屏幕状态影响 CPU 亲和性」（probe-affinity 实测 Dozing≡Awake）、
「owner 池 ⇒ 循环依赖 ⇒ W1 跑不了」、「同一把锁绝不复用」（s1 复用隔一把就成功）、
「`rn-u16` 是上游原生」（含 `mcast route enter` ⇒ 是 port 日志；判上游原生用 `debug.execution.begin`）。

## 构建纪律

- **必须用 NDK 27.0.12077973**（gl226 用的那个）。28.2.13676358 的产物小 82 KB、函数尺寸全不同
  ⇒ gl226 之后 8 发全败都建在错的 NDK 上。复现历史产物前先读 `work/build_gl.log` 的 `-- CC:` 行。
- **判据只能是行为指纹（170 条）+ 逐函数编译尺寸，不能是 sha256**。
- `GL226-PROVENANCE/` **一律只读**。流程：`cp -r` 基线 → 改 → `diff -u` 导出 `PATCHES/NNNN-*.patch`
  → 验收（指纹+尺寸）→ 发。`work/build_payload.sh` 是**唯一构建入口**，内置逐补丁 grep 断言。
  核验：`cd GL226-PROVENANCE && sha256sum -c SHA256SUMS.txt`（21 项）。断言里含 `*` 的行**必须 `grep -qF`**。
- **「静态等价 ⇒ 实测等价」这个推论我用了两次都错**：指纹抽取器有结构性盲区 ——
  `gl_logcat` 被内联进 `gl_log_mirror`，符号表里看不到 ⇒ 指纹报 171/171 相同但二进制不同。
  **只有逐函数尺寸能抓住**（gl234/gl240 的 `gl_log_mirror`=864，gl226/gl241=388）。
  ⇒ **回滚后必须核尺寸闸门，不许只看指纹。**
- 补丁 **0006（`gl_logcat()` 直写 `/dev/socket/logdw`，加在每行 `pr_*()` 热路径上）= gl240 失败的唯一原因**，
  已停用，形状不许写回来。0007（在用户态读内核地址，必 SIGSEGV）、0008（slot1 拒绝紧邻锁）均已停用。
- **教训：更宽/更强的守卫不等于更安全。**

## 其余持久约定

- **偏移唯一来源**：`src/kernels/offsets.h` 的 `known_offsets[]`；不要从 `target.h` 的 6.6 默认值读。
- **陷阱**：这类旋钮常判 `if (lm && *lm)` ⇒ **只看非空**。写 `"0"` 等于**开**，要关必须**置空**。
- `hot.sh` 的 `runner_env` **只有第一个键生效**（`Jailbreak.kt` 的 `raw.substringBefore('#')`）
  ⇒ **实验关键旋钮必须写进 `config.h` / 编译进 payload**。
- **不要用 adb shell 直跑 payload**（shell 域能跑不代表 app 域能跑）。adb push 必须 `export MSYS_NO_PATHCONV=1`。
- **不许滥用后台任务**：hot.sh 一律前台单轮跑。
- 每完成一次可复核改动就提交；runner 构建后立刻归档。
- **不许滥用 `★`、`!!!` 等 unicode 符号**，冷静陈述。
- 手头有精确二进制 `work/fw/vmlinux.elf` 与上游源码 `work/upstream/repo` ⇒ **先读，不要猜**。