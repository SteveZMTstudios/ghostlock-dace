# Round 25 — 工作区清理 + seccomp 机制定论 + Magica 实测

设备：TicWatch Pro 5（dace / SW5100），`5.15.144-android13-8-gc8ae98590581-ab151`，
**user 版**（`ro.debuggable=0`），**32 位用户态**（`ro.zygote=zygote32`，`abilist=armeabi-v7a`）。
约束未变：只做 W1，不写 `persist`，不解锁 bootloader，不上传设备信息。

---

## 1. 工作区清理

| 动作 | 内容 |
|---|---|
| 归置 | 31 个旧二进制 `gl_dace4..gl_dace41` → `work/attic/bin/` |
| 归置 | 52 个旧日志 / ramoops 转储 → `work/attic/log/` |
| 保留 | `gl_dace42 / 43 / 44`；`devref/ dis/ fw/ tools/ghostlock-app/src/ GhostLockApp/ Magica/` |
| 原则 | **只 `mv` 不 `rm`**，随时可回滚 |

同时纠正上一轮的错误判断：**不存在"并行 agent"**。`gl_dace43`、
`w1_44..w1_50.log`、`.ghostlock_root.sh` 都是我自己更早轮次的产物；把失败归给
"别人改坏了源码"是错的，真正的失败是我自己的载荷形状改动。

---

## 2. seccomp：AOSP 的开关找到了

`frameworks/base/core/jni/com_android_internal_os_Zygote.cpp`：

```c
static void SetUpSeccompFilter(uid_t uid, bool is_child_zygote) {
  if (!gIsSecurityEnforced) {                      /* ★ */
    ALOGI("seccomp disabled by setenforce 0");
    return;
  }
  if (uid >= AID_APP_START) {
    if (is_child_zygote) set_app_zygote_seccomp_filter();
    else                 set_app_seccomp_filter();
  } else set_system_seccomp_filter();
}

/* nativeSecurityInit —— zygote 启动时快照一次，之后不再重读 */
g_is_security_enforced = security_getenforce();
```

**含义**：

- **`g_is_security_enforced` 只在 zygote 启动时读一次**。W1 是在运行时把
  `selinux_state.enforcing` 写成 0，那时 zygote 早已快照为 1，
  ⇒ **光有 W1 的 permissive 不能关掉 seccomp**。
- 必须让 **zygote 在 `enforce == 0` 期间重启**，新 zygote 才会走 `return` 分支，
  此后 fork 出来的所有 App 进程**一个 filter 都不装**。
- 这正是 Magica README 里 `setenforce 0 && stop && start` 的真实含义
  （它用 `adb root` 拿到 setenforce，我们要用 W1 代替）。

旁证：
- Android O 官方数据：arm64 的 app filter **只拦 17 / 271 个 syscall**，
  arm 拦 70 / 364。
- 公开案例："关闭 selinux，**重启 zygote** 后，被 seccomp 拦的 syscall 在 system
  下就可执行了"——与上面的推导完全一致。

### 本机实测（`adb shell stop`）

```
$ adb shell stop
Must be root
$ adb shell start
Must be root
```

⇒ **`stop`/`start` 需要 root**，而 root 又需要 seccomp 先关掉 —— 这条路在无 root
状态下闭环，走不通。

---

## 3. 备选"邪道"：清 `TIF_SECCOMP`（已用反汇编验证可行）

本机 `el0_svc_common` 反汇编（`work/dis/el0_svc_common.txt`）：

```
+0x1c  mrs   x21, sp_el0        ; x21 = current（task_struct）
+0x20  ldr   x8, [x21]          ; x8 = *(task + 0)  = thread_info.flags   ★
+0x38  tbnz  w8, #5, +0x90
+0x40  tst   x8, #0x1f00        ; bits 8..12 = SYSCALL_TRACE/AUDIT/TRACEPOINT/SECCOMP/EMU
+0x44  b.eq  → invoke_syscall   ; ★ 全为 0 ⇒ 完全跳过 syscall_trace_enter
+0x70  bl    syscall_trace_enter; seccomp 在这条路径里执行
```

- `CONFIG_THREAD_INFO_IN_TASK=y` ⇒ **`thread_info.flags` 就在 `task + 0`**。
- arm64 `_TIF_SECCOMP = 11` ⇒ 掩码 **`0x800`**。
- 把 `task+0` 的 bit 11 清掉，`tst x8,#0x1f00` 结果若为 0 就**直接进
  `invoke_syscall`，seccomp 根本不会被调用**。

优点：不移除 filter、不动引用计数、不碰 `seccomp.mode`（改成
`SECCOMP_MODE_DISABLED` 会走进 `__seccomp_filter()` 的 `default: BUG()`），
纯内存、单线程生效、可随时恢复。

代价：需要一个**任意地址写**（我们有）和**目标线程的 `task_struct` 地址**
（这条还没解决），且写 8 字节会顺带覆盖 `flags` 的其他位——写 0 最省事，
但会丢掉可能存在的 `TIF_NEED_RESCHED`/`TIF_SIGPENDING`（下一个 tick / 下一个信号
会自行重建）；写 `base+0x100` 那种地址会置上 bit 21（`TIF_SINGLESTEP`），不能要。

---

## 4. Magica 实测：capability 那半**完全可用**，seccomp 是唯一卡点

### 4.1 capset hook 成功保住了 capability

```
AppZygote.doPreload            Capabilities: cap_setgid,cap_setuid,cap_setpcap=eip
                               Hook registered successfully          ★
AppZygote[post-preload]        CapPrm=0x1c0 CapEff=0x1c0  Seccomp_filters=2
(隔离服务 fork 时)              Skip capset ×2                        ★ hook 生效
RootService[pre-root]          uid=90000 CapPrm=0x1c0 CapEff=0x1c0   ★★
                               NoNewPrivs=1  Seccomp=2  Seccomp_filters=3
```

`0x1c0 = CAP_SETGID(6) | CAP_SETUID(7) | CAP_SETPCAP(8)`。
**`change_cap()`、`setresuid()` 所需的一切能力都到位了。**

### 4.2 但隔离进程里所有改 uid 的 syscall 都被 filter 拦掉

Magica 原本只调 `setresuid`。我把它改成依次尝试
`setresuid → setuid → setreuid → setreuid(-1,0)`，结果：

```
W: SIGSYS  → setresuid        errno=88 (ENOTSOCK，filter 伪造的返回值)
W: SIGSYS  → setuid           errno=88
W: SIGSYS  → setreuid         errno=88
W: SIGSYS  → setreuid(-1,0)   errno=1  (陈旧 errno)
post-root  CapEff=0  uid=90000(u0_i0)  context=u:r:isolated_app:s0
```

⇒ **四个调用号全部被拦，一条都没漏。**

### 4.3 反过来：非隔离进程放行，但没有 capability

把 `isolatedProcess` 去掉、改用 `android:process=":root"` 后：

```
RootService[pre-root] uid=10096 CapEff=0x0000000000000000  Seccomp_filters=1
Magica: Skip change_cap: 1        ← 没有 CAP_SETPCAP，直接跳过
Magica: setresuid failed with 1: Operation not permitted   ← EPERM，不是 SIGSYS ★
.context=u:r:untrusted_app:s0:c96,...
```

`Seccomp_filters` 从 3 降到 1，`setresuid` 变成 **EPERM（放行）**——
证实多出来的那两层 filter 正是凶手；但该进程是从**真 zygote** fork 的，
capset hook 没在 fork 时生效 ⇒ `CapEff=0`。

> `useAppZygote` 只有在 `isolatedProcess=true` 时才真正走 app zygote。
> 两个条件**不能同时满足**：要 capability 就得隔离（3 层 filter，被拦），
> 要 filter 少就不隔离（没 capability）。

### 4.4 一个必须记住的坑：`SECCOMP_RET_TRAP` 会**伪造成功**

第一版阶梯判据用返回值，结果：

```
W: SIGSYS ...
I: uid0 via setresuid          ← 返回 0，"成功"
RootService[post-root] uid=90000  ← 但 uid 根本没变
```

Android 的 app filter 用 `SECCOMP_RET_TRAP`：**syscall 被跳过**，SIGSYS 投递后
线程带着 filter 指定的返回值继续跑，而本机那个返回值是 **0**。
⇒ **任何被 seccomp 拦过的调用都不能看返回值，必须回读实际凭证**
（`getuid()/geteuid()`）。已在代码里修掉并加注释。

---

## 5. 结论与下一步

| 组成 | 状态 |
|---|---|
| W1（内核写 → `enforcing=0`） | 已达成过，但非确定（adb 侧偶发 panic），App 侧几何已验证命中 |
| Magica 的 capability 半 | ✅ 完全可用（`CapEff=0x1c0`） |
| Magica 的 seccomp 半 | ❌ 隔离进程 3 层 filter，改 uid 的 syscall 全被拦 |
| `stop`/`start` 全局关 seccomp | ❌ 需要 root，与"拿到 root"循环依赖 |
| 清 `TIF_SECCOMP`（`task+0` 清 bit 11） | 🟡 机制已用反汇编钉死，缺目标线程 `task_struct` 地址 |

**推荐下一步（按性价比排序）**

1. **让 W1 的写落到 `current->thread_info.flags` 而不是 `selinux_state.enforcing`**，
   且让"盖章线程"就是"随后调 `setresuid` 的线程"。需要先把 W1 的写值从
   `base+0x100`（会置 bit 21 单步）改成可指定值（例如 0 或 `flags & ~0x800`）。
   这是唯一不需要 root、不需要重启、纯内存的关 seccomp 路径。
2. **先让 W1 稳定**（App 侧已确认 `off=0x60` 命中 `waiter->lock`，
   崩在更下游的 deadlock 检测块 `+0x4b8`，即
   `fake_lock->waiters.rb_leftmost` 读出了用户态地址 —— 见 §6）。
3. 一旦拿到 root，再 `stop && start` 让 zygote 在 permissive 下重启，
   seccomp 就对整个用户态永久关闭（仍不写 `persist`、不动 `/system`）。

---

## 6. 附带：W1 在 App 侧失败点的现状（未解决）

两次 App 侧 panic 签名**完全一致**（非随机）：

```
pc : rt_mutex_adjust_prio_chain+0x4b8/0x14c0
+0x4ac  tbz  w20,#0,+0x4cc
+0x4b0  ldr  x0,[x27,#0x10]     ; x0 = fake_lock->waiters.rb_leftmost
+0x4b4  cbz  x0,+0x4c28
+0x4b8  ldr  x8,[x0,#0x38]      ; ★ 崩：rb_leftmost 被当成 waiter
x27 = <该轮 fake_lock>          ; 与日志 lock=... 完全吻合 ⇒ off=0x60 命中
x0  = 0000007f...                ; 用户态地址
```

即 `payload_base + LOCK_OFF + 0x10` 处读出来的是用户态地址，而 `util.c:908`
明明写了 `put64(p, LOCK_OFF+0x10, fake_w0)`。下一步应做**零崩溃诊断**：
进 route 前把 `payload_base+LOCK_OFF+0x00..+0x20` 读回来打日志比对，
怀疑 `payload_base` 没落到 skb frag 真正着陆的那页，或喷完被回收
（App 语境内存压力比 adb shell 大得多）。

---

## 产物

- `work/attic/{bin,log}` —— 归置的旧产物
- `work/tools/ghostlock-app/src/core/main.c` —— 新增 `--seccomp-probe` 模式
- `work/GhostLockApp/libmagica/src/main/jni/magica.cpp` —— uid/gid 阶梯 + 凭证校验
- `work/GhostLockApp/app/src/main/java/.../RootService.kt`、`AppZygote.kt` —— 能力/状态诊断
- `work/secprobe.log`、`work/magica_test{2,3,4}.log` —— 实测证据
- `work/gl_app.sh`、`work/build_runner.sh`（注意默认 PROVEN 模式不编译源码）
