# 里程碑：**锁定 BL 的 TicWatch Pro 5 上拿到 root 并铺出会话通道**（2026-10-05 19:1x）

> 设备 `C101X36101815` / `dace` / `TMDB.240925.002` / 内核 `ab151` / **`flash.locked=1`（BL 锁定）**。
> 全程**只写 `/data`**（`/data/local/tmp`）；**未碰任何分区、未碰 `persist`**。
> 证据目录：`work/shellbench-2026-10-05_191551/`。

---

## 1. 结论

一次 shell 域运行（`gl208`，配方 = 规范 + `GHOSTLOCK_PAIRS=8`）**完整走通**：

```
[+] no app seccomp filter (adb/shell flow); skipping W3      ← W3 真的不需要
[+]   [ckpt] enforce=0 -- write LANDED before the join        ← W1 落地
[*] child uid = 4294967168 (0xffffff80) -- cred swap landed   ← W2 落地
[+] W2 witness: beacon lead_uid=0 -- child_task really is uid 0   ← 独立证人
[GLROOT] payload: doors open
[GLROOT] shell up
[+] SELinux restored through root (enforce=1 checkreqprot=0) ← 用 root 通道恢复 enforcing
[*] [T+84574ms] exploit complete
```

运行后设备上**真的有一个 uid-0 进程在跑**：

```
Name: ghostleaf_01234   Uid: 0 0 0 0   CapEff: 000001ffffffffff   Seccomp: 0
```
通道文件已发布且标签正确：`.gllive/.glout/.glpid/.glreq/.glstate` 均 `root` + `u:object_r:shell_data_file:s0`。

**这不是回归，是首次做到**：`bench-results.csv` 里 W2 独立证人出现过，但"链条走完 + enforcing 被恢复 + root 进程存活"是第一次同时成立。

---

## 2. 为什么此前做不到：一个硬阻塞（已修）

`main.c` 的 `GHOSTLOCK_TASK_LEAK` 块在 **4762** 行调用 `perf_find_task()`，
而它内部用 `SLIDE_INIT_TASK` → 走 `active_offsets->kernel_phys_load`；
**`select_offsets()` 却在 4799 行才调用** ⇒ `active_offsets == NULL` ⇒ `ldr x9,[x9,#0x18]` 读地址 `0x18` ⇒ SIGSEGV。

- 判据：`select_offsets()` 会打印 `kernel:` / `offsets matched:` / `soc:` / `init_cred image:`；
  崩溃那发日志里**这四行一行都没有**。
- 源码 `main.c:4773-4782` 的注释记录了**同一签名**（`NULL+0x18`、"five perf leaks, then SIGSEGV"）——
  他们修了 owner pool 那个调用点，**漏了 perf 这个**。
- ⇒ **凡配方含 `GHOSTLOCK_TASK_LEAK=1`（规范配方与 app 配方都有）的完整跑法，此前全部死在开跑瞬间。**
  上一轮 `bench-results.csv` 里那些 `w1_landed=0 / rt_mutex_adjust_prio_chain+0x1b0` 行，
  至少有一部分是**陈旧 pstore 里的内核 oops 掩盖了这次 userspace 崩溃**（判据纪律里早有警告）。

**修法**：在 TASK_LEAK 块内、`perf_find_task()` 之前插入
`if (!active_offsets && select_offsets() < 0) return 1;`
→ 产物 sha256 `d6623835a6a049e4…`（设备 `gl208`）。

---

## 3. 新的、精确的阻塞：`u:r:kernel:s0` 在 enforcing 下不能 exec

```
root 子进程 pid 8543/11193/11194 → u:r:kernel:s0
客户端 (adb shell)              → u:r:shell:s0
gl.out:234  [+] SELinux restored through root (enforce=1 …)
gl.out:235  sh: <stdin>[1]: tr: inaccessible or not found      ← 紧跟其后
gl.out:236  sh: <stdin>[1]: sleep: inaccessible or not found
```

**因果链**：root 子进程由**内核域**任务创建 ⇒ 标签是 `u:r:kernel:s0`；
permissive 窗口内它可以 exec `/system/bin/*`；**一旦 `enforce=1`，`kernel` 域 exec 用户态二进制被拒**
⇒ 监听者的应答循环里 `tr`/`sleep`/`rm` 全部失败 ⇒ 客户端 `no answer for nonce …`（`CLIENT_RC=5`）
⇒ payload 自己判定"NO root channel reachable"并**撤回** `su`。

⇒ **会话 root 必须在 permissive 窗口内建立**；凡要活过 `enforce=1` 的东西，要么在窗口内做完，
要么配合 **live policy patch**（round99 的"路线 C"，Magisk 的本质）。这与 round99 的结论一致，
但现在是**指令级/标签级实证**。

**尚未尝试**：`setexeccon`/`/proc/self/attr/exec` 重标（需 `allow kernel …:process transition`，多半被拒）；
`magiskpolicy --live`（需要 32 位用户空间可跑的 `magiskpolicy`；Magisk 30.7 的 armv7 资产已随 app 打包）。

---

## 4. 下一步（按收益排序）

1. **`GHOSTLOCK_KEEP_PERMISSIVE=1` 重跑** ⇒ 保住在 enforcing 之前可用的窗口，
   在窗口内：装 Magisk 运行时（`from_app.sh` 从已装 `com.topjohnwu.magisk` 抽文件 → `/data/adb/magisk`）
   → `magiskpolicy --live` 打补丁（覆盖 `kernel→shell`、`shell→magiskd`）→ 起 `magiskd`
   → 再由我们**从 shell 域客户端**恢复 `enforce=1` 并验证 `su -c id` 仍可用。窗口不关，全程可逆。
2. 若 (1) 中 `magiskpolicy` 因 32 位/ABI 跑不起来 ⇒ 退到"**纯会话 root**"：
   在窗口内发布 `su` 并把窗口关掉（`enforce=1`），接受"会话内可用、重启即失"——这已经满足
   "锁定态 + 不写 persist + 设备可用"的目标形态之一。
3. 把 `PAIRS=8` 与规范配方的差异**收敛**（`recipe/sync.sh` 的方向要定死：谁是真相源）。

---

## 5. 设备状态（本次之后）

- 运行期间**未重启**（`uptime` 连续；`bootreason=kernel_panic` 与 pstore 里的 oops 是 19:12 那一发的残留）。
- `getenforce=Enforcing`、`checkreqprot=0`；**蓝牙 `state: ON` / `crashed 0 times`**；`system_server`+`zygote` 在。
- 19:12 那一发（未修 TASK_LEAK、`PAIRS` 默认 48）**panic 重启**，崩点 `rt_mutex_adjust_prio_chain+0x1b0`
  （`waiter->lock == NULL`，`Comm: gl208`、`T1968` = consumer）；重启后自动 `enforce=1`，设备正常。
