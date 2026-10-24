# security-audit — 长期事实

**目标**：TicWatch Pro 5（Mobvoi `dace`/SW5100，BL 锁定），纯 app 域一键取得会话级 Magisk
（`su -c id` = `u:r:magisk:s0`）。不用 Shizuku、不把 shell 权限转交 app。
验收 = 干净重启 ×3 连发，**数局数**（1 负继续，2 负停手回滚，不许开第三发）。

## 判据纪律

- 本区自写文档不可靠。判据只有：上游 `YuKongA/ghostlock-app` 源码、设备实测。
- **不承认偶然失败**（上游 ~95% 成功率 ⇒ 每次失败都要指到"哪里不对"）。不用"N 发出率"代替根因。
- W1=写 `selinux_state.enforcing`（判据 `/sys/fs/selinux/enforce` 翻 0）；
  W2=写 `task->cred`/`real_cred`（判据 **cred pair 闭合**，不是 route 信号）；W3=seccomp，永不删。
- `route won` / `clean=1/1` / `success=1` **都不等于写落地**。rn-up1 三者齐全仍 `Write 1 failed`。
- 最终判据：`magiskd` 在 `u:r:magisk:s0` + 裸 `su -c id` 同域。
- 会话 root 必须在 permissive 窗口内建立（root 子进程标签 `u:r:kernel:s0`，enforce 恢复后 exec 被拒）。
- 禁止推理（连犯）：「寄存器 X == 日志 Y ⇒ 内核读到我们的 stamp」；「route success ⇒ 写应落地」。
- **vmlinux 里定位函数用 `llvm-nm -n` 定界符号，不要用字节序列搜索**（`atomic_inc_not_zero`
  的 20 字节序列出现 588 次）。该区域符号边界会失效，objdump 的函数归属不可信
  （曾把 `rt_mutex_adjust_pi` 标成 `kvm_get_kvm`）。
- **触发前只清一次 logcat**，之后只append 式抓取；反复 force-stop + `logcat -c` 会冲掉证据
  （2026-10-21 因此丢了两次现场）。

## app 域操作纪律（2026-10-21 立规）

- **一切测试必须在 app 域内完成**，行为由我们自己的应用进程发起。
  禁止 `adb shell` 直接下发/执行 payload（含 shizuku、脚本、广播、content provider、
  以 shell 上下文起服务）。唯一允许：本地构建 APK → `adb install` → `adb` 触发
  → 只通过 app 自身日志观察。
- 触发参数以 `RunActivity.kt:112-133` 为准：`--ez autorun true` --es route app` `--ez dryrun false`。
  **漏 `autorun` 会静默 return 且不打任何日志**（`RunActivity` 自己不打log）。
- **`adb shell pm clear` 会把 `use_upstream` pref 洗成默认 false** ⇒ 之后跑的是旧 payload
  `libghostlock64.so`（`cpu pair: main=3 consumer=0` + `[settle]` 扫 meminfo min 90s/cap 180s），
  不是上游 `libglup64.so`。clear 之后必须先用
  `am start .MainActivity --ez use_upstream true` 设回来（app 会打 `use_upstream -> true`）。
- 判别跑的是哪个二进制：`resolved profile loaded` 只在 `libglup64.so`；
  `cpu pair`/`build config`/`p0 profile` 两个都有，不能用来判别。
- **已知阻塞（未解决）**：`RunActivity` 声明 `directBootAware="true"`，`am start` 不会为它
  启动进程，系统回落到 `BootReceiver` 的 broadcast 队列，而其 AFU 门禁
  （`if (action == LOCKED_BOOT_COMPLETED || !isUserUnlocked) return`）直接 return
  ⇒ `ExploitService` 无人拉起。**这是入口契约缺陷，必须改代码，换命令无解。**

## dace app 域阻塞点（2026-10-21）

四发 app 域实测（dace.bin profile）：rn-up1 `clean=1/1` → `Write 1 failed`；
rn-u1b `prepare_kernel_page` 4 次 retry 全失败、未进 route；rn-u2 / rn-up2 日志止于 `heap spray done`。

- `w1_attempts` 对 multicast 强制 = 1（`cve_2026_43499_backend.cpp:395`，注释
  "a non-resident multicast write cannot safely retry a missed W1"）⇒ W1 一炮定生死。
- dace 只能走 multicast（pselect 的 fd_set 窗口比 waiter 高 0xE8，已逐帧否掉）⇒ 两约束叠加卡住 app 域。
- u2/up2 死在 `heap spray done` 之后、`race.start_threads()` 之前。
- 已排除：CPU 掩码（app 与 shell 域 `Cpus_allowed_list` 均 0-3）；dace 4 核同频无大核
  （cpu0/cpu3 max 均 1708800 kHz）⇒ `main=3/consumer=0` 无拓扑收益，且与唯一到达 route 的 rn-up1 相反。
- `CMP_REQUEUE_PI errno=35`（EDEADLK）是**必需路径**不是故障：正是这次被中止的 proxy-lock 回滚
  把 rt_waiter 悬垂在 waiter 内核栈上（= CVE 本体）。
- `check_selinux_off()` 是真实 W1 验证器（W1 后 MAC 拒绝消失、文件重新可读）——
  「app 域 W1 verify 永久盲」是错的，已作废。
- **multicast route 完全不用 `request->target`**（`do_kernel5_fake_lock_route()` 里 `(void)request;`），
  stamp 只写 `fake_task` / `fake_lock` 两个指针 ⇒ W1 落地只能来自 PI walk 消费 fake waiter 的过程。

## app 域成功铁证（另一台设备）

`work/PHONE-upstream-reference-2026-10-13.log` = 上游原生 `libglup64.so` +
`attr=u:r:untrusted_app:s0` + 全链通（W1 第4次尝试 → `child is root!` → `KernelSU ready` → exit 0）。
⇒ 「上游原生跑不通 app 域」是错的；交付形态 = app 里驱动上游 native binary。
dace 上真成功样本（base1/base2/rev3）全是 shell 域；app 域最好 = `doors open`，`magisk:s0` 计数 0。

## 核心机制

- **一次 PI walk 是破坏性的**（`rt_mutex_dequeue/enqueue` 就地改写 `rb_node`/`rb_leftmost`，
  erase 消费条目）⇒ 一把锁只能被 walk 一次。对已消费锁再 walk ⇒ 内核在损坏的 rt_mutex 树上死循环
  （= 2026-10-21 16:16 soft lockup 1866 s，设备 31 分钟不可用）。
- **rn-u3（2026-10-21 22:20）= `rt_mutex_adjust_pi + 0x138`**：
  `atomic_inc_not_zero(x19 + 0x38)` 的 `stxr` 打到**只读页**，`x19` = `task_struct *`（推断）。
  `task = 0xffffffeaeb9090d8` 落在 vmalloc 区，而 fake task 在 direct map ⇒
  **被 PI walk 消费的 task 不是我们 stamp 的那个。**
  正面意义：`pi_lock` 的 `casa` 已成功 ⇒ **第一次拿到「PI boost walk 真的跑了」的证据**
  （此前 rn-u2 / rn-up2 止于 `heap spray done`，从未进 route）。
- `+0x1b0` 崩溃 = `waiter->lock == NULL` 空指针（pstore `Code:` 与 `adjchain.txt` 逐字节对齐）：
  x19=task、x25=我们的 fake_lock、x28=`task->pi_blocked_on`=盖在内核栈上的 fake waiter。
  清零窗口：`+0x0fc` 读到 fake_lock → `+0x1a0` 重读得 0，其间 IRQs 关且持 `task->pi_lock`
  ⇒ 只能是盖章线程本人被 tick 抢占/深调用改写 ⇒ **MCAST_RESTAMP 修不了**。
- vmlinux 几何：`greqs = S-0x358`、`rt_waiter = S-0x2f8`、`waiter_off = 0x60`、`optlen` 严格 264。
  `getuid()` 读 `task->cred->uid`（`ldr x8,[x8,#0x798]`）。被 walk 的 waiter 不在 264 字节 stamp 窗口内。

## 构建与 profile 纪律

- **必须用 NDK 27.0.12077973**（28.x 产物小 82 KB、函数尺寸全不同）。复现前先读 `work/build_gl.log` 的 `-- CC:` 行。
- 判据 = 行为指纹 + **逐函数尺寸**，不能是 sha256（`gl_logcat` 被内联 ⇒ 指纹同而二进制不同）。回滚后必须核尺寸闸门。
- `GL226-PROVENANCE/` 一律只读；`work/build_payload.sh` 是唯一构建入口；断言含 `*` 的行必须 `grep -qF`。
- 补丁 0006/0007/0008 全部停用（0006 = `gl_logcat()` 直写 `/dev/socket/logdw`，热路径热路径；0007 = 用户态读内核地址必 SIGSEGV；0008 = slot1 拒绝紧邻锁）。**更宽/更强的守卫不等于更安全。**
- **profile 二进制是派生产物**：`dace.bin` 由上游 exporter 生成
  （`cd work/upstream/repo && JAVA_HOME=<jdk21> ./gradlew :profile-core:exportKernelProfiles`），
  对当前 `.conf` 逐字节复现历史版 ⇒ 调参只能改 `.conf` 再导出。**手改二进制字节 = 未验证改动。**
- execution 默认值来自 `execution-tuning.conf`（`cpus.main=0/consumer=1`、`prepare_max_attempts=4`、
  `w1_attempts=15`）。**没有** multicast 专用 conf。
- dace 侧上游修正：`MM_ORDER=2`（slabinfo 实测 mm_struct 16 objs/4 pages = 16 KB）；
  `PAGE_SIZE` 与 Bionic 宏冲突要 `#undef`；`pin_to_core()` 按 affinity 允许集钳位且不 abort。
- `threads.cpp` 已修：route prologue 等待加 deadline（2× race_route_done_timeout_ms），不再无 deadline 全速自旋
  （2026-10-21 16:16 CPU0 100% 死机成因）。
- `hot.sh` 的 `runner_env` 只有第一个键生效（`raw.substringBefore('#')`）⇒ 关键旋钮写进 `config.h` 编译进 payload。
- 不要用 adb shell 直跑 payload；push 要 `MSYS_NO_PATHCONV=1`；hot.sh 前台单轮跑，不后台。

## 设备事实 / 红线

- dace 内核 arm64、用户空间 32 位；payload 是 64 位静态 ELF。**别拿设备属性论证这些事实。**
- `panic_on_oops=1`、`kptr_restrict=2`、`/proc/config.gz` 可读；内核 `5.15.144-...`，`task_real_cred=0x790`/`task_cred=0x798`。
- app 域 vs shell 域对本漏洞的唯一差异是 seccomp。
- **屏幕非活跃时绝不许常亮**（不 `svc power stayon true`、不调大 timeout、不点屏绕）；
  CPU 掩码收缩只能在 payload 进程内修（`wake_parked_cores()` 250 ms 突发）。
- 卡在开机第二屏与 exploit 无关（PAL 音频 HAL `loadHwModule() error -19`），`adb reboot` 约 40 s 恢复。
- 记录 pstore 前必须核时间戳（可能是上一发残留现场）。
- 不得破坏硬件：不往 `/data` `/cache` 外写、不改 bootloader/内核、SELinux 标签坏了立刻修。

## 单一二进制铁律（2026-10-22 立规，Steve 连批三次）

**shell 域与 app 域的唯一差别是 seccomp。因此只能有一个 runner，只有 app 域走 W3。**

- 禁止按域切换二进制（曾经的 `use_upstream` + `libglup64.so` 就是这条的反面教材）：
  它让 app 域与 shell 域的结果**无法比较**，且把我已验证过的 shell 成功路径
  悄悄换成了 `libglup64.so`——该二进制在 dace 上从未成功过一次。
- "shell 域以前能成功、现在死在 W1" 的真相：**不是逻辑被改坏，是二进制被换掉。**
  判据：成功样本 base1/base2/rev3 的指纹是
  `[*] cpu pair: main=0 consumer=N` + `[*] [settle] ... cpu-kwork-ji/s` +
  `startup context ... attr=u:r:shell:s0 Seccomp=0`，且**没有** `resolved profile loaded`。
  `resolved profile loaded` 只属于 `libglup64.so`。
- 已在 2026-10-22 删除：`libglup64.so`（两个 ABI）、`assets/ghostlock/glk1/dace.bin`、
  `Jailbreak.UPSTREAM_RUNNER/useUpstream/ensureUpstreamProfile`、
  `MainActivity` 的 `--ez use_upstream`、`ExploitService` 的上游分支与状态轮询分支。
- 域差异若要处理，只能在 payload 内部按 `Seccomp==0` 跳过 W3，不得在 APK 层分叉。

### ★ shizuku 域唯一验证到 magisk 的二进制 = gl268（PATCHES 0001–0014，**无 0015**）（2026-10-24）

- 证据：s6/s7（提交 `58d8bbe`，series 2-0，`su -c id`=`u:r:magisk:s0`）跑的就是它；
  `git ls-tree 58d8bbe:work/PATCHES/` 只有 0001–0014；10-23 12:25→16:47 无新构建；
  用该提交的 PATCHES + 只读基线重建 ⇒ 与 `gl268` **逐字节相同**
  （sha256 `cc06729bc47f195a`，2487392 B）。复跑（res287）全套判据再次满足：
  `HIT` → `routed=1 (verified=1)` → `creds normalised uid=0` → `su -c id`=`u:r:magisk:s0` → `magiskd=2`。
- **0015 之后的所有补丁（0016–0025）从未在 shizuku 域验证过。**
  动共享配方/二进制前，先跑一发 shizuku 当闸门；app 域的实验只准用 env/域内开关。
- **`second shot` 的 witness HIT/MISS 是 reclaim 抽签，不是回归**：
  同二进制同配方，res286 五发全 MISS（slab/buddy），res287 第一发就 HIT。
  判据：HIT 的页 `flags=0x8000 slab=0 buddy=0`（被 frag 占住）；
  MISS = `slab=1`(0x8080) 或 `buddy=1`(0x0400)。一次 5/5 MISS **不许**改二进制/配方。
- 顺带推翻旧结论：gl268 这条路上 W1 落 `target=…f8` 后 `dmg_sig=0`、标签全对
  ⇒ "mcast W1 必清零 `initialized`（概率 1）"（da59bd4）在此路径上不成立，待单独核。

## 原则 0：取得任何进展必须在本地 git commit（2026-10-23 Steve 再次指出）

每取得一次实质进展（新判据 / 新补丁 / 新的设备读数 / 新工具），**立刻**
`git -C <workspace> add -A && git commit`。不要攒到最后，也不要用"还没收敛"当借口。
判据：`git log --oneline -1` 的时间戳必须晚于最近一次设备开火或补丁生成。

## 故障判据与取证介质（2026-10-23 定型，跨分支复用）

- **`selinux_state` 布局（设备自身 vmlinux 反汇编，不许再猜）**：
  `enforcing`@0x0、`checkreqprot`@0x1、`initialized`@0x2（**按 bit0 判**）。
  地址 `0xffffffc00ad240f8`（KIMAGE_TEXT_BASE + 0x02D240F8）。
- **permissive 不是故障**：出厂即 permissive 的机器一切正常；本机 s6/s7 也在 `enforce=0`
  下拿到 `u:r:magisk:s0`（需 sid↔context + transition 全通）。permissive 下 AVC 用**数字 sid**
  工作（`ssid=1188 … permissive=1`），坏的是**转换**。判据只有 `initialized` bit0。
- **`initialized=0` 的签名**：`pid2(kthreadd)→"kernel"` 成功、其余全 `EINVAL`；
  dmesg 里 `security_sid_to_context_core: called before initial load_policy on unknown SID N`。
  后果链：property_service 的 `getpidcon()` 失败 ⇒ 属性写统一打回 ⇒ system_server FATAL ⇒
  zygote 按设计退出 ⇒ init 写不进 `init.svc.*`/`sys.powerctl` ⇒ **reboot 变空操作**；
  新 inode 无 security xattr（`ls -Z` = `?`，持久级损坏）。
- **`checkreqprot` 是 W1 落地值的用户态见证字节**（偏移 1，无需 root、不建 inode）：
  W1 的 child-node 值字节1 恒奇 ⇒ 落地后应读 1；读 0 说明落地值不是它或被谁清过。
  **W1 之后 100 ms 内读它**，0 就停手，别再往下 W2/W3。
- **闸门的真实缺陷**：偶数页闸门验的是"准备出来的页面"，store 是 PI walk 走到的节点执行的；
  两者不一致时闸门全绿、内存照样偶数。缺的是**落地值校验**。
- **pstore 一律 `cat /sys/fs/pstore/dmesg-ramoops-N`，不要先 `ls`**（目录读被拒不代表文件读不到）。
- **dmesg / logcat 都是环形缓冲，按分钟回绕**（本次 183 条被冲成 47 条）。
  取证必须 `adb logcat -v time > PC` 与 `adb shell dmesg -w >> PC` **并行流式**，
  事后 `-d` 抓基本取不到故障窗口。
- **不许 SIGTERM 驱动进程**（它同时是 logcat 搬运工和 restore agent 的宿主）。

## ★ W1 的落地值是 `target-8`，不是 `base+0x100`（2026-10-23，字节算术结案）

- mcast 臂落到 `*(target)` 的是节点的 `__rb_parent_color` = **`target - 8`**。
  闸门（`prepare_good_kernel_page` 的 byte2 奇偶）验的是 pselect 臂的 `fake_right`，
  **两者不是同一个数** ⇒ 闸门对 mcast 完全无效（日志里它按规矩拒了 8 个偶数页，
  放行的三页 byte2=0x73/0x9b/0x93 全奇，但落地的根本不是那个值）。
- `selinux_state = ffffff8002d240f8` ⇒ 落地字 `ffffff8002d240f0` ⇒ 字节 `f0 40 d2 02 80 ff ff ff`
  ⇒ enforcing(bit0 of f0)=0、checkreqprot(40)=0、**initialized(d2)=0（d2 恒偶数）**、policycap 垃圾。
  **三个可读字节全中**。⇒ 只要 W1 走 mcast，`initialized` **每次都被清零，概率 100%**。
- 现场指纹：`/proc/2/attr/current` → `kernel` 成功，`/proc/1|1042|self` → `EINVAL`；
  dmesg `security_sid_to_context_core: called before initial load_policy on unknown SID N`。
- 后果链：property_service 的 `getpidcon()` 拿不到调用方域 ⇒ **所有属性写入统一拒绝**
  （不是"拒绝"，是问不出是谁）⇒ system_server 亮度属性写失败 → FATAL → SIGKILL → zygote 按设计退出
  → init 写不进 `init.svc.*`/`sys.powerctl` ⇒ **adb reboot 变空操作，只能长按电源键**。
- 唯一修复：`restore_selinux_through_root()` 脚本里的 **`load_policy`**（在链的最后）。
  跑得到 root 的发次被它修回（s6/s7）；跑不到的，必须在几十秒内 reboot（reboot 此时还有效）。
- 保留性破坏：污染窗口内新建的 inode **落盘无 xattr**，重启后 enforcing 下连 `ls -Z`/`unlink`
  都被拒（实测 `/data/local/tmp/z1`）⇒ 必须用 root 跑一次 `restorecon -R`。
- **判据（实测有健康基线）**：`cat /proc/self/attr/current`（好=`u:r:shell:s0`，坏=`Invalid argument`）、
  `setprop debug.xxx 1`（好=rc0，坏=rc1）。**`service.adb.tcp.port`/`persist.*`/`ctl.start`
  健康态也失败，不能当判据**；`checkreqprot` 前后都是 0，也不能当判据。

## 手机（RMX6688）日志 = 上游形状基线（2026-10-23 重读，PHONE-upstream-reference-2026-10-13.log）

- `attr=u:r:untrusted_app:s0` + `Seccomp=2`，**`perf task: … (66/256 votes)` 成功** ⇒ app 域不需要 shizuku。
- `main=pselect`；W1 attempt 4/8 才 permissive；W2 attempt 1/10 → `child uid = 0` / `child is root!`。
- **`W2b` 出现 0 次，`init_cred` 只出现 1 次（地址）** ⇒ collateral/第二跳/W2b 全是本 fork 的 mcast 产物。
- W3 两笔 `TIF_SECCOMP` 与 `seccomp mode` 均 leaf=1 且都落 ⇒ "只能 MODE_ONLY" 同样是 mcast 产物。
- 手表与手机的三处差异：pselect vs mcast；app 域 perf 可用 vs 被拒(SELinux perf_event + seccomp)；
  W2 一次中 vs 需第二跳+W2b。
