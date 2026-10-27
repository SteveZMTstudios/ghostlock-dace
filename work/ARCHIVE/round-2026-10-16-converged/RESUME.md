# 断点续传说明书 — 2026-10-16 收敛轮

> 这份文件是给"明天的、记不住今天的"人看的。全部内容都有实测证据支撑；
> 凡是没有实测支撑的推断，都已标成「推断」或直接删除。

## 0. 一句话状态

**W1 基本稳定落地（3/4）；W2 落地率明显上升；第三枪（写 `task->real_cred`）是唯一的墙。**
最好的一发（A1）已经做到 W1 落地 + W2 落地 + **子进程以 root 起来**（`witness worker forked`）。

## 1. 先做这件事（5 秒，防止误判）

```bash
cd work/tools/ghostlock-app && git log --oneline -1     # 必须是 26a2963
sha256sum src/core/config.h                              # 必须是 8ebe8da8f391ebce...
```
若不符，先从这个目录的 bundle 恢复：
```bash
git clone work/ARCHIVE/round-2026-10-16-converged/ghostlock-app-26a2963.bundle ghostlock-app-restored
```

## 2. 唯一判据（**最重要的一条**）

```
[+ ]   [ckpt] enforce=0 -- write LANDED before the join
```

**只有这一行代表写入落地。** `mcast route won ... success=1` 只说明 consumer 开火了、
kernel 走了 PI 链 —— **不代表写入落地**。y3 一发里 walk 连赢 4 次（restamps=2/3/4），
4 次写入全部没落地（每跳都是 `[ckpt] t+100ms enforce=1`）。
别再把"`route won` 多"读成进展。

## 3. 当前生效配置（已提交，`config.h`）

| 键 | 值 | 为什么 |
|---|---|---|
| `LOCK_MM` | `1` | 关掉后 6 发零落地（实测），必须保持非空 |
| `FAKE_OWNER` | `0` | 开着的那 6 发零落地（实测） |
| `SYNTH_CRED` | `1` | 上游模型：装自造 cred ⇒ 不必修 init_cred、不必单独写 real_cred |
| `MAX_ATTEMPTS` | `5` | 上游语义（w1/w2_attempts=15）：stage 内部重试，不靠重启 |
| `W2_SECOND` / `_FRESH` | `realcred` / `0` | 同页第二枪（注释记载"02:57 BFU run rooted a child with exactly this"） |
| `MCAST_FILL` | `264` | **仅 slot 1**；让 kernel 把整个 264B 拷进栈局部（copy-length 假设，f1 证实） |
| `MCAST_LOCK_SLOTS` | `12` | 上游 profile 的 `mcast_lock_slots_*`；代码夹紧到放得下的 5 个 |
| `MCAST_TRIPLE_OFF` / `MCAST_SHAPE` | `0` / `a` | 唯一有落地实证的组合（p1、w1）。`b` 和 `0x18` 各 4 发、0 落地 |
| `POSTBOOT_WAIT`（hot.sh） | `180` | Steve 的假设：开机后延迟启动风暴要 3 分钟才过去 |

⚠️ **陷阱**：`LOCK_MM` 这类旋钮代码判的是 `if (lm && *lm)` —— **只看非空，不比值**。
写 `"0"` 等于**开**。要关必须**置空**。

## 4. 今天从上游挖出来的、此前没人看过的东西

`work/c-era/app/src/main/assets/kernel_profiles/5.15.189-*.json` 的 `geometry`：

```
mcast_waiter_off         = 96     (0x60)
mcast_task_offset        = 48     (0x30)
mcast_lock_offset        = 56     (0x38)
mcast_lock_slots_offset  = 128    (0x80)   ← 11 行之前完全没写过
mcast_lock_slot_count    = 12
mcast_lock_slot_stride   = 8
```

f1 实测的 fault `stamp+0xE8` = waiter+0x88 = **`lock_slots[1]`** —— kernel 在读我们 buffer 里
**我们从没写过的那一格**。补上之后第三枪第一次落地（k3）。
（同一份 profile 的 task 偏移与 `src/kernels/5.15.144-.../offsets.h` 的 BTF 逐项一致，
说明运行时代码走的是正确偏移 —— 这条已核对，不是 bug。）

## 5. 今天修掉的真 bug（都进 git 了）

1. `fops.c` 上游形状分支**一个写节点都不写** ⇒ slot 1 的 payload 整个缺失。
2. `util.c` 自造 task 的 `pi_lock` 写的是 **0** ⇒ walk 顺 waiter→task 后必然空指针解引用。
3. `LOCK_MM` 的 `"0"` 当真值陷阱（见上）。
4. `lock_slots` 越界写：12 个 slot 排到 `0x138`，超出 264B 缓冲 0x30 字节，砸相邻栈变量。
5. `MCAST_FILL` 只在 `MCAST_STAMP=upstream` 分支编译 —— 历史上 b264「fill=264 仍读 0」的证据
   就是这么无效的（那条记录可以作废）。

## 6. 下一步（唯一靶子：第三枪）

**目标**：让第三枪（`second write target=<child_task>+0x798`，`mode=2`，写 `task->real_cred`）
既落地又不 panic，并让 `cred pair` 闭合。

已知：
* k3 是**唯一**第三枪落地过的一发（`second write routed=1`，restamps=12，**无 panic**），
  但当时 `cred pair never closed (cred=4294967168 real=2000)`。
* k3 的 slot-1 stamp **在 +0x18 没有节点**，只有 fill markers + lock_slots。
  A1 在我加了「把节点镜像到 +0x18」之后死在 walk#3 ⇒ 已于 `26a2963` 撤掉。
* 第三枪的 target 偏移是**对的**（`+0x798` = dace BTF 的 `task_cred`），不是打偏。

**建议顺序**：
1. 用当前 build 连打，目标只是**再拿一次 k3 那样的第三枪落地**（概率不低：A1/A2/A4 都到了第三枪门口）。
2. 一旦复现，立刻看 `cred pair`：`SYNTH_CRED=1` 下 cred 与 real_cred 指向**同一个**自造 cred，
   两者的 `uid` 都应为 0 ⇒ pair 应闭合。若仍不闭合，看 `witness lead_uid=` 与
   `getuid()` 的读回值，问题就在「自造 cred 的 uid 字段偏移」或「第二枪打到了 cred 之外」。
3. 若第三枪在复现时 panic：**逐字节对齐 k3 的 stamp**（bundle 的 `5efc77f` 与 `a2f05b3`
   之间就是那段历史），一次只改一处。

## 7. 别做这些（已被今天的数据否掉）

* 不要为了「更贴上游」把 `LOCK_MM` 关掉 / 开 `FAKE_OWNER`（6 发 0 落地）。
* 不要用 `MCAST_SHAPE=b` 或 `TRIPLE_OFF=0x18` 当"上游更对"的理由替换当前值（各 4 发 0 落地）。
* 不要用 `adb shell` 直跑 payload 做判定（shell 域结果不可外推）。
* 不要把「N 发里中了 M 发」当结论去调参 —— 样本不够时只记录，不改默认值。
