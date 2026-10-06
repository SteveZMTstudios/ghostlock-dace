# Round 74 — AFU 解决方案：两个叠加问题 + 一次跑出结论的实验

日期：2026-10-01 16:5x
前提（Steve）：上游连 untrusted_app 域都能直接拿到 root ⇒ AFU 条件本身不是死结，
是端口在某处偏离了上游。

---

## 1. 与上游逐行对照的结论（本轮新增）

把上游 `very-not-stable-dev` 的 `support/util.cpp` 全文拉出来（740 行）与本端口
`util.c` 逐段对照后，**prepare/reclaim 窗口的结构本身已经对齐**：

| 环节 | 上游 | 端口 | 判定 |
|---|---|---|---|
| leak 子进程生命周期 | waitpid(WNOHANG) 循环等退出 → 才 `close(leak_fd)` | 同（util.c:1941-1953） | ✅ 一致 |
| pcp shaping socketpair | 1 个，send 65536 后关 | 同（SKB_SEND_SIZE=20096） | ✅ 结构一致 |
| 批量关 memfd | 每 slab 关 1 个（stride） | 同（util.c F3 段） | ✅ 一致 |
| `pin_to_core` + yield×4 | 有 | 有（util.c:2070） | ✅ 一致 |
| reclaim | 1 对 × 4 次 sendmsg（MSG_DONTWAIT） | 48 对 × 64 sendmmsg（扫 sweep） | ⚠️ 端口加宽 |
| presteal（D1） | **没有** | 持有/释放 ~1040 块 | ⚠️ 端口独有 |
| flush bursts（D2/D3） | **没有** | bit0 载重（BFU FLUSH=0 必崩） | ⚠️ 端口独有 |
| 目标块几何 | order-3（32 KiB） | order-2（16 KiB，被 dace 的 mm_struct cache 决定） | 结构性差异 |

**结论：窗口内不存在"漏抄上游"的机制。** leak 释放发生在我们 pin 的 CPU 上（孩子
已被 waitpid 收尸，memfd 是最后一个引用，close 在我们的 syscall 里）——跨 CPU PCP
假说也不成立。上游在 AFU/ appartement 域能赢，靠的不是某个我们缺的步骤，而是
**上游的 W2 写法在内容条件下落点正确**。

## 2. AFU 的两个叠加问题（证据链）

### 问题 A：walk 可靠性 —— 机器状态问题，**已有已验证解法**

* 12:05 的 AFU run（`quiet_afu.sh`：关 wifi/BT + `am kill-all`，alloc=34/s）：
  **W1 attempt=1 赢、W2 也 route won、走到 "child is root!"**。
* 之后所有 AFU 失败 run（15:00/15:22/15:5x/16:1x/16:2x/16:3x）都**没有跑这套消抖**，
  只靠 settle gate——settle 只等 churn 下降，**关不掉正在 crash-loop 的蓝牙栈这类
  定时炸弹**。
* **⇒ A 的解法 = quiet 配方 + settle，双保险。** 12:05 已证明可行。

### 问题 B：W2 写方向 —— 端口 base 固有，**swapcred 系是从未真正测过的解**

* BFU：同一段代码 `W2_SECOND=realcred` 把孩子真的变成 uid=0（02:57 全链 ROOT-OK）。
* AFU（14:41，walks 都落地、无 panic）：`child uid = 0xffffff80`
  = init_cred 指针的高半 —— **store 落偏了**（内容条件分支走向了别的槽）。
* A/B（16:2x）：gl130（老）与 gl137（新）在 AFU 行为一致 ⇒ 不是本轮改动的回归。
* 关键：**swapcred 实验（16:3x）根本没测到**——它死在更早的 W1 walk（机器不安静）。
* 端口代码注释（main.c:530-537）写得明白：**"this port's write lands on `target`
  only when `*(target+8) != 0`"** —— 落点是**内容条件**的，而 AFU/BFU 的 slab 内容
  状态不同（425 vs 210 进程，`cached_requested_key` 等邻居字段不同）⇒ 同样的
  fake node 在两种机器状态下走不同的 `__rb_change_child()` 分支。
* `swapcred`（role-swapped：ADDRESS-8 进 fake_right、DATA 进 target）是端口内置的
  方向纠正，但**它只修 real_cred（0x790）**——而 `getuid()` 和全部权限检查读的是
  **`task->cred`（0x798）**。就算 swapcred 完美落地，getuid() 仍是 2000。

**⇒ 本轮新增 `swapcred8`**（gl138）：role-swapped 写瞄准 cred-8（=child+0x790，
落到 0x798）。配套 `W2_SECOND=realcred`：cred 槽被写成 init_cred 之后，第二发
（普通摆法）打 0x790 时内容条件 `*(0x798) = init_cred ≠ 0` 成立 → 落在 real_cred。
**一发 run 换掉 cred 对的两个半边。**

## 3. 决战实验（afu_final.sh / gl138）

```
quiet(wifi/BT off, am kill-all) → settle → W1（默认路径，12:05 已证）
→ W2 stage = swapcred8（init_cred → task->cred 0x798）
→ W2 second = realcred（init_cred → real_cred 0x790，内容条件已被 stage 满足）
→ child uid=0 → payload → root script → magisk 30700 handoff → enforcing restored
```

**判据**：`child uid = 0 (0x00000000)`；`[+] magisk handoff ready`；`magiskd>0`；
`su -c id` = uid=0；`enforcing restored`（20 s 内）。

**分支计划**：
* uid=0 → 全链验收（§8 清单前后各一遍）。
* uid=2000 → swapcred8 的 store 也没落地 ⇒ 内容条件在 AFU 恒不成立 ⇒
  下一步做 W2 专用页（upstream 的 stash/activate prebuilt，§16 方案），
  让 second/stage 打在一个内容可控的页上。
* uid=0xffffff80 → 与 14:41 同签名 ⇒ swapcred8 走了与普通摆法相同的错误分支
  ⇒ 直接跳到 stash/activate。
* panic → 归档 pstore，回到问题 A 的消抖强度（可能需要连 wifi 探测都关）。

## 4. 风险控制

* swapcred8 的 store 目标恒在孩子的 task_struct 内（0x798），无内核镜像写风险
  （shape B 事故的守卫 `in_direct_map()` 对 second write 仍然生效，main.c:572）。
* 跑完立即核对 enforce；若留 permissive 立即 reboot（契约不变）。
* 每次只动一个变量：本轮唯一新变量 = `W2_TARGET=swapcred8`。

---

## 5. 实测结果（17:0x）：quiet 配方被击穿

afu_final.sh（gl138 + swapcred8）：settle 210s 后 32 pages/s 安静点火 →
W1 页 prepared attempt=1（`00 81 6d`）→ walk 进入（shape=A 三元组正确）→
**panic（第 6 次）**。

**否定性结论**：quiet 配方不足以保证 AFU walk 生存。12:05/14:41 的两次成功
是概率性的（~2/9），不是配方性的。settle 只降噪，不提供页所有权保证。

**⇒ 主线收束到 §16：stash/activate prebuilt 页保活**——把 payload 页连同
memfd + reclaim sockets 钉住直到 walk 结束，消除 prepare→walk 之间的被偷窗口。
swapcred8（问题 B）已就位，A 修好后一发验收。
**页保活落地之前不再跑 AFU 实验。**
