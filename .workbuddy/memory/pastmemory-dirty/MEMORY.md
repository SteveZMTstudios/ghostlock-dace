# 项目长期记忆（ghostlock / dace）— **只放不该重新推导的铁律**
细节：`.workbuddy/memory/2026-10-*.md`（10-03 那份 116 KB 最全）、`work/round*.md`、`work/port-deviations.md`。
**本文件只追加/就地改段。**（10-04 去重过一次：删掉逐字重复段、把被实测推翻的条目改为"已更正→见 X"。）


## ★★★★★ 观测/判据的坑（round116/今日，全部已修）
- **日志通道**：payload 的 `pr_*` 走 stdout **管道** → app 内 `jni_bridge` → 落盘（**fsync ≤1/s**）
  ⇒ panic 时丢掉"未读字节 + 最后 1 秒"，**日志停在哪 ≠ 死在哪**。已修：`pr_*` 经 `gl_log_mirror`
  **直写日志文件**（页缓存不因 panic 丢）＋ `setvbuf(_ILOBF)`。
- **跨线程行序＝flush 块序**，不是时序；用它断先后要极小心。
- **子进程在 cred swap 后静默**（kernel 域被拒写 stdout）⇒ 子进程侧行为在日志里不可见。
- ★ **"W3 chain retry N/3" 是外层轮次提示，不是 W3 本身**（曾据此误判"到 W3 了"）。
- ★ **perf 自泄漏投票**：内核静态对象在每次采样的多寄存器里出现，票数会压过 `current`
  ⇒ 必须**剔除 init_task±512 MB 的候选**（真 task 在 +700~900 MB）。否则 child_task 是镜像区垃圾、
  W2 永不开始。
- ★ **"过度检查"是本项目一类主要 bug**：理论上正确的门（init_task 单走守卫、管道式 leaf 探测、
  泄漏两次一致要求）会把**概率失败变成确定失败**。判据：任何 `return 0`/refuse 必须能用数据说明
  它比"放行"更好，否则默认放行、留旋钮。
- ★ 性能上：`MCAST_ROUTE_ATTEMPTS` 的重试只在 `calls==0`（锁仍干净）时发生 ⇒ 放大重试无正确性代价。

## ★★★★★ 动手前只做两件事
1. 读 `work/recipe/dace-5.15.144.env`（**唯一真相源**，每行带 `[wear]/[dev]/[payload]/[today]` 来源标记）；
   **不要从源码考古 knob、不要手抄 env**。改后必须 `recipe/sync.sh`（→app assets）**并重建 APK**——`bench.sh run` 自动做。
2. `work/bench.sh verify`（`enforce=1 checkreqprot=0`、`ss=1`、无遗留 payload/magiskd）。
- 点火一律 `CONFIRM=yes work/bench.sh run [recipe] <glNNN>`。单变量实验用**派生配方**
  （如 `recipe/exp-presteal0.env` = canonical + 一行，用 `diff` 证明只差一行）。
- knob 可发现：`--env-dump`（全部 60 个生效值）、`work/recipe/knobs.tsv`、`GHOSTLOCK_RECIPE=<file>`（**已设置的变量优先**）。
- 已踩：**不要全局 export `MSYS_NO_PATHCONV`**（gradlew 报 `ClassNotFoundException`）；`adb install` **必须相对路径**；
  **`cp` 二进制必须校验 sha**（否则静默测旧二进制）；`csv()` 不能用 `column`（不吃参数就读 stdin ⇒ 挂死）。

## ★★★★★ 两条操作铁律
- **绝不留 permissive**：`cat /sys/fs/selinux/policy > /sys/fs/selinux/load` → `restorecon -R /data/local/tmp /data/misc
  /data/system /persist` → `echo 0 > checkreqprot` → `echo 1 > enforce`；**必须与"拿到 root"同一跳**；收尾核验
  `enforce=1`+`checkreqprot=0`+system_server 存活。★ **DIRECT 触发不重启 ⇒ 没人替你恢复**（bench 已加收尾恢复）。
- **绝不无人看管批量点火**：点火前明说、用户在场；一次一样本、回合卡在每次点火后。panic 不伤硬件，但丢未 checkpoint 写入。

## ★★★★★ 先问"我在对谁动手"（两次事故同源）
- 读错对象：判据读的 task ≠ 被写的 task（栽两次）。写错对象：**bench 曾把 APK 装到/重启了用户的 9T Pro**
  （手表当时没连）⇒ 已有 `assert_device()`：多设备时**按序列号选 dace** 并钉 `ANDROID_SERIAL`，非 dace 直接
  `REFUSING`(rc=5)，**在装/重启之前**执行。
- 加任何判据前先答：**这个读数属于哪个 task/进程？谁写的它？两者是不是同一个？**

## ★★★★★ SELinux `initialized` 判据 = bit0（奇偶）
上游 `payload_builder.cpp:96-105`：`((layout->right>>16)&1)==0 → 拒`。端口写成 `==0` 且默认关奇偶 ⇒ **非零偶数被放行
⇒ 10-02 蓝牙就是这样坏的**。守卫必须 `reject=(byte2&1)==0`（`GHOSTLOCK_INIT_PARITY=0` 才宽松），判定放
`prepare_good_kernel_page()`（`util.c:2563`）**按阶段**（target==SELINUX_ENFORCING）；不要按路由判。体检 `ls -laZ` 见 `-?????????` 即中招。

## ★★★★★ app 形态（上游就是用户态 app）
- **幽灵进程限制器（A12+）**：>32 个无 binder 子进程 ⇒ AMS 整组 trim，runner `rc=-2009`(SIGKILL) 且**无输出**；
  `adb shell` 不受限。`settings put global settings_enable_monitor_phantom_procs false`（持久）+ `device_config put
  activity_manager max_phantom_processes 2147483647`（**重启丢**，`PhantomProcs.kt` 每次重设）。
  ★★★★ **"无 adb"的硬阻塞**：`WRITE_SECURE_SETTINGS` **只能 adb 授** ⇒ **不满足**"只装 PoC + Magisk"。
- **app 域 seccomp**（`--gidprobe`，零写入）：`Seccomp=2 CapEff=0`；只有 `setresuid`(147) 放行（其余 7 条 TRAPPED）；
  `prctl(PR_SET_SECCOMP,DISABLED)`→**EINVAL** ⇒ 无用户态 API 能摘 filter ⇒ 归一化只成功 1/3。
- ★★★★★ **`W3` 绝不能删——它就是"把 root 交出去"**：filter 跨 `fork()` 继承、跨 `execve()` 保留，且 **`fork()` 在
  `seccomp.mode != 0` 时重挂 `TIF_SECCOMP`** ⇒ W3 必须**同时**清 `thread_info.flags` 与 `seccomp.mode`。它之后 exec 出的
  `sh`→`magisk` shim→`magiskpolicy`→`magisk --daemon` 才无 filter；**不跑 W3 它们全带 filter 启动**
  （`Fatal signal 31 SIGSYS (sh)`），而 Magisk 必然是 exec 出来的二进制。❌ 不要删 W3、不要把 root 脚本"进程内化"、
  ❌ 别用 `GHOSTLOCK_W1_LEAF=1` 抄近路（偶数字节 0 被奇偶守卫拒）；`--sigsysexec` 实测 `rc=-2031` ⇒ **W3 不可绕开**。
- ★★★★★ **一个 owner 只能被 walk 一次**（`util.c:1437-1439` 按 `g_walk_seq % g_owner_count` 轮转且永不重置；复用即
  `+0xfa8`）。已修：建池 `g_walk_seq=0` + `init_task` 只在 `g_owner_count==0` 时补（gl174）；**每次 walk 前按需补池**
  （gl179，重建＝新起 leaker ⇒ 未走查过的 owner）。判据 `grep -c 'mcast route won'` vs `owner pool: N tasks`。`LEAKS=6`。
- ★★★★★ **PI-walk 崩点＝同一处读取的三种表现**：站点 `Image+0x1737b74`（`Code: f9401c08`）＝
  `ldr x0,[x27,#0x10]`(`lock->waiters.rb_leftmost`) → `cbz x0,→安全BAIL` → `ldr x8,[x0,#0x38]`(`w->lock`)。
  ① `+0x4b8` 读到**用户栈地址**→致命 fault；② `+0x4b8` 而 `x27` 的页**不在本轮任何 route 页列表里**（残留）；
  ③ `+0x14b0`＝`rtmutex_common.h:118` `BUG_ON(w->lock != lock)`，`x27` 是本阶段的页。
  ⇒ ❌ 不要用"`x27` 低位＝`page+0xe80`"推断那是我们的锁。统一语义＝**这把锁的 `rb_leftmost` 不是"我们的、且属于
  这把锁"的节点**（页不是我们的 / 同一把锁走查两次 / **stamp 被改写**）。
- **consumer 发布顺序竞态（gl178 已修）**：ack 先于 `inflight=1` ⇒ 可观察到"新 ack + 上一轮旧 inflight==0"而
  **提前离开窗口**，于是路由在 waiter 线程自己的栈上做 `log_sync()`，把 stamp 改写成**用户态 `stamp[]` 地址**。
  修：`inflight` 先于 ack + `consumer_done_seq`（走查真正返回才推进）+ 排水 `inflight==0 && done_seq==seq`，只许 `yield`。
  ⚠️ **绝不能**拿 `setsockopt(MCAST_BLOCK_SOURCE)` 返回值当门：实测 `stamp_ret=-1 errno=99` **每次都如此**（上游也接受）。
- **页归属证人：已可用**。`/proc/kpageflags` 要 CAP_SYS_ADMIN，app 域与 pthread 都读不到（cred 是 per-task）⇒
  由**已 root 的 leader** fork worker 读，通道＝**fork 前的 `MAP_SHARED` 匿名页**（零 syscall，不进路由窗口）。
  判决 `COMPOUND_HEAD && !SLAB && !BUDDY`；已抓到真实 `MISS(buddy)`。**gl187 起接成闸门**：MISS ⇒ 拒绝点火 →
  `retry_write_stage()` 换新页（`GHOSTLOCK_WITNESS_GATE=1`）。⚠️ 只在 **W2 落地之后**才有 worker ⇒ W1/W2 首发仍
  "未验证就点火"；且**拦不到**"锁来自被改写的 stamp"那一族。
  附 `pfn(va) = ((va-DIRECT_MAP_BASE)>>12) + (PHYS_OFFSET>>12)`，本机 `PHYS_OFFSET=0x40000000`（少加＝读内存空洞）。
- ★★★★ **崩点永远是 consumer 自己那一发走查**（round115 §15，**更正**"死在 spray 内部"的说法）：三次 oops 调用栈
  逐帧同为 `__do_sys_sched_setattr → rt_mutex_adjust_pi → chain`；日志"停在 spray"只是 **panic 截断了未取走的管道输出**。
  判据：崩溃时 fake lock 的页 vs 日志里最后一次 spray 的 `slab_base` ⇒ 同页＝刚造那页有问题（证人能拦）；
  不同页＝**锁来自被改写的 stamp**（证人拦不到）。
- 已否定的旋钮：`MCAST_TRIPLE_OFF=0x18`、`MCAST_STAMP=upstream`、`W1_UPSTREAM_SHAPE=0`（那次被 `+0x4b8` 竞态污染，
  **可干净重测**）；**`MCAST_SHAPE=b` 设计上违反生存条件 ⇒ 不要跑**。
- **W2 判据已换**：`g_last_write_routed` **既非充分也非必要**（只是 consumer `sched_setattr` 返回 0），
  **不能**宣布"both stores on the target"。W2 的独立证人＝beacon 的 **`lead_uid==0`**（gl186 起 OR 并入，绝不用于否决）。
- 偏移：`TASK_CRED_OFF=0x798` 已证；`TASK_SECCOMP_OFF=0x860` **未验证**（另 0x8E8/0x9C8/0x900 三候选）。
- 一次"武装"必须在点火瞬间消费掉（`BootReceiver` 做事前 `setArmed(false)`；止血 `--ez disarm true`；
  `done_this_boot` 按 `boot_id` 失效）。**锁屏点亮**：FSI 在 Wear OS 不生效 ⇒ 用
  `FULL_WAKE_LOCK|ACQUIRE_CAUSES_WAKEUP`（`ScreenWake.kt`，60 s 有界）；Android 不允许事后改频道 importance。
  **读 panic 前 payload 输出**：`--ez dumplog true` + `logcat -s GhostLock:V | grep 'PL|'`。
- `--dry-run` 只覆盖 app 侧链路；`run-as` 在 BFU 读不到 app 私有目录；app 侧 `su` 被标 `shell_data_file`（`error=13`）。

## ★★★★ Magisk 运行时：从"用户已安装的 APK"组装
- 取 root 后**从用户自装的 Magisk APK 取文件组装 `/data/adb/magisk`**，**不改 APK**（签名件）。工具
  `work/tools/magisk_from_app.sh` ↔ 资产 `assets/ghostlock/from_app.sh`（**改完两边同步**）。
- **三变体命名不同**：官方/Alpha `libmagisk.so→magisk`；**Lite（25.x）只有 `libmagisk32.so→magisk32`** ⇒ 清单从 APK
  **动态枚举**、ABI 不能写死、运行时名要解析（写 `$MAGISKBIN/.ghostlock_bin`）。`env_check`＝
  `busybox magiskpolicy util_functions.sh` + 一个可执行 magisk*。
- **接线**：`do_handoff()` 解析二进制**第一顺位 `"$HOME_DIR/magisk"`** ⇒ 把 shim 放那里（payload 以 **uid 0、
  permissive** 执行它 ⇒ 其 `load_policy` 后、`enforce=1` 前是 `magiskpolicy --magisk --live` 唯一生效窗口）。
- **防变砖**：动 boot 分区者**全经 libsu 常驻 root shell**（`FlashViewModel.kt`→`MagiskInstaller.kt`）
  ⇒ ❌ execve hook、❌ 删脚本都无效。✅ 硬闸门 `blockdev --setro boot/init_boot/vbmeta/dtbo`。
- `build_runner.sh` 的 **PROVEN 已过期且危险**：判据 `strings <bin>|grep -c GHOSTLOCK_INIT_PARITY`（Gradle 会 strip `.so`）。
- ★ app 侧 **`jailbroken` 不可信**：`= (stage=="ready")`，而 `from_app.sh` 只做文件装配时**也会无条件写 `ready`**；
  真正的端到端检查 `runAsRoot()` 存在但**没接进去**。

## ★★★ 工作区结构 / 设备事实
- **唯一 app = `work/GhostLockApp/`**（`io.github.ghostlock.dace`，冻结）。`work/wear/`（09-30 前身）归档在
  `work/ARCHIVE/wear-glwear-2026-09-30/`（**持有 owner/W3 机制的一手说明，别删**）。`work/Magica/`＝第三方 vendored
  参考，**不是**我们的 app。`work/tools/ghostlock-app/`＝payload 源码树。`work/devref/`＝上游 C++ 参考实现
  （三条路由 + `route_policy.hpp`）；`work/ref-perongh/`＝本 payload 血统；`work/port-deviations.md`＝**偏离台账**。
- 用户空间**只 32 位**、无 `linker64`；`verifiedbootstate=green`、非 A/B ⇒ **打补丁 boot.img 破坏 AVB**。
  用户已自装 `com.topjohnwu.magisk`（只 app，无 su/magiskd）。enforcing 下 socket 只在 permissive 有效。

## ★★★ 取证 / 上游 / 构建
- **panic 取证不需 root**：shell 属 `log` 组 ⇒ `/sys/fs/pstore/{console-ramoops-0,dmesg-ramoops-0}`（后者含**完整
  寄存器 + Call trace**）按完整路径 cat 可读；`ro.boot.bootreason` 判 panic；**panic 清空 logcat（RAM）** ⇒ 用户态现场
  只能靠落盘。**grep 否定不能当证据**。★ pstore 里**可能有多个 oops**（含无关驱动线程）⇒ 取 crash_site 必须取
  **payload 自己的 oops 块**里的 `pc :`。
- **蓝牙坏**（`avc: denied … bt_config.conf unlabeled:s0`）：permissive 窗口里 `cmd bluetooth_manager enable` 自愈；
  **判决必须看 enforcing**。
- **上游** `origin/main`（10-03 = `7114dca`）：profile 驱动（`docs/kernel_profiles/`），三条路由
  （`TcpZerocopy`/`SelectStack`/`MulticastWaiter`）+ `fallback_route()`；**我们只抄 mcast 一条**，且
  `multicast_route_selected()` 是 stub ⇒ **没有 fallback**。`handoff()`：settle→`'G'`→enforce 轮询 200×100ms→
  `load_policy` 兜底；**恢复 enforcing 的责任方是 KernelSU 模块**。★ mcast 载体＝`setsockopt(fd, IPPROTO_IP,
  MCAST_BLOCK_SOURCE, stamp, 264)`，stamp 落在**死掉的 `futex_wait_requeue_pi` 内核栈帧**上（`waiter = stamp+96`）；
  上游协议＝**装 stamp → 放 consumer → 收 consumer → 等 inflight=0**（我们以前少了两步）。
- **构建**：arm64 静态 ELF，NDK 28.2 + `-O2 -flto … -static`（照抄 `work/build_runner.sh`）。
- **改 manifest 后必做两步**：`grep -n -- "--" AndroidManifest.xml | grep -v "<!--" | grep -v -- "-->"`（XML 注释禁用连续
  双连字符，已踩三次）+ python `ET.parse`。

## ★★★★★ W3 写原语（**已被下一节取代**，只留指针）
- 形状数学、两条臂、gl182 的制度性结论全部并入下面「双节点定案」一节；
- 门级结论：**零写必须用 leaf 臂（right=0，无附带重连）**；W3 = 先零写 flags 再零写 +0x860。

## ★★★★★ 双节点定案 + consumer 窗口 + init_cred 污染（round116，2026-10-04）
- **waiter 里有两个 rb_node，都携带写**（BTF：tree_entry@0x00、pi_tree_entry@0x18、task@0x30、lock@0x38）：
  - `tree_entry`（fops.c stamp 三重，默认 shape A = `{pc=target-8, right=value, left=0}`）→ site1
    （`lock->waiters`，需 `waiter==top_waiter`）→ ARM-LEFT：主写 `*(target)=value`，**附带 +0x140
    `*(value)=pc`**；
  - `pi_tree_entry`（util.c，`[upstream shape]` = `{pc=value, right=0, left=target}`）→ site2/3
    （`task->pi_waiters`）→ ARM-RIGHT：主写 `*(target)=value`，**附带把 `target` 写进 `init_cred+8/+0x10`**。
  - 实测归因：**W2 生效的是 pi_tree 臂**（附带落 init_cred+8 ⇒ "uid=0 gid=垃圾"），tree_entry 臂未 fire。
- **consumer 等待窗必须是 100M spins（≈200 ms）**——上游常量；2M（≈4-5 ms）让每路由新建的 consumer
  来不及被调度 ⇒ `calls=0 step=55` 失败族（曾 18/18）。gl188 改后全绿、doors_open 回归。
- **W2 的附带写污染全局 init_cred**；上游有 `w2_fast_repair`（零写 `data_alias(init_cred)+8`）。
  gl189 起我们有 **W2b repair**（`do_one_write(init_cred_alias+8, leaf=1)`；leaf 臂 right=0 ⇒
  ARM-LEFT 跳过 +0x140 ⇒ 自身无附带；W2 未落地时无害）。**上游用 `WriteMode::Zero` ⇒ "写 0"经 leaf 臂可行**。
- **+0x1b0 = 链上追到 `waiter->lock == NULL`**（`ldar w8,[x27]`，`x27=*(x28+0x38)`）＝同一 owner
  第二次走查的陈旧 PI 链接。**init_task 单走守卫**（util.c `g_init_task_walked`）已加：pre-W1 的
  init_task 兜底只许走一次，再犯拒绝 ⇒ panic 变干净失败。
- **新火线**：① child 的 perf 自泄漏随 boot 系统性偏掉（一致票投内核镜像别名，sanity check 正确拒指
  ⇒ W2 没跑）；② reclaim 随 boot 有 12/12 全 miss（D1 必要性实验可做了）；③ `+0x1b0` 的非 init_task
  变体（W1 spray 阶段即崩）。

## ★★★ 长等待期的状态提示（用户要求）
- **PC 侧 `work/alerts.sh`**（`play|wait`）：start=`Windows Proximity Connection.wav`、success=`Windows Proximity
  Notification.wav`、fail=`chord.wav`；播 `ffplay -nodisp -autoexit`；`ALERT_MUTE=1` 静音。`bench.sh` 用
  `alerts.sh wait 330` 取代固定 `sleep`（有判据即提前收工）。★ 判据串必须与 payload 同步（曾因改名导致**成功音永不触发**）；
  **别信陈旧的 `ro.boot.bootreason`**（DIRECT 不重启 ⇒ 继承上一轮的 `kernel_panic` ⇒ 误判 FAIL 并打断正在跑的点火）；
  watcher 每次 adb 调用要**加超时**。
- **手表侧 `Cues.kt`**（`VIBRATE`）：start 在 `BootReceiver`，终态在 `ExploitService`；**panic 无法自报** ⇒ 失败提示放
  **下一次开机**的 BootReceiver（先读 `Jailbreak.stage` 再清理）。
- ★ `adb wait-for-device` **会永久阻塞**（21:35 手表掉线 ⇒ 静默卡 15 分 49 秒）⇒ 一律**有界等待**。
- ★ 核对 APK 内 manifest 权限要用 `strings -el`（AXML 是 UTF-16LE；普通 `strings` 是假阴性）。

## ★★★ 界面 / 运行可见性
- **BFU 下后台 Activity 起不来** ⇒ 老流程"arm→重启→无界面服务"**屏幕必然空的**。已加 **`RunActivity`**
  （BFU 可见、就地显示 payload 实时日志），`bench.sh` 的 DIRECT 触发改指向它。
- **契约**：`work/UI-CONTRACT.md`（本体 `JailbreakUi.kt`）。界面只依赖 `JailbreakState.state`
  （`StateFlow<JailbreakUiState>`）与 `JailbreakActions`（`runNow/armAndReboot/disarm/stopEverything/openMagisk`）。
  三条硬约束：RunActivity 的 manifest 属性别删；不要自己起 payload；**别改 adb extra 名与类名**
  （`/.RunActivity --ez autorun true`、`/.MainActivity --ez selfcheck|dumplog|arm true`）。**布局由用户负责**。

## ★★★ harness 判据纪律（本会话被"坏判据"坑三次）
- **不要固定 sleep 采集**：`sleep 8` 取一次 `dumplog` 会把走到 W3 的好运行打成 `w1=0 doors=0`（真实 `1/1`、159 s）。
  现为最多 5 次重试、每次 15 s、取最大一份。
- **`crash_site` 取 payload 自己 oops 块里的 `pc :`**（不是文件里第一个 chain 串，也不是 `lr :`）。
- **`trigger` 列**（`direct`/`reboot`）必须分开统计——两种不是同一个测量（direct 会继承上一轮状态）。
- **W3 列**接受 `child seccomp fully bypassed` **或** beacon 的 `seccomp=0`（后者现指 leader）。
- **`doors open`** 出厂配方下由**子进程主线程**打印 ⇒ 只是"leader 被 root"的**弱证据**，**不是** pair 关闭或 W3 成功的证据。
- ★ 改任何判据前先想"**这个判据在 app 域/BFU 下还能拿到吗**"——判据坏了比 exploit 坏了更难发现。
