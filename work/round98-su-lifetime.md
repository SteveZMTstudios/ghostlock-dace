# Round 98 — `su` 的生命周期：只在能用时存在（gl166）

用户要求（2026-10-03 03:1x）：
> 让 su 文件只在能用（成功）时存在，重启自动消失，未成功也不存在，
> 或者因为某种原因进程自己死了也消失。

## 核心思路：有效性不是文件的属性，是**监听者**的属性

一个文件无法知道自己还有没有后台。所以把"有没有监听者"变成**内核可判定**的东西：

| 机制 | 谁做 | 为什么可靠 |
|---|---|---|
| **存活令牌**：监听者对 `<home>/.gllive` 取 `flock(LOCK_EX)` 并**终身持有** | payload 的监听进程 | 内核在**进程死亡时自动释放**（SIGKILL 也算），重启后锁也不存在 ⇒ "锁是自由的" ⟺ "没有 root 通道"。无需心跳、无需超时、无需防 PID 复用 |
| **第二信号**：`.glpid` 里的 pid 必须存在 | payload 写 | 便宜、独立于锁 |
| **客户端把关**：`--connect` 先测上面两条；不满足就**先删掉自己的产物再报错退出(3)** | `su` → `gl` 客户端（shell 域） | 把"僵尸 su"变成"第一次用就消失 + 明确说明" |

配套两处清理：
- **工具启动即预清**（shell 域，可以删 `su`/`glroot.info`/通道文件）；
- **payload 启动再清一次**（此时 W1 的 permissive 窗口还在，**只有这时**才能删掉
  `initialized=0` 期间产生的 unlabeled 残留，例如 `glroot.sock`——实测 enforcing 下
  `rm: glroot.sock: Permission denied`）。

## 传输入换成了文件类（这才是 enforcing 下唯一可行的形状）

设备实测（03:14，enforcing）：

| 操作 | 结果 |
|---|---|
| shell 建/写/读/删 `/data/local/tmp` 里的 `shell_data_file` **普通文件** | **全部允许** |
| shell 连 `shell_data_file` 的 **sock_file** | **拒绝**（`{ write }` 检查在 socket 文件本体上，与对端域无关） |
| kernel 域 `search /data/local/tmp`（enforcing） | **拒绝** ⇒ 按路径轮询 = 失败 + 审计洪水 |
| shell 删 root 所有的 `su` / `glroot.info` | **允许**（目录可写） |
| shell 删 unlabeled 的 `glroot.sock` | **拒绝** |

⇒ 通道 = `.glreq`(0666, 客户端写) → `.glout`(0666) → `.glstate`(0666)，
payload **在 permissive 时 open 一次并保留 fd**，之后只用 `pread`/`write`
（SELinux 只在 open 判权，后续不再检查）。轮询**自适应**：忙时 50 ms，闲 2 s 后降到 250 ms
（避免在手表上永久 20 次/秒唤醒）。

**重要修正**：02:5x 那次 1942 条 `{ search }` 洪水，来自 gl165 的**按路径轮询**版本
（`open()` 每 50 ms 一次）。当前源码已是 fd 版；本次测试期间 AVC 增量 = **0**。

## 验证（不点火，用 `work/tools/lkhold.c` 造"监听者活着/死了"）

`lkhold` = 20 行静态 arm64 程序，像 payload 一样对 `.gllive` 持锁 N 秒。

| 场景 | 命令 | 期望 | 实测 |
|---|---|---|---|
| **A 没有监听者** | `./gl166 --connect -c "id -u"`（只有假产物） | rc=3 + 全部删除 | `no live root channel ...` / `removed 7 stale artifact(s)` / rc=**3** ✓ |
| **B 监听者活着** | `lkhold .gllive 45 &` 后同样调用 | 放行、**不得删除** | 走到 `socket ... Permission denied -- using the file channel`，7 个文件**原样保留** ✓ |
| **C 监听者被杀** | `kill -9 <lkhold>` 后同样调用 | rc=3 + 全部删除 | `removed 7 stale artifact(s)` / rc=**3** ✓ |
| **D 启动预清** | `./gl166 --dry-run`（不写内核） | 清掉旧产物 | `startup: purged 7 stale artifact(s)` ✓ |

回归：测试期间 AVC 增量 0；`enforce=1 checkreqprot=0`；system_server + zygote 存活；无 gl 残留。

## 仍然存在的残余（诚实列出）

1. **未成功 = 不留新产物**：链路失败时 payload 不运行 ⇒ 不发布；旧产物由
   "工具启动预清" + "客户端首次使用自删" 兜住。若两者都没发生，`su` 会短暂存在但**不可用**，
   而它一说谎就会被客户端拆穿（rc=3 + 自删）。
2. **unlabeled 残留**（如 `glroot.sock`）**只有 permissive 窗口能删**。
   若某次运行连 W1 都没落地，它就只能留到下次。根治办法是奇偶守卫保证 `initialized` 有效
   （gl155+ 已改回上游判据），使新产物从一开始就带正确标签。
3. **`su` 可用 ≠ enforcing 可用** —— 现在两者都成立（文件通道在两种状态都工作），
   但这条只在**下一次真实运行**里验证过才算数：目前"存活判据"和"文件通道"分别验过，
   **端到端（payload 真的持锁 + `su -c id` 返回 uid=0）还没验**。
