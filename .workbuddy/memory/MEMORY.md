# 安全审计工作区 — 长期事实

> 目标：TicWatch Pro 5（Mobvoi `dace`/SW5100）**锁定 bootloader** 下取 root + 会话级 root 通道。
> exploit = CVE-2026-43499（futex PI UAF）；上游 `YuKongA/ghostlock-app`；载体 `work/GhostLockApp`；
> 移植 `work/tools/ghostlock-app`（C，`main.c` ~5900 行 + `util.c`/`fops.c`）。
> 逐日细节 `.workbuddy/memory/2026-10-0X.md`；10-06 全文 `DETAIL-2026-10-06-full.md`；
> 交接 `work/HANDOFF-2026-10-06-why-W1-collapsed.md`；任务 `ultragoal/2026-10-06-ghostlock-w2-reliability/`。

## ★★★★★★ 2026-10-08 定案（最新，优先读）

### A. 第一条**认证的 AFU 成功**；交付配置 = 配方原样
`work/afu-1008_144817-slot1`：`DOORS-OPEN`、`walk_won=4 write_landed=4`、`lead_uid=0`。
**四项硬判据**：① uid 2000 经 `/data/local/tmp/su -c id` → `uid=0(root) context=u:r:kernel:s0`；
② file channel `.glstate="ab1 0"` / `.glout=uid=0…`；③ root 域可执行；④ BT `crashed 0`、**BL 仍锁定**。
配置 = `FLUSH=0` + `PRESTEAL=0` + `PAIRS=48` + `W2_SECOND=realcred` + `W2_SECOND_FRESH=0`。
⚠️ **口径**：闸门时 memfree 13.2 MB，**开火时 63.8 MB** ⇒ 说"**开火时约 64 MB**"；上一轮"深水区 11.2 MB 打通"
**已撤回**（未认证 + 配置被驱动覆盖）。样本 **1**，不足以谈率。

### B. 路由决策：**AFU + shell(Shizuku)**（不要 BFU+untrusted+W3）
| | AFU + shell | BFU + untrusted |
|---|---|---|
| 实证 | **认证成功**（见 A） | 今天崩：`Comm: libghostlock64.` `+0x14b0` |
| W3 | **不在关键路径**（shell 域 `Seccomp: 0` ⇒ payload `skipping W3`） | 只有 Magisk handoff 才真需要；**拿 root 本身同样卡 PI 链** |
⇒ **W3 不是 app 域的墙**（实测更正）；app 域的墙与 shell 域同类 = PI 链。
★ **自举的物理边界**（Steve 2026-10-08 晚）：**"只有经外部 adb 才能到 BFU，那就不叫自举"** ⇒
自举的 app 永远面对 **AFU**；**评估 app 一律用 AFU**，别再为 BFU 设计。
★ **harness 永远不许写它没被要求写的键**（同类第 3 例）：`afu-shot.sh` 曾硬写 `PRESTEAL=2` 覆盖配方
⇒ 几发"认证样本"跑的是第三配置，我据此报的"交付配置 1 胜 1 负"**已撤回**。
⇒ 驱动只写臂要求的键（arm KV + `EXTRA_KV`），其余**只校验并打印**。

### C. Shizuku 服务端**只能由 manager 启动**（第三方起不来，已钉死）
- 服务端主类 = **`rikka.shizuku.server.ShizukuService`**（**不在 `moe` 包**）；starter = `moe.shizuku.starter.ServiceStarter`，
  参数 `--token=` / `--package=` / `--class=`（**不是 `--apk=`**）；模板见 APK 的 `assets/rish`：
  `app_process -Djava.class.path=<apk> /system/bin --nice-name=<n> <主类> <args>`。
- **token 必须由 manager 签发**（手工起服务端被拒：`IllegalArgumentException: unable to find token <x>`），
  而 `moe.shizuku.manager.starter.StarterActivity` **不是 exported** ⇒ 第三方无法让它发 token。
- Shizuku 官方"通过 ADB 启动"**在本机不可用**：要写 `/storage/emulated/0/Android/data/<manager>/`，
  而**该目录不存在**（`/storage/emulated/0` 是空的）。
- **自举的正解**：Shizuku 自带**无线调试自配对**（`manager.adb.AdbPairingClient/AdbPairingService` +
  `receiver.BootCompleteReceiver`），配对一次后可自启服务端。**本机 `adb_wifi_enabled=0`、`wifi_on=0`**。
- 工具：**`work/shizuku-start.sh <token>`**（token 需从 Shizuku 的 ADB 页读出；自带 uid 2000 校验）。

### D. 判据纪律（今天三个缺陷，同一根因族：判据与生命周期/权威不一致）
1. **SELinux 只有三个值，且无 root 也能全判**（`Selinux.kt` = **单一权威**）。实测依据：
   `/sys/fs/selinux/enforce` 是 **0644** 而 app 域读被拒 ⇒ **拒绝只能来自 MAC，而 MAC 拒绝只在 enforcing 下生效**；
   `/proc/self/mounts` 可读（`grep -c selinuxfs`=1）。判定：`0`=宽容 / `1`=强制执行 / `2`=已停用 /
   **被拒=强制执行** / **未挂载=已停用**。**"?" 是缺陷**：native 早把 EACCES 判成 ENFORCING，而 Kotlin 侧把失败吞成 -2。
2. **证据必须绑 boot**：root 是 per-boot，而 beacon（`/data/local/tmp`，永不擦除）与 stage（device-protected prefs，
   故意跨启动存活）不是 ⇒ `BootScope` 读 `/proc/sys/kernel/random/boot_id`（**app 域可读**，`/proc/uptime` 是 EACCES）；
   payload beacon 盖 `boot_id=`/`hb=`；`setStage` 写 `stage_boot_id`。
3. **同一事实只许有一处权威**；**地址相等 ≠ 内容归属**（"x27==fake_lock ⇒ 页是我们的"是非逻辑，已撤回）。

### E. 环境坑
- **aapt2 的 XML 注释里禁止 `--`**（构建报"注释中不允许出现字符串 --"）。
- `/storage/emulated/0` **是空的** ⇒ 任何依赖外部存储 app 目录的方案不可用。
- 构建 APK 绕开 `gradlew`：`unset CLASSPATH` + 显式 `JAVA_HOME`（JDK21）+
  `java -classpath gradle/wrapper/gradle-wrapper.jar org.gradle.wrapper.GradleWrapperMain assembleDebug`。

## ★★★ 里程碑：锁定 BL 下已取到 root（2026-10-07 03:53）—— **⚠️ 该发是 BFU 工况**
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。
## ★★★★★ 交付前提 = **AFU**（Steve 2026-10-07 纠正）—— 别再拿 BFU 的数当交付数
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## ★★★★★ settle 闸门确证是缺陷（2026-10-07），已改为**相对**判据
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。
## ★★★★★ 两个 regime 的瓶颈**不同**（2026-10-08 定案；明细见 ARCHIVE）
| regime | n | doors | `+0x4b8`（页不是我们的） | `+0x1b0`（stamp 没送到/为 0） |
|---|---|---|---|---|
| **AFU** | 16 | **0** | **12** | 4 |
| **BFU** | 13 | 2 | 4 | **8** |
⇒ 两个工况要**不同的杠杆**；把 BFU 的数当交付数 = 上一轮的错。
## ★★★★★★ AFU 打通：**根因 = 目标被冲进 buddy 尾**；交付配置 = `FLUSH=0` + `PRESTEAL=0` + `W2_SECOND=realcred`
**2026-10-08 13:52 实测（`afu-1008_135100-slot1`，工况 `procs=427 memfree=11252 kB` = 迄今最深）**：
`DOORS-OPEN`、`walk_won=3 write_landed=3`、`lead_uid=0`。**四项硬判据**：uid 2000 发起
`/data/local/tmp/su -c id` → `uid=0(root) context=u:r:kernel:s0`；file channel `.glstate="vv 0"` /
`.glout=uid=0…`；BT `crashed 0`、**BL 仍锁定**、可用；设备回读配置见下。
**机制**：`FLUSH` bit0（默认 1）与 `PRESTEAL=2` 都会把 `pcp->count` 推过 `high` ⇒ 目标的 free
走 `free_pcppages_bulk()` **进 buddy**；而 `add_to_free_list()` 是**尾插**、分配取**表头** ⇒
新释放的块**最后**才被发出 ⇒ 深水区（buddy 里几百个 order-2 块）**永远轮不到**（witness 报
`flags=0x400`=KPF_BUDDY，目标就那样空在 buddy 里）。**关掉这两条 ⇒ 目标留在 per-CPU 表（短、近似 LIFO）
⇒ 紧接着的 order-2 分配弹到它**。这正是**上游的排序**（"two frees with nothing in between … PCP LIFO head
… 4 frag allocations suffice"）⇒ **D1/D2 两条 port 偏离在 AFU 下是净伤害**。
（`FLUSH=0` 在 **BFU** 必 panic ⇒ **AFU 专属配置**。）
**交付配置**：`W2_SECOND=realcred` + `W2_SECOND_FRESH=0` + **`GHOSTLOCK_FLUSH=0`** + **`GHOSTLOCK_PRESTEAL=0`**
（`PAIRS` **不变**，仍是 48 —— 足迹不是变量）。
**待办**：写进源配方 `work/recipe/dace-5.15.144.env` + app asset；再重复 2–3 发取重复证据。

## ★★★★★ AFU 下的**浅水区**成功（2026-10-08 13:15，同一个 `slot1`，但当时内存宽裕）
→ 全文见 `ARCHIVE-MEMORY.md`。
## ★★★★★ AFU 判据（2026-10-08 再次更正；两条都是坑）
- ❌ `/data/user/0` 的 **f2fs/dm 挂载计数不是判据**：刚开机 38 s 的设备上它也是 1。
- ❌ `dumpsys user` 的 **`Last logged in` 跨启动持久**，不能当"本次开机已解锁"。
- ❌ 只用 **`procs`** 也不够（只是旁证：BFU≈369、AFU 420–550）。
- ✅ **`dumpsys user` 的 `Unlock time:` 不是 `<unknown>`**（`State: RUNNING_UNLOCKED` 是其派生）；
- ✅ 或 **能列出 CE 目录里的真实文件名**（未解密只有密文名）。
- ⚠️ **`afu-shot.sh` 的 AFU 闸门是按我自己做的解锁序列**（`keyevent 224`→`82`→`wm dismiss-keyguard`
  →`input text <PIN>`→`66`）**造出来的 AFU** —— 必须如实说明"是我解锁的"，不要暗示成用户解锁。

## ★★★★★ 守则：**root 持有的残留进程 = 结果，不是垃圾**
2026-10-08 13:20 我的残留守护发现 root 持有的 `gl223` 杀不掉就 `adb reboot` ⇒ **`boot_id` 一变，
刚打通的 `su` 通道当场作废**（设备回来 `gl: no live root channel`），Steve 当场看见。
`afu-shot.sh` 已改：root 残留 ⇒ 报告 + **拒绝测量（exit 8）、绝不重启**（`FORCE=1` 才在它之上测）；
非 root 残留 ⇒ `pkill`，杀不掉则默认拒绝（`ALLOW_REBOOT=1` 才允许旧行为）。
**通则：「拒绝一次测量」的代价远小于「毁掉交付物」。**

## ★★★★★ 交付口径（Steve 2026-10-08 二次纠正）：**Shizuku 与 AFU 是 "and"，不是 "or"**
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## ★★★★★ W3 = app 域的墙（细节见 ARCHIVE）
- W3 = 用写原语把子任务 `seccomp.mode` 清 0（必要时清 `TIF_SECCOMP`）。**两条实测定案**：
  ① **非零值是死路**（`value` 在 erase 重链接里**当指针用**：`0x100000000` → `WRITE to read-only memory at ...`，
  故障地址就是 value）；② **零写也不落在 nominal**（`AIM_DELTA=±8` 两边都 `witness HIT` 但 `lead_seccomp=2`）。
- **领先假设：写对地址、写错 task**（`seccomp` 是 per-task；payload 写 `child_task`、beacon 量 leader）。
- **仪器 `GHOSTLOCK_FAKE_SECCOMP=1`**：payload 自装 `SECCOMP_RET_ALLOW` ⇒ `Seccomp: 2` 且孩子继承 ⇒ **W3 真的执行**；
  新开关 `GHOSTLOCK_W3_MODE_ONLY` / `GHOSTLOCK_W3_AIM_DELTA`。**W3 失败不 panic** ⇒ 可廉价迭代。
- **★ 绕开而非撞**：AOSP `SetUpSeccompFilter()` 在 `!gIsSecurityEnforced` 时**不装过滤器**，而该值
  **只在 zygote 启动时采样一次** ⇒ **趁 `enforce==0` 重启 zygote**（= 本项目已实测的软重启）⇒ app 进程无过滤器，W3 从关键路径消失。
- `prctl(SECCOMP, DISABLED)` 在 5.15 返回 **EINVAL** ⇒ 过滤器从用户态不可撤销。
## 硬约束（Steve，反复确认）
- bootloader **保持锁定**；解锁**仅应急**；不写 `persist`；设备必须仍可用。
- 审查/研究：只出意见与判据，先问"该不该做"再问"怎么做"。git 只为**本地快照/回滚**。
- 要他动手的事（输密码、硬重启等）用 **AskUserQuestion 选项卡片**，别用正文打断。
- **没取得实质进展前不要中断会话**；同一轮里尽量走完"取证→改动→验证"。
- panic 预算每会话 30 封顶（本轮已重置）。

## ★★★★★ 设备存活纪律（最高优先级）
1. 设备必须时刻可用；每轮失败/重启后先确认 BT 正常（`dumpsys bluetooth_manager` = `state: ON` `crashed 0 times`）。
2. **BL 锁定时，改动除 `/cache` `/data` 以外任何分区 ⇒ 永久变砖**。
3. `blockdev --setro` 只是软闸门；真闸门 = **代码里根本不存在写 boot/init_boot/vbmeta/dtbo 的路径**。

## ★★★★★ 元规则（Steve）
- **不承认"偶然失败"**：上游 ~95% ⇒ 任何一次失败必须能指到"哪里不对"。**记成"概率/彩票"= 掩盖问题。**
- 不用"N 发统计出率"代替找根因；**默认假设是"我方实现错了"**；**率的结论必须先证明仪器可靠**。
- **先懂机制再实现**；与上游语义不同之处必须说清为什么。
- 批次漂移极大 ⇒ **一律交错配对设计（A/B 交替）**。报数前**全量枚举**，不许抽样估算。
- ★ **不虚构用户消息**（2026-10-08 Steve 纠正）：不得把未发生的话（含任务通知、系统事件、我自己的推断）
  记为"用户说"。上一轮我多次这样做，实际上用户只发了 3 条。
- ★ **用户的话是输入，不是判据**（同一次纠正）：判据只来自设备/内核/文件里可核对的字段；
  用户说"app 显示已越狱"只有**去查**之后才成为事实——不是因为"用户说了所以对"。
- ★ **归档必须自带工况**：任何"率"的前提是**每发可认证**（`regime.txt` 落盘），否则该发**不计入**。

## permissive 是受支持的正常状态（Steve 纠正）
- **不要**把 `enforce=0` 当紧急、**不要**为它自动重启（`PERMISSIVE_REBOOT=1` 可开）。
- 真正危险 = **`selinux_state.initialized` 的 bit0=0** ⇒ 新 inode 永久 `u:object_r:unlabeled:s0` ⇒ 已有 **parity 闸门**挡住。

## ★★★★★ app 侧的 root 通道（2026-10-07 打通，`RootChannel.kt`）
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## ★★★★★ 软重启（保留 root）—— 2026-10-07 实测通过
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## 复现率：有限次跨启动自动重试（`Jailbreak.KEY_RETRY_BUDGET`，默认 0=关）
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## ⚠️ 环境：主机现在挂着**两个** adb 设备
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## 设备
- 构建 `TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 `user`/release-keys。
- **32 位用户空间 + arm64 内核**：无 `linker64` ⇒ payload 必须 `-static`。
- `MemTotal=1816976 kB=1774 MB`；`mm_struct` SLUB `obj 1024 / 16 per slab / order 2`（与 payload 日志一致）。
- `/proc/pressure/memory` 在 **enforcing 下对 shell 域不可读** ⇒ 影响 settle 判据。
- `panic_on_warn=0`/`panic_on_oops=1`；⚠️ WARN **不**必定致死（`brk #0x800` 常继续）。

## ★★★★★ settle 闸门
`util.c:681-691` 判据选择=“第一个可读来源胜出”（先 PSI）⇒ enforcing 下 PSI 被挡，静默退化成 `vmstat-pages/s<=80`；该阈值基本达不到 ⇒ 多数是 **cap(20 s) 硬发**。真达标 ⇒ W1 6/7；cap 硬发 27/57。

## ★★★★★ 回收机制（失败签名来源）
`util.c:174 presteal_pool()` + `2440-2630`：① 池持 **1040 个 order-2 块**；② **一次性释放**推 `pcp->count` 过 `high`，使紧接着的 free（目标 slab 4 页）走 `free_pcppages_bulk()` **进 buddy**；③ `sendmmsg` 48 对×26 frag = **1248 块**，赌其一是目标块；④ mcast stamp 写伪造 waiter（**这一步写在 waiter 线程的栈上，是 AFU 真正的瓶颈**）。
- 最脆处 = **目标块落在哪个 CPU/哪条 pcp 链表**（PCP per-CPU；`discard_slab` 可能在子进程 CPU）。
- `GHOSTLOCK_PAIRS` 加宽**无用**。目标 slab 释放见证 `[slab] target window …` **只在 `GHOSTLOCK_DIAG>=2`** 打印。

## ★★★★★ 偏离账本（`util.c:19-92`）+ D4（已判定成立）
- D1 `presteal_pool()`（默认 1）；D2 `flush_pcp_burst()` pre-close（`FLUSH=0` 在 BFU 可复现 panic ⇒ **载重**）；D3 同函数 post-close（恒 `post=0` ⇒ 无效）。
- **D4**（`util.c:2078-2106`）：回收分配 order-2 **UNMOVABLE** frag，而释放的页按**所在 pageblock 的 migratetype** 归档 ⇒ 只在目标 slab 页处 UNMOVABLE pageblock 时才可能赢。**mode 1（历史默认）在 AFU 上"严格更差"**；**mode 2** 先分配 burst（偷+改标）再释放 ⇒ 确定性拿到。
- **判定：D4 成立**（`ARMS="1 2 0"` 交错，n=20，全 `enforce=1`）：mode 0 W1 2/5；mode 1 W1 9/9 但 `+0x4b8`×7（全用户 VA）；**mode 2 W1 5/6、W2 4/6、完整 3/6、panic 3/6**，`+0x4b8` 零次。文档 `ultragoal/…/deliverables/S3-presteal-mode-ab-result.md`。
- 口径：W1"46%"是跨所有批次/模式总数；**已收敛配置 W1 ≈ 87%（13/15），瓶颈是 W2**。

## 已修的 5 个真缺陷（本轮分水岭）
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。
## ★★★★★ 判据速查 / 仪器纪律
| 想回答 | 看什么 |
|---|---|
| W1 落没落 | `mcast route won seq=1 walk#1` |
| W2 cred / W2b | `… walk#2` / `W2b repair routed=1` + `witness … -> HIT`（`MISS(buddy)`=没落） |
| **写是否真生效** | **独立见证**（`/proc/<pid>/status` 的 `Uid:`、`getuid()`）—— `route won` ≠ store 落到 target |
| **cred 写落没落** | `getuid()` 出现 **`0xFFFFFF80`** = 已落地；`cred pair never closed (cred=… real=…)` 给两侧真值 |
| 崩在哪个 stage | 最后一个 `=== <stage> ===` + 随后 `walk#N` |
| 崩因 | pstore `pc :` + 故障地址是否**用户 VA** |
| **这一发 panic 没有** | **先比 `boot_id`**；`ro.boot.bootreason` |
- 符号：`rt_mutex_adjust_prio_chain`=`0xffffffc0097376bc` 长 `0x14c0`；`rb_erase`=`0xffffffc008a45748`；`init_cred`=`ffffffc00ab7cab8`；`init_task`=`ffffffc00abc26c0`；`selinux_state`=`ffffffc00ad240f8`。工具 `work/crash-parse.py`（**按线程**归因，报 initiating/terminal 两 pc）。
- ⚠️ pstore 第一条 `pc :` 不是致命项（每发先出现无关 `WARNING … __alloc_pages_slowpath+0xa68` = `WARN_ON_ONCE_GFP`）。
- ⚠️ **判定字符串绝不能"多命令往返+按行号取"**（曾伪造 `DOORS OPEN`）。设备端**自带标签**、主机**按标签**读、计数取**末尾数字**、解析不出**重试不猜**。
- ⚠️ **先问"这一发 panic 没有"（`boot_id`），再看崩点**。

## 崩溃签名（指令级核实，2026-10-08 用 vmlinux 反汇编逐条自证）
| pc | 指令 | 语义 | 类别 |
|---|---|---|---|
| `+0x4b8` | `ldr x0,[x27,#0x10]`→`cbz x0`（**0 被处理**）→`ldr x8,[x0,#0x38]`→`cmp x8,x27` | `x27 = waiter->lock`（来自 `ldr x27,[x28,#0x38]`，`x28` 在内核栈）；`x0 = lock->waiters.rb_leftmost`，崩在读 `[x0+0x38] = w->lock` = `rt_mutex_top_waiter()` 的 BUG_ON | **页不是我们的**：模板写的是 `page+0x1180`（低 12 位 0x180），实测 **62/62** 是用户地址且低 12 位恒 `0xff0`（= 活 mm_struct 的用户栈指针字段）⇒ 回收/接头 miss |
| `+0x1b0` | `ldar w8,[x27]`（`x27=[x28,#0x38]`） | 读锁自己的 `wait_lock`；`x27==0`（**33/34**）| **stamp 没送到**：那份 waiter 的 `lock` 字是 0 |
| `+0xe88` | `brk #0x800` | `refcount_inc()` 打在 `usage==0` ⇒ `get_task_struct(owner)` 的 owner 已死 | 伪造对象没活过 PI 链 |
| `+0x13fc` | 同上（另一处 refcount） | 同上 | 同上 |
`waiter` 布局（指令验证）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `ww_ctx`@0x48。
✅ 关于 `+0x4b8` 的**结论纠正（两次）**：旧笔记"x27=mm_struct ⇒ 回收 miss"→ 我先改成"stamp 老化"
→ **现在回到"回收 miss"，但理由换了**：`x27` 只证明 **stamp 里那个 `lock` 字活着**，
它**不**证明 `page_base` 那页属于我们；而 62/62 的 x0 形态证明那页不是我们的。
**通则：地址相等 ≠ 内容归属。**

## ★★★★★ 两个 cred 指针（离线定案）
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。
## ★★★★★ 最后一公里 = `real_cred` 从未被写
→ 全文已移入 `ARCHIVE-MEMORY.md`（历史记录）。
## 上游 W2 语义（与我方**逐项一致** ⇒ 页内容/形状不是病根）
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。
## 写入原语 / 偏移
- **值写**（leaf=0）node=`{pc=value, rb_right=0, rb_left=target}`；**零写**（leaf=1）node=`{pc=target-8,0,0}` ⇒ `*(target)=0`。
- 连带写：shape B ⇒ `*(value+8)=target`；shape A ⇒ `*(value)=target-8`。W1 value=`base+0x100`（页内，无害）；W2 value=`init_cred`（`.data`，有害，靠 W2b 修）。
- 偏址：`pi_waiters` 0x898 / `rb_leftmost` 0x8a0 / `pi_lock` 0x884 / `pi_top_task` 0x8a8 / `pi_blocked_on` 0x8b0 / `cred` 0x798 / `real_cred` 0x790 / `comm` 0x7a8 / `seccomp` 0x860 / `mcast_waiter_off` 0x60 / `mcast_buffer_size` 264。
- `GHOSTLOCK_MCAST_SHAPE` 只控制 **stamp** 三元组形状（`fops.c:550-555`）；页内 pi_tree_entry 由 `util.c:1537` 决定。`GHOSTLOCK_MOVRECLAIM=512` 单独开**无效**（0/4）。

## 运行域：shell vs app
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## 配置 / 配方 / 构建
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## 解锁 / BFU
- `input keyevent 224`(WAKEUP，幂等) → `82`(MENU) → `wm dismiss-keyguard` → `input text <PIN>` → `66`。⚠️**不要用 `26`(POWER)**。**PIN 不入库**，只用 `UNLOCK_PIN` 传。
- **Shizuku 路必须 AFU**（BFU 下 `ShizukuProvider` 不实例化）。判据 `sys.user.0.ce_available=true`。
- 起服务：`adb shell <apk>/lib/arm/libshizuku.so`；`pm grant <包> moe.shizuku.manager.permission.API_V23`（**先授权再起服务端**）。
- **UI 入口已接线**：主按钮与干跑入口都走 shell 分支，autorun 默认 `route=shizuku`（`--es route app` 仍可达）。

## 五个"不许再用"的坏判据
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## 静默回退地雷（均实测）
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
## 已否证 / 已作废（勿再引用）
`SETTLE_MAXMS=6000` · `ROUTE=tcp` · `MCAST_STAMP=upstream` · 提高 `PRESTEAL_PAIRS`(80/160) · 加宽 `PAIRS` · `am kill-all` · MOVRECLAIM 单独 · **"W1 只有 15%"（读错文件）** · **"adb 路 0/4 证明 launcher 无罪"（依据无效）** · **"Shizuku 只有 14%"（跨 payload 版本）** · **"2048 MB ⇒ 内存假设"**（每发都见 176–290 MB ⇒ MemFree 量级**不是**判别量）· **"slab 几何算错"** · **"起跑 permissive 利于 W2"** · **所有起跑状态量**（`boot_ms`/`procs`/`memavail`/`zone_free`/`pcp_*`/`mm_struct` 数/`alloc_pages_per_s`/`retries`/futex 耗时 —— 全部 |Δ|<40% 且不单调）· **"shape B 让 miss 不崩"**。
**已证实有效**：补 `cleanup_page_prepare_state()` · `W2_SECOND=` 清空 · `W2_SECOND_FRESH=1` · `PRESTEAL=2` · 三个扫描器的仪器修复 · 跳过 `keyevent 26`。

## 会话级 Magisk root（2026-10-05 21:47，Enforcing 下存活）
→ 全文见 `ARCHIVE-MEMORY.md`（历史过程/细节，内容未删）。
## 版本控制
→ 全文见 `ARCHIVE-MEMORY.md`（内容未删）。
