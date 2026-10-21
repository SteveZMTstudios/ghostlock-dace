# 成果盘点 —— app 域一键取得会话级 Magisk

盘点时间：2026-10-21 22:30。目标口径不变：**app 域（`untrusted_app`）一键流程取得会话级 Magisk**
（`su -c id` = `u:r:magisk:s0`），不使用 Shizuku，不把 shell 权限转交给 app。
验收 = 干净重启连发、**数局数**（1 负继续，2 负停手回滚）。

---

## 一、按文件归类的状态

### A. 已完成（有设备实测证据）

| 文件 | 内容 | 证据 |
|---|---|---|
| `Jailbreak.kt` | `ensureUpstreamProfile()`：校验 profile v2 头（magic `2107000d` + version 2）+ 原子写（tmp→fsync→rename）+ 读回逐字节比对 | 设备 logcat 实测 `upstream profile verified: …/dace-glk1.bin 1958 bytes magic=2107000d v2`；commit `7d1bf9c` |
| `ExploitService.kt` | `execRunner()` 在 profile 校验失败时 `return -4071` **拒绝发射**，不再带着空profile 打一发 | 同上 commit |
| `assets/ghostlock/glk1/dace.bin` | 上游 exporter 从 `.conf` 重新导出的 profile（1958 B，md5 `de8d9983…`），含 `prepare_max_attempts=16` | `work/rn-u3.log` 实测 `debug.execution.heap.prepare_max_attempts=16` |
| `jniLibs/arm64-v8a/libglup64.so` | 上游原生 native（853832 B，md5 `0a704b56…`），两次重建逐字节一致 | 两次 APK 重建哈希相同 |
| `FINDINGS-rn-u3-panic.md` | rn-u3 panic 的完整定性（见下） | commit `5898320` / `3d93805` |

### B. 部分完成

| 文件 | 已完成 | 缺口 |
|---|---|---|
| `ExploitService.kt` | 上游 native 的**加载、启动、日志回收**全链跑通 | 拿不到会话级 Magisk；`magisk:s0` 计数仍为 0 |
| `assets/ghostlock/magisk*.sh` | Magisk 包已内置（`30.7-armeabi-v7a` 全套） | 从未在 app 域真正执行过（没有 root 就没有 handoff） |
| `Selinux.kt` / `RootChannel.kt` | 状态机、UI 呈现 | 从未在 app 域走到 enforcing 翻转之后 |
| 全部 W2/W3 | 代码路径存在 | 从未执行（W1 未落地 ⇒ 后续不启动） |

### C. 尚未开始

- **W3（清 seccomp）的 app 域实测** —— 完全空白。
- **`su -c id` = `u:r:magisk:s0` 的端到端验证** —— 从未发生过。
- **app 域的多局连发脚本化**（干净重启 ×3、数局数）—— `hot-upstream-app.sh` 是手工单轮，尚未固化成验收脚本。
- **回滚流程的书面化** —— 2 负时的回滚步骤只在记忆里，未写成可执行脚本。

---

## 二、本轮唯一的新事实（正面进展）

`work/FINDINGS-rn-u3-panic.md` 全文。此处只给结论：

**rn-u3 的 kernel panic 定位到 `rt_mutex_adjust_pi + 0x138`**，一条
`ldxr/add #1/stxr` 的 `atomic_inc_not_zero` 循环，对**只读页**做 32 位 store-exclusive
（`WnR=1`、`level 3 permission fault`）。

意义有两层：

1. **PI boost walk 确实跑起来了。** 这是第一次拿到"内核真的进入了 PI walk"的正面证据。
   此前 rn-u2 / rn-up2 都止于 `heap spray done`，从未进入 route。
   `pi_lock` 的 `casa` 已成功获取（`+0x20c` / `+0x218` 可见），说明内核把这个对象当成活的 rt_mutex 在 boost。
2. **但被 boost 的 `task` 指针落在 vmalloc 只读区**（`0xffffffeaeb9090d8`），
   而我们的 fake task 在 direct map（`0xffffff80…`）的 skbuf 页上。
   ⇒ 内核手上这个指针**不是**我们 stamp 的那个值。

这是一个**新的、与历史失败都不同的失败模式**（历史是`waiter->lock == NULL` 或二次 walk）。

---

## 三、阻塞性问题 vs 可后续补全

### 阻塞性（不解决就无法交付）

| # | 问题 | 状态 |
|---|---|---|
| B1 | **PI walk 消费的 `task` 指针来源不明** —— 是 stamp 字节被当指针解引用，还是内核自己在 walk 里取到了某个 vmap 对象？ | **无寄存器组，无法区分。** `adb bugreport` 的 `LAST KMSG` 段不含 oops 寄存器。这是当前唯一的硬阻塞。 |
| B2 | **W1 从未在 app 域落地过** —— 四发实测 `Write 1 failed` 或根本没到 W1 | 未解决 |
| B3 | **multicast 写不可重试**（`w1_attempts` 强制 = 1）⇒ W1 一炮定生死 | 上游设计约束，未绕过 |

### 可后续补全（本轮不展开）

- `task_struct` 各偏移（`+0x38` / `+0x7c` / `+0x358` / `+0x884`）与 5.15 头文件的逐项核对
  —— 推断值已写进文档并标注「待验证」。
- `0xffffffea…` 这个 vmap 地址由谁分配。
- W2/W3 的一切细节。

---

## 四、时间与打法

剩余约 1.5 h。按用户指示，**不逐字段追内核**。

现实评估：**B1 是硬阻塞，且解开它需要一次新的崩溃 + 完整的 oops 寄存器组**。
在拿到寄存器组之前再打一发，只会重复"崩溃但不知道崩在哪"。

因此下一步的**唯一高价值动作**是：**先把 oops 寄存器组的获取路径打通**（这是 B1 的前置），
再决定是否消耗第二发。这比盲打一发更符合"不承认偶然失败"的纪律。

具体：`/proc/sys/kernel/kptr_restrict=2`、pstore 与 dmesg 在 shell 域均不可读。
可试路径按优先级：
1. `adb root` 后重跑，让 `dmesg` 可读（若userdebug/eng 构建允许）。
2. `sys.boot_completed` 后由 **app 自己**读 `/proc/sys/kernel/` 下的panic 相关节点。
3. `adb bugreport` 的 `LAST KMSG` 之外，检查 `dumpstate_*` 段是否含完整 oops 行。

---

## 五、commit 记录（本轮）

| commit | 内容 |
|---|---|
| `3d93805` | analysis: 修正 `x19` 为 `task_struct`（prio/deadline/pi_blocked_on 偏移自洽），所有未验证偏移标注「待验证」 |
| `5898320` | analysis: rn-u3 panic = `rt_mutex_adjust_pi+0x138`，`stxr` 到只读 vmap 页 |
| `7d1bf9c`（GhostLockApp） | fix(app): 校验上游 profile 抽取，不再信任 `copyTo` |
| `b5599e1`（GhostLockApp） | app: 从 `.conf` 重新生成 `dace.bin`，W2 切到 app 域形态 |

更早（本轮之前，已提交）：`cfaadfa`、`746c79d`、`695d35e`、`b1d14fa`、
`dd45b5e`、`5d957f6`、`8ca27f7`、`1ebbf2c`、`3a63337`、`8bd2a9a`。