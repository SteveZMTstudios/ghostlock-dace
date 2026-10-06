# Round 64 — FBE 解锁状态对稳定性的影响：BFU 可靠 / AFU 直接注入必崩

日期：2026-09-30 11:15–12:15 · 设备：TicWatch Pro 5 (dace) `C101X36101815`
约束：bootloader 锁定、systemless / partitionless、不持久化
被测二进制：`gl_dace97`（链接：`GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 GHOSTLOCK_W2_SECOND=realcred`）

---

## 一、结论先行

| 组 | 状态 | 试验 | 结果 |
|---|---|---|---|
| **BFU**（重启后**不**解锁） | `RUNNING_LOCKED` | 4 次 | **4/4 ROOT**（每次 10–20s 完成） |
| **AFU**（已解锁） | `RUNNING_UNLOCKED` | 3 次 | **3/3 CRASH**（都在首轮 walk 附近） |

**"解锁后不稳"不是错觉，是可复现的。** 而且根因不在权限，在**内存**。

### 可用做法（已实测）
```
1) 重启，停在锁屏（BFU，不要解锁）
2) 注入：GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 GHOSTLOCK_W2_SECOND=realcred ./gl
3) 解锁（输 PIN）
4) 用 /data/local/tmp/su —— root shell 照旧可用
```
验证（解锁后实测）：
```
state=RUNNING_UNLOCKED   enforce=0(Permissive)
socket=srw-rw-rw- root root .../glroot.sock    server 进程 UID=0
su -c → AFU-SU:uid=0:enforce=Permissive
读 /data/adb ✔   读 CE 存储(/data/system/users/0/settings_secure.xml) ✔
```

---

## 二、AFU 的失败机制（有寄存器级证据）

### 崩点
```
afu1: pc=rt_mutex_adjust_prio_chain+0x4b8   fault=0000007fd5b2402b (用户态地址)
      x27=ffffff804089ce80 (= 我们的 fake_lock，页 0xffffff804089c000 + 0xE80)
      x19=ffffff80317c8000 ← 被遍历的却是**另一页**
afu2: 同样签名（prep 一次就成、spray 全部正常、payload ready，然后 seq=1 当场崩）
afu3: 同一签名，但**先 W1 落地**（permissive），再在 W2 的那一页崩
```

### 机制
`prepare_kernel_page` 的取页方式 = **先释放一块 order-2（16 KB）块，再用 `sendmsg` 让内核从 buddy 里取一页当作 frag page、并填入我们的 skb 内容**。
- 抽中：我们的内容真的落在"leak 到的那块"里 → walk 读到的 `lock->waiters` 等字段都是我们写的 → 成功
- 抽不中：`sendmsg` 拿到的是**另一块**，我们内容去了别处，而 leak 指的那块被系统别的分配拿走 → walk 顺着该块里的**外来数据**走 → 解引用到用户态地址 → oops

### ★ 关键：每次 prepare 是一次独立抽签
`afu3` 的会话把这点演示得很干净：
```
prepare_kernel_page ok attempt=2 → route won seq=1 → [+] SELinux permissive → Write 1 complete   ← W1 那页是好签
W2: cred attempt 1/1 → prepare_kernel_page ok attempt=1 → 崩（同一签名）                          ← W2 那页是坏签
```
整条链需要 **2 次 prepare**（W1 一页、W2 一页），AFU 下两次抽签几乎必然输一次。
另外注意：`attempt=N` 是 prepare **内部**的重试计数，失败是**安全**的（返回 0 再来）；
真正致命的是"prepare 报成功、但页已被抢"——它没有任何校验能发现。

### 为什么 AFU 更差
解锁后 CE 存储挂载、后台应用/服务开始跑，分配活动显著增多 ⇒ 在
`close(memfd_leak)` 到 reclaim `sendmsg` 这个极短窗口里"抢块者"变多。
BFU 时系统近乎静止，所以 4/4 全中。

---

## 三、本轮附带修掉的两个"假数据"来源（都在我的实验脚架里）

1. **重启竞态**：`adb reboot` 在设备真正重启前就返回，`sys.boot_completed` 可能读到**上一次 boot 的 1**
   ⇒ exploit 被扔到正要重启的机器上 ⇒ 记成 CRASH。
   修法：`dreboot` 快照 `/proc/sys/kernel/random/boot_id`，`dwait` 必须等到 **boot_id 变化 + boot_completed=1**。
2. **判定 grep 永不匹配**：日志行带 ANSI 颜色码，真实字节是 `[+]` + `ESC[0m` + `SELinux permissive`，
   而我的模式里写了空格 ⇒ `perm` 恒为 0 ⇒ 成功的试验被标成 `root-under-enforcing`。
   另外 `d 'ls ...'` 是把整串当一个 argv 传给 adb（`unknown command`），要用 `ds 'ls ...'`。
   修好后回算 BFU 三份日志：**三条都是 ROOT**（`perm=1 routes=3 second_write routed=1 uid=0(root)`）。

> 教训：这两处都会把"成功"记成"崩溃"，正是它让最初的数字看起来毫无规律。

---

## 四、稳定性改进：下一步的设计（未实施）

**"一张页、三槽、自指目标"** —— 把整条链压到**一次 prepare**：

```
slot0: W1 的节点   → target = selinux_state.enforcing, value = page+0x100
slot1: W2a 的节点  → target = 本进程 cred(+0x798),      value = init_cred
slot2: W2b 的节点  → target = 本进程 real_cred(+0x790), value = init_cred
一次 prepare → walk slot0 → walk slot1 → walk slot2 → 本进程 uid0 → 直接跑 payload
```
要点：
- **不再 fork 子进程**：目标是**我们自己**的 cred（`g_leaked_current` 已知），
  所以三个 target/value 在 prepare 时全部已知 —— 这是"一页搞定"的前提。
- 需要给 `prepare_skb_payload` 加**按槽写入不同节点**的能力（现在两槽写的是同一份），
  并加第三个槽（空闲区 0x1B00–0x2800 可放 lock/waiter/task 一套）。
- owner 仍按**每次 walk 一个不同 task**（`gl_dace98` 的 owner 池已实现）。
- 收益：抽签次数 **2 → 1**，AFU 下成功率从 ≈p² 提到 ≈p。

**已在手但未用的另一件**：`gl_dace98` 的 owner 池 + 允许 W1 重试（默认 15 次），
能提高"W1 落地"的概率，但对"页被抢"这种崩**无效**（崩发生在 walk 里，重试机会都没有）。

其它未测的缓解手段（按性价比）：
1. 注入前 `am kill-all`（减少抢块者）——一行命令，值得先试。
2. 增大 reclaim 的 sends/pairs（提高"某一次 send 正好拿到目标块"的概率）。
3. 注入前一并停掉后台 dexopt/媒体扫描类作业。

---

## 五、产物

- 试验脚架：`work/fbe_trial.sh`（单次试验，boot_id 感知重启、FBE 状态打标、早退、verdict 分类）
  `work/fbe_reclass.sh`（用修正后的分类器回算历史日志）、`work/dev.sh`（已重写）
- 账本：`work/fbe_tally.txt`（BFU 3 条 + AFU 3 条 + 1 条 BFU 注入）
  `work/fbe_tally_pre-harnessfix.txt`（脚架修好前的 2 条，不可信）
- 日志：`trial_bfu{1,2,3}.log`、`trial_locktime.log`、`trial_afu{1,2}.log`、`trial_afu3-flush0.log`
- 转储：`pstore/dmesg-afu1.txt`（`+0x4b8` + 外来页寄存器）、`pstore/dmesg-afu3.txt`
- `gl_dace98`（owner 池，编译完成、未上机）
