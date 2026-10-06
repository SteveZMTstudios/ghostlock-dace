# GhostLock `very-not-stable-dev` 取得 root 之后做了什么 —— 与 dace 端口的逐项对照

日期：2026-10-01 12:3x
上游：`https://github.com/YuKongA/ghostlock-app`，本地 `very-not-stable-dev` @ `b411bb4`
（`origin` 只有 `main`；dev 是本地分支，无对应远程）

---

## 0. 结论

dev 在 **W1 之后**和**取得 root 之后**各有一道我们端口**没有**的工序：

| 工序 | dev | 我们的端口 |
|---|---|---|
| **W1 后修复 `policycap`** | `w1_resident_repair()`：用常驻写原语往 `selinux_enforcing() + 4` 写一个**低 21 位清零**的值 | **完全没有**（端口里 `resident` 一词都不存在） |
| **dispatch 前 settle** | `usleep(handoff_pre_dispatch_settle_ms)`，默认 **2000ms** | **有**——`main.c:3288` 的裸 `sleep(2)`，数值一致；缺的只是名字和注释（12:4x 已补） |
| 三项轮询 | module / log / **enforce = 200×100ms（20 秒窗口）** | enforce 原为 `20×500ms = 10 秒`，**12:4x 已改为 200×100ms 对齐 dev** |
| `load_policy` 兜底 | 有（root 脚本内） | 有（同源） |

**勘误（2026-10-01 12:4x）**：本文件早先一版写"我们端口发 `'G'` 是立刻的、没有 settle"——
**那是 keyword grep 的假阴性**：settle 存在，是 `main.c:3288` 一个没有名字、没有注释的
`sleep(2);`，按 `handoff`/`settle` 搜当然搜不到。这是本项目第二次踩
「grep 的否定结果不能当证据」这个坑（第一次记录在 MEMORY.md 取证纪律）。
真正缺的只有两样：**`w1_resident_repair()`** 和 **enforce 的 20 秒窗口**（后者已补）。

---

## 1. dev：W1 之后立刻修 `policycap`

`src/core/route/exploit_procedure.cpp:410`

```cpp
if (!w1_resident_repair()) return StageResult::Failed;
attack::timer_mark("Write 1 complete");
```

`src/core/route/multicast_waiter_route.cpp:442`（multicast 路由的实现）

```cpp
bool w1_resident_repair() override {
    if (!session_.profile.multicast_resident()) return true;
    const profile::MulticastWaiterLayout mcast = session_.profile.multicast_layout();
    uintptr_t repair =
        (session_.addresses.data_alias(kernel::KIMAGE_TEXT_BASE + mcast.fake_bss_image_offset) +
         mcast.fake_lock_offset)
        & ~static_cast<uintptr_t>(0x1fffff);          // ← 低 21 位清零
    if (!route::kernel5_resident_write(
            session_.addresses.data_alias(ghostlock::profile::selinux_enforcing()) + 4,   // ← policycap
            repair)) {
        pr_warning("W1 policycap repair failed\n");
        route::kernel5_resident_stop();
        ...
```

文档里的定位（`docs/development/adding-a-route.md:280`）：

> | `w1_resident_repair()` | **W1 后修复常驻 policycap** | multicast |

**⇒ dev 明确承认 W1 会顺手打坏 `policycap`，并在 W1 之后立刻用常驻写原语把它修回来。**
修法要点：**值取一个 2 MB 对齐的地址（`& ~0x1fffff`）**，这样写进 `enforcing+4`（即 `policycap`）
的低 3 个字节是 `00 00 00`；而 2 MB 对齐的地址仍然是一个**合法的内核指针**，
所以能塞进 PI-tree 的 waiter/right 字段。

**我们的端口没有这一步。** 后果：`policycap[0..4]` 被 W1 强行写成
`36/63 80 ff ff ff`（实测），**整场运行 + 直到下次重启都保持"全部打开"**。

---

## 2. dev：handoff 阶段（settle → `'G'` → 三段轮询 → `load_policy` 兜底）

`src/core/route/exploit_procedure.cpp:419 ExploitProcedure::handoff()`

```cpp
/* Let the repaired credential and reclaimed waiter state settle before the
 * rooted child reloads SELinux policy and late-loads KernelSU.  Dispatching
 * immediately regressed the proven 5.15 path: KernelSU loaded, then init
 * exited during policy recovery and the device panicked. */
usleep(session::g_exploit_session.profile.handoff_pre_dispatch_settle_ms() * 1000U);
attack::timer_mark("exploit complete");
...
if (child_alive) {
    const ssize_t sent = write(pipes.cmd_write.get(), "G", 1);   // ← 这里才 dispatch
    ...
}
...
const HandoffProbeResult handoff_result = handoff_probe_run(handoff_policy, ksu_log_path);
if (handoff_result.enforce_ok)      pr_info("enforce=1 (enforcing)\n");
else if (handoff_result.ksu_log_loaded) pr_warning("enforce=0 (still permissive)\n");

/* Fixup: permissive, load_policy, late-load. Module init re-enforces;
 * policy reload keeps it working after enforcing is back. */
```

`src/core/session/handoff_probe.cpp`（`handoff_probe_run`）的三段：

```cpp
/* 1) module poll */
for (i < policy.module_poll_attempts && !(result.module_visible = kernelsu_module_visible()); i++)
        usleep(policy.module_poll_interval_ms * 1000U);

/* 2) log poll —— untrusted_app loses /proc/modules once enforcing is restored,
 *    所以改扫 app 可读的日志 */
for (i < policy.log_poll_attempts && !(loaded || failed); i++) {
        scan_ksu_log(ksu_log_path, result.ksu_log_loaded, result.ksu_log_failed);
        if (!(loaded || failed)) usleep(policy.log_poll_interval_ms * 1000U);
}

/* 3) enforce poll */
for (i < policy.enforce_poll_attempts && loaded && !enforce_ok; i++) {
        result.enforce_ok = read_enforce_enforcing();
        if (!result.enforce_ok) usleep(policy.enforce_poll_interval_ms * 1000U);
}
```

`src/core/session/handoff_probe.cpp:47`，恢复 enforcing 的**责任方**：

```cpp
/* Module init re-enforces at the very end of kernelsu_init; a denied read or ...
```

策略值（`docs/kernel_profiles/defaults.md:50-51`）：

| 字段 | 值 | 说明 |
|---|---|---|
| `handoff.enforce_poll_attempts` | `200` | **恢复窗口 20 秒** |
| `handoff.enforce_poll_interval_ms` | `100` | 与上者相乘 = 20 s |
| `handoff.module_poll_attempts` / `..._interval_ms` | — | `/proc/modules` 找 kernelsu |
| `handoff.pre_dispatch_settle_ms` | — | dispatch 前等待 |

**⇒ 恢复 `enforce=1` 不是"我们去 setenforce"，而是 KernelSU 模块 `kernelsu_init` 自己做的；
工具只负责等 20 秒、轮询确认、再用 `load_policy` 把 enforcing 之后还能用的状态补回来。**

---

## 3. 我们端口的现状（`tools/ghostlock-app/src/core/main.c`）

有（从 dev 同源抄来，连注释都一样）：

| 位置 | 内容 |
|---|---|
| `main.c:3295` | `write(pipes.cmd_w, "G", 1)` —— 但有**前置 sleep 吗？没有** |
| `main.c:3313` | module 轮询 `30 × 100ms` |
| `main.c:3318-3333` | log 轮询 `60 × 500ms`，扫 `[+] KernelSU module loaded` |
| `main.c:3336-3342` | enforce 轮询 **`20 × 500ms = 10s`** → `"enforcing restored"` / `"SELinux left permissive"` |
| `main.c:3344` | 注释 `/* Fixup: permissive, load_policy, late-load. Module init re-enforces; ... */` |

**没有：**

* `w1_resident_repair()` / `resident_write()` / `multicast_resident` —— **一个都没有**
* dispatch 前的 `handoff_pre_dispatch_settle_ms`（我们把 settle 只用在**运行前**的 `settle_gate()`）
* enforce 窗口只有 dev 的一半（10 s vs 20 s）

---

## 4. 那条脆弱时序（就是你记忆里的"之后 setenforce 会导致设备异常"）

我们端口 root 脚本（`main.c:1030-1112`）里的原文：

```sh
# a reload unlabels running processes, init exits 127 on the stale SID
for i in $(seq 1 10); do
  load_policy "$POLICY" >>"$LOG" 2>&1 &
  ...
done
...
  "$KSUD" late-load --kmi "$KMI" --allow-shell >>"$LOG" 2>&1
...
if [ "$(cat /sys/fs/selinux/enforce 2>/dev/null)" != "1" ]; then
  echo 1 > /sys/fs/selinux/enforce 2>/dev/null      # ← 就是这里
fi
else
  echo '[!] fixup failed; SELinux left permissive' >>"$LOG"
fi
```

**"reload 会把运行中的进程变成 unlabeled，init 在陈旧 SID 上 exit 127"** —— 脚本作者自己写了。
而 dev 的 `handoff()` 注释把后果说得更直白：

> Dispatching immediately ... **KernelSU loaded, then init exited during policy recovery and the
> device panicked.**

**⇒ 这套 "load_policy → ksud late-load → 强制 enforce=1" 的序列本身是危险的，
必须先把机器等到稳定再走（dev 用 `pre_dispatch_settle_ms`），而我们是立刻走。**
这和我们设备上的 `ro.boot.bootreason = kernel_panic,oops:_fatal_exception` / `kernel_panic,bug`
是同型的。

---

## 5. 为什么我们的设备一直停在 permissive（本次症状的直接原因）

工具把恢复 enforcing 的责任交给了 KernelSU 模块。而在我们的设备上这一步**从来没成功过**：

* 日志永远停在 `[-] temporary root ready; KernelSU module load pending`
  （`main.c:3351`，即 `seccomp_ok` 分支：既没等到 `[+] KernelSU module loaded`，
  也没等到 `[!] KernelSU module not loaded`）。
* `$KSUD` 的解析顺序（`main.c:976-993`）：
  `/data/local/tmp/ksud` → `/data/app/**/libksud.so`（4 个包名）→ `/data/local/tmp/ksud`
  → `/data/adb/ksu/bin/ksud`。
  设备上 `/data/local/tmp` 只有一个 **`KernelSU_v3.3.0_32601-release.apk`**，
  **没有 `ksud` 可执行文件** ⇒ 大概率走到 `[!] ksud missing; cannot late-load` → `exit 1`。
* 而且我们这几次连 `.ghostlock_ksu.log` 都没生成（`g_ksu_log_path =
  /data/local/tmp/.ghostlock_ksu.log` 不在设备上）⇒ **root 脚本根本没跑到**，
  说明是在 payload 起 root shell 之前就出事了（与 panic 对得上）。

**⇒ 链条：模块没装成 → `kernelsu_init` 没跑 → 没人重新 enforcing →
`enforce=0` 一直留着 → SELinux 审计洪水 → system_server 被 watchdog 反复重启。**

---

## 6. 要做的事（先给方案，没动代码）

按优先级：

1. **补 `handoff` 的 pre-dispatch settle**（最小改动、收益最大，而且直接消掉我们遇到的 panic 型）。
   需要一个 profile/宏值，且**必须与 dev 的命名对齐**，便于日后同步上游。
2. **补 enforce 轮询窗口**：10 s → dev 的 20 s（`200 × 100ms`）。
   我们现在的 10 s 会把"还在恢复中"误判成"left permissive"。
3. **补 `w1_resident_repair()`**：这一项**不是小改动**——
   dev 用的是 `kernel5_resident_write(target, value)`，**value 可控**；
   我们端口的 mcast 路由把 value 硬编码成 `base + 0x100`，低字节由回收到的页地址决定，
   **做不到 `& ~0x1fffff` 那种"低 21 位清零"**。
   要做就得先有"value 可控的写原语"（或在 2 MB 对齐页上放伪对象），这是个独立设计题。
4. **搞清 KernelSU 为什么在这台设备上装不成**（大概率是缺 `ksud`）。
   在它修好之前，**"靠模块 init 恢复 enforcing"这条路在本机根本不成立**，
   那么无论怎么补 1/2/3，设备最后还是会停在 permissive。
   ⇒ 这一步其实是本机能不能稳定跑的前提。

---

## 7. 勘误与补充（12:5x）：本机构建必须 `-static`；这才是「KernelSU 不可用」的准确机制

**实测：**

```
设备上的 gl130:  ELF executable, 64-bit LSB arm64, static, for Android 35,
                 built by NDK r27 (12077973), not stripped      ← 能跑
我构建的 ghostlock: 动态 -pie（Makefile 默认 LDFLAGS）          ← exec 报
                 ./gl133: No such file or directory
```

* `uname -m` 报 `armv8l` 是 **32 位 personality 下的报告值**，不代表内核不支持 aarch64——
  `gl130` 是 arm64 且在跑，**内核能执行 arm64**。
* 动态 arm64 二进制需要 `/system/bin/linker64`，而这台 **32 位平台没有 64 位 linker**
  ⇒ `exec` 返回 ENOENT，shell 显示 "No such file or directory"。
* **⇒ dace 的构建必须 `-static`**（`LDFLAGS += -static`，产物 ~9.3 MB）。
  已按此重建，`--dry-run` 在设备上通过（offsets matched，无内核写入）。

**⇒ 这把「KernelSU 要求 armv8a，而我们的用户空间是 armv7」精确化了：**

> 不是"内核不能跑 arm64"，而是**动态链接的 arm64 二进制在本机没有解释器（无 `linker64`）**
> ⇒ `ksud` / KernelSU 管理器组件跑不起来；**静态 arm64 可以跑**（我们的 exploit 本身就是）。

这也把「`$KSUD` 解析失败」和「就算有 ksud 也跑不起来」统一成了同一件事：
**本机缺的不是 `ksud` 文件，是能加载它的 64 位动态链接环境。**

## 8. 本轮实际改动的代码（`tools/ghostlock-app/src/core/main.c`）

| 位置 | 改动 | 对应 dev |
|---|---|---|
| `main.c:3288` | 给裸 `sleep(2)` 补注释：标明它是 `handoff.pre_dispatch_settle_ms = 2000`，**必须保持在第一个 `'G'` 之前** | 防止下一次再被 keyword grep 当成"没有 settle" |
| `main.c` enforce 轮询 | `20 × 500ms (10s)` → **`200 × 100ms (20s)`** | `handoff.enforce_poll_attempts=200 × interval=100ms` |

构建/验证：`mingw32-make NDK_ROOT=…30.0.16138531 LDFLAGS="-static -pthread -fPIE -pie"`，
产物已推到设备为 **`gl133`**，`--dry-run` 通过。**未做任何真实内核写入的测试**——
那需要 Steve 在场解锁/配合，且每次运行仍有 panic 风险。

**仍未做（按计划等待拍板）：** `w1_resident_repair()`（需要 value 可控的写原语）、
KernelSU → MagiskSU 的重新指派（依赖"Magisk 怎么装"这个决定）、假设 H 的验证
（去掉 `load_policy` 的收尾对比实验）。
