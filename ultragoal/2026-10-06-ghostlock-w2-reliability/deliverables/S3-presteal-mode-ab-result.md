# S3 结果：`GHOSTLOCK_PRESTEAL` 三臂交错实验（2026-10-07 00:42–02:49）

**这是 D4 的预注册证伪测试**（`util.c:2078-2106`，port 自己的偏离账本）。原文判据：

> "AFU + PRESTEAL=2 should root (or at least the kpageflags witness should report the payload page as ours),
> while AFU + PRESTEAL=1 keeps failing. **If PRESTEAL=2 changes nothing, the pageblock migratetype is not the
> deciding variable and this comment is wrong.**"

## 臂定义（单变量；PAIRS=48 / PRESTEAL_PAIRS=40 / W2_SECOND=空 / 同一二进制 gl213）

| 臂 | 语义 | 日志标志（每发自行核实） |
|---|---|---|
| **1**（历史默认） | 持住 ~1040 个 order-2 块、在目标 free 前一次性释放 ⇒ 整个 spray 期间**清空** `free_list[UNMOVABLE][2]` | `order-2 pool: held 1040 … (presteal=1)` + `pool(held=1040 seed=0 rel_pairs=40)` |
| **2**（D4 提议） | 先把 burst 分配掉（偷 pageblock 并改标为 UNMOVABLE）**再释放** ⇒ slab 遇到有货的 UNMOVABLE 表 | `UNMOVABLE seed: allocated 1040 … released 40 pairs BEFORE the first slab alloc (presteal=2)` + `pool(held=0 seed=1040 rel_pairs=0)` |
| **0** | 完全不用池（纯 LIFO，最接近上游） | 两条 pool 行都没有 + `pool(held=0 seed=0 rel_pairs=0)` |

## 结果（20 发；全部 `enforce=1` 起跑 ⇒ 判据统一为 `vmstat-pages/s`，无判据混淆）

| 臂 | n | W1 落地 | W2 落地 | W3 落地 | `repair routed=1` | `witness HIT` | **跑完整条链** | panic | `lead_uid=0` |
|---|---|---|---|---|---|---|---|---|---|
| **0** | 5 | 2/5 | 2/5 | 2/5 | 1/5 | 2/5 | 1/5 | 4/5 | 0/5 |
| **1**（默认） | 9 | **9/9** | **2/9** | 2/9 | 2/9 | 2/9 | **2/9** | 7/9 | 0/9 |
| **2**（D4 提议） | 6 | 5/6 | **4/6** | 4/6 | **3/6** | **4/6** | **3/6** | **3/6** | 0/6 |

**致命崩点按臂分布（线程归因，见 `work/crash-parse.py`）**：

```
mode 0:  +0x1b0 = 4
mode 1:  +0x4b8 = 7          <-- 全是"用户 VA"故障地址 = 回收 miss（页不是我们的）
mode 2:  +0x1b0 = 2, +0xe88 = 1
```

## 结论

1. **D4 的机制成立，而且最强证据不是"率"而是"类别"**：
   `+0x4b8` + 用户 VA = **"目标页不是我们的"** 这一类失败，**只出现在 mode 1**（7/7）。
   mode 2 **一次都没有**——它的失败改成 `+0x1b0`（`waiter->lock==0`）/ `+0xe88`（`refcount_inc` 打在 usage==0），
   即**页已经是我们的了，死在"伪造对象没活过 PI 链后续遍历"**。
   ⇒ D4 说的那个变量（泄漏子进程 slab 页所在 pageblock 的 migratetype）**确实是决定变量**；
   D4 原文的"若 mode 2 无变化则此注释错误"这条**未被触发**。
2. **mode 2 是本机目前最好的臂**：W2 落地 4/6 vs mode 1 的 2/9；跑完整条链 3/6 vs 2/9；panic 3/6 vs 7/9。
3. **mode 1（= 全部历史默认配置）是唯一会产生"页不是我们的"那一类的臂** —— 与 D4 的"mode 1 在 AFU 上严格更差"一致。
4. **mode 0 不能替代**：W1 只 2/5，且它的失败是 `+0x1b0`/`+0xe88` 一类（伪造对象）。
   所以 D1 的"预占池"在本机**不是可有可无**的（它把 mode 1 的 W1 从 2/5 抬到 9/9），
   但**它的正确形态是 mode 2**（先分配再释放），不是历史默认的 mode 1。
5. **`beacon lead_uid=0` 在 20/20 里都没出现** ⇒ 20 发里 root 通道一次都没起来。
   「Reclaim」这一层现在可由 mode 2 提供较稳定的载体，但**最后一公里（cred / 两个指针）仍未打开**，
   并且它是**独立于回收**的另一道墙（见 `decisions.md` 的"两个独立终点"）。

## 下一步（已按此排队）

1. **把 mode 2 变成基线**（它已满足"与上游语义不同必须说清为什么"：D4 给了机制与预注册判据）。
2. 在 mode 2 之上修「伪造对象活不过 PI 链」这一类（`+0x1b0` / `+0xe88`）：
   `+0xe88` = `get_task_struct(owner)` 打在 `usage==0` 上 ⇒ 伪造 lock 的 `owner` 指向了已死 task；
   现有物证是 `owner pool: 7 tasks` + `owner pool exhausted (walk_seq=14 of 7) -- rebuilding`。
3. 最后一公里（独立问题）：**shape B + `GHOSTLOCK_W2_SECOND=realcred` + 两个见证分开记**
   （`/proc/<status>` 的 `Uid:` = real_cred 0x790 与子进程 `getuid()` = cred 0x798；
   `commit_creds()` 的 `BUG_ON(cred != real_cred)` 要求两者都写）。判据：`getuid()==0`。

## 成本与仪器（本轮修掉的）

- 20 发有效；`POLL_MAX=150`；单发墙钟 **~3.5–4 min**（跑完整条链后会多一次重启用于清 stray）。
- **修掉两个"每发 ~12 分钟"的真原因**：① poll 循环每 tick 3 次 adb 往返（现改为单次往返、按标签解析）；
  ② 驱动把脚本输出接进 `grep`，grep 的 stdio 块缓冲把进度全吞了（现改为整流传给文件，事后过滤）。
- **修掉护栏的设计缺陷**：stray 不是"拒绝测量"的理由而应"先清理再测量"——
  跑完整条链不 panic 的发会**故意**留一个 root 通道守候进程，原护栏把它当拒绝条件，
  **静默丢掉 9/15 次调用**。现逻辑：`pkill` → 复核 → 仍活着就 `adb reboot` 拿已知起点 → 照常发射。
- 归档：`work/sweep-2026-10-07_0{02,1,2}*/`（每发 `presteal40-a1.{log,native.log,ramoops.txt}` + `sweep.csv`）；
  `work/.presteal-ab.log`、`.presteal-ab2.log`；汇总表 `.presteal-final.txt`。
