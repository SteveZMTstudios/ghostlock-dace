# round107 — W3 **不能删**（我上一轮的建议是错的），以及 W3 崩点的真实机制

日期：2026-10-03 15:58–16:1x。触发：用户问「你后面怎么把权限给 magisk 呢？这不是把你自己的出路堵死了吗？」+
「工作区有两个 app 项目，你启动了哪一个？清理掉一个。」

---

## 0. 先纠正我自己：**W3 是唯一的出路，不是障碍**

上一轮我建议"让 `child_root_payload()` 不再 `execl("/system/bin/sh", …)`，就不需要 W3"。**这个推论是错的**，
用户一句话点中。正确的机制是：

1. **seccomp filter 跨 `fork()` 继承，且跨 `execve()` 保留。** 并且源码注释明写
   （`main.c:4427-4431`）：**"fork() re-arms TIF_SECCOMP while mode != 0"** —— 所以 W3 要清的是**两样**：
   `thread_info.flags` 的 `TIF_SECCOMP` **和** `seccomp.mode`（只清 flags 不顶用，fork 会再挂上）。
2. W3 作用在**被 root 的子进程**上，于是**它后续 fork 出来的所有东西**（root 脚本的 `sh` → `$HOME_DIR/magisk`
   shim → `magiskpolicy` → `magisk --daemon` → `busybox`）都自动处于"无 filter"状态。
3. 反过来说：**不跑 W3，这些 exec 出来的程序全部带着 app 的 filter 启动**。run4 的
   `F/libc: Fatal signal 31 (SIGSYS) … tid 5390 (sh)` 就是这条铁证。
4. 而 **Magisk 必然是 exec 出来的独立二进制**（`magisk`/`magiskpolicy`/`magiskd`/`busybox`）——
   不可能"进程内化"。所以**要打通 Magisk，就必须让 W3 落地**。

**结论**：W3 不是"堵住出路的东西"，**W3 就是把出路交出去的那一步**。要把精力花在"让 W3 稳"，而不是删掉它。

（附：`round95` 记录 2026-09-30 在 app 域曾跑到「**W1/W2/W3 全部走完**」——所以 W3 在本机是**做得到**的，
今天是**回归**，不是"从没成功过"。我上一轮写的"这条 leaf/value-0 臂在本机零验证"也要一并更正。）

## 1. 今天的崩点机制：owner 被复用（日志 + 源码双证据）

**源码**（`util.c:1434-1439`）：

```c
} else if (g_owner_count >= 2) {
    waiter_task  = g_owner_pool[g_walk_seq % g_owner_count];
    waiter_task2 = g_owner_pool[(g_walk_seq + 1) % g_owner_count];
    ...
    g_walk_seq += 2;                 /* 每次 walk 前进 2，且从不由建池重置 */
}
```

**建池**（`main.c:1355-1372`）：`g_owner_count = 0` 重数一遍，然后
**只要 `g_owner_count < 8` 就无条件追加 `SLIDE_INIT_TASK`** ⇒ **池的最后一格恒为 `init_task`**。

**run6 的 payload.log 把这条链完整摊开了**：

```
 24: [*] owner pool: 1 tasks
 25: [*]   owner[0]=0xffffff8002bc26c0            ← 只有 init_task（perf 被拒 ⇒ leak 全失败）
 44: [-] slot1 owner == slot0 owner (…26c0); walk 2 will follow a stale PI link
      -- set GHOSTLOCK_TASK_LEAK=1 or use set_route_owners()      ← 引擎自己已经在警告了
152: [*] owner pool: 5 tasks                       ← W1 转 permissive 后 leak 恢复
157: [*]   owner[4]=0xffffff8002bc26c0            ← init_task 落在 index 4
158: [*] W2 owners: 5 fresh tasks from the pool
206: [*] owner pool: 5 tasks
211: [*]   owner[4]=0xffffff8002bc26c0            ← 又一次，index 4 = init_task
212: [*] W2 second owners: 5 fresh tasks from the pool
249: [*] owner holding f_pi_target, chained on f_pi_chain ret=0 …   ← 之后进 W3 → 崩
```

**配合 `wear` 工程里早就写下的注释**（`work/wear/.../GlRunner.kt`，2026-09-30）：

> "**Only one walk may use a given owner task: a walk rewrites that task's PI tree, and the next walk reusing it
> dies at `rt_mutex_adjust_prio_chain+0xfa8`.** In this domain `perf_event_open` is denied until W1 has turned the
> policy off, so before W1 nothing can be leaked, W1 falls back to `init_task` … The binary builds the pool right
> before W2, when the leak works again; **ask for enough tasks that W2's two walks and W3's one each get an
> untouched owner.**"

⇒ **崩因＝轮到 W3 时，`g_walk_seq % g_owner_count` 落到了一个"已经走过一次"的 owner**
（`LEAKS=4` ⇒ 池只有 5 格、有效 fresh 的只有 4 个，而 W1/W2-cred/W2-第二发 + W3 的**两次**写入累计需要更多）。

## 2. 由此得到的修法（按性价比，都不需要"删掉 W3"）

1. **最便宜（纯 app 侧 env，无需重建 payload）**：把 `GHOSTLOCK_LEAKS` 从 **4 提到 6**——
   这正是 `wear` 当年用的值，注释里给了理由（"W2 的两次 walk + W3 的一次各要一个 untouched owner"）。
   注意这只是**推迟**撞上 `init_task` 那一格，不是根治。
2. **根治（payload 侧，需重建 + `--dry-run` 复验几何）**：让"已用过的 owner"不可能再被选中。两个候选：
   - **建池时也重置 `g_walk_seq = 0`**，让每个新池从 index 0 开始被消费；
   - **`init_task` 只在 `g_owner_count == 0` 时才补进池**（即"最后手段"，而不是每当池没满 8 就补），
     这样有 leak 成功时轮转里根本不存在 `init_task`。
   两条一起做最稳：`LEAKS=6` + 池内不含 `init_task` ⇒ 7 个 fresh owner 供 ~7 次 walk。
3. **顺带的确定性收益**：`g_walk_seq` 不重置这件事本身就该修——它让"池多大"这个旋钮的效果变得不可预测。

**不要做**：删 W3、或把 root 脚本/子进程改成"进程内完成"——那会把 Magisk 挡在门外（§0）。

## 3. 两个 app 工程的来龙去脉（用户的第二个问题）

| 工程 | applicationId | 最后修改 | 状态 |
|---|---|---|---|
| **`work/GhostLockApp/`** | `io.github.ghostlock.dace` | **今天 15:49** | **★ 唯一在用的**：设备上装的就是它（15:50 装的 `app-debug.apk`，33,806,627 B），本轮所有改动都在这里 |
| `work/wear/` | `com.stevezmt.glwear` | 2026-09-30 23:46 | 前身；**但它是唯一记录过"app 域 W1/W2/W3 全部走完"的壳**，其 `GlRunner.kt` 注释就是 §1 那条机制说明 |

**我启动/安装的一直是 `work/GhostLockApp`**（包名 `io.github.ghostlock.dace`，设备上 `pm list packages` 只此一个）。

**处置**：把 `wear` 移到 `work/ARCHIVE/`（**移动、不删除**，可随时挪回）。理由：它虽然不是活代码，
但**它是 §1 那份"W3 该怎么修"的一手来源**，删掉等于把答案删掉。`work/` 顶层此后只剩一个 app 工程。
若确认要彻底删除，说一声即可。

（另注：`work/Magica/`、`work/tools/ghostlock-app/`、`work/upstream/repo/ghostlock-app-main/` 里也有
`app/` 目录，但它们分别是**旧的 libmagica 库工程 / payload 源码树 / 上游快照**，不是并列的 app 工程；
真正的 app 工程只有上面两个。）
