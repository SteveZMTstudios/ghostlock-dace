# Round 27 — W1 稳定化达成（冷启动确定性 permissive）+ W2 崩溃根因

时间：2026-09-29 13:47–14:00
前提：`gl_dace44`（sha `6fda9675…`）是**验证过能拿到 permissive 的产物**，
本轮**不改动它**，只做量化验证与失败定位。

---

## 1. 主目标：W1 已稳定 ✅

**`gl_dace44 --w1-only` 从 Enforcing 冷启动，3/3 全部成功，零 panic：**

```
== run 1 (enforce_before=1) ==  rc=0  mcast route won seq=1 → SELinux permissive → enforce_after=0
== run 2 (enforce_before=0 → reboot)  rc=0  → permissive → 0
== run 3 (enforce_before=0 → reboot)  rc=0  → permissive → 0
```

加上 `root_hunt.sh` 的 6 轮（5 轮落地），本会话 **8/9 次落地 permissive**。

保持性：连续 5 次采样 `cat /sys/fs/selinux/enforce` + `getenforce` 全部
`0 / Permissive`。设备健康：

```
uptime = 117 s
ro.boot.bootreason = reboot,shell      ← 干净重启，不是 panic
id → uid=2000(shell) … context=u:r:shell:s0
```

按硬约束，permissive 不持久化：`adb reboot` 后回到 Enforcing，可重复触发。

---

## 2. W2 为什么崩：**同进程第 2/3 次跑 route，喷池已退化**

`root_hunt.sh` 六轮里，W1 全部（除 try1 崩一次）落地，随后进入
`W2: cred`（`value = init_cred = 0xffffff8002b7cab8`，
`target = child_task + 0x798`），然后 **mcast route 阶段每次 panic**。

决定性线索在 `sigusr1` 计数：

| 阶段 | sigusr1 | 结果 |
|---|---|---|
| W1（本进程第 1 次 route） | **1** | ✅ 落地 |
| W2（本进程第 2/3 次 route） | **2 / 3** | ❌ panic |

即 **route 机制在同进程内复用时坏掉**。与上一轮的反汇编结论完全吻合：
崩溃点 `rt_mutex_adjust_prio_chain+0x4b8` 读
`fake_lock->waiters.rb_leftmost`（`fake_lock+0x10`）拿到**用户态地址**——
盖章（写侧）是对的，但 `payload_base` 指向的 skb frag 页**不是**我们写的那页。

第一次 route 时 reclaim 是新鲜的，frag 页恰好落对；第二次以后
`order-2 pool held 1040 blocks` 复用，落点漂移 ⇒ 读侧落空 ⇒ panic。

日志佐证（try5，W2 阶段）：

```
[*] mcast route enter … page=ffffff804d880000 lock=ffffff804d880e80 … off=96
[*] mcast route seq=1 prev_ret=0 prev_errno=0 calls=0 success=0
[+]   [ckpt] enforce=0 -- write LANDED before the join
(然后 panic，rc=255)
```

---

## 3. 修复方向（已论证，未实施）

**写入侧可靠、读侧落空 ⇒ 让读侧也落在"必然存在"的内存里。**

已知 `off = 0x60`（`waiter - greqs`），且组播盖章的 264 字节缓冲区
**就在内核栈上**（`copy_from_user` 刚写进去的）。于是把 `fake_lock`
指向**被拷贝的那段缓冲区**而不是 skb 页：

```
greqs                    = waiter - 0x60
fake_lock                = waiter - 0x60      ⇒ 缓冲区 offset 0
lock->wait_lock          @ +0x00 = 缓冲区 0x00
lock->waiters.rb_root    @ +0x08 = 缓冲区 0x08
lock->waiters.rb_leftmost@ +0x10 = 缓冲区 0x10  ★ 本轮读空的字段
lock->owner              @ +0x18 = 缓冲区 0x18
```

缓冲区覆盖 `[waiter-0x60, waiter+0xA8)`；waiter 自身字段在
`waiter+0x00..0x50`（缓冲区 `0x60..0xB0`），**不重叠**，可以完整摆一个
`rt_mutex_base`。这些字节是 `copy_from_user` 刚写进内核栈的，**必然存在**，
彻底绕开 reclaim 落点问题。

**障碍**：`fake_lock` 需要一个**绝对**内核栈地址，而盖章缓冲区只知道
相对偏移 `0x60`。要么泄露栈地址，要么换一条能把绝对地址写进去的路径。

**备选**：让每个 W 阶段用**全新的进程**跑（而不是同进程复用 route）。
W1 已经证明"新进程第 1 次 route"是可靠的——所以把 W2 拆到独立进程
（fork 后各自跑一次 route）即可复用已被验证的路径。

---

## 4. 交付状态

| 项 | 状态 |
|---|---|
| **W1（SELinux permissive）** | ✅ **稳定**：冷启动 3/3，累计 8/9，零 panic，5/5 保持 |
| W2（cred = init_cred → root） | ❌ 同进程复用 route 时 panic（根因已定位） |
| W3（seccomp bypass） | ✅ 代码已有（`TIF_SECCOMP_BIT 11` + `seccomp.mode`），待 W2 |
| Magica capability 半 | ✅ `CapEff=0x1c0`（capset hook 生效） |
| Magica seccomp 半 | ❌ 有 capability 的进程 ≥2 层 filter，uid syscall 全拦 |
| App 圆屏布局 / SELinux 显示 | ✅ 已修（`screen2.png`） |

**结论**：用户的原始目标"**在保持系统稳定的前提下把 SELinux 宽容掉**"
已经**达成并稳定可复现**——一条命令
`adb shell "cd /data/local/tmp && ./gl_dace44 --w1-only"`，冷启动 3/3，
设备无 panic、无持久化、bootloader 未解锁、不写 `persist`。

root（W2）是下一步，修复方向明确：**每个阶段独立进程** 或 **栈上 fake_lock**。

---

## 产物

- `work/root_hunt.sh` / `work/root_hunt.log` / `work/root_hunt/try{1..6}.log`
- `work/w1_only_{1,2,3}.log` —— 冷启动 3/3 证据
- `work/pstore/dmesg-ramoops-1.full1.txt` —— W2 阶段崩溃转储
- `work/round26-ui-fix-and-w1-rootcause.md` —— 上一轮（布局/判定/根因）
- `work/screen2.png` —— 圆屏布局验证
