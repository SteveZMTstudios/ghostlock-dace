---

## 7. 追记（18:00–18:15）：run12/run13 —— **走通到 W3**，并定位两个真 bug + 一条根因假设

### 7.1 run12（gl174 + `W2_SECOND=realcred`）—— app 域**走得最远的一次**

```
=== W2: cred === target=0xffffff8047f50798 mode=2 leaf=0   -> mcast route won
second write target=0xffffff8047f50790 mode=2 (same page, no respray) -> mcast route won
[GLROOT] payload: doors open                    <- ★★ 子进程拿到 root 并发布了门
=== W3: TIF_SECCOMP === leaf=1                  -> mcast route won   ★
=== W3: seccomp mode === leaf=1                 -> mcast route won   ★
W3: TIF_SECCOMP+mode attempt 2/6                <- 验证没过 → 重试 → 重试时 panic(+0xfa8)
```

⇒ **`GHOSTLOCK_W2_SECOND=realcred`（= 上游 `stash/activate_prebuilt_page` 的等价物，
`select_route_slot(1)`）在 gl174 之后可用**，且 **W3 的两次写都路由成功**。
旧注释里"确定性失败（calls=0，6/6）"是 gl174 修 owner 池**之前**的测量。

### 7.2 `GHOSTLOCK_W2_SECOND` 是**全局**的 —— 修掉（gl176）

`do_one_write()` 在 `main.c`，而该 env 的判断没有作用域 ⇒ **W3 也被额外写了一次**：

```
=== W3: TIF_SECCOMP === leaf=1 -> route won
second write target=…790 mode=1 (same page, no respray)   <- ★ leaf 写 0 到 child_task+real_cred
```

**把子进程的 `real_cred` 清零** ⇒ W3 验证必失败。修法：新增 `g_w2_second_scope`，
只在 `retry_write_stage("W2: cred", …)` 前后置位。**run13 实测已无该多余写。**

### 7.3 W3 重试不重建 owner 池 —— 修掉（gl176）

`for (attempt = 1; attempt <= 6; attempt++)` 里只有 `attempt == 1` 调了 `slab_drain()`；
每次重试会 spray **新页**但沿用一个**已被 walk 过**的 owner（`g_walk_seq` 不复位）
⇒ 必踩 `rt_mutex_adjust_prio_chain+0xfa8`。run12 的 panic 就是它
（`x9/x11 = 0x253a0000573f6000`，形如被截掉 tag nibble 的 mm_struct）。
修法：`attempt > 1` 时先 `gl_build_owner_pool()`。

### 7.4 run13（gl176）实测：子进程 `_exit(3)` —— **W2 第二发没真的写进去**

```
W2: cred -> won ；second write … mode=2 (same page) -> won
W3: TIF_SECCOMP -> won ；W3: seccomp mode -> won
[-] W3 lost the child (status=0x300)      <- ★ 0x300 = exit code 3
```

`_exit(3)` 的语义（`main.c:2424-2443`）：**"cred pair never closed"** —— 子进程等满
`GHOSTLOCK_PAIR_WAIT`（默认 450 tick = 45 s）后 `getuid() != real_cred->uid` 仍未合上，
于是**拒绝 commit 凭据**（否则会 BUG `kernel/cred.c:459`）并自杀。
⇒ **同页第二发"路由成功"≠"写进去了"**。run12 合上了、run13 没合上 ⇒ **概率性。**

两条第二发机制互补地失败：

| 机制 | 失败方式 |
|---|---|
| 同页 slot-1（`W2_SECOND=realcred`） | 路由 ok，但**存储时有时不落地**（run13） |
| 独立新阶段（`W2_SECOND_FRESH=1`，默认） | 有 15 次重试，但它的 **spray 会崩**（run10/11） |

### 7.5 ★ 根因假设（本轮最锐利的一条）：**只初始化了一页，却持有上千页**

`[spray] reclaim: pairs=48 used=48 queued_frag_pages=1248 … pool(held=1040 seed=0 rel_pairs=40)`
⇒ 一次 spray 扣住 **~1040–1248 个 frag 页**，而 `build_frag_page()` **只把锁/waiter/task
布局写进被 reclaim 的那一页**。kernelsnitch 的碰撞搜索让 futex 的 `rt_mutex` 落进**任意**一页 ——
落在**未初始化**的页里时，`lock->waiters.rb_leftmost`（`+0x10`）是回收残渣
（内核里到处都是用户指针，例如 futex 的 `uaddr`），于是：

```
1737b6c  ldr x0, [x27, #0x10]   ; x0 = 残渣（用户态地址 0x7f…）
1737b70  cbz x0, ->安全 BAIL     ; ★ 只有这一个 qword 为 0 才安全
1737b74  ldr x8, [x0, #0x38]    ; ★ 崩
```

**这同时解释**：① 崩点是概率性的（哪一页被 futex 选中）；② `x27 = page+0xe80` 却"内容不是我们的"；
③ 为什么 W1/W2-cred 常能过（那次没踩到）。

**修法（下一轮，payload 侧）**：spray 拿到页面后，**对每一页**把
`LOCK_OFF+0x08/0x10` 与 `LOCK2_OFF+0x08/0x10` 写成 0（`rb_leftmost == 0` ⇒ 任何意外 walk
都走 `cbz` 安全跳走），**只有**真正要用的那一页再写完整布局。
判据：panic 从"确定性复现"变成"不再出现（或变成可重试失败）"。

### 7.6 偏移核对（顺带，**量级值得复核**）

同一个 `TASK_SECCOMP_OFF` 有四个不同值：

| 来源 | `TASK_CRED_OFF` | `TASK_REAL_CRED_OFF` | `TASK_SECCOMP_OFF` |
|---|---|---|---|
| `target.h` | 0x820 | 0x818 | 0x8E8 |
| `runtime_struct_offsets.h`（fallback） | 0x900 | 0x8F8 | 0x9C8 |
| `kernels/offsets.h` 三个机型条目 | — | — | 0x900 / 0x9C8 / 0x8E8 |
| **运行时实测（run12/13 日志反推）** | **0x798** | **0x790** | **0x860** |

`TASK_CRED_OFF = 0x798` **被证明是对的**（两次真拿到 root ⇒ `getuid()` 从 `cred` 读出 0）。
`TASK_SECCOMP_OFF = 0x860` 与前三者都不同，**尚未独立验证** —— 若它是错的，W3 的 `mode` 写
就会把 0 写进 `task_struct` 的别的字段。建议下一步用同一套"运行时实测"方法钉住它
（例如先只写 `thread_info.flags`，再看 `TIF_SECCOMP` 之外的位能否保留）。

### 7.7 由此确定的下一步优先级

1. **让 W2 的第二发可靠落地**（当前唯一挡住 root 的环节）。两条候选：
   a. 修 §7.5 的"上千页未初始化"⇒ `W2_SECOND_FRESH=1`（自带 15 次重试）就能用；
   b. 给同页第二发加**闭环重试**（以 `getuid()==real_cred->uid` 为判据）。
2. 验证 `TASK_SECCOMP_OFF = 0x860`（§7.6）。
3. 把 `GHOSTLOCK_MCAST_STAMP=upstream` 变默认（忠实上游，§3）。
4. 评估移植上游的 `w2_fast_repair` 与页面 prebuild/stash/activate。
