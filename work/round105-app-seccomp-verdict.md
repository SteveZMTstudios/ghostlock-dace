# round105 — app 域 seccomp 阻塞：把它从"现象"变成"一组确定的事实"

2026-10-03 14:21–14:35。目标不是立刻修，而是**先把不确定性清零**——之前关于 app 域 seccomp 的所有说法
（round25/68）都是间接推断，而且已经错过一次（那次探的是 147，结论"setresuid 未被挡"被误当成"凭据操作没问题"）。

---

## 1. 新增工具：`--gidprobe`（零内核写入）

加在 `run_exploit()` 最前面的同级门（和 `--seccomp-probe` 一样，**在 `write_root_script()` 与 W1 之前**返回），
所以它和 `--dry-run` 一样安全。它逐条发起 syscall，用一个**专门的 SIGSYS 处理器**区分
"被 TRAPPED" vs "放行但返回错误"——这是普通探针做不到的（原来的容错处理器只打印、不区分）。

app 侧入口：`am start … --es mode gidprobe --ez autorun true`（jni_bridge 里加了 `gidprobe → --gidprobe`）。

## 2. 实测裁决（TicWatch Pro 5 / Android 13 / app 域 `uid 10089`）

环境：`Seccomp=2`、`Seccomp_filters=1`、`CapEff=0000000000000000`、`NoNewPrivs=0`。

| syscall | 结果 |
|---|---|
| `setregid`(143) `setgid`(144) **`setresgid`(149)** `setfsgid`(152) `setgroups`(159) `setreuid`(145) `setuid`(146) | **TRAPPED by seccomp**（逐条 `si_syscall` 核对） |
| **`setresuid`(147)** | **ALLOWED**，rc=-1 errno=1（EPERM，仅缺 capability） |
| `prctl(PR_SET_NO_NEW_PRIVS,1)` | ALLOWED，rc=0 |
| `prctl(PR_SET_SECCOMP, SECCOMP_MODE_DISABLED)` | ALLOWED 到 filter 层，**rc=-1 errno=22 (EINVAL)** |
| `prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER)` | 同上 EINVAL |

对照组：同一个二进制在 **shell 域**跑 `--gidprobe` → 8 个 setter **全部 ALLOWED**（只是 EPERM，没有 filter）。
⇒ 差异纯粹来自 app 域的 filter，不是内核配置。

## 3. 三条由此**确定**的结论

1. **app 域里唯一的凭据 syscall 是 `setresuid`。** 想改 gid 的七条路全断。
2. **没有任何用户态 API 能摘掉/关闭 filter。** `SECCOMP_MODE_DISABLED` 根本不是 `PR_SET_SECCOMP` 的合法取值
   —— 内核 `prctl_set_seccomp()` 只接受 STRICT/FILTER，其余一律 EINVAL。**"用 prctl 关掉 seccomp"是死路**，
   之前如果有人这么想过，现在有证据结束了。唯一能摘掉的是**内核侧**（W3 清 `TIF_SECCOMP`）。
3. 因此 payload 里那段"用户态归一化"（`gl_install_sigsys_tolerance` + setgroups/setresgid/setresuid）
   **在 app 域里注定只能成功三分之一**：`setresuid` 能跑，`setresgid`/`setgroups` 只会被跳过。
   这与实测完全吻合：`payload could not normalise creds: uid=0 gid=978702224` —— **uid 已经对了，只有 gid 是坏的**。

## 4. 重新界定问题：真正的杀手可能不是 gid

payload 注释里那条"gid 不对 → exec sh 会死"的证据来自 **2026-09-30**，而那次连 **uid 都是 0xFFFFFF80**。
现在 uid=0 已经正确、task 拿着 init_cred 的完整 caps。**gid 非 0 本身大概率不是致命的**
（内核判权限看的是 caps，不是 gid）。真正结束这次运行的是子进程的
`[!] FAULT sig=11 addr=0x0 pc=0 lr=28203c` —— **从地址 0 执行**，即调了一个空函数指针。

`lr=0x28203c`（用 gl169 的符号解析）落在 `select_offsets` 内部。一个寄存器说明不了问题，
所以已给 `gl_fault_handler` 加上 **x0..x30 + pstate + sp + 栈窗口**的转储（`gl171`），
下一次点火就能直接读出"是谁的空指针"，而不是靠猜。

## 5. 剩下的两条路（都需要一次受控点火）

* **A（零代码，最便宜）**：`GHOSTLOCK_PAYLOAD_DELAY`。payload 由**闹钟 tick** 进入、默认只等 6 秒就归一化，
  而 W3（清 `TIF_SECCOMP`）是**父进程**在后面做的。把延迟调大（app 侧已支持
  `--es runner_env "GHOSTLOCK_PAYLOAD_DELAY=30"`），如果 W3 能在归一化之前落地，**所有 setter 立刻恢复**。
  这一次点火同时会回答"W3 在 app 域到底有没有机会跑完"。
* **B（内核侧，更根本）**：让 W2 直接写一个**完整正确**的 cred（uid 与 gid 一起），不再依赖用户态补救。
  代价是改 W2 的写策略并重新验证几何。

**下一次点火的日志会同时给出两件事**：延迟实验的结果，以及崩溃点的寄存器现场。
在此之前不再新开理论。

---

## 6. 第一次带 `PAYLOAD_DELAY=30` 的点火（14:42）：延迟实验**无效**，但抓到了真凶

设备：bootid `39ea815d…`，链路真的跑起来了（`armed=true` 这次正常存活、receiver 正常触发、
`file channel ... in /data/user_de/0/io.github.ghostlock.dace/files` ← gl168 的修复在生效）。

```
[*] waited 11000ms for the cred pair (cred/real_cred now match)
[!] SIGSYS: syscall 159 blocked ...      [14:42:28.278]
[!] SIGSYS: syscall 149 blocked ...      [14:42:28.278]
[-] payload could not normalise creds: uid=0 gid=1138937744
[*] [T+23103ms] PI route done            [14:42:29.273]
[-]   self uid=10089 euid=10089 (post-route)   [14:42:29.274]
[!] FAULT sig=11 addr=0x0 pc=0 lr=282d34 fp=7fd8ab6c60 sp=7fd8ab6c40   [14:42:29.386]
[GLROOT] payload: doors open             [14:42:58.348]
F/libc: Fatal signal 31 (SIGSYS), code 1 (SYS_SECCOMP) in tid 5390 (sh), pid 5390 (sh)
[-] SELinux restore through root FAILED -- REBOOT NOW
```

### 6.1 延迟旋钮**在结构上就无效**
`GHOSTLOCK_PAYLOAD_DELAY` 那段 `sleep` 在源码里位于**归一化之后**（`main.c:2413`，而归一化在 `2384-2397`）。
所以调大它根本管不到 seccomp —— 这条假设**当场作废**（要靠它必须先改代码把等待挪到归一化之前）。

### 6.2 真凶：`retry_write_stage` 调了 NULL 的 verify 回调（**与 seccomp 无关**）
寄存器转储（新加的 x0..x30 + 栈窗口**当场起作用了**）：

```
x0..x7 : 0000000000000000 0000000000000000 0000000000297ff0 ffffffffffffffff
         ffffffffffffffff 0000007fd8ab61fd 722d74736f702820 0a296574756f722d
x19 = ffffff8043e2cf90        ← 内核目标地址
x30(lr) = 0000000000282d34    ← 符号解析落在 retry_write_stage 内
```
`x6/x7` 是 ASCII 的 `" (post-r"` / `"-route)\n"` —— 就是上一行那句 `(post-route)` 的残骸，
说明崩溃紧跟在那句打印之后。`x0=x1=0` + `pc=0` = **调用空函数指针**。

对上了 `main.c:4324`：

```c
int r2 = retry_write_stage("W2: real_cred (fresh page)",
                           g_child_task + TASK_REAL_CRED_OFF, 2, 15, 100000,
                           NULL, NULL, 0);        // ← verify = NULL
```
而 `retry_write_stage` 里 `verify(context)` **在每次写完后无条件调用**（还有开头 `attempt>1` 那处和结尾的
`return verify(context)`）⇒ verify==NULL 就是 pc=0。

**所以 app 域的链子是被端口自己的空回调崩掉的**，时间点在凭据归一化后约 1.1 秒，
**根本没走到 seccomp 相关的地方**。shell 流程没暴露它，大概只是因为没走到那个"第二发"分支。

**修法（gl173）**：加 `stage_verify_ok(verify, ctx) { return verify ? verify(ctx) : 1; }`，
三处调用点全部替换；语义＝"没有验证器"由调用方用 `g_last_write_routed` / 子进程 uid 自行判定。
回归：`--dry-run` 与 `--gidprobe` 都正常（`sh` 域 11 行、几何不变）。

### 6.3 另一个确凿现象：**exec 出来的 `sh` 被 seccomp 杀死**
`F/libc: Fatal signal 31 (SIGSYS), code 1 (SYS_SECCOMP) in tid 5390 (sh)` ——
这正是源码注释预言的"execve 重置 disposition，所以被 exec 的 shell 仍然需要 W3/TIF_SECCOMP 路径"。
也就是说 **W3 在 app 域里从没成功过**（日志里一条 `W3:` 都没有）。

## 7. 更正与两条新线索

* **探针自己的标签错误**：`SECCOMP_MODE_FILTER` 的兜底值我写了 1（实际 2），所以那行"FILTER"其实测的是
  STRICT。已修。修正后：`PR_SET_SECCOMP, FILTER(2)` → **EFAULT**（filter=NULL 真的走到了
  `seccomp_set_mode_filter`）⇒ FILTER 是合法模式；`DISABLED(0)` → **EINVAL** ⇒ **仍然没有任何 prctl 能摘掉 filter**。
  （顺带：seccomp filter 只会叠加、只能变严，自己装一个更宽松的 filter 也救不了。）
* **一条尚未验证的思路**：Linux 里 `execve()` 在"进程会获得特权（setuid / file-capability）且
  `no_new_privs` 未设"时会**丢弃 seccomp filter**。所以如果设备上存在带 file capability 的可执行文件，
  exec 它就可能把 filter 甩掉 —— 那之后所有 setter 都回来。**未测**，但这是目前唯一看得见的纯用户态出口。
* 设备已恢复：`enforce=1 checkreqprot=0`、bootid `e276ab16…`、`payload=0`、`armed=false`（未循环）。
