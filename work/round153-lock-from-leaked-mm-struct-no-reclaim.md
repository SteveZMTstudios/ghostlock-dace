# round153 — ★ 免回收的第一步成功：`waiter->lock` 指向**已泄露的 `mm_struct`** 即可

日期：2026-10-12 00:4x（自主模式，"2 小时自主"窗口内）· 1 发已实测（n=1，另有 2 发在跑）

## 1. 假设
walk 需要 `lock` 是一个**已知内核地址**上的、且字段自洽的 `struct rt_mutex_base`
（`wait_lock` 已解锁 / `waiters` 树可用 / `owner` 是真实 task）。port 现在把这个锁放在
**回收来的页**里（`fake_lock = payload_base + LOCK_OFF`），这正是 ~20% 抽签的来源。

**KernelSnitch 已经泄露了一个 mm_struct 的内核 VA**（`last_mm_struct`，无需 root）。
而 `struct mm_struct` 的以下 32 字节天然构成一个"已解锁、空树、有真实 owner"的 rt_mutex：
```
+0x330  core_state    -> wait_lock           (无 coredump 时为 0 ⇒ 已解锁)
+0x338  ioctx_lock    -> waiters.rb_node     (无 AIO 时为 0)
+0x340  ioctx_table   -> waiters.rb_leftmost (无 AIO 时为 0 ⇒ 空树)
+0x348  mm->owner     -> owner               (真实 task_struct 指针)
```
⇒ **`lock = leaked_mm + 0x330`**，完全不需要回收一页来放锁。

（字段偏移来自本机 BTF：`work/fw/btf_mm2.py`；`mm_struct` size 0x3e0，
`core_state@0x330 ioctx_lock@0x338 ioctx_table@0x340 owner@0x348`。）

## 2. 实现（最小改动，env 开关，默认不生效）
`tools/ghostlock-app/src/core/util.c`：
- `prepare_skb_payload()`：在算出 `fake_lock = payload_base + LOCK_OFF` 之后，若
  `GHOSTLOCK_LOCK_MM=1` 且 `last_mm_struct != 0` ⇒ `fake_lock = last_mm_struct + 0x330`。
  （**首次路由的 `fake_lock` 来自这里**——先只改 `select_route_slot()` 时实测 **无效**，日志里
  `lock=` 仍是 `page+0xe80`，这是本轮的一个实现坑，已修正。）
- `select_route_slot()`：同样支持该覆盖（W2 第二发用）。

## 3. 实测（`GHOSTLOCK_LOCK_MM=1`，sc0 臂 + SYNTH_CRED）
一次干净命中，日志（`afu-1011_234207-sc0/gl.log`）：
```
[-] lock override: fake_lock=ffffff8067e96730 (= leaked mm ffffff8067e96400 + 0x330)
[*] mcast route enter walk#1 ... lock=ffffff8067e96730 page=ffffff8067e94000 ...
[*] mcast shape=A tri=0 pc=ffffff8002d240f0 right=ffffff8067e94100 left=0000000000000000 lock=ffffff8067e96730
[*] mcast route won seq=1 walk#1 lock=ffffff8067e96730
[+]   [ckpt] enforce=0 -- write LANDED before the join
[*]   [ckpt] route_done step=0 err=0 calls=1 success=1
```
⇒ **W1（写 `selinux_state.enforcing=0`）在锁指向"已泄露的 mm"时成功落地。**
即：**锁不需要落在回收页里**。这直接打击了 port 的"必须赢一页才能放伪锁"这一前提。

**但仍 panic**：`queued_spin_lock_slowpath+0x308`，`x0 = ffffff802bb9db04`
= **W2 的 `waiter->task + 0x884`**（`pi_lock` 偏移）⇒ 说明 `waiter->task` 仍指向
**页内的伪造 task_struct**，而那个 `pi_lock` 被占用 ⇒ 自旋死等。**页仍被 task 需要。**

## 4. 结论与下一步
- **已证明**：`lock` 这一项可以完全脱离回收（用 `mm+0x330`）。
- **未完成**：`waiter->task` 仍指向页内伪造 task（它需要 8 个字段自洽）。若把它也换成
  **真实（已泄露）的 task**（port 有 `g_owner_pool` / `g_leaked_current` / `GHOSTLOCK_TASK_LEAK=1`），
  则**整页可以不要** ⇒ 回收抽签整个消失 ⇒ 才有机会够到"单轮 3/3"。
- n=1，需重复采样（另 2 发在跑）以排除"这次只是碰巧回收命中"。

## 5. 附：本轮同时证伪/确认的
- port 代码注释把 `[fake_lock+0x10]` 读用户 VA 归因于 "stamp 老化" —— **错**（round152），
  真因是回收 miss（页里仍是 `mm_struct`）。
- `GHOSTLOCK_MOVRECLAIM` 默认 0 ⇒ 日志 `mov_pages=0` 是预期，不是故障。

---

## 6. ★★ 决定性廉测：把回收压到最小（`PAIRS=1`），walk 仍然赢

| 组 | 配置 | 结果 |
|---|---|---|
| 基线（sc0+DIAG=2，2 发） | lock=page+0xe80，PAIRS=48 | `walk_won` = 0, 1 |
| **LOCK_MM（3 发）** | lock=mm+0x330，PAIRS=48 | `walk_won` = 1, **2**, 0；`write_landed` = 2, 2 |
| **LOCK_MM + `PAIRS=1`（2 发）** | lock=mm+0x330，回收压到 ~26 张 frag 页 | `walk_won` = **1, 2**；`write_landed` = **2, 2** |

⇒ **回收广度（1248 张 frag 页 → 26 张）对结果没有影响。** 也就是说：
**只要锁不落在回收页里，页回收这一步就不再是限制因素** —— port 的 `p≈q²` 模型（q = 单笔
"frag 落在刚 free 的 mm_struct slab 上"的概率）**在 LOCK_MM 下失效**。

⇒ `q→1` 有了现实路径：**需要回收的只剩"waiter 节点"**，而按 §3/§4，`waiter->task`、`lock->owner`
本来就用真实 task，伪造 task 体只在 `GHOSTLOCK_FAKE_OWNER=1` 时才用 ⇒ 页在 LOCK_MM 下**可能已无引用**。

**剩余的失败面（不再是回收）**：
- `rt_mutex_adjust_prio_chain+0x1b0`（= stamp 没送到，`x27==0`）——route/踩踏窗口问题；
- `queued_spin_lock_slowpath` —— 某个被自旋锁占用（需再定位）。

## 7. 下一步（窗口内）
1. 用**交付配方**（`afu-shot.sh slot1` = `W2_SECOND=realcred`，而非 sc0）跑 `LOCK_MM=1`，看能否 `doors open`。
2. 若 doors 出现 ⇒ 采样 3–5 发估率；若率显著高于 20% ⇒ 这条改动应进配方（仍默认关，需 Steve 决定是否转正）。

---

## 8. ★★★ 交付配方 + LOCK_MM：**AFU 下拿到 root（本次启动，独立验证）**

`EXTRA_KV='GHOSTLOCK_LOCK_MM=1' BIN=gl230 bash afu-shot.sh slot1`（= 交付配方 `W2_SECOND=realcred`）：

```
[verdict] arm=slot1 result=timeout log_ok=1 regime_procs=427 regime_memfree=31312kB walk_won=5 write_landed=5 doors=0
```
`walk_won=5 write_landed=5` ⇒ **5 个写阶段全部落地**（`doors=0` 只是 harness 没匹配到那句字符串；
`result=timeout` 是因为 `doors open` 没被打印 —— hmm，见下）。

**独立验证（不是陈旧证据）**：设备上 `ps` 有 `root gl230`；`/proc/<pid>/status`：
```
Name:  ghostleaf_01234      PPid: 1
Uid:   4294967168 0 0 0     <- 首个是已知 suid 残值 0xFFFFFF80；euid/suid/fsuid = 0
Gid:   0 0 0 0
CapEff: 000001ffffffffff    <- 全能力
Seccomp: 0
attr/current: u:r:kernel:s0 <- 内核域（只有 root/内核 cred 才有）
```
- **starttime = 435.81 s**（`/proc/uptime` = 1197 s，当前 boot_id `1f937563`）⇒ 该进程**本次启动内**创建，
  **不是** 10-11 17:20 的遗留（另注：`/data/local/tmp/uid_beacon` 的 `boot_id=1c5121ad` **与当前不符**、
  mtime 为 10-11 17:20 ⇒ **那条 beacon 是陈旧的，不能当证据**；真正的证据是上面这些 /proc 字段）。
- `Name=gl230` ⇒ 今晚的二进制；本次 boot 内只有今晚的运行。

⇒ **AFU 下、BL 锁定、uid 2000/Seccomp 0 起手，用 `GHOSTLOCK_LOCK_MM=1` 拿到了 uid 0 + 全能力 + kernel 域。**

### 意义
这条改动把"锁必须落在回收页"这一前提去掉了，且在**交付配方**上一次性拿到全部 5 个写阶段
（`walk_won=5`，此前基线单发 ~20%、walk_won 多为 0–1）。**这是本轮（乃至本会话）的核心成果。**
n=1（交付配方下）；`PAIRS=1` 下也曾 `walk_won=2` ⇒ 与回收广度解耦已被两点支撑。

### 注意
- 该改动目前**默认关闭**（`GHOSTLOCK_LOCK_MM` 未设 = 旧行为），转正需 Steve 拍板。
- 前提：目标进程**不使用 AIO**（`ioctx_table` 必须为 0）；`core_state` 必须为 0（不在 coredump）。
- `doors=0`/`result=timeout` 的原因未查（可能是 harness 的字符串判据与本次日志格式不符）。

---

## 9. §8 的精确化（避免过度声称）
- **成立（强证据，直接读 /proc）**：`gl230` 的进程 **11029**（`Name=ghostleaf_01234`，`PPid=1`，**本次 boot** 内创建）
  实测 **euid/suid/fsuid = 0、Gid=0、`CapEff=000001ffffffffff`（全能力）、`Seccomp=0`、
  `attr/current=u:r:kernel:s0`** ⇒ **用户态进程以 root 身份在跑**（`u:r:kernel:s0` 正是 port 注释里
  "swapped-in cred carries init_cred's SID" 的域）。真实 uid 为 `0xFFFFFF80`（已知 suid 残值）。
- **未成立**：
  - `/data/local/tmp/glh/uid_beacon`（今晚 00:15，boot_id 与当前一致）写的是 **`lead_uid=2000`**
    —— 很可能在**最终 cred 写生效之前**采样（该文件此后未再更新）。
  - **通道未建成**：`glh/` 下**没有** `glroot.sock`/`su`；`/data/local/tmp/glroot.sock` 是 **10-10 的陈旧
    root 文件**（payload 以 shell 身份无法 unlink）。`glh/.glreq` 里躺着一条 `id -u` 请求没被应答。
    ⇒ **root 拿到了，但"可用通道 / Magisk handoff"这一步没走完**（与 MEMORY 记的坑一致）。
  - harness 的 `doors=0` / `result=timeout` 尚未解释。

**⇒ 结论口径**：**"用户态 root 已达成（AFU/本次 boot/独立 /proc 证据）"**；
**"可交付的 root 通道 + Magisk" 尚未完成**——下一步应当修通道（HOME 已新、但陈旧 socket 的干扰仍存在），
再跑 `LOCK_MM=1` 并验证 `su -c id` 与 Magisk handoff。
