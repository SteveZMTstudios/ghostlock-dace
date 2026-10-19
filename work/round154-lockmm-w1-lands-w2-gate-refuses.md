# round154 — LOCK_MM 的真实效果：W1 落地、W2 被 witness 门控拒绝

## 1. 取证结论（本 boot，设备只读）

`gl.out`（`.gl.out` 单一 launch 标记 `00:11:27 boot_id=1f937563`，工具 pid=5115）：

- **W1（SELinux）**：`mcast route won seq=1 walk#1 lock=ffffff8062652b30` →
  `[ckpt] enforce=0 -- write LANDED before the join`。**LOCK_MM 生效**（`lock override: fake_lock=... = leaked mm + 0x330`）。
- **W2（cred）**：`=== W2: cred === target=0xffffff8030372b98`（= `child_task 0xffffff8030372400 + 0x798`，即子进程 `task->cred`）。
  5 次尝试的 witness **全部** `flags=0x400 slab=0 buddy=1 -> MISS(buddy)` →
  `witness[W2: cred]: page ... is NOT ours -- REFUSING to ignite on it` → 每次 backoff。
  最终 `W2 witness: beacon lead_uid=2000 ... NOT rooted`。

⇒ **本轮的失败点 = W2 的 reclaim 没拿到页 + witness 门控把"未拥有页"变成拒绝点火。**
不是 LOCK_MM 无效（W1 证明有效），也不是触发层没跑。

## 2. 关键对照

| 运行 | 臂 | witness 结果 | 后果 |
|---|---|---|---|
| `afu-1012_000409-sc0`（LOCK_MM，sc0） | W2 cred | `no worker yet -- page unverified` | **不拒绝**，`write LANDED`，`walk_won=2 write_landed=2` |
| `afu-1012_000926-slot1`（LOCK_MM，slot1） | W2 cred | `MISS(buddy)` | **拒绝点火** ×5，没 root |

同一个门控在不同臂上给出完全相反的后果 ⇒ **门控本身是这次 slot1 失败的近因**。

## 3. 代码事实

`main.c:835-848`（`do_one_write`）：
```c
int wv = witness_check(page_base, desc);
int gate = 1;
const char *e = getenv("GHOSTLOCK_WITNESS_GATE");
if (e && *e && strcmp(e, "0") == 0) gate = 0;
if (wv < 0 && gate) { pr_warning("... REFUSING to ignite ..."); return 0; }
```
⇒ `GHOSTLOCK_WITNESS_GATE=0` 可把门控退回"只记录不拦截"。

## 4. 待做实验（单变量）

`BIN=gl230 EXTRA_KV='GHOSTLOCK_LOCK_MM=1;GHOSTLOCK_WITNESS_GATE=0' bash afu-shot.sh slot1`

预测（可证伪）：
- 若 W2 的写入真能落地 ⇒ **首次出现 `doors open`，通道建立** → 能测 `su -c id`。
- 若落地但 panic ⇒ 门控是必要的（ignite 在非自有页上不安全），需另想办法。
- 若仍不落地且不 panic ⇒ W2 的写确实依赖页归属，回到"减少抽签次数/去掉页依赖"的机制路。

## 5. 补充：dmesg 判据

`child_root_payload()` 的第一动作是写 `/dev/kmsg` 的 `GLROOT payload entered`。
本 boot dmesg 覆盖 uptime 357→1717（payload 窗口在内），**`GLROOT` 计数 = 0**
⇒ 确认**本轮从未进入通道发布代码**（与"无 `.glout/.glstate/.gllive`、无 `glroot.sock`"一致）。
