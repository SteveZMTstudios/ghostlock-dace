# 交接文档 — TicWatch Pro 5（dace）会话级 Root

> 写于 2026-10-27 23:41。读者：接手这个仓库的人（可能是你自己，或有 root 研究经验的工程师）。
> 先读 `PROJECT-BOOK.md` 的架构与目录，再读本文的"已知问题"和"注意事项"。

---

## 1. 当前进度（一句话）

**能做出来，但不稳定、且 app 外壳的显示与交接通道有明确缺陷。**
2026-10-27 23:32 那一发由用户手动点火成功：`uid_beacon lead_uid=0`、`adb su -c id` = `u:r:magisk:s0`、`magiskd` ×2、SELinux 恢复为 `enforce=1 checkreqprot=0`。

### 1.1 今日量化（2026-10-27，同一 payload / 同域）

| 口径 | 值 |
|---|---|
| 总发数 | 29 |
| 成功（MAGISK） | 12 |
| 真正点火（走到 `doors open`） | 14 |
| 全口径成功率 | **41.4%**（Wilson 95%: 25.5–59.3%） |
| 点火率 | **48.3%** |
| 点火后胜率 | **85.7%** |

结论：**瓶颈在点火前的取页（页闸门），不在 Magisk 交接。**

### 1.2 设备当前状态（交接时）

```
boot_id      208b3b7c-2dfc-4cb3-84de-7a51ea03ddd0   （23:24 重启后）
enforce      Enforcing        checkreqprot=0        attr=shell:s0（SID 正常）
magiskd      2 个进程（u:r:magisk:s0）
payload      3 个 libghostlock64.so 仍活着（u:r:kernel:s0）——会话级 root 仍有效
已安装 APK   payload=7f21e9a7（0033） / dex=4c8c47b1 / attempts=15 / leaks=6
```

**先别重启**：现在这个窗口可以用来测 Magisk 模块 / app 行为；重启后需要重新利用。

### 1.3 仓库状态

- 分支 `master`，HEAD 见 `git log -1`；无 remote（本次任务要建私有仓库）
- 已跟踪 1902 个文件、**445 MB**（`work/ARCHIVE` 里 4 个 ~72 MB 的 APK/bundle 占大头）
- 本地 `.git` 252 MB（含 10-01 起的历史）
- 工作树干净（唯一 ` m` 是子模块指针 `work/ARCHIVE/payload-snapshot-2026-10-04`）

---

## 2. 待办（按优先级）

### P0-1 GUI 日志为空

**现象**：app 的日志屏一条不显示；`logcat -d -s GhostLock` 空（root 身份也空）。
**同时**：payload 自己的镜像 `/data/local/tmp/.ghostlock_native.log` 正常增长（23:32 那发 597 行 / 40 KB，权限 `shell:shell 666`，**app 读得到**，不是权限问题）。

**代码路径**：
```
payload stdout ──redirectOutput──▶ /data/local/tmp/.ghostlock_native.log
   ShizukuUserService.forward()  （RandomAccessFile + 120ms 批量读）
     └─ callback.onLog → ShizukuJailbreak.kt:363 onLog { emit(); UiLog.add(line) }
```
`emit()` 只到 logcat，`UiLog.add()` 才是 UI。两者都没被调用 ⇒ 断点在 tailer 或 binder 回调。

**下一步判据**（不用改代码就能判定）：
```bash
adb shell logcat -G 4M
adb shell logcat -c
# 启动一次运行，边跑边：
adb shell logcat -s GhostLock
```
- 有行 ⇒ tailer 活着，问题在 `UiLog` 与 UI 的绑定；
- 仍无行 ⇒ tailer/binder 断了，去 `ShizukuUserService.forward()` 加计数（读了多少字节 / 回调返回是否异常）。

**注意**：本次运行后 logcat 已被 Telegram 的 `DLTD` 刷满（buffer 默认小、`/data/misc/logd` 无落盘文件），事后追不了。必须先 `logcat -G 4M`。

### P0-2 root 通道在恢复 SELinux 后死亡

23:32 那发的 payload 日志结尾：

```
[GLROOT] payload: doors open
[GLROOT] shell up
[-] restore agent: payload artefacts appeared -- restoring SELinux
[+] SELinux restored through root (enforce=1 checkreqprot=0)   ×2
gl: file channel: no answer for nonce 1793115140.5627 (payload running?)
[-] NO root channel reachable (file channel rc=5, socket unreachable)
[+] enforcing restored
[-] temporary root ready; root manager handoff pending
```

后果：app 的 handoff 拿不到通道，UI 停在 pending；但 `su` 本身可用（magiskd 已起）。

**判据**：
1. 在 `restore_selinux_through_root()` 前后各做一次 `RootChannel.exec("id", 2000)`，看是"前后都行、之后死"还是"restore 期间死"；
2. 检查 `/data/local/tmp/glroot.sock` 在 restore 后的属主/权限（当前 `root:root srw-rw-rw-`）；
3. 若 socket 正常但 nonce 无应答，查 channel 的 listener 进程是否被 `restore` 的 `am kill-all`/重扫带走。

### P0-3 点火率（48%）——不要用"加重试"解决

- 页闸门拒绝的三种签名：`MISS(buddy)`（`+0:0400`，页已回 buddy）、`MISS(slab)`（`0x8080`）、`MISS(no-chead)`；
- 2026-10-27 s1 那一发：15 次里 **11 次被拒**、4 次 `flags=0x8000` HIT、4 次 `route won`，**仍然没落地** ⇒ 重试次数不是解；
- 真正的抓手是 reclaim 的"页没被留住"：日志里 `[spray] reclaim: … pool(held=0 seed=0 rel_pairs=0) mov_pages=0`，`held=0` 在所有发（含成功发）都一样，**不是判别量**（这条已被证伪，别再追）。

### P1

- 把 `classify_shot.py` 接进 `hot.sh`，每发自动更新 `FAILURE-FAMILIES.md` D 表；
- `pstore` 读取自动化：Enforcing 下 `adb pull` 会被拒，用 `dumpsys dropbox --print SYSTEM_LAST_KMSG`（见 §4.3）；
- 清理 `work/ARCHIVE` 的超大文件（4 × ~72 MB），否则仓库无法推送到 GitHub。

---

## 3. 已知问题清单

| # | 问题 | 状态 | 证据 |
|---|---|---|---|
| 1 | GUI 日志空 | **未修** | 23:32 发：payload 镜像 597 行，`logcat -s GhostLock` 0 行 |
| 2 | 通道 restore 后死亡 | **未修** | `no answer for nonce` / `NO root channel reachable (rc=5)` |
| 3 | 点火率 48% | 未修 | 页闸门 `MISS(*)` 占失败的大头 |
| 4 | A1 族崩溃（`+0x1b0`） | 未修 | 两种子型：`x27=0`（NULL）；`x27=` 崩溃时刻的 ktime（TS）。23:15 手动那发：`0x1eae306eb25` = 2108.342856 s，比 oops 早 21 µs，奇数地址 ⇒ `FSC=0x21` 对齐故障 |
| 5 | A2 族崩溃（`+0x1364` / `+0x14ac`，`brk #0x800`） | 未修 | 23:25 **基线 payload** 手动那发：`+0x14ac`，栈 `rt_mutex_adjust_pi ← __sched_setscheduler ← __do_sys_sched_setattr`，`bootreason=kernel_panic,bug` |
| 6 | `do_exit+0xce8`（点着之后才崩） | 未定机制 | `brk #0x800` 在 `release_task` 循环后；`__bug_table` 被 strip，只能证明是 `BUG()` |
| 7 | 补丁 0033 的可疑点 | 已知但未触发 | 落地版只做**单窗口**多数表决（探针是三窗口交叉）；早退绕过 `init_task` 过滤 |
| 8 | 补丁 0034 | **已停用** | 破坏"一 owner 一 walk"，13 owner 时第 14 walk 回卷 ⇒ `+0xfa8` |
| 9 | 电池/成本 | 不可逆 | 本月高频上机；`cycle_count=0` 说明该节点不计数，不能当健康判据 |

---

## 4. 关键配置与注意事项

### 4.1 构建

| 项 | 值 | 为什么 |
|---|---|---|
| NDK | `27.0.12077973` | 28.x 产物小 82 KB、函数尺寸全不同 |
| clang 目标 | `aarch64-linux-android35-clang` | `-android21` 的 `PT_TLS align=8` 被 Bionic 拒绝（需 64） |
| 产物判据 | `cmp` 与 `work/gl268` 逐字节相同 | `build_payload.sh` 的 acceptance 是拿 gl226 比，**不是** gl268 |
| 已验证哈希 | `cc06729b…c158`（12 补丁）/ `7f21e9a7…7ca9`（+0033） | 两次独立构建都能复现 |

**改 payload 的唯一合法方式**：在 `work/PATCHES/` 加/改补丁 → `bash build_payload.sh <tag>` → `cmp` 校验。不要手改 `GL226-PROVENANCE`（有 `SHA256SUMS.txt` 闸门）。

### 4.2 配方（最容易踩）

`work/GhostLockApp/app/src/main/assets/ghostlock/recipe.env` 是**生成物**，被 `.gitignore` 排除。
真源：`work/recipe/dace-5.15.144.env`。

```bash
# 改完源文件后必须：
bash work/recipe/sync.sh        # 重新生成 recipe.env
cd work/GhostLockApp && ./gradlew :app:assembleRelease --offline
```
**教训**：2026-10-27 两次配方改动（`MAX_ATTEMPTS=5→15`、`LEAKS=6→12`）只改在生成物里，源文件一直是旧值；任何人跑一次 `sync.sh` 就会无声回退。别再这样。

当前生效值：

```
GHOSTLOCK_MAX_ATTEMPTS=15     # 数字由助手选定（调用点 main.c:5818/5898 也是 15），不是用户指定
GHOSTLOCK_LEAKS=6             # 源文件注释写着"6 就够，payload 会自己重建池"
```

### 4.3 读 pstore（Enforcing 下）

```bash
# 错：ls 列不出目录（shell 无 pstorefs 权限），adb pull 也会 EACCES
# 对：
adb shell stat -c '%s %y' /sys/fs/pstore/dmesg-ramoops-0     # 先看 mtime
adb shell dumpsys dropbox --print SYSTEM_LAST_KMSG            # 拿内容（8 条历史）
```
**必须比 mtime 与本次开机时刻**（`date +%s` 减 `/proc/uptime`）：早于开机 = 上一次开机的现场，不能算到这一发（`hot.sh` 现在会自动标 `STALE`）。

### 4.4 单发 harness

```bash
cd work
EXPECT_DEX=4c8c47b18f263100 bash hot.sh <tag>     # 会安装本地 APK
```
- `hot.sh` **每一发都安装本地构建**，所以 `adb install <存档>` 之后再跑 `hot.sh` 等于白装；
- 它只信任 `dex=` 与 `payload=` 两个哈希，其他身份一律不算；
- 冷启后会等框架（`pidof system_server` + `cmd package path android`），避免撞进 `ctl.restart zygote` 窗口。

### 4.5 成本红线（写在 `MEMORY.md`，必须遵守）

1. 每发前读 `/sys/class/power_supply/battery/{capacity,cycle_count}`，<40% 不跑；
2. 单次会话 ≤3 发，**禁止 `for` 连发**；
3. 能离线回答的问题不上机（反汇编、源码、日志复读优先）；
4. 每发必须绑定一个可机器判别的判据，写不出就不发；
5. 每发计入 `FAILURE-FAMILIES.md`。

### 4.6 设备红线

- 屏幕非活跃时不许常亮；
- 不写 `/data`、`/cache` 之外；不改 bootloader/内核；
- 不许 `SIGTERM` 驱动进程（它同时是 logcat 搬运工和 restore agent 宿主）；
- 记 pstore 前先核时间戳。

---

## 5. 不要重复的坑（都是真花过时间的）

| 日期 | 坑 | 现状 |
|---|---|---|
| 10-13 / 10-23 / 10-24 | "回到上游页内假 task" | **已被源码自证否掉**（PI walk 每步读 `pi_blocked_on/pi_waiters`，页内假 task 全 0） |
| 10-25 | `LOCK_SRC=initmm` | 只适合单次 walk，第二次崩 `+0x4b8` |
| 10-27 | `pool(held=0)` 当判别量 | **已证伪**：成功发也是 `held=0` |
| 10-27 | `settle`（`POSTBOOT_WAIT`） | 已证伪，默认 0 |
| 10-27 | 用 90 秒观察窗判"永不返回" | `CHANNEL_TIMEOUT_MS=120_000`，是等得不够 |
| 10-27 | `for i in 1 2 3` 连发 | 撞进上一发的 `ctl.restart zygote` 窗口，`bootreason=reboot,shell` 是自己的 `adb reboot` |
| 10-27 | 改 `recipe.env` 生成物 | 源文件没变，一跑 sync 就回退 |
| 10-27 | 把 `ls /sys/fs/pstore` 为空当"没现场" | 目录列不出来 ≠ 文件不存在；用 `stat` + dropbox |
| 10-27 | 把"15"说成用户要求 | 用户只说过"5 次太少"，数字是自己选的 |

---

## 6. 快速上手（10 分钟）

```bash
# 1) 环境
cd work && bash build_payload.sh chk && cmp chk gl268 && echo "构建可复现"

# 2) 装当前构建（payload=7f21e9a7 含 0033）
cd work/GhostLockApp && ./gradlew :app:assembleRelease --offline
adb install -r -d app/build/outputs/apk/release/app-release.apk

# 3) 一次性跑一发（注意成本红线）
cd work && EXPECT_DEX=4c8c47b18f263100 bash hot.sh t1

# 4) 读结果
python classify_shot.py t1
# 现场：rn-t1.log / rn-t1-pstore.log / rn-t1-app.log / rn-t1-handoff.log
```

成功判据：`RESULT=MAGISK` **且** `adb shell su -c id` 返回 `u:r:magisk:s0`。**不要**只看 `doors open`。

---

## 7. 关键文件索引

| 文件 | 作用 |
|---|---|
| `work/hot.sh` | 单发 harness（安装/冷启/点火/抓现场/身份闸门） |
| `work/build_payload.sh` | 唯一 payload 构建入口 |
| `work/PATCHES/` | 0001-0014 + 0033 启用；`DISABLED-2026-10-27/` 里是 0034 |
| `work/FAILURE-FAMILIES.md` | 失败族活文档 + 每发记录（**每次实验后必须更新**） |
| `work/HANDOFF-2026-10-26-recovery.md` | 逐日技术档案 §1-§17（含 R8 确定性、软重启、handoff 重排等） |
| `work/recipe/dace-5.15.144.env` | 配方唯一真源 |
| `work/EVIDENCE-2026-10-27-manual-crash.log` | 23:15 手动那发的 pstore（TS 子型） |
| `work/rn-manual-ok.log` | 23:32 成功那发的 payload 原始日志（597 行） |
| `work/HANDOFF-98260-to-other-session.md` | 第二引擎（CVE-2026-98260）交接，本会话不再推进 |

---

## 8. 一句话总结

利用本身**能成**（今日 12/29，点火后 85.7%），但**外壳与通道不可靠**：看不到日志、交接拿不到通道、点火率只有一半。
下一步不要动 payload，先把 P0-1 与 P0-2 这两条"显示/通道"缺陷定位到代码行——它们的判据都不需要重新利用内核漏洞。

---

**交接时间**：2026-10-27 23:41
**设备**：TicWatch Pro 5（dace），会话级 root 当前有效，未重启
**构建**：payload `7f21e9a7` / dex `4c8c47b1` / attempts 15 / leaks 6
