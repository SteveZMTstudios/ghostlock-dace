# Round 61 — 凭据交换被证实拿到 uid 0；最后一个阻塞点是 SELinux 域

日期：2026-09-30 01:xx  ·  设备：TicWatch Pro 5 (dace) `C101X36101815`  ·  约束：bootloader 锁定、systemless/partitionless、不持久化

---

## 一、本轮的四条硬结论

### 1. 一个 boot 内可以成功走 **两次** walk（新增能力）

实现：同一个 16 KB frag page 里铺 **两套独立的路由树**（lock + waiter + fake task），
开关/偏移见 `target.h: LOCK2_OFF 0x2800 / W02_OFF 0x2A00 / FAKE_TASK2_OFF 0x2C00`，
运行时用 `select_route_slot(0|1)` 切换 `fake_lock/fake_w0/fake_task`。

实测（`gl_dace91/92`）：
```
[*] route slot=1 lock=ffffff803aabe800 w0=ffffff803aabea00 task=ffffff803aabec00
[*] mcast route won seq=1
[-] second write routed=1          ← 第二次 walk 完整跑完，无 panic
```

### 2. 两次 walk 必须用 **不同的 owner task**（关键）

`rt_mutex_adjust_prio_chain` 会 boost **锁的 owner**，也就是会就地改写
`owner->pi_waiters / ->pi_blocked_on`。两槽共用同一个 owner 时：
- walk 1 在该 owner 的 PI 树里留下一个悬空 waiter
- walk 2 在 `rt_mutex_adjust_prio_chain+0xfa8` 解引用该链接 → oops
  （fault `000015ffdd37c758`，`x27` = slot-1 lock，`x19 = 0xffffff8002bc26c0` = 共用 owner）

修法（`util.c`）：slot 0 用 `g_leaked_current`（我们自己那个 task，坏掉无所谓），
slot 1 用 `SLIDE_INIT_TASK`。需要 `GHOSTLOCK_TASK_LEAK=1` 才有第二个真实 task。

> 之前 slot-1 的第一版崩溃是 `kernel/locking/rtmutex_common.h:118 BUG_ON`（top_waiter），
> 换 lock 区域后变成 `+0xfa8` 的 paging fault，换 owner 后**消失**。

### 3. ★ 凭据交换确实拿到 **uid 0** —— 两个独立证据

**(a) 内核自己打出来的**：只写 `real_cred`(0x790) 时
```
kernel BUG at kernel/cred.c:459!     pc : commit_creds+0x47c/0x4e4     Comm: sh  PID 2779
```
`cred.c:459` 就是 `commit_creds()` 里的 `BUG_ON(task->cred != old)`。
也就是说 **8 字节写入原语确实落在了凭据指针字段上**，只是把 `real_cred` 与 `cred`
写成了不一致 ⇒ 下一次 `commit_creds()` 直接 BUG。
**⇒ 结论：必须两个字段都写（W2 + W2b 式的两发），这正是本轮两槽机制要解决的问题。**

**(b) 子进程退出码位图**（`gl_dace92`，`exit=(bits|128)&0xff`）：
```
[-] ORACLE child exit: exited=1 code=131      →  bits = 1 | 2 | 128
     bit0(1)   getuid()==0                 ← 内核确认是 root
     bit1(2)   /sys/fs/selinux/enforce 以 O_WRONLY 打开成功
     bit2(4)   向 enforce 写 "0" 被拒
     bit3(8)   建不了 /data/local/tmp/glroot.info
     bit4(16)  建不了 /data/local/tmp/su
     bit5(32)  AF_UNIX 监听 socket 绑不上
     bit7(128) execve("/system/bin/sh") 尝试过且失败
```

### 4. 因此最后一个阻塞点 = **换上的 cred 带的是 init_cred 的 SELinux 域（u:r:kernel:s0）**

在 **enforcing** 下，这个域：能打开 enforce 节点但**写不进去**（`security { setenforce }`
被 avc 拒），建不了 /data/local/tmp 里的文件，绑不了 unix socket，exec 不了 `/system/bin/sh`。
**uid 0 + 全部 capability 都已经到手，缺的只是"域"。**

---

## 二、意图中的修法（已实现并跑了两轮，未完成）

顺序换成：**W1 先用 slot 0 把政策关掉 → W2 用 slot 1 换 cred**，这样被 root 的子进程
醒来时是 **permissive**，上面那 6 个 bit 全都应该能过。

`gl_dace93`：W2 阶段前 `select_route_slot(1)`（`main.c`）。

实测两轮：
| 轮次 | W1(slot 0) | W2(slot 1) |
|---|---|---|
| CHAIN.log | route won 但 store 未落（`Write 1 failed`，enforce 仍 1） | 未跑到 |
| CHAIN2.log | **成功**（`[+] SELinux permissive`，`Write 1 complete`） | `route slot=1 …` 后设备掉线，新签名：`fault at 000000000000000a`（近 NULL） |

### 下一轮的第一个假设（很具体）

**页内容是在 W1 的 prepare 阶段一次性写好的**，所以 chain 里 slot 1 的
`write_pc/write_right/write_left` 装的仍是 **W1 的值**（target=`&selinux_enforcing`、
value=`page+0x100`），而 W2 需要的是 target=`child+0x798`、value=init_cred。
独立两发（`gl_dace91/92`）之所以成功，是因为两发 target/value 恰好相同。

⇒ 要么让 `prepare_skb_payload` 的 slot 1 装 **W2 的值**（需要把 W2 的 target/value
在 prepare 时就确定下来，即把子进程 fork 提前到页准备之前），
要么在 W2 前**重新 prepare 一张页**（现在已知一个 boot 能走两次 walk，值得试）。

---

## 三、外部接入（已实现，随 root 一起生效）

`child_root_payload()`（`main.c`）在 uid==0 时做：

| 产物 | 作用 |
|---|---|
| `/sys/fs/selinux/enforce` = 0 | 先关政策；permissive 后所有 fd 恢复可用 |
| `/data/local/tmp/glroot.info` | 环境清点（pid/uid/sid/enforce/root_manager） |
| `/data/local/tmp/glroot.hook.sh` 或 `/data/adb/glroot.hook.sh` | **可插拔接管点**：存在即以 root 执行 —— 根管管理器（Magisk / KernelSU 模块）的接入缝 |
| `/data/local/tmp/glroot.sock` | AF_UNIX 监听；每次连接 fork 一个 root `sh -i` |
| `/data/local/tmp/su` | shim：`exec /data/local/tmp/gl --connect "$@"`，普通工具直接调 su |
| `gl --connect [-c CMD]` | 主机侧对接：把 stdio 接到 root 监听（`./gl93 --connect -c 'id; getenforce'`） |
| `GHOSTLOCK_ADB_ROOT=1`（可选） | `setprop service.adb.root 1` + `ctl.restart adbd`，把 `adb shell` 变 root（延迟后台执行，因为会切断当前会话） |

设计意图：**让它当"上游"而不是终点** —— root 一旦进来，Magisk/KSU 模块（或任何脚本）
通过 `glroot.hook.sh` 接手 `su` 控制，我们的 socket/`su` shim 只是保底通道。

---

## 四、当前状态

| 项 | 状态 |
|---|---|
| W1 permissive | 可用（`gl_dace49`；本轮 CHAIN2 里落地） |
| 一次 boot 两次 walk | **已实现且实测通过**（两槽 + 两个 owner task） |
| 凭据写入 | **已证实生效**（`cred.c:459` BUG + 退出码 bit0） |
| 子进程 uid 0 | **已达成**（bit0=1） |
| root shell | 未达：换上的 cred 落在 kernel 域，enforcing 下什么都做不了 |
| 外部钩子 | 代码就绪（socket / su shim / hook 脚本 / `--connect` / adb root 可选） |

设备保持 bootloader 锁定、无持久化；每次失败都是可重启恢复。全程只操作
`-s C101X36101815`（用户手机未触碰）。

## 五、产物

- 二进制：`gl_dace88`（两槽+payload+hook）、`gl_dace89/90`（特权判据/census）、
  `gl_dace91`（两个 owner task）、`gl_dace92`（位图退出码）、`gl_dace93`（W2 走 slot 1）
- 日志：`TWO2.log` `TWO3.log` `TWO4.log`（code=131）`CHAIN.log` `CHAIN2.log` `RC3.log`
- 转储：`pstore/dmesg-latest.txt`（cred.c:459）、`pstore/dmesg-2nd-slot1.txt`（+0xfa8）、
  `pstore/dmesg-chain-w2.txt`（fault 0xa）
- 工具：`dev.sh`（健壮 adb 助手）、`build_gl.sh`（固定构建命令行 + SHA256 记账）
