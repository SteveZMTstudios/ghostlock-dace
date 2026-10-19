# round138 — 跨启动自愈"app 纯自身"实测：机制成立、暴露挂死风险

日期：2026-10-10 13:0x–13:4x
设备：TicWatch Pro 5 dace，5.15.144，BL 全程 locked=1；只写 /data、/cache。

## 1. 本轮做了什么（首次真正把"无人值守自愈"打开并观察）

把 app 的 **跨启动重试**（`Jailbreak.KEY_RETRY_BUDGET`）从默认 0 设为 20，武装后 reboot，
走 **BootReceiver → ExploitService → app 纯自身（untrusted_app，不用 Shizuku）** 这条路。

逐字证据（logcat，tag GhostLock / google_poc_app）：

```
boot: android.intent.action.LOCKED_BOOT_COMPLETED locked=true armed=false
boot: previous run never finished (stage='preparing') -- failure cue
boot: retry budget 16 -> 15; re-arming for one more attempt
boot: firing (dry=false bundle=app:com.topjohnwu.magisk) -- arm consumed
recipe: 28 keys from ghostlock/recipe.env
magisk shim -> /data/user_de/0/io.github.ghostlock.dace/files/magisk (executable=true)
phantom limiter disable=true
exec /data/app/.../lib/arm/libghostlock64.so mode=jailbreak (uid=10089 euid=10089)
[settle] +55.0s memfree-kB/s=4487 thr<=2048 (best=100) quiet=0/3
[settle] +65.0s memfree-kB/s=171  thr<=2048 (best=100) quiet=2/3
[settle] +70.0s memfree-kB/s=1066 thr<=2048 (best=100) quiet=3/3
[settle] +75.0s memfree-kB/s=483  thr<=2048 (best=100) quiet=4/3
```

判读：
- **app 纯自身自愈确实按设计工作**：BFU 自动开火、载荷在 BFU 跑完整 settle 门、失败后
  跨启动重试（预算 20 → 16 → 15 → … → 12，即已自行重启 ≥8 次）。
- **BFU 的开火指标是 `memfree-kB/s`**（不是 CPU-kwork），且启动洪峰里它在 4487↔171↔1066↔483
  剧烈抖动；`SETTLE_MINMS=90000` 是"地板"，但**真正让门等的是 quiet=3/3**（+70s 满足），
  90s 地板只浪费约 20s。⇒ 缩短 MINMS 的收益很小。
- app 域路 8 发 **0 doors**（与历史 BFU 2/13、AFU 0/16 同量级，~15%/boot）。

## 2. ★ 曝光的问题：**电池被跑空**（更正：不是内核挂死）

第 ~9 发之后，**手表从 USB 总线整体消失**（主机侧连 `VID_18D1` 都不再枚举），
持续 >25 min 未回，我一度判为"启动早期挂死"。

**2026-10-10 更正（Steve 提供事实）**：**那是电池耗尽关机**，不是内核挂死。
手表一直插在**电脑 USB 口**上，但仍有电被跑空。

据此重判：
- 前 8 发**不是**"干净 panic 重启后回来"这一条被推翻——它们照样重启；
  但每发都是**重负载**（前台服务 + 屏/唤醒 + ~1000 个 order-2 块的 spray + 每次重启），
  **PC USB 口的充电电流抵不过耗电**，约 40 分钟内把电池跑空 → 关机 → USB 消失。
- 所以"挂死 vs panic"的分界**目前没有证据**；已记档的挂死担忧**撤回**，改为"功耗墙"。
- 好消息：设备没有卡死——电池一到就回来（`work/recover-watchdog.sh` 会在回来瞬间停循环）。

⇒ **新结论：无人值守重试的第二个硬约束是"功耗"**（第一个仍是"率"）。
一个 ≥80% 的方案（~11 次启动）必须让**每次尝试的耗电**足够低，且电源要能补上
（PC USB ≈ 500 mA，壁充/带电源的 hub 才够），否则会像这次一样半途断电。

## 3. 已实施的修复（本轮）

**电量闸门**（`Jailbreak.powerState/powerOk/minBattery` + `BootReceiver` 开火前）：
- 开火前读电量；**低于阈值（默认 30%）就不开火，且不消耗 arm**（`armed` 保持 true），
  发一条通知，等下次开机（充上电）继续。
- 效果：把一次无人值守会话的放电**钳在阈值以上**，半途断电不再发生；充上电即可续跑。
- 可用 `--ei min_battery <pct>` 调整。
- 附带说明：仅"插着"不足以判定安全（PC USB 口会净放电），所以闸门看**电量**而非 plugged。

**自动恢复**（`work/recover-watchdog.sh`）：设备一回 adb 就 `pm disable-user` 停循环并取证，
避免"跑空 → 充上电 → 又自动开火 → 又跑空"的循环。

## 4. 待办（回来就做）

1. 每次尝试**低功耗**：确认开机路不强亮屏（BFU 下 activity 本就被拒，大概率不是主因）；
   缩短 settle 空等；必要时把前台服务通知降级。
2. 把无人值守会话放到**壁充/带电源 hub**（PC USB 不够）。
3. **仍缺"app 路一次成功（doors→handoff→Magisk）"的现场证据**——需要在足电 + 充足电源下跑一次完整重试会话。
4. 率：仍 ~15%/boot ⇒ ≥80% 需 ~11 次启动；这是当前的主要"效率"瓶颈。

## 5. 设备安全

BL 全程 `locked=1`；未写 `/data` `/cache` 以外任何分区。
设备已恢复：`5ab44090`、Enforcing、app 重新 enable 且 `armed=false`/`retry_budget=0`（不自动开火）。

## 6. ★ 会话实跑结果（14:23–15:02，budget=10）

安全修复全部生效、机制全通，但**10 发 0 中**：
- 电量闸门实测有效：会话中 41%→63%（PC USB 也够，因为发与发之间有重启/充电），**未再跑空**。
- 灭屏实测有效：`ScreenWake` 从未触发，开机 ~30s 后 `mScreenState=OFF/Dozing`。
- 重试实测有效：`retry budget 10->9 … 1->0`，共 10 次启动，每次 `power gate ok` + `arm consumed`。
- 失败是**干净 panic→reboot**（pstore `Comm: libghostlock64` / `rt_mutex_adjust_prio_chain+0x14ac`）。
- **结果：10 次 doors=0。** `P(0/10 | p=0.15)≈20%` ⇒ 既可能运气差，**也可能 app 路(p) 低于 shell 路**。
- 终态：`d90e83a6` stable、Enforcing、电量 63%、`stay_on_while_plugged_in=0`、无 residue、无循环。

**结论**：机制侧"app 纯自身自举"已经闭环；**瓶颈仍是单发命中率**，且现在多了一个疑问——
app 路是否比 shell 路更差。下一步应是**用最少代价测这两条路的 p**（而非再打长循环），
再决定把重试预算放在哪条路上。
