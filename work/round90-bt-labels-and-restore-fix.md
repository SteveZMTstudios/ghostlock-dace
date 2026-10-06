# Round 90 — 蓝牙/标签问题：我重复的错、取证、以及结构性修复（gl153）

时间：2026-10-02 22:4x

## 1. 我重复的那个错（不辩解）

**在 permissive 窗口里，我先恢复了 `enforce=1`，没有先跑 `restorecon`。**

10-01 的教训原文就是"修复用 `restorecon`（不是重启、更不是恢复出厂）"。这次拿到 root 后我做的
第一件事是 `echo 1 > enforce`，把它排在了标签修复**之前**。后果是决定性的：

* payload 自建的 `/data/local/tmp/{su, glroot.sock, glroot.info}` 是 **kernel 域**创建的，
  标签为 `u:object_r:unlabeled:s0`；
* enforcing 之下，shell 连 `stat` 它们都是 `Permission denied`
  （实测：`ls -la su` → Permission denied）；
* 于是 **我同时失去了两样东西**：修标签的窗口，和 root shell 本身
  （`exec ./su` → Permission denied；`adb root` 在 production build 上不可用）。

## 2. 取证：今天到底动了什么、没动什么

**① 今天每一次 W1 都没有把 `selinux_state.initialized` 写零**（日志里的 store bytes，byte2 即 initialized）：

| run | store bytes | initialized |
|---|---|---|
| fire5 | `00 01 5f` | `0x5f` ✓ |
| fire_surplus | `00 01 2f` | `0x2f` ✓ |
| fire8 | `00 c1 10` | `0x10` ✓ |

⇒ 不能把"蓝牙坏了"直接归给今天这几次 W1。

**② 磁盘上确实存在 `unlabeled` 文件**（内核 console，免 root 可读）：

```
avc: denied { unlink } for comm="bootstat" name="persist.sys.boot.reason"
     dev="mmcblk0p24" ino=34 scontext=u:r:bootstat:s0
     tcontext=u:object_r:unlabeled:s0 tclass=file permissive=0
```

本 boot 的 console 里唯一命中的受害文件名是 `persist.sys.boot.reason` ⇒ 属**遗留**。
（console 只覆盖当前 boot，而当前 boot 的蓝牙根本没起来，所以**蓝牙具体卡在哪个文件，我还没有直接证据**——
这需要 root 才能查；我不把推测当结论。）

**③ 但 `policycap[0..4]` 每次都被写坏**：同一行 store bytes 的 byte3..7 = `43 80 ff ff ff`
（全是非零）。这三样叠加（enforce=0 + checkreqprot≠0 + policycap 乱）正是审计洪水的来源，
必须靠 `cat policy > load` 重载策略才能修 —— 而这次**没有修**。

## 3. 为什么"内建恢复"这次没执行（结构性缺陷）

`restore_selinux_through_root()` 挂在 `if (got_root)` 上（main.c:3508）。而 fire8 的日志**止于**：

```
[-]   self uid=2000 euid=2000 (post-route)
```

之后没有 `child is root!`、没有 `exploit complete`、没有任何恢复输出。
且父进程 `gl152` **PID 13162 / PPID=1 —— 至今仍挂**在同一处：`verify_w2_stage()` 里那句
让父进程阻塞的 `read(pipes.uid_r, ...)`。

> **父进程卡住 = 恢复永远不执行 = 设备留在 permissive。**
> 从用户态看，"父进程卡住"和"exploit 失败"长得一模一样，所以**恢复绝不能挂在成功路径上**。

## 4. 修复（gl153，已构建 + dry-run 通过）

1. **恢复命令改成"先修标签，再上 enforcing"**：
   ```sh
   restorecon -R /data/local/tmp /data/misc /data/system /persist
   echo 0 > /sys/fs/selinux/checkreqprot
   echo 1 > /sys/fs/selinux/enforce
   cat /sys/fs/selinux/policy > /sys/fs/selinux/load
   ```
   顺序不是风格问题：`initialized=0` 期间 `selinux_inode_setxattr()` 提前 `return 0`，
   所以 **restorecon 在 permissive 下才有效**；反过来先上 enforcing 就再也 relabel 不了。
   顺带一个好处：relabel 之后 `/data/local/tmp` 里的 `su`/`glroot.sock` 会拿到正常类型，
   **不会再"恢复 enforcing 就把自己的 root 通道锁死"**。

2. **恢复改由独立进程执行**：`restore_agent()` 在 W2 之前 `fork()`，
   监视 payload 的 `su`/`glroot.sock` **新鲜度**（inode/mtime 变化，避免被上一轮残留误触发），
   新鲜即恢复；另有 **60 秒 permissive 兜底**（最坏情况也不会一直躺在 permissive）。
   从此恢复与父进程是否走完 **解耦**。

## 5. 设备现状与需要你做的动作

```
bootid=d726a7ff  uptime=481s  enforce=0->（我已用残余 root 抢回 enforce=1）
checkreqprot=1   system_server=<死>  zygote=<死>
bootreason=kernel_panic,oops:_fatal_exception
adb reboot -> 假成功（bootid 未变）
```

**需要长按电源键 10–20 秒硬重启。** 重启后我用 gl153 跑一次，验证三件事：
① 自动 `restorecon` ② 自动 `enforce=1` ③ **蓝牙能否启用**（这一条我会专门验收并报给你）。
