# 安全审计工作区 — 长期事实（curated）

> 目标：TicWatch Pro 5（Mobvoi `dace`/SW5100）**BL 锁定**下取 root + 会话级 Magisk。
> 交付口径：**AFU + Shizuku/shell（uid 2000, Seccomp 0）**，完整 Magisk，率要高。**验收 = 单轮 3/3 全中**。
> 原语①CVE-2026-43499（futex PI UAF，~20%）；原语②CVE-2026-52933（io_uring poll）**已出局**。
> 载体 `work/GhostLockApp`；移植 fork `work/tools/ghostlock-app`；上游 `work/upstream/repo`。
> **全文在 `ARCHIVE-MEMORY.md` 与 `work/roundNNN-*.md`、`.workbuddy/memory/2026-10-0X.md`。**

## ★ 当前前沿（2026-10-12 17:4x）— 一键流程 + 单发即崩的修复（round159）

### 会话级 Magisk：根因就一条命令
`magisk-enable.sh` 结尾 `runcon u:r:magisk:s0 ... --post-fs-data` 要求该域存在，
而 **dace 原厂策略里没有 `magisk` 域**（靠 boot 时 magiskinit 打补丁创建）。
⇒ 交接必须先跑，且必须在窗口仍 permissive 时：`magiskpolicy --magisk --live`。
实测：补丁前 `runcon u:r:magisk:s0 /system/bin/true`=`Invalid argument` rc=1；**补丁后 rc=0**。
**复现取证**：`magiskd`×2 跑 `u:r:magisk:s0`；`magisk -v`=`30.7:MAGISK:R`；
**裸 `su -c id`→`uid=0(root) ... context=u:r:magisk:s0`**；magic-mount inode 一致（ino 12==12）；
`stub.apk: CONSUMED_ok`；su policies uid=2000→Allow(2)。
**运行时来源**：用户装的 `com.topjohnwu.magisk` 30.7 APK（`from_app.sh`，armeabi-v7a）。
**硬限制**：交接跑在内核域 root 子进程里，那里 `cmd: Can't find service: package`（rc=20）
⇒ 远端 `pm path`/`dumpsys package` 永失败；**APK 路径与管理器 uid 必须由 app 域解析后传入**。

### 接进一键流程（Steve：不是单独点一下，是一键流程里的后续）
- `MagiskHandoff.kt`（唯一实现）：探测活通道 → 落脚本 → **一条**通道命令完成
  `(0)运行时 →(1)magiskpolicy --live →(2)enable →(3)管理器 su policy →(4)verdict`；写 `stage=magisk-up`。
- `RootChannel.execHome()` 返回**哪个 home** 答的（app 路由 = Shizuku work dir `/data/local/tmp`）。
- `ShizukuJailbreak`：交接挂在 **`doors open`** 那一刻（`AtomicBoolean`）；软重启前 join。
- `ExploitService.runHandoffViaChannel()` 收敛为调用它；闸门从 `ok`（payload 从不写 status）改为活通道。

### ★ 让交接能点火的四个坑（都已修，勿再犯）
1. **`runner.run()` 在 doors 之后不返回**：payload 打完 `exploit complete` 仍长期存活
   （实测 3m39s，`wchan=nanosleep`，父进程=ShizukuUserService）⇒ `proc.waitFor()` 不返回、
   `running` 永不释放 ⇒ **此后每次点击都回 "already running"**。
   **修法**：`waitBounded(timeoutMs=900s, idleMs=180s, tailer)` —— **进展式**：见终局 token 即放行，
   仅无新日志 180s / 绝对 15min 才放弃（**勿再用固定 120s**：payload 在 `[settle]` 里会花 175s）。
2. **staging EACCES**：`/data/local/tmp` 0777 但**非 sticky**，早先 adb push 的同名脚本属主 `shell`
   ⇒ app 截断失败 `EACCES`。**修法**：四级回退（canonical→unlink 重写→私有子目录→唯一名）。
3. **触发绝不能只押在日志管道上**：`ShizukuUserService.forward` 只处理 `len > offset`，
   而 payload 以 `O_TRUNC` 重开日志 ⇒ 截断后 `len < offset` **永久静默**。
   **修法**：① `if (len < offset) { offset=0; partial=reset }`；② **通道看门狗**（每 5s
   `RootChannel.exec("id")`，uid=0 即点火）——通道是地面真值，不依赖 tailer/binder。
4. **应用侧日志与载荷侧日志必须分开**：应用（untrusted_app）在 enforcing 下**无权在
   `/data/local/tmp` 建文件**（`shell_data_file`）⇒ 一进去 `FileNotFoundException: ENOENT`
   直接崩（这就是"界面日志空白"的根因）。**修法**：应用自己的日志/status = **应用私有目录**
   （`ExploitService.appPath`，永远可写）；载荷/root 侧那份 = **工作目录**（`payloadEnvFor` 用 `homePath`）。
   **顺序即语义**：`payloadHome` 必须在 `payloadEnvFor()` **之前**赋值，否则读写两处算到不同目录。

### ★★ 单发即崩：已定责到 stamp，不在锁地址（2026-10-12 19:0x 更正）
**完整交接见 `work/STATE-HANDOFF.md`（接手先读它）。**
崩溃：`kernel BUG at rtmutex_common.h:118`（`rt_mutex_top_waiter` 的 `BUG_ON(w->lock != lock)`），
栈 `sched_setattr → rt_mutex_adjust_pi → rt_mutex_adjust_prio_chain`，`pc=+0x14ac`（早期现场曾 `+0x1364`）。
反汇编钉死**成功条件** `*(lock+0x10) == 0`（`rb_leftmost`；`rt_mutex_base`：`wait_lock@0 / rb_root@8 /
rb_leftmost@0x10 / owner@0x18`）。BTF：`+0x330 core_state / +0x338 ioctx_lock / +0x340 ioctx_table / +0x348 owner`。
- ✅ **已证**：现场 `x27=x25=0xffffffc01d53bb60`（**栈/VMAP**），而我们摆的锁是 `0xffffff8056d35730`
  （`mcast … lock=` 与 `lock override: fake_lock=` **相等**）⇒ **pi 链读到的 `lock` 不是我们那个**
  ⇒ **问题是 stamp 没把 `waiter+0x38` 覆盖成我们的锁**（家族 `+0x1b0 = stamp 没送到`）。
- ❌ **已否**：改用 `init_mm+0x330` 当默认锁 —— **崩溃签名完全不变**，已回退
  （默认 = 泄露的 mm；`GHOSTLOCK_LOCK_SRC=initmm` 才用 init_mm）。改锁地址/`LOCK_MM_DELTA` 也是错层。
- **下一步**：`fops.c`（stamp 构造、`S_W0+0x38`、`FAKE_WAITER_LOCK_OFF`）与 `util.c::S_LOCK_EFF`。
  判据：崩溃时 `x27/x25` 必须等于 `mcast … lock=`。

### 验收（设备侧，除授权/安装外全在设备上）
`work/verify-onetap.sh`（重启清场+删残留+一次触发+外部取证）、`verify-onetap-retry.sh N`、
`work/sim3.sh N MAX`（从 Wear 启动器开应用→点「一键越狱」chip，**连续 N 发中才停**）。
判据 = `magiskd` 标签 `u:r:magisk:s0` 且 `/debug_ramdisk/magisk su -c id` 回 `u:r:magisk:s0`。
**产物≠证据**：`/data/local/tmp/magisk-handoff.log` 跨重启残留，曾把上一 boot 记录当本轮
（magiskd pid 相同即露馅）⇒ 触发前必须删。

## ★ root 通道（round157/158，已达成）
- **首次成功（AFU, BL 锁定，round157，`gl236`）**：`fresh 臂 + LOCK_MM=1 + WITNESS_GATE=0 +
  MAX_ATTEMPTS=1 + SKIP_FINAL_EXEC=1 + SKIP_W2B=1` → `DOORS-OPEN walk_won=3 doors=1`，无 panic。
  序列：W1 walk#1 → W2 walk#2 → `witness: worker forked` → 第二笔(fresh page) walk#3
  `routed=1 (verified=1)` → `[GLROOT] doors open` → `root channel USABLE`。
- **外壳 shim 最后一里（已修）**：`GL_SU_SHIM_BODY` 加 `GHOSTLOCK_HOME=${0%/*}`；
  注意它作 **printf 格式串**用 ⇒ 必须写 `%%`（写 `%` 会被吃掉 → `${0/*}` 展开空 → 撤门）。
- **率（round158）= 3/4 DOORS-OPEN**，出处是**壳路线**(`afu-shot.sh fresh`, uid2000/shell 域)，**n=4**；
  **不可挪用描述 app 路线**（app 路线今天多为单发即崩）。报率必须同时报 **n+路线+产物 mtime+判据**。
  第 4 发失败定责：**owner 池 slot 0 是 `perf_find_task()` 假阳性**（`owner[0]` 与 panic `x0=task+0x884`
  同址；qspinlock 值 `0xdc898eb2` 非法）。
- **每个开关对应一个实测阻塞点**：`WITNESS_GATE=0`←W2 五次全被 `MISS(buddy)→REFUSING` 拒；
  `MAX_ATTEMPTS=1`←attempt 2+ 必崩；`SKIP_W2B=1`←W2 后第一笔额外 walk 就崩；
  `SKIP_FINAL_EXEC=1`←`execve→commit_creds` BUG(cred.c:459)；`LOCK_MM`←伪锁原需落在"赢来的页"上。
- **子进程确实会进通道发布路径**（round155）：W2 落地后 fork kpageflags worker（`main.c:2956`），
  dmesg 出现 `GLROOT payload entered` + `glroot.info` + `glroot.sock`。
- **采样竞态（已修）**：`adb reboot` 后必须等 **`boot_id` 变化**，不能只看 `boot_completed=1`。
- **★ 判据纠错（必读）**：`[ckpt] enforce=0 -- write LANDED` 条件只是"读到 `enforce==0`"（`main.c:764`），
  **W1 之后恒真** ⇒ `write_landed=N` **非落地笔数、无信息**。`walk_won=N`=路由成功行数，**路由赢≠落地**。
  唯一可信落地判据：`enforce` 1→0（W1）；子进程 `witness: worker forked`/dmesg `GLROOT`（W2）。

## ★ 原语① 关键结论
- **只有 W1 与 W2-first 是盲写**（miss 必 panic）；W2-second 同页不回收。盲写笔数=2。
- **率墙=W1 的 order-2 回收可达性**（free 正确，纯 buddy 尾插可达性）。`SKIP_W1` 为负。
- **控制环境边界**：关键窗口竞争者=内核态；用户态静音全无效；能冻结分配器的开关全在 root 后⇒循环论证。
- **`SYNTH_CRED=1`（VALIDATED）**：写完整 dace cred（uid/gid=0、caps 全、refs→init_* 静态量），
  删 W2b 与 cred+4 修复。**`W2_SECOND=realcred` 必需**；`sc0` 臂错；fake-owner 使 W2 不落地。
- **app 域系统性敌意**：上游 native 同样死第一笔 W1⇒域级墙；可用路只有 port shell 路。
- **`GHOSTLOCK_LOCK_MM=1`**：伪锁 = 泄露 `mm_struct + 0x330`（BTF：core_state/ioctx_lock/ioctx_table/owner）。
  与回收广度解耦，但**前提"目标 mm 无 AIO"**——已由 `LOCK_INITMM`（默认 init_mm）消除。

## ★ 地址 / 崩溃签名
`cred.uid@0x04 gid@0x08 suid@0x0C security@0x78`；`task.real_cred@0x790 cred@0x798 comm@0x7A8 seccomp@0x860`。
`+0x4b8`/`+0x14ac`=`rt_mutex_top_waiter` BUG_ON（取不到 rb_leftmost⇒回收 miss；取到锁不符）；
**`+0x1364`**=`rt_mutex_adjust_prio_chain` 内联 `rt_mutex_top_waiter`，条件 `*(lock+0x10)!=0`（见上，已修）；
`+0x1b0`=stamp 没送到；`+0xe88`/`+0x13fc`=refcount_inc 打 0。**判 panic 先比 `boot_id`**。
判据：W1=`route won seq=1 walk#1`；W2=`walk#2`。写入原语：值写 `{pc=value,right=0,left=target}`；
零写 `{pc=target-8,0,0}`⇒落 target-8（`W3_AIM_DELTA=+8`）。

## ★ 设备 / 环境
`TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 user/release-keys。
**32 位用户空间+arm64 内核**（无 linker64⇒payload 必 `-static`）。4 核仅 CPU 0/2 可用；~1.8GB RAM。
`kptr_restrict=2`、`dmesg_restrict=0`、`/data`+`/cache` `nosuid,nodev`、**`panic_on_oops=1`**、
`init_on_alloc=1`、`slub_debug=-`、KASAN 运行时 OFF。cmdline `irqaffinity=0-2`。
**取证通道**：shell 读 cmdline/dmesg 被拒 → 用 bugreport 解包的 KERNEL LOG；panic 用 `/sys/fs/pstore/dmesg-ramoops-0`。
**★ 实测能力**：`kcmp` 可用、`/proc/self/map_files` 存在、`PR_SET_MM_MAP` 返回 EPERM（缺 CAP_SYS_RESOURCE）
⇒ `CONFIG_CHECKPOINT_RESTORE=y`。`work/dace-kernel.config` 与设备不符，**勿再作判据**。
**解锁**：`224`→`82`→`wm dismiss-keyguard`→`input text <PIN>`→`66`；判据 `dumpsys user` 的 `Unlock time:`。
**UI 触发**：Wear 应用列表 = **STEM_PRIMARY keyevent 264**（上滑是通知流，不是应用列表）。
**运行入口**：`work/run.sh`（`GHOSTLOCK_HOME=/data/local/tmp`）。Shizuku `13.6.0…wear`；app `io.github.ghostlock.dace`。
**构建**：Gradle wrapper 坏 → 用 `~/.gradle/wrapper/dists/gradle-9.1.0-bin/*/gradle-9.1.0/bin/gradle assembleDebug --offline`。
**`adb install` 的 Success ≠ 构建成功**（Gradle BUILD FAILED 时仍装上一次 APK）⇒ 核对 mtime/内容。

## ★ 交付配方（canonical，`work/recipe/dace-5.15.144.env`）
`FLUSH=0/PRESTEAL=0/PAIRS=48/W2_SECOND=realcred/FRESH=0` + `SETTLE=1/MINMS=3000/MAXMS=20000` +
`FORCE_W1=1/KEEP_PERMISSIVE=1`。settle 中性，别再调。
**app 侧还需两处非开关差异**（已写进 `Jailbreak.runnerEnv` 派生键）：`GHOSTLOCK_FLUSH=0`（非 1）
+ 第二笔取 **fresh 形状**（`W2_SECOND=` 空 + `W2_SECOND_FRESH=1`）；合并顺序 overrides 在最后。

## ★ 已否证/已作废（勿再引用）
settle/route=tcp/mcast/单加宽 PAIRS/单 MOVRECLAIM/BALLOON_RELEASE/CORE=3/drain+breadth/大排空/
静音环境/"dace 缺 execution 块"/"上游在 dace 也差"（是 setup bug）/"W1 只 15%"/"Shizuku 只 14%"/
"slab 几何算错"/"起跑 permissive 利 W2"/"shape B 让 miss 不崩"/"trim 是杠杆"。
Adreno CVE-2025-21479 否（A702 固件拦 CP_SMMU_TABLE_UPDATE）；Chronomaly 否（DEBUG_LIST=y）；
Copy Fail 否（无 CONFIG_CRYPTO_USER）。**CVE-2026-52933 否**（dace 用 BIT(30)+30 位掩码，非漏洞版）。

## ★ 元规则（Steve）
不承认"偶然失败"（上游 ~95%⇒每次失败必须指到"哪里不对"）；不用"N 发出率"代替根因；
默认假设"我方实现错了"；先懂机制再实现；**报数前全量枚举**；判据只来自可核对字段；
**没实质进展前不中断会话**；要他动手用 AskUserQuestion 卡片；**UI 操作全归 Steve**（我只准备+盯日志）。
**授权**：可 reboot 清场；只写 `/data`+`/cache`；BL 保持锁定；设备必须可用；屏幕常亮默认关；panic 预算 30/会话。
