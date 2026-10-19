# round126 —— 交付链第一次有认证仪器；粘性 `runner_env`；trim 判据被决断

日期：2026-10-08 21:17–22:17（Steve 要求暂停时收尾）

---

## 0. 一句话

本轮**没有**新的 `doors open`。但交付链（app→Shizuku→payload）**第一次被认证仪器量到**，
并决断了一条事先写死的判据：**开火前的 `am kill-all` 不是杠杆**；
同时揪出并修掉一个**会让所有 app 路样本跑错臂**的缺陷（粘性 `runner_env`）。

---

## 1. 起手（系统要求 + 取证）

- `MEMORY.md` 已按系统要求压缩重写（17.5 KB → ~11 KB，未丢操作事实）。
- 设备起手实测：BFU（`Unlock time: <unknown>`）、BL `locked=1`/`green`、`enforce=1`、
  `shizuku_server` uid 2000、无 root、BT `crashed 0`、无残留载荷、`boot_id=96ea5510`（与上一轮终态同一 boot）。
- 无 PIN 时 `unlock-afu.sh` 循环 5 次失败（锁屏有凭据，`MENU`/`dismiss-keyguard` 不足以过）；
  Steve 给了 PIN 后一次成功：`Unlock time: +9s801ms ago` / `RUNNING_UNLOCKED` / MemFree 30.8 MB / procs 407。

## 2. 交付链的五个前置项：**实测**（不是假设）

| 项 | 实测 |
|---|---|
| shizuku starter | 设备**只有 `lib/arm/`**（32 位用户空间）⇒ `shizuku-start.sh` 硬编码 `lib/arm` **正确**；10928 B 且可执行 |
| 权限 | `manager.permission.API_V23: granted=true` |
| ghostlock 包 | **只有一个** `io.github.ghostlock.dace`（"装了两个"不存在） |
| 源配方 vs app asset | `ASSET==CANONICAL` |
| **已安装 APK 的 asset** vs 源配方 | **`INSTALLED-ASSET==CANONICAL`** |

最后一条是**必需**的：app 只"运输"配方（`Jailbreak.kt:169 RECIPE_ASSET`），
⇒ "这一发跑了哪个配置"是 **已安装 APK 的属性**，必须查。

## 3. 新仪器：`work/app-shot-afu.sh <def|notrim|trim>`

**为什么必须另写**：`afu-shot.sh` 打的是 `adb shell` 的 `/data/local/tmp/run.sh` ——
**adb 代理路**，与交付链同 uid/域，但
① 不经 `ShizukuUserService` ⇒ **看不到 `GHOSTLOCK_UITRIM`**；
② 喂 `/data/local/tmp/recipe.env` 而不是 app 的 asset。
⇒ **交付链此前没有仪器**（`afu-appshizuku-1008_204428` 是手搓的，归档里 `app.log` 是 0 字节）。

新驱动复用同一套纪律：AFU 闸门（`Unlock time`，开火前）+ `regime.txt` 落盘 + asset 校验 +
四项硬判据 + **不写任何配方键** + 从不 reboot。

## 4. ★★★★★ 粘性 `runner_env`：我的第一发跑错了臂（缺陷，已修）

第一发要"默认臂"、**没传** `UITRIM`，但 logcat 写：
```
GL| <s> trim: DISABLED (GHOSTLOCK_UITRIM=0)
```
`GHOSTLOCK_UITRIM` **不在 asset 里** ⇒ 只能来自 `runnerEnvOverrides()`：
`RunActivity.kt:112` `getStringExtra("runner_env")?.let { setRunnerEnvOverrides(this, it) }`
→ `Jailbreak.kt:269` **写 SharedPreferences**，`runnerEnvOverrides` 是**整串替换**（按 `;` 切）。
⇒ **不传 = 上一发的值永远幸存**。

- **这个坑早已被记下**：`shizuku-freshboot2.sh:17,22`、`shizuku-hunt.sh:155`。**我的新驱动重复了它**
  —— 又一次"harness 里我以为的默认值"。
- **修法（已落）**：**每发都显式传** `--es runner_env`；默认臂传 `''`（空串 ⇒ overrides 为空 ⇒ 真回到 asset 配方；
  字面引号必需，否则 `am` 报错）；并**从 app 日志回读实际生效的臂**，不符则 `trim_match=0`、该发标为**不可用**。
- 排除项：`restamp=50000` **不是**第二个粘性键，是 payload 默认（`fops.c:529` `MCAST_RESTAMP_ROUNDS_DEFAULT 50000L`）。
  `GHOSTLOCK_UITRIM` 不在 payload 源码里（只被 Kotlin 读），不需要进 payload 白名单。

## 5. ★★★★★ 载荷身份：**排除**（app 装的就是成功那发的二进制）

| 来源 | size | sha256 |
|---|---|---|
| app `lib/armeabi-v7a/libghostlock64.so` | 2401688 | `d252add5…` |
| app `lib/arm64-v8a/libghostlock64.so` | 2401688 | `d252add5…` |
| 成功那发的 `bin=` | 2401688 | `d252add5…` |

⚠️ 成功发的 launch 行是 **`bin=gl225`**（记忆里曾误记 `gl223`）。⇒ 交付链跑的就是那条成功过的 binary，
**"app 里是另一个 payload" 这个怀疑被干净地否掉**。

## 6. ★★★★★ app 路 A/B：判据被决断 —— **trim 不是杠杆**（n=4，全部臂已回读核实）

| 目录 | 臂 | trim_obs | match | payload `state` 开火时 | 结果 |
|---|---|---|---|---|---|
| `appshot-def-1008_213521` | def | ON | 1 | procs 389 **memfree 288 MB** | PANIC `+0x4b8` |
| `appshot-def-1008_214520` | def | ON | 1 | procs 447 **memfree 281 MB** | PANIC `+0x4b8` |
| `appshot-notrim-1008_214020` | notrim | OFF | 1 | procs 603 memfree 23.4 MB | PANIC `+0x4b8` |
| `appshot-notrim-1008_215015` | notrim | OFF | 1 | procs 503 memfree 18.4 MB | PANIC `+0x4b8` |

**事先判据**："若开火前的 `am kill-all` 正是让交付链 miss 的那一环，`notrim` 应到 `doors open`、`def` 不到。"
⇒ **两臂同签名（全 `+0x4b8`、`walk_won=0`）⇒ trim 不是杠杆。**

**更强的一条**：`def` 臂在 **288 MB（极浅）**也死在 W1。⇒
**"内存深度决定 W1"在交付链上不成立**。而 trim 恰好把开火内存推到两个极端
（ON ⇒ ~285 MB；OFF ⇒ ~18 MB），**交付链从未落在 ~64 MB —— 唯一那条成功所在的区间**。

### 与成功发的逐段对比（同 target / 同 `slide=pselect` / 同 `restamp=50000` / 同 `off=96`）

| | 成功（adb 路 `gl225`，63.8 MB） | 失败（app def，288 MB） |
|---|---|---|
| `zone_free` | 15956 | **70403** |
| `mm_struct` | 256/16/256 | **208/13/193** |
| `alloc_pages_per_s` | 29 | **48** |
| W1 | **`mcast route won`** | 崩 `+0x4b8` |

⇒ 差别**只在几何**，不在载荷、不在配置。

## 7. adb 路对照（同二进制 `gl225`、同交付配置、只改"开火前是否 `am kill-all`"）

| 目录 | 臂 | 门时 memfree | 开火时 | `walk_won` | 结果 |
|---|---|---|---|---|---|
| `afu-1008_220028-slot1` | T | 19012 | 17948 | **1** | PANIC |
| `afu-1008_220451-slot1` | N | 11344 | 13688 | **1** | PANIC |
| `afu-1008_220921-slot1` | T | 22168 | 13836 | **2** | PANIC |
| `afu-1008_221352-slot1` | N | 19804 | 14692 | **0** | PANIC |

两条**新的、可用的**事实：
1. **`am kill-all` 的效应是秒级瞬态**：adb 路里打完 30–60 s 后 memfree 已回到 13–22 MB
   ⇒ 只有交付链"exec 前 800 ms 才 trim"才吃得到那个 ~285 MB 的瞬态。
   ⇒ 本轮 T/N 因此**没能真正制造"浅水开火"条件**（这是本实验的设计缺口，须记下）。
2. adb 路在 ~13–22 MB（深水）**`walk_won` 可以是 1 甚至 2**，而 app 路在同深度是 **0**
   ⇒ 两条路在**同配置、同二进制**下仍有系统差异，**不只是内存深度**。（n=4，不足以定位，仅登记。）

## 8. 本轮结论（只说站得住的）

1. 交付链**已有认证仪器**（`app-shot-afu.sh`），臂可回读、工况落盘。
2. **trim 不是杠杆**（判据已决断）。
3. **载荷二进制不是解释**（app 装的 == 成功过的那个）。
4. **"内存深度"不足以解释**：交付链在 288 MB 也 miss，而 adb 路在 13–22 MB 也能 `walk_won≥1`。
5. ⇒ 剩下的差异候选（**未验证**）：① 开火时的**几何**（`zone_free`/`mm_struct`/`alloc_pages_per_s`
   这一组随"trim 瞬态 vs 自然状态"变化，而交付链只经历过两个极端）；
   ② **执行上下文**（ShizukuUserService 的 exec 环境 / `run.sh` 包装差异）。
6. **`doors open` 仍然只有 1 条认证样本**（`afu-1008_144817-slot1`，开火 63.8 MB）。

## 9. 下一格（已排序，判据待写）

1. **让交付链在 ~60 MB 开火**：把 `TRIM_SETTLE_MS`（=800 ms，编译期常量）变长，或 trim 后先等再 exec
   —— 这是"交付链唯一没试过的区间"，且**机制上直推**（trim 效应是秒级瞬态）。
   ⚠️ 属**跨范围改动**（改 app 常量/新增 runner_env 键）⇒ **先问 Steve**。
2. 若 ① 无效 ⇒ 分离**执行上下文**：`run.sh` 与 ShizukuUserService 的 exec 环境逐键差分
   （`/data/local/tmp/run.sh` 已知会额外设置环境，见 `run.sh`）。
3. 把 adb 路的"自然 settle 到 ~60 MB"**变成可复现的臂**（而不是靠 uptime 巧合），再谈率。

## 10. 设备终态（暂停时实测）

`boot_id=9a7483da…`（最后一次 panic 重启后）、uptime 87 s、**BFU**（`Unlock time: <unknown>`）、
`enforce=1`、BL **仍 `locked=1`/`green`**、MemFree 198 MB、procs 448、
**无残留载荷进程**、`shizuku_server` 未在跑（随 reboot 消失）、app 进程存活（正常）。
无残留 harness 进程。
