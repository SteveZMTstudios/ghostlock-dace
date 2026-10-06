# Round 78 — AFU 首次零 panic（shape B + MOVABLE 流）：三次 walk 全部存活

日期：2026-10-01 18:5x　|　日志：`work/afu_comm_4733.log`　|　二进制：gl139

---

## 1. 结果

配置：quiet（关 wifi/BT + kill-all）+ `GHOSTLOCK_SETTLE=1`（1 page/s 点火）
+ **`GHOSTLOCK_MCAST_SHAPE=b`** + **`GHOSTLOCK_MOVRECLAIM=512`**
+ `GHOSTLOCK_W2_TARGET=comm`（未设 W2_SECOND）+ `TASK_LEAK=1`。

| 项目 | 结果 |
|---|---|
| panic | **0**（bootid `ef160e3f` 全程未变，uptime 584 s） |
| walk 存活 | **3/3**（W1 + W2 两轮，全 `route won seq=1` / `success=1`） |
| W1 落地 | ✔ `store bytes: 00 41 6c`，实时 `enforce=0` |
| W2（target=comm） | child uid=2000（预期：comm 不是 cred） |
| 前 8 次 AFU（shape A） | 8/9 panic |

**AFU 上第一次跑出「多次 walk 全部存活」**。

## 2. `00 41 6c` 证明了一件事

W1 的 value = `0xffffff80666c4100`（= slab_base+0x100），其低三字节正是
`00 41 6c`；store 后 `enforce=0`（byte0=0）、`checkreqprot=0x41`（byte1）、
`initialized=0x6c`（byte2）三者同时被这份日志自证。
⇒ **shape B 的 store 确实是 `*(target) = value`，无条件**——
这同时印证了 round76 反汇编里 `[x27+0x10]` 分支的语义：shape B 把 `left` 置成
**target 本身（一个合法内核地址）**，于是 walk 的 `ldr x0,[x27+0x10]` →
`ldr x8,[x0+0x38]` 读到的是映射内的内核内存，**不会 translation fault**。

## 3. 两种解释，必须分离（A/B）

1. **shape B 是主角**：它的 node 结构让 walk 每次解引用都是合法地址，
   即使 reclaim 落空（stale mm 残留字段也多半是合法指针）也**不 panic**——
   代价是「落空时静默失败」而不是崩机。
2. **MOVRECLAIM 是主角**：512 页 order-0 拆分真的把目标块接住了。

**分离实验（各一次，需解锁）**：
* `shape=A + MOVRECLAIM=512`：panic ⇒ 主角是 shape B。
* `shape=B + 无 MOVRECLAIM`：panic ⇒ 主角是 MOVRECLAIM。

## 4. 更正一处我先前的误读

日志第 108 行 `child comm after W2 route: [67 68 6f 73 74 6c 65 61 66 5f 30 31 32 33 34 0a]`
= `"ghostleaf_01234\n"`（孩子原始 comm），但它出现在 `=== W2: cred attempt 1 ===` **之前**，
是**基线读取**，不是 W2 之后的复读。所以「W2 的 store 没落到 comm」**不能**由本轮推出——
本轮没有 W2 后的 comm 复读。结论撤回。

## 5. 下一步（决定性）

```
quiet + GHOSTLOCK_SETTLE=1 + GHOSTLOCK_MCAST_SHAPE=b + GHOSTLOCK_MOVRECLAIM=512
      + GHOSTLOCK_W2_TARGET=swapcred8 + GHOSTLOCK_W2_SECOND=realcred
      + GHOSTLOCK_HANDOFF=magisk ./gl139
```
判据：`child uid=0` → `magiskd>0` → `./su -c id`。
（上一次 AFU 的 `uid=0xffffff80` 是 shape A 的条件落点造成的；shape B 无条件
`*(cred 槽)=init_cred` 预期给出 uid=0。）

设备：本轮结束已 `adb reboot` 恢复 enforcing（permissive 的审计洪水会污染下一次实验）。
