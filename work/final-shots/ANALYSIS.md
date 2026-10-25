# 四局 UI 按钮实测：1 胜 3 负 的真实差异

> Steve 质疑「一胜三负看起来不对」。这个质疑是对的——我上一轮把它写成
> 「reclaim 抽签」违反了项目纪律（memory：**不承认偶然失败**）。
> 本文只列可核对的量，结论留给判据。

## 双样本对照表

| 项 | res286/287/288/289（10-24，5 胜中的 4 局） | shot1–4（10-25，UI 按钮） |
|---|---|---|
| 触发方式 | `hot.sh` → `am start .RunActivity --es route shizuku` | 手点主按钮 → `ShizukuJailbreak.launch` |
| **APK 形态** | **`app-debug.apk`（未混淆）** | **`app-release.apk`（R8 + shrinkResources）** |
| payload | gl268（2487392 B） | gl268（同一 sha256 `cc06729bc47f195a`） |
| recipe | 29 键 | 29 键 + app 侧 5 个（`env applied: 38 keys`） |
| trim 前 MemFree | 15.9–27.0 MB | 27.9 MB（shot1） |
| **trim 后 MemFree** | **301 788 – 322 736 kB** | **170 916 kB**（shot1） |
| settle 判据 | `cpu-kwork-ji/s`，11–14 | `cpu-kwork-ji/s`，4（shot1） |
| W2 阶段 churn | 8–223（res287: 140/24/33） | 8–24（shot2: 24/8/24） |
| W2 阶段 memfree | 121–209 MB | 152–156 MB |
| 结果 | 3 胜 1 负（唯一负是 res286 的 5×MISS） | 1 胜 3 负（1×5MISS + 2×panic） |

## 已排除的项（有数）

- **W2 阶段内存**：历史 121–209 MB，今天 152–156 MB，**完全重叠** ⇒ 不是差异。
- **cpu pair**：两边都是 `main=3 consumer=0`（`GHOSTLOCK_CORE=3` 生效）。
- **payload 二进制**：`cc06729bc47f195a` 逐字节相同。
- **`pagetype unreadable`**：所有局都有（shot1=1, res287=1, shot2=5）⇒ 常态，不是差异。
- **settle 判据/阈值**：两边同一条 `cpu-kwork-ji/s`，历史还有过 `[CAP]`（res287）却赢。
- **页闸门**：两边 `prepare_kernel_page ok attempt=1`，没有重试。

## 剩下的两个差异

### 1. 空闲内存基线少 130–150 MB（确定，方向待定）

```
res286  15856 -> 322736
res287  27044 -> 312096
res288  25132 -> 308640
res289  20408 -> 301788
shot1   27936 -> 170916      ← 今天
```

差 ~140 MB。可能是 app **热态**（我已操作界面很久，Compose/JIT/图片缓存全在）
对比 hot.sh 的 `am force-stop $PKG` 冷启动。

⚠ 方向与 memory 里那条「深水区（空闲多）目标轮不到、浅水区（空闲少）轮得到」**矛盾**：
按那条应有 171 MB 更容易，实测反而更差。**所以该条记忆的适用性要重估，不能直接套。**

### 2. APK 形态：debug vs release（确定，未验证影响）

`hot.sh:19` 硬编码装 `app-debug.apk`；UI 测试装的是我 R8 后的 release（5.78 MB）。
同一个 payload `.so`，但宿主 app 是两个不同的 dex：
R8 重命名/内联/裁剪，`proguard-rules.pro` 是我新写的（此前不存在）。

shot1 赢了说明 AIDL/binder/env 没被 R8 弄坏，但**这不等于行为等价**。

## 取证失败（这才是"1 胜 3 负说不清"的直接原因）

```
shot1  429 行（cpu_pair=1, startup_ctx=1）
shot2  144 行（只有尾部，无启动段）
shot3    0 行
shot4    0 行（未落盘）
```

panic 之后 logcat 环形缓冲被重启冲掉。而 payload **自己**的持久日志在
`/data/local/tmp/jailbreak/payload.log`（`GHOSTLOCK_PAYLOAD_LOG`），我一次都没去拉。

⇒ 三次失败里，两次（shot3/shot4 的 panic）**完全没有日志**，一次（shot2）只有尾部。
在这种证据条件下说"抽签"，等价于把"我没取到证据"写成"设备随机"。

## 已知且已知属于抽签的一项（有历史依据，不是本文的新结论）

`second shot` 的 witness HIT/MISS：同二进制同配方，res286 五发全 MISS、res287 第一发 HIT。
memory 2026-10-24 已记录，且明确指出「一次 5/5 MISS 不许改二进制/配方」。
shot2 的 5 次 attempt 形态（`0x8080 slab=1` / `0x0400 buddy=1`）与 res286 同类。

## 要做的判据（未执行）

1. **拉 shot3/shot4 的 `/data/local/tmp/jailbreak/payload.log`**，解码那两次 panic
   （pstore 已给 `+0x1364`、`x27` = 我们的页锁）到具体阶段与 owner。
2. **同 APK 形态对照**：用 release APK 跑 `hot.sh`（或把 UI 用的 APK 换回 debug），
   把「APK 形态」这一个变量单独切出来。
3. 只有在 1、2 都做完、失败仍无法归因时，才允许谈概率。

---

# 追加（12:2x）：拿到设备上的持久 payload.log 之后，真正的判据浮出来了

`/data/local/tmp/jailbreak/payload.log` 有 **10 173 032 字节 / 220 861 行**，包含今天全部运行。
我上一轮只看 logcat（shot3/shot4 是 0 行）就下结论，这是错的。

## 判据：W1 的写到底有没有落地

| 局 | `[ckpt] enforce=0 -- write LANDED` | `W1: SELinux attempt 2/5` | 结果 |
|---|---|---|---|
| res287 | 4 | 0 | 赢 |
| res288 | 4 | 0 | 赢 |
| res289 | 4 | 0 | 赢 |
| shot1 | 4 | 0 | 赢 |
| **shot2** | 4 | **0** | 输（只在最后 witness 5×MISS） |
| **shot4** | **0** | **1** | 崩 |

**赢的 4 局全是 `LANDED=4 / attempt2=0`。** shot2 也是 4/0 —— 说明它的 W1、W2 cred、W2b
全部一次落地，输在唯一一个已知抽签点（second shot 的 witness）。

## shot4 的真实失败模式（不是抽签）

```
consumer FIRE seq=1 tid=8173 self=8175 cpu=0 calls_this=0
consumer seq=1 setattr done ... ret=0 errno=0
mcast route won seq=1 walk#1 lock=ffffff8061736b30
mcast route done=1 calls=1 success=1 step=0 errno=0 restamps=87
owner holding f_pi_target, chained on f_pi_chain ret=0 errno=0 cpu=3
 [ckpt] t+0ms   enforce=1          ← 没有 LANDED
 [ckpt] t+100ms enforce=1
 ...
 [ckpt] t+500ms enforce=1
 [ckpt] route_done step=0 err=0 calls=1 success=1
[T+4433ms] PI route done
W1: SELinux attempt 2/5             ← 于是重试
[T+4591ms] heap spray start
lock override: fake_lock=ffffff806221af30
task override: fake_task=ffffff804d944800 fake_task2=ffffff804d945a00
→ 崩
```

这就是 memory 里那条铁律的实例：**`route won` / `done=1 calls=1 success=1` 都不等于写落地**，
判据只有 `/sys/fs/selinux/enforce` 翻 0。shot4 三者齐全，`enforce` 一直是 1。

机制上这意味着：consumer 的 `sched_setattr` 走完了 walk（`success=1`），但**没有走到我们的节点**
（否则 `*(target)` 会被写成 `target-8`，enforce 必翻 0）。最可能的解释是：**在我们自己的
consumer 之前，已经有别人的 `sched_setattr` 消费掉了树上那个 waiter**，于是我们的 walk 走了空树，
"成功"返回而什么都没写。

## 一个可量化的关联（尚不是判据）

`restamps` ≈ walk 期间 consumer 的等待长度 ≈ 被外人插进来的窗口：

| 局 | W1 的 restamps | 落地 |
|---|---|---|
| shot2 | 57 | ✅ |
| res287 | 71 | ✅ |
| **shot4** | **87** | ❌ |

方向一致（等得越久越容易被插队），但 res287 的 71 也落地了，所以**不能当判据**，只能当线索。

## shot2（5×MISS）反而证明前三级都健康

```
W1: SELinux attempt 1/5 → route won → Write 1 complete
W2: cred  attempt 1/5 → walk#2 won → PI route done
W2b: repair init_cred+4 attempt 1/5 → walk#3 won → W2b repair routed=1
W2: real_cred (fresh page) attempt 1..5 → 全部 MISS(slab)/MISS(buddy) → REFUSING
restore agent: ... SELinux restore through root FAILED → REBOOT NOW
[T+139378ms] exploit complete
```

三次 walk 全部 attempt 1、全部落地，池一直是 7 tasks（没有触发重建）。
唯一失败点是 second shot 的目标页归属：`0x8080 slab=1` / `0x0400 buddy=1`。
**这个形态与 res286（10-24 唯一的那一负）逐字节同类**，属于 memory 已记录的 reclaim 抽签。

## 因此「1 胜 3 负」拆成三件不同的事

1. **shot2** = 已知的 witness 抽签（与 res286 同类，不改配置）。
2. **shot4** = W1 的写没落地后被重试放大（`attempt 2` 那次崩）。这是**新形态，历史 6 局里没有**。
3. **shot3** = W1 落地、W2 期间崩（pstore `+0x1364`，`x27=ffffff80684e5f30` 既不是 W1 的锁
   `…736b30` 也不是 W2 的锁 `…21af30`），即别人锁的树上挂着我们的 waiter。

所以真正"不对"的是 2 和 3，而它们都不是抽签：一个是**写没落地**，一个是**悬垂 waiter 挂到了
别人的锁上**。两者共同的候选原因：app 热态下（trim 后只剩 171 MB，历史是 301–322 MB）系统里
`sched_setattr`/`sched_setscheduler` 的并发更高，把我们的 waiter 提前消费或挂错。

## 下一步（判据已写死）

1. **W1 必须自己验证落地**，不能只认 `success=1`：若 `enforce` 未翻 0，**不要重试**——
   重试就是再 spray 一次、再多一个悬垂 waiter（shot4 正是死在 attempt 2）。正确做法是
   先确认树上那个 waiter 还在不在，不在就**换一把新锁再打**，而不是在同一进程里继续。
2. 争用能否降低：payload 启动后把 app 的 binder tailer 停掉（UI 实时日志改 500 ms 批量），
   减少 race 窗口内的 binder 往返。**这解释不了 shot2 的 MISS，但可能解释 2 和 3。**
3. 若要区分"app 热态"与"APK 形态"，用 release APK 跑一次 hot.sh（`am force-stop` 冷启动）
   即可把这两个变量分开。

---

# 追加（12:3x–12:5x）：同配置再打两发，**2-0**，并且推翻我上一轮的两个判据

配置完全不动：release APK（R8）+ gl268（`cc06729bc47f195a`）+ 29 键 recipe + UI 主按钮。
每发都是 `adb reboot` 干净重启 → 起 shizuku server → `am start` → 手点 (161,405)。

| 局 | 结果 |
|---|---|
| shot5 | ✅ 168 s，`su -c id` = `u:r:magisk:s0`，`magiskd=2` |
| shot6 | ✅ 156 s，`su -c id` = `u:r:magisk:s0`，`magiskd=3` |

## shot5 的形态（脏路径也能赢）

```
W1: SELinux attempt 1/5
[slab] whole prepare  ×3        <- 页闸门拒了两次，三次 spray
[T+8365ms] heap spray done
mcast route enter walk#2        <- 编号从 walk#2 起步（不是 walk#1）
owner pool exhausted (walk_seq=6 of 7) -- rebuilding   <- 池重建了
mcast route won seq=1 walk#2 → Write 1 complete
W2: cred walk#3 won → W2b walk#4 won (routed=1) → second shot HIT → exploit complete
```

**推翻我上一轮的两条**：

1. **「池重建必崩」——错。** shot5 的 `walk_seq=6 of 7` 触发了重建，照样一路赢到底。
   （我上一轮从 app293 推出来的"重建=在坏掉的内核里再打一次"没有实测依据。）
2. **「`write LANDED` 是 W1 成功的判据」——错。** shot5 的 `write LANDED` 计数是 **0**，
   但有 `Write 1 complete`，而且赢了。那行 `[ckpt] enforce=0 -- write LANDED before the join`
   只在某些路径打印（shot4 走的是 "waiting for the walk" 的 ckpt 轮询路径）。

**页闸门重试（多次 spray）也不等于 W1 重试**：shot5 三次 spray 但 `W1: SELinux attempt` 始终 1/5。

## 修正后的判据（目前唯一站得住的）

| 局 | W1 attempt | `Write 1 complete` | 结果 |
|---|---|---|---|
| shot5 | **1/5**（3 次 spray、池重建） | ✅ | 赢 |
| shot6 | 1/5 | ✅ | 赢 |
| shot1 | 1/5 | ✅ | 赢 |
| res287/288/289 | 1/5 | ✅ | 赢 |
| shot2 | 1/5 | ✅ | 输（只在 second shot 5×MISS，已知抽签） |
| **shot4** | **2/5** | ❌ | 崩（重试那次） |
| shot3 | 1/5 | ✅ | 崩在 W2（悬垂 waiter 挂到别人的锁） |

⇒ **判据是「W1 是否在第一发就写出 `Write 1 complete`」**。写了 = 后续至少能走到 second shot；
没写而进入 attempt 2 = 崩（shot4）。

## 当前战绩

今天 5 局：**3 胜 2 负**（shot1、shot5、shot6 胜；shot2 抽签、shot3 W2 崩、shot4 W1 重试崩 —— 实际是 6 局 3 胜 3 负）。
历史 6 局：5 胜 1 负。
合并 **8 胜 4 负**。

**release APK + UI 按钮这条路径没有系统性退化** —— 连打两发全中，其中一发还是最脏的形态。
