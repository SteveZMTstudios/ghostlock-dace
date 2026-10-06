# 为什么是 2/10：把"运气"拆成可机械核对的机制（2026-10-03 02:2x）

## 0. 先说结论

不是 reclaim 抽签、不是"设备不够安静"。**整条链的失败几乎全部来自两个端口自造的缺陷 +
一个我被自己写错的门控**，它们让 10-03 的第三发（`real_cred`）在大多数情况下**根本不可能成功**。

修掉之后，**记录在案的运行是 3/3**（gl157 / gl158 / gl160）。

---

## 1. 决定性统计：route 从来没有"跑了但输"

对 `work/` 全部日志（含 10-01 归档）统计每一条 `mcast route done=` 行：

| 组合 | 次数 |
|---|---|
| `done=1 calls=1 success=1`（消费者跑了并且赢） | **120** |
| `done=0 calls=0 success=0`（消费者**压根没跑**） | **2** |
| `calls=1 success=0`（跑了但输） | **0** |

⇒ **"route 竞赛输掉"在本机从未发生过。** 只要 route 机制真的启动，它就赢。
所以 round79 那套"安静度决定胜负"不是当前 BFU 状态下的限制因素（至少不是主因），
真正的限制是**"route 有没有被启动"**和**"链路有没有给它机会"**。

---

## 2. 逐次运行的阶段表（`night20261003/*.log` + `fire*.log`）

| run | zone_free | W1 | W2-cred | W2-realcred | 结局 | 失败点 |
|---|---|---|---|---|---|---|
| fire14 | 171189 | ✓ | **✗** | – | 无 root | W2a route 没启动 |
| fire16 | 180501 | ✓ | ✓ | （被跳过） | 无 root | 见 §3-B |
| fire17 | 180805 | ✓ | ✓ | （同页，未启动） | 无 root | §3-A |
| fire18 | 173860 | ✓ | ✓ | （同页，未启动） | 无 root | §3-A |
| fire19 | 174886 | **✗** | – | – | 无 root | W1 route 没启动 |
| fire20 | 175174 | ✓ | ✓ | **✗ calls=0** | 无 root | §3-A |
| gl155 | 166468 | ✓ | ✓ | **✗ calls=0** | 无 root | §3-A |
| gl156 | 174059 | ✓ | ✓ | **新页，但 panic** | panic | §3-C |
| **gl157** | 170705 | ✓ | ✓ | **✓** | **ROOT** | – |
| **gl158** | 169241 | ✓ | ✓ | **✓** | **ROOT** | – |
| gl159 | 169991 | ✓ | ✓ | （被跳过） | 无 root | §3-B |
| **gl160** | 176178 | ✓ | ✓ | **✓** | **ROOT** | – |

---

## 3. 三个失败机制（各带证据）

### A. 同页第二发：消费者从没跑（6/6）

`GHOSTLOCK_W2_SECOND=realcred`（`same page, no respray`）在本机**确定性失败**：

```
[-] second write target=0xffffff806a89bd90 mode=2 (same page, no respray)
[*] mcast route done=0 calls=0 success=0 step=55 errno=0     ← 消费者没跑
[-] second write routed=0
```

而**同一份二进制**的 W1/W2-cred 都是 `done=1 calls=1 success=1`。
10-02 它能成两次（fire4 / fire8：`calls=1 success=1`），10-03 是 0/6 ⇒
这是**机器级确定性缺陷**，不是抽签。
→ 修法：`GHOSTLOCK_W2_SECOND_FRESH=1`（第二发改走 `retry_write_stage()`，
自己 prepare 一张新页 + 重建 owner 池）。

### B. 子进程的 15 秒凭据对预算 + 我的门控 = 死锁

`child_root_payload()` 等待 `cred == real_cred`，上限 **150 tick × 100 ms = 15 s**，
超时打印 `cred pair never closed ... refusing to commit credentials` 并 **`_exit(3)`**。

而父进程的 `verify_w2_stage()` 是**通过管道问子进程 uid** 的。一旦子进程进了 payload
（每秒的 alarm tick 一看到特权 cred 就进），它就不再响应管道；超时后更直接退出。

两条日志把后果写得很清楚：

```
[*] mcast route won seq=1                     ← W2a 落地了
[-] cred pair never closed (cred=4294967168 real=2000) -- refusing to commit ...   ← 子进程放弃
[-] ORACLE child exit: exited=1 code=3
[-] W2 failed after 15 rounds                 ← 父进程永远问不到答案
```

**注意 `cred=4294967168`（0xffffff80）——cred 那一半其实落地了。**
可是父进程的 `got_root` 永远为 0，而我加的第二发门控是
`if (got_root && g_child_task)` ⇒ **第二发被跳过** ⇒ 凭据对永远不闭合 ⇒ 全套死锁。
（gl159 / fire16 就是这个。）

### C. 开了新页、但 owner 池没开 ⇒ 必然 panic

gl156（`W2_SECOND_FRESH=1` 但不带 `OWNER_POOL`）：
```
pc : rt_mutex_adjust_prio_chain+0xfa8
Unable to handle kernel paging request at 0fde0000a151002c
```
端口注释早就预言过：**这正是"拿 init_task 当 slot-0 owner"的崩溃点**
（W1 弄脏了 init_task 的 PI 树，W2 去解它的陈旧 waiter）。
`gl_build_owner_pool()` 是 **opt-in**，默认 `owner pool: disabled` ⇒ 我们整晚都在踩它。
→ 修法：`GHOSTLOCK_OWNER_POOL=1 GHOSTLOCK_LEAKS=4`。

---

## 4. 本次修复（gl161，`55b1b0d2`）

1. **第二发不再依赖父进程的 verify。** 新增 `g_last_write_routed`：
   `retry_write_stage()` 里只要 `do_one_write()` 返回成功就置位；
   门控改成 `if ((got_root || g_last_write_routed) && g_child_task)`。
   理由：**"存储落地了"是父进程自己就有的事实，不需要问任何人**。
   这一条同时解掉 §3-B 的死锁**和**那个"子进程先跑 payload 导致 verify 永远失败"的竞态。
   实测依据：gl157 里 cred route 在 T+11.17s，verify 成功，第二发在 T+15.87s 落地——
   也就是说那条路径本来就是靠"verify 抢先成功"的运气。
2. **子进程的凭据对预算 15s → 45s**（`GHOSTLOCK_PAIR_WAIT` 可调，默认 450 tick）。
   依据：gl157 实测第二发比第一发晚 4.7s，而第二发要走一次**完整的**
   prepare（pool 重建 + perf 泄漏 + heap spray + route），15s 落在噪声里；
   而一旦超时就是整轮报废。

---

## 5. 仍然存在的（诚实清单）

* **W1 也偶尔 route 不启动**（fire19，1 例）——目前没有归因，样本太小。
* `GHOSTLOCK_MAX_ATTEMPTS=1` 是刻意的：`attempt 2+` 在端口注释里被标为"不可靠（会 panic）"，
  所以 W1/W2a 一旦 route 没启动，这一轮就直接报废，只能靠重启后再来。
  ⇒ 命中率的天花板很大程度上由"每次点火只买一张票"决定。
* 整链仍是**串行三发**：任何一发没启动 → 整轮失败 + 设备留在 permissive + 需要重启。
  这才是"2/10"里另一半的原因（失败成本 = 一次重启周期）。
* 收尾通道（`glroot.sock` 的 relabel）已在 gl160 改为 payload 自 relabel，但**尚未在一次
  成功运行里验证**（今晚 gl160 那次成功了，但 `su` 的可用性还没复测）。

## 6. 复现命令（当前最佳配方）

```sh
cd /data/local/tmp
cp -f gl161 gl152            # payload 的 su 包装脚本硬编码 gl152
dd if=/dev/zero of=.gl_fill bs=1M count=1600; sync; rm -f .gl_fill; sync
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 \
GHOSTLOCK_OWNER_POOL=1 GHOSTLOCK_LEAKS=4 GHOSTLOCK_W2_SECOND_FRESH=1 \
GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_HANDOFF=magisk \
setsid nohup ./gl161 >>gl161.log 2>&1 </dev/null &
# 点火后不要碰设备（宿主机动作自己就会把 churn 抬到 400–1300）
```
