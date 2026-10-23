# app 域现状（2026-10-24 04:3x）

## 一、已经做到的

**app 域（uid 10096 / untrusted_app）第一次把整条链跑完，设备不死**：

```
binary  gl274 = PATCHES 0001..0019
env     GHOSTLOCK_CORE=3;GHOSTLOCK_W2_SECOND_FRESH=0
W1  Write 1 complete（enforce=0）
W2  cred attempt 1 → child is root!
W2b repair init_cred+4 → child uid after W2b = 0
W3  TIF_SECCOMP attempt 1/6 → route done   go_ack_us=2 restamps=26
W3  seccomp mode            → route done   go_ack_us=2 restamps=26
[T+44301ms] exploit complete        （设备 uptime 继续涨，没崩）
```

**perf 在 app 域是通的**（`perf task: … 888/1024 votes`）⇒ 旧的「app 域拿不到 perf、
必须走 shizuku」结论作废：14:56 那个 `errno=13` 更可能是 enforcing 期的 SELinux 拒绝。

## 二、为什么还没拿到会话

### 卡点 1：cred pair 没闭合，payload 按设计拒绝提交

```
cred pair never closed (cred=0 real=10096) -- refusing to commit credentials
(that would BUG kernel/cred.c:459)
```

`cred` 指针被 W2 写成 init_cred（uid=0），`real_cred` 还是旧的 ⇒ 任何 `commit_creds`
都会 `BUG_ON(task->cred != old)`。所以 **second shot（写 real_cred）是必需的**，不能跳过。

### 卡点 2：second shot 一打就崩，而且和 W2-cred 共用一堵墙

| 尝试 | 结果 |
|---|---|
| 默认（second shot on，app273） | `W2: real_cred (fresh page)` 崩：`+0x1b0`、`x27=0x2b3b57f9f9`、**FSC=0x21 对齐错** |
| `GHOSTLOCK_OWNER_POOL=1` | **W1 就崩**：`x27=0x6ba`，同样对齐错 ⇒ 池里的 task 不能当 owner |
| 补丁 0020：slot0 改用 child_task | 两发都在**更早的 W2-cred** 崩/未落地，没走到 second shot ⇒ **未验证** |

代码里已经写明这条路的历史：池关闭时回退 `set_route_owners(init_task, child_task)`，
而 `init_task` 已被 W2-cred 走过一次，树里留着上一跳的陈旧 waiter ⇒ 文档过的 `+0xfa8`
家族。我们测到的 `+0x1b0 + 对齐错 + 垃圾锁值` 是同一族的另一个落点。

### 附带的波动：W2-cred 本身不稳

同一 binary、同一 env：

- app274：W2 cred **attempt 1 就中**；
- gl275 的一发：W2 cred **attempt 1..4 全部 `child uid = 2000 -- NOT rooted`**，第 5 次崩。

⇒ 在修 second shot 之前，**W2 的落地率本身要先稳**，否则任何 second-shot 实验都会被噪声淹没。

## 三、这轮新增的补丁与依据

| 补丁 | 内容 | 依据 |
|---|---|---|
| 0016 | `GHOSTLOCK_MCAST_SLACK_US`（stamp 后纯用户态延时） | 用来证伪「4 ms 必死」，结果确实是伪 |
| 0017 | `go→ack` / `go→done` 计（`cntvct_el0`，纯用户态） | 实测 ack 3–20 µs，偶发 3.8 ms |
| 0018 | **看到 ack 立刻停 restamp** | `waiter->lock=0` 就是 restamp 在 walk 期间写出来的 |
| 0019 | **写入在飞时不点火**（`mcast_stamp_quiet`） | 关掉「最后一次 restamp 与 walk 重叠」窗口 |
| 0020 | second shot 的 slot0 换成 `child_task` | 避开 init_task 的陈旧树（**待验证**） |

## 四、下一步（按顺序，不跳）

1. **先把 W2-cred 的落地率测出来**（同一 binary 连打 4 发 `--w1-only` 式的单 W2 不好做，
   用全链但只看 W2 行），把"1/1 中"和"0/4 中"这两种发次分开，找出差别在 owner 还是 consumer。
2. **再验 0020**：找一个 W2 一次就中的发次，让它继续走到 second shot，看 `x27` 是否变成
   合法值（不再是垃圾/对齐错）。
3. 若 0020 不行，third owner 候选只有"本进程新建且**当前阻塞在我们那把锁上**"的线程——
   这需要先弄清 `waiter_task` 被 stamp 进 waiter 后，walk 对它做了什么（读 `util.c:1700-1760`
   与 `set_route_owners` 的完整语义）。

---

## 五、04:5x 两个新事实（都会影响所有后续判断）

### 1. survivable log 是**追加**的，必须按最后一次 `exploit start` 切段

我先前拿 `grep '=== W'` 读全文件，把**上一发**的 `route owners slot0=init_task` 当成本发的结果，
差点得出"补丁 0021 没生效"的错误结论。实际最后一发（app276）只走到 W1 就崩了。

**纪律**：读 payload 日志一律
`L=$(grep -an 'exploit start' <log> | tail -1 | cut -d: -f1); tail -n +$L <log>`

### 2. W1 的 owner 是谁，取决于 **perf leak 能不能做**，而 leak 又取决于当时是不是 permissive

```
enforce=1（刚开机 / phase A）  → perf_event_open 被 SELinux 拒 → g_leaked_current=0
                              → W1 的 slot0 回退 init_task
                              → init_task 是"一次性"owner：再走一次就撞陈旧 waiter
enforce=0（W1 已落地 / phase B）→ leak 成功（`perf task: … 888/1024 votes`）→ 每发都有新 owner
```

这解释了两件一直看着矛盾的事：
- 为什么 app 两阶段流里 phase B 的 W2/W2b/W3 都能落（那时已经 permissive，leak 可用）；
- 为什么单发全链（shell 域）时好时坏：W1 在 enforcing 下只能用 init_task，
  **第一次通常能落，一旦要重试，第二次走的就是被自己污染过的 init_task ⇒ `+0x1b0` 对齐错**。

### 3. 因此 next-action 变了

不是先调 W2 的 owner（0021 仍待验证），而是：
**W1 在 enforcing 下的 owner 只有 init_task，所以 W1 必须"一次成功或干净退出"**。
`GHOSTLOCK_INIT_TASK_ONCE=1` 正是把这个"第二次必崩"变成"第二次直接拒绝"的开关——
先用它把崩溃换成可控失败，再谈提高 W1 一次成功率。
