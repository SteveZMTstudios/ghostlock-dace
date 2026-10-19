# round132 — app 自载"会话级 Magisk"：机制取证、缺口修复、验证狩猎

日期：2026-10-09 17:2x–18:0x ｜ 设备 `C101X36101815`（dace / TicWatch Pro 5，BL 始终 `locked=1`）

---

## 0. 定性的纠正（Steve）

> 「root 残留？那不叫残留，那叫**接口**！我们要做的就是让 GhostLock app **纯自身**载入会话级 magisk。」

⇒ ① 别再"检测到 root 就 reboot 清场"；那份活 root **就是交付物/接口**，要么留着，要么**立刻用它**。
② 目标 = **app 自己**（不靠 PC、不靠手工脚本）把**会话级 Magisk** 载起来。
（本轮据此把之前的"清场策略"停用，改为"命中即用"。）

---

## 1. 取证：app 里"自载 Magisk"的机器**已经存在**（在已装 APK 内）

| 件 | 位置 | 作用 |
|---|---|---|
| `MagiskBundles.kt` | app java | 解析来源（已装管理器 `app:<pkg>` ▸ 设备 bundle ▸ APK 内 asset），解包 + `ensureTools()` 铺 shim |
| shim `magisk.sh` | `assets/ghostlock/` → `$HOME_DIR/magisk` | payload 的 `do_handoff` **首查**此处；负责 assemble 运行时 |
| assembler `magisk_from_app.sh` | `assets/ghostlock/` → 设备 | 从**已装 Magisk APK**（`lib/armeabi-v7a/` + `assets/`）解出 32 位运行时到 `/data/adb/magisk` |
| 运行时 | `assets/magisk/30.7-armeabi-v7a/files/*` | 整套（magisk/magisk32/stub.apk/magiskpolicy/busybox/magiskinit/init-ld…） |
| env 接线 | `ExploitService.prepareEnv`（route=app） | 设 `GHOSTLOCK_HANDOFF=magisk` + `GHOSTLOCK_MAGISK_*` |

**免 root 的组装验证通过**（`shim` 的 rehearsal 路径，装到可写目录）：
```
[*] apk=…/com.topjohnwu.magisk…/base.apk (11613864 bytes)  version 30.7 (30700)  abi=armeabi-v7a
[*] magisk -c = 30.7:MAGISK:R (30700)
[*] env_check: missing=[] boot-only-missing=[] util_ver=MAGISK_VER='30.7'
装配目录：magisk(256808) magisk32 stub.apk(70013) magiskpolicy busybox magiskinit init-ld …
```
⇒ **上半段（组装）是真的、可跑。** 变 `--daemon` 时输出 `Cannot connect to daemon`（无 root，起不了 daemon，符合预期）。

---

## 2. 缺口（10-09 实测，均已修，见 §3）

1. ★ **`GHOSTLOCK_HANDOFF=magisk` 只在 ExploitService（route=app）设** → Shizuku 路（shell 域）没设 ⇒ `do_handoff` 落 ksud 分支 `[!] ksud missing` ⇒ **永不载 Magisk**。
2. **shim 命名**：Shizuku 路 `extractTools` 保持原文件名 ⇒ 铺成 `magisk.sh`，而 payload 找 `$HOME_DIR/magisk`。
3. **shim 只 `exec magisk --daemon`** ⇒ 跳过 boot stages；而 10-05 里程碑第 116 行实测：`--daemon` 不跑 `preserve_stub_apk` ⇒ 管理器被自己卸载、`su` 不被服务。**app 的机器比**已验证的** `dev-magisk-enable.sh` 缺了下半段**（`/debug_ramdisk` tmpfs + WORKERDIR 挂载 + applet 软链 + `--post-fs-data/--service/--boot-complete` + `Allow=2` 策略）。
   ⇒ 关键事实：`load_recipe_file()`（`main.c:4832-4870`）**把 recipe 里每个键都 `setenv`**（非白名单，只跳过已设的）⇒ **Magisk 键放进 recipe 即可让任何路执行 handoff**，无需 C 侧改动。

---

## 3. 本轮实施的修复（app 侧）

| # | 文件 | 改动 |
|---|---|---|
| 1 | `assets/ghostlock/magisk-enable.sh` | **新增**：把 10-05 **已验证**的会话 Magisk 配方放进 assets（`SRC` 参数化为 `$GHOSTLOCK_MAGISK_HOME`；su 策略额外补 `$GHOSTLOCK_MAGISK_SU_UID`）。 |
| 2 | `assets/ghostlock/magisk.sh` | `--daemon` 调用改为**跑 `magisk-enable.sh`（已验证全流程）**，不再裸 `exec magisk --daemon`；`-V` 轮询仍走快速转发。 |
| 3 | `MagiskBundles.kt` | `TOOL_ENABLE` + `ensureTools()` 一并铺 `magisk-enable.sh`（route=app）。 |
| 4 | `shizuku/ShizukuUserService.kt` | 铺 shim 名 `magisk.sh → magisk`（copy）；设 `GHOSTLOCK_HANDOFF=magisk`、`MAGISK_HOME/APPLY_POLICY/ASSEMBLER/ENABLE`（work dir 相关）。 |
| 5 | `recipe/dace-5.15.144.env` + `assets/ghostlock/recipe.env` | 新增 `GHOSTLOCK_HANDOFF=magisk`、`GHOSTLOCK_MAGISK_HOME`、`MAGISK_APPLY_POLICY`、`MAGISK_PROTECT_BOOT`、`MAGISK_FROM_APP`（canonical == asset）。 |

构建：`BUILD SUCCESSFUL`；APK 校验：`assets/ghostlock/magisk-enable.sh`(10790) 入包、asset recipe 带 5 个 Magisk 键、**payload 仍是 `d252add5`（未动）**、dex 含新串；`adb install -r` → `Success`。
`sh -n` 四个 shell 脚本全 OK。

---

## 4. 率：真正的门（本轮再确认）

- 8 发 AFU 电池：`CORE=3` 得 **3/3 doors**；随后同配置 8 发狩猎 **0/8**（`walk_won` 3/0/3/…，全部 PANIC）。
  ⇒ **`CORE=3` 不是银弹**，率的方差极大（0/8 ~ 3/3），本质是"每发**第一次写**的单发回收命中率"。
- 复核电池归档：arm-B（`main=3`）确实 `doors=1`、arm-A（`main=0`）`doors=0` ⇒ 该批 CORE=3 的优势**真实**，但不稳定。
- 物理：`/proc/cmdline` 有 `irqaffinity=0-2` ⇒ **只有 CPU3 无 IRQ**；`adb shell` affinity mask=9={0,3}；cpuset 全 `0-3`。
- Shizuku 路曾报 `core 3 not active; remapping main -> 0`（瞬态 affinity 读取），另一次 `cpu pair: main=3`。

⇒ **要"稳定自载"，率必须解决**；抓手仍是"给第一次写一个见证"或"补回收确定性"（payload 级，改哈希）。

---

## 5. 验证狩猎（进行中）

`work/afu-magisk-hunt.sh 12`（recipe 自带 Magisk 键 + `CORE=3`）：每发 AFU 路，命中 `DOORS-OPEN` 即停，
当场抓：payload 的 `magisk/handoff/ksud/doors` 行、`/data/local/tmp/su` 通道、**`/debug_ramdisk/magisk su -c id`**、`magiskd` 进程。
设备侧已铺好**新** shim（`/data/local/tmp/magisk`，8608B）+ `magisk-enable.sh`(10790) + assembler(16727)。
**目的**：拿到第一条"exploit → 真会话 Magisk（`su` = `u:r:magisk:s0`）"的认证证据。

---

## 6. ★ 新增硬证据：**开火安静度是成败的分界**（本轮 12+4 发）

把"开火时的 `[settle] firing: cpu-kwork-ji/s=N`"当作自变量重新排：

| 批次 | 开火 kwork | 结果 |
|---|---|---|
| 电池 arm-B（10-09 17:1x） | **27 / 27** | `won=3` / `won=4`（**满胜**，doors=1） |
| 电池 arm-A | 33 / **134** | `won=1` / `won=0` |
| **hunt-1（12 发，CORE=3）** | **116 121 137 170 160 117 156 129 132 33 126 131** | **全部 `won=0`**（doors=0） |

⇒ **≤~30 ⇒ 胜；≥~116 ⇒ 全败。** 而这批 hunt 几乎全在 ~120 的噪声里开火 ——
机理在 `util.c:873-905`：闸门是**相对**判据（当前样本 ≤ 本次历史最优 ×1.25），地面的 `calm` 对 `cpu-kwork-ji/s` **恒为 0**
（注释：idle ≈4，任何"像样的地面"都永不满足），而 **`SETTLE_MAXMS=20000` 只给 4 个样本** ⇒ 等不到安静窗就
`[CAP -- never found a quiet moment]` 开火 —— 正是闸门存在要避免的那段抖动。
⇒ **这是免重编杠杆**（`SETTLE_MINMS`/`MAXMS` 已被 `load_recipe_file` 与 afu-shot 的 `EXTRA_KV` 覆盖并回读校验）：
**`GHOSTLOCK_SETTLE_MINMS=90000; GHOSTLOCK_SETTLE_MAXMS=180000`**（让它在解锁后的活动洪峰过去、机器真安静时再开火）。
本批狩猎（8 发）正在跑，判据 = 开火 kwork ≤40 且 doors 率上升。

> 关联：这条与"每发第一次写的单发回收命中率"是**同一个问题**的两面 —— 抖动越大，目标 order-2 块越容易在
> prepare→walk 之间被抢走。闸门就是唯一能在**同一发内**降低抖动的免重编手段。

## 7. 设备与产物
设备：多次 panic 重启、**BL 全程 `locked=1`**、无残留、可用（只写 `/data`、`/cache`）。
新增/改动：`assets/ghostlock/magisk-enable.sh`、`assets/ghostlock/magisk.sh`、`recipe/dace-5.15.144.env`、`assets/ghostlock/recipe.env`、`MagiskBundles.kt`、`shizuku/ShizukuUserService.kt`；
工具：`work/app-magisk-shot.sh`、`work/afu-magisk-hunt.sh`。
