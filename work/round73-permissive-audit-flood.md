# Round 73（更正版）— 设备的不稳定是我们造成的：permissive 留下的 SELinux 审计洪水

日期：2026-10-01 12:2x
**本文件替换了同轮次被我删掉的 `round73-afu-w1-lands-and-bluedroid-damage.md`。**
那一版的结论（"这表本来就是坏的，风暴早于我们"）**是错的**，已删除；下面是查明后的版本。

---

## 0. 一句话

W1 那一次 8 字节存储把 `selinux_state` 留在
`enforce=0` + `checkreqprot≠0` + `policycap[0..4]` 全为非零 的状态，**而且我们没有把它恢复**。
在这个状态下内核的 SELinux 审计会洪水式溢出，system_server 因此被 watchdog 反复重启
（每 2–12 分钟一次），设备表现为"界面无响应"；同时这个风暴把机器的分配速率顶到 ~3200 pages/s，
**这又正是"AFU 永远打不中 W1"的近因——自伤。**

---

## 1. 我是怎么错的（Steve 的 CTS 论证）

Steve 的反驳：一台零售表不可能带着这么多 wtf 甚至无法运行还能过 CTS。

我的错误有两处，都是方法上的：

1. **把"dropbox 里 00:28 就有"当成了"早于我们"。**
   `dumpsys dropbox` 上限 **300 条**，而 00:28→03:11 这个窗口**整段都在我们自己的操作期里**
   （00:41 有 t20 运行、02:57 `bfuroot.sh`、03:05–03:11 A/B 循环、03:14 我做的 sysrq 重启）。
   "dropbox 最早的一条"根本不是"设备最早的问题"。
2. **没有识别形态。** 那串"风暴"每簇**恰好 7 条**：
   `1×AlarmManager + 5×SystemServiceRegistry + 1×com.google.wear.services` ——
   这不是"慢性病"，**这是 `system_server` 走一遍 `startOtherServices()` 的指纹，也就是它在重启。**

---

## 2. 证据：风暴窗口 == 我们的活动窗口

把 dropbox 的时间轴摊开（`SYSTEM_BOOT` × 11，7 条簇 × 30）：

```
SYSTEM_BOOT : 00:50 00:54 00:58 01:07 01:15 01:22 01:59 02:35 02:39 03:18 12:15

wtf 7-簇   : 00:43 00:44 00:48 00:52 00:53 00:54 00:58 01:00 01:01 01:02 01:07
             01:10 01:22 01:24 01:32 01:34 01:39 01:45 01:49 01:53 01:58 02:01
             02:03 02:29 02:37 02:52 02:58 03:11 03:18 | —— 9 小时空白 —— | 12:12
```

* **簇数 30 ≫ boot 数 11** ⇒ 不是启动产物，是运行期反复重启。
* **风暴区间 00:43 → 03:18** —— 正是我们整夜在跑 exploit 的区间。
* **03:18 之后停了整整 9 小时**（只剩 06:03 / 09:39 / 11:51 / 11:54 / 12:03 几个零散单点）
  —— 那段时间设备闲置、我们没碰它。
* **12:03 / 12:05 / 12:11 / 12:12 我一开跑，7 条簇立刻回来。**

**⇒ 变量是我们，不是这台表。**

---

## 3. 机制：审计洪水（直接证据）

`SYSTEM_AUDIT` 转储（每次启动采上一轮内核 audit 尾）里**只有一种内容**：

```
[ 4298.347228][ T1699] audit: rate limit exceeded
[ 4306.286183][ T1699] audit: rate limit exceeded
[ 4454.548571][ T1699] audit: rate limit exceeded
[ 4741.465105][T20177] audit: rate limit exceeded
[ 4875.287461][T26436] audit: rate limit exceeded
...
```

`audit: rate limit exceeded` 是审计队列溢出时内核打的。**整段尾全是它** ⇒ 审计在被洪水式冲刷。

为什么？W1 的 store 值恒为 `base+0x100`，小端展开后落进 `selinux_state` 的 8 个字节：

| 偏移 | 字段 | 我们写入的值 | 后果 |
|---|---|---|---|
| 0 | `enforcing` | `00` | permissive：**所有本会被拒的访问全部进审计** |
| 1 | `checkreqprot` | 非 0（实测 `0x01`/`0x41`） | 改变了"检查哪一侧保护"，产生新形态的 denial |
| 2 | `initialized` | `base` 的第 3 字节（守卫保证非 0）| 这一项是好的 |
| 3–7 | `policycap[0..4]` | `36 80 ff ff ff` / `63 80 ff ff ff` | **5 个 policy capability 全被强行打开** |

布局不是猜的：`enforcing@0x00 / checkreqprot@0x01 / initialized@0x02 / policycap@0x03`
来自本镜像的 BTF，而且**偏移 0 和 1 被读回验证过**——跑完 W1 后
`cat /sys/fs/selinux/enforce` = 0、`checkreqprot` = 1，与写入字节逐位吻合。

**⇒ 在一个按 enforcing 调优的 Android 策略上强行打开全部 policycap 并切到 permissive，
denial/audit 数量是设备从未被测试过的量级** ⇒ 内核审计溢出 ⇒ `logd`/`auditd` 饱和 ⇒
system_server 主线程被拖住 ⇒ **Watchdog 杀掉 system_server ⇒ 重启 ⇒ 一串 7 条 wtf。**

这条链同时解释了另外两件事：

* **蓝牙**：`LegacyConfigFile::Write()` 断言失败（`StorageModule::SaveImmediately`）在
  00:48–01:03 密集出现 39 次，之后 11 小时再没有过 —— 它跟着风暴窗口走，不是"这台表的慢性病"。
* **"AFU 永远打不中"**：端口注释记录的 AFU 基线是 `alloc_pages_per_s ≈ 3200`，
  而那正是我们自己上一轮留下的 permissive 状态制造出来的抖动。
  12:05 那次设备刚闲置 9 小时后我跑 AFU，**`alloc_pages_per_s = 34`，W1 attempt 1 就赢。**
  ⇒ 所谓 AFU/BFU 的差别，很大一部分是**自伤**。

---

## 4. 该套上的保护（best practice，尚未实施）

W1 必须写这 8 个字节（这是漏洞利用本身），所以**保护要放在"写完之后"**：

1. **root shell 一立起来就立刻恢复 `enforce=1`。**
   payload 此时已经是 root（`context=kernel`），`echo 1 > /sys/fs/selinux/enforce` 即可。
   这一条就能掐掉审计洪水的来源。
2. **同时恢复 `checkreqprot = 0`**（`/sys/fs/selinux/checkreqprot` 可写）。
3. **把 `policycap` 也修回来**：重载策略即可重新初始化 `selinux_state`
   （`cat /sys/fs/selinux/policy > /sys/fs/selinux/load`，root 在 permissive 下可行）。
   这是唯一能修 policycap 的干净办法——它没有 sysfs 单点接口。
4. **`[-] SELinux left permissive` 这个"正常退出"必须取消**：
   工具不允许把设备留在 permissive 状态；退出前若 `enforce != 1` 应报错并自动恢复。
5. **`W1_HOLD_SAMPLES`（故意 hold 5 秒）不能出现在默认路径上**，
   它只应该属于显式诊断开关，且退出前恢复。
6. `--w1-only` 同理：它现在跑完就 `return 0`，什么都不恢复。

---

## 5. 设备现状 / 要不要恢复出厂

**不需要恢复出厂。**

* 03:18 → 12:12 的**9 小时完全安静**证明：这次损伤是**内存里的 `selinux_state`**，
  **重启就没了**；不是磁盘级不可逆损坏。
* 磁盘上还剩的是少量 `unlabeled` 文件（`/data/local/tmp` 下 3 个：
  `gl131`/`gl132`/`ab_flush.sh`，以及可能的 `/data/misc/bluedroid/*`）。
  按项目铁律：**`restorecon` 修，不用重启、更不用恢复出厂。**
* 当前设备：重启后在 `enforce=1 / checkreqprot=0`，框架正常，处于 BFU 锁屏。

## 6. 这轮还顺手确认的两件事

* `--w1-only` **也会 panic**：`ro.boot.bootreason = kernel_panic,bug`
  ⇒ W1 的 PI 路由在 miss 时会走到 `BUG()`，所以"只跑 W1 就不会崩"这个假设不成立，
  用它做隔离实验会被脏掉（12:22 那次就是这么废掉的）。
* 上一轮我用 `--spray-only` 做的"复现"仍然成立（BFU 上 1/8），
  但当时把它的意义读小了：**那个失败率很可能同样是被上一轮留下的 permissive 抖动抬高的。**
  干净起点的对照（12:05，闲置 9 小时后）是 `attempt=1` 一次过。
