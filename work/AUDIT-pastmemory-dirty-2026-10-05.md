# 审计：脏记忆 + 上游对照（2026-10-05）

> 对象：`.workbuddy/memory/pastmemory-dirty/`（464 KB，2026-09-25 → 10-04）。
> 目的：说清**哪些沉淀是会毁设备的**、**哪些是把上一轮带进沟里的**，以及**与上游的结构差距**。
> 全部结论都以仓库内文件为证；没有改任何代码。

---

## 1. 上游 vs 我们：不是"移植"，是"另写 + 换运行域"

| | 上游 `YuKongA/ghostlock-app` | 我们 |
|---|---|---|
| 形态 | **C++ 分层**：`core/{attack,kernel,memory,profile,race,route,session,support,tests}`；`main.cpp` 仅 **128 行** | **C 单体**：`core/main.c` **5,910 行** + `fops.c`/`util.c`/`target.h` |
| 规模 | 12,562 行 C/C++ | 13,361 行 C（**体量相当，分层没了**） |
| 偏移 | **profile 驱动**：`docs/kernel_profiles/`（PROFILE_SCHEMA）+ `app/assets/kernel_profiles/` **64 个 .conf**；**dace 不在其中** | 编译期 `target.h` / `kernels/offsets.h` |
| 路由 | **三条**（TcpZerocopy / SelectStack / MulticastWaiter）+ `fallback_route()` | **只有 mcast**；`multicast_route_selected()` 是 stub ⇒ **无 fallback** |
| 运行域 | app + **Shizuku**（`app/shizuku/ShizukuExploitRunner.kt`、`GhostlockUserService.kt`）⇒ payload 以 **shell uid** 跑 | 无 Shizuku，payload 以 **untrusted_app** 跑 |
| app 模块 | `com.ghostlock.app`；含 `data/ota/`（`HttpRangeReader`/`OtaPayloadExtractor`/`PayloadBinUtils`/`XzDecoder`）**自己下 OTA 抽 payload**；`domain/usecase/OffsetMatching.kt` | `io.github.ghostlock.dace`（WearOS）；无 OTA、无偏移匹配 |
| handoff | `session/handoff_probe.cpp`、`session/root_child_frontend.cpp`、`attack/ops.cpp`（KernelSU late-load） | 自写 `Magica`（`setresuid`）+ `from_app.sh`（Magisk 运行时装配） |

### ★ 一句根因

**上游把 payload 放在 `shell` 域跑；我们把 payload 放进了 `untrusted_app` 域。**
上一轮最贵的一批问题，全都是这个差别的副产物，与 exploit 本体无关：

- **app 域 seccomp**：`Seccomp=2`、`CapEff=0`，只有 `setresuid` 放行 ⇒ 才需要 W3；
- **幽灵进程限制器（A12+）**：>32 无 binder 子进程 ⇒ AMS 整组 trim / `rc=-2009`，而解药
  `WRITE_SECURE_SETTINGS` **只能 adb 授** ⇒ 直接把"只装 PoC + Magisk"这条路堵死；
- **`/proc/kpageflags` 要 `CAP_SYS_ADMIN`** ⇒ 页归属证人只能由已 root 的 leader fork worker；
- **`setsockopt` 需要 `INTERNET`** 权限，否则 `EPERM(errno=1)` 静默不路由；
- **BFU 下后台 Activity / FSI 起不来** ⇒ 才有 `RunActivity`/`ScreenWake` 那一堆适配。

⇒ 结论：**先决定"payload 在哪个域跑"，再谈调参。** 上游用 Shizuku 是有原因的。

---

## 2. 脏记忆里**会毁设备**的两条（必须处理）

### 2.1 `restorecon -R … /persist` —— **每轮成功都在写 `/persist`**

- 记忆把它写成"操作铁律"（`MEMORY.md:32-33`、`2026-10-02.md:450`），
  且**当前 payload 仍在执行**：`tools/ghostlock-app/src/core/main.c:1553` 与 `:3835`。
- 它自我辩护的理由是"蓝牙 `bt_config.conf` 变 unlabeled"——但该文件在 **`/data/misc/bluetooth`**，
  **不需要** `/persist`。给 `/persist` 做 relabel 属于**顺手指带**。
- `/persist` 在 Qualcomm 机型上放传感器/WiFi/BT 校准与 `persist.*` 属性 ⇒ **不可逆的状态改变**。
- **建议**：从两处 `restorecon` 列表里去掉 `/persist`（改为只 `/data/local/tmp /data/misc /data/system`）。
  **未擅自改，等 Steve 定夺。**

### 2.2 把 `blockdev --setro boot/init_boot/vbmeta/dtbo` 当"硬闸门"

- 记忆原文称它"内核级、与版本/UI 无关、`dd`/`magiskboot flash` 一起挡"（`MEMORY.md:102-103`）。
- 事实：**它只是把块设备节点置只读**，保留 root 即可 `blockdev --setrw` 解掉 ⇒ **软闸门**。
- 更早的树里存在 `ui/flash/FlashViewModel.kt → core/tasks/MagiskInstaller.kt`
  （`patchBoot()/flashBoot()/restore()/uninstall()`，全经 libsu 常驻 root shell）——**真能写 boot**。
- 按 Steve 2026-10-05 的纪律：**BL 锁定时改除 `/cache` `/data` 外任何分区 ⇒ 永久变砖**。
  ⇒ 真正的闸门不是 `setro`，而是**代码里不存在那条路径**。（当前 `GhostLockApp` 已不含那两个文件，
  但 `assets/magisk/…` 里仍带 `boot_patch.sh`/`magiskboot`，需要确认无人会去调。）

---

## 3. 把上一轮带进沟里的：**观测系统比被观测系统更复杂**

### 3.1 四条主判据，记忆**自己**都标注为不可信，却仍在用来决策

| 判据 | 记忆原文 |
|---|---|
| `g_last_write_routed` | "**既非充分也非必要**"（只是 consumer `sched_setattr` 返回 0） |
| `doors open` | "只是 leader 被 root 的**弱证据**，**不是** W3 成功的证据" |
| `jailbroken` | "app 侧 **不可信**"（`= (stage=="ready")`，文件装配完就写 ready） |
| `ro.boot.bootreason` | "**别信陈旧的**"（DIRECT 不重启 ⇒ 继承上一轮 `kernel_panic`） |

⇒ 判据不可信 ⇒ **"成功"不是真成功，"失败"不是真失败** ⇒ 无法收敛。

### 3.2 在单发结果上叠加守卫 ⇒ 把概率失败变成确定失败

记忆自己把它命名为"**本项目一类主要 bug**"（★"过度检查"），却又亲手加了：
`init_task 单走守卫`（W1 重试 12/12 全拒）、管道式 leaf 探测（W3 **每次**确定性放弃）、
泄漏"两次必须一致"。**知道类别 ≠ 不再犯。**

### 3.3 观测通道的洞被当成"死因"

payload 日志经 stdout→jni→落盘（`fsync ≤1/s`）⇒ panic 丢尾巴 ⇒
"日志停在哪 = 死在哪"是错的（后来才改成 payload 直写）。同类："崩在 spray 内部"
（实为三次 oops 调用栈逐帧同为 `__do_sys_sched_setattr → rt_mutex_adjust_pi → chain`）。

### 3.4 跑法不符合上游门禁

DIRECT（不重启）会继承上一轮状态 ⇒ **数据本身不可用于归因**；
RESULTS-2026-10-04 自述"有两次违反纪律并因此把系统改坏"。

---

## 4. 这份脏记忆里**该留**的东西

不是全废。以下条目是硬事实，值得搬进正式记忆：

- **`consumer_window ≥ 100M spins`**（2M ≈ 4–5 ms 会让 consumer 来不及被调度 ⇒ `calls=0` 族）。
- **`kernelsnitch.collisions` 4→8**（泄漏票数从投中镜像区垃圾变成投中真 task）。
- **一个 owner 只能被 walk 一次**（复用即 `+0xfa8`），需按需补池。
- **`+0x4b8` 三态同源**：`lock->waiters.rb_leftmost` 不是"我们的、且属于这把锁"的节点。
  （本次离线分析进一步给出了**可预测**机制：`rb_leftmost = rb_next(node) = pc & ~3`。）
- **W3 不可绕开**：filter 跨 `fork()` 继承、跨 `execve()` 保留，且 `fork()` 在 `mode != 0` 时重挂
  `TIF_SECCOMP` ⇒ W3 必须**同时**清 `thread_info.flags` 与 `seccomp.mode`。
- **`post-build` 门禁**、pstore 取证不需 root、`adb wait-for-device` 会永久阻塞（须有界等待）。

---

## 5. 距离"无损 + 会话级 Magisk"

| 环节 | 状态 |
|---|---|
| W1（关 SELinux，可恢复 `enforce=1`/`checkreqprot=0`） | ✅ 已验证（全历史 71%） |
| W2（cred=init_cred → 子进程 uid 0） | ✅ 有独立证人 `lead_uid=0`（24%） |
| W2b（修 `init_cred+8` 附带损伤） | ✅ 有 |
| **W3（摘 seccomp）** | ❌ **0 / 59 —— 唯一的门** |
| Magica `setresuid(0,0,0)`（要求 seccomp 关） | 未验证（受 W3 阻塞） |
| Magisk 运行时装配（`from_app.sh`）→ 会话级 `su` | 未验证（受 Magica 阻塞） |

⇒ **只差 1 个门 + 1 段接线 + 可靠性**，不是"差很多步"。而且这一步现在有可预测判据了：

1. **形状 B 是干净零写**（离线指令级已证），W3 的 `mode=0` 用它是对的；卡住不是形状问题。
2. **`rb_leftmost` 观测**：写完读 `task+0x8a0` / `lock+0x10`，离线预测值 = `pc & ~3`。
   吻合 ⇒ `+0x4b8` 从"抽签"降级为可预测现象。
3. **假 waiter `+0x38`** 必须指向我们控制的 `rt_mutex_base` 且 `wait_lock(+0)=0`（`+0x1b0` 的真码语义）。

**最大的非技术风险**：把 §2 的两条（写 `/persist`、软闸门当硬闸门）带进下一轮。
