# round117 —— app 越狱状态、软重启、以及"复现率"的真实数字

日期：2026-10-07 21:3x–22:0x
本轮四件事，前三件已闭环并实测；第四件给出**测量结果**（不是承诺）。

---

## 1. 设备上确实装了两个 ghostlock ⇒ 卸载旧的那个

| 包 | 版本 | 来源 | 处置 |
|---|---|---|---|
| `io.github.ghostlock.dace` | 1.0 | `work/GhostLockApp`（当前） | 保留 |
| `com.stevezmt.glwear` | 0.2 | `work/ARCHIVE/wear-glwear-2026-09-30`（旧 "GL" 版） | **已卸载** |

判据：`cmd package query-activities -a android.intent.action.MAIN -c android.intent.category.LAUNCHER`
列出两个入口；`pm path` 各自独立。卸载后只剩 `io.github.ghostlock.dace/.MainActivity`。

---

## 2. "已越狱但 app 显示未越狱" —— 两个真因，都不是显示层

### 2a. ★★★★★ 源配方长期是旧的（这才是 app 走不通的原因）

`work/recipe/dace-5.15.144.env` 一直写着 `GHOSTLOCK_W2_SECOND=realcred` +
`W2_SECOND_FRESH=0` —— 而这对值**在本机是确定性失效 6/6**
（`main.c:5375-5389`，consumer op 从不运行）。

10-07 03:53 那一发之所以能成，是因为 `presteal-sweep.sh` 在**它自己拷贝出来的副本**上
`sed -i` 覆盖了：

```
GHOSTLOCK_PAIRS=48
GHOSTLOCK_PRESTEAL_PAIRS=40
GHOSTLOCK_W2_SECOND=          # ← 覆盖掉 realcred
GHOSTLOCK_KEEP_PERMISSIVE=1
+ EXTRA_KV: GHOSTLOCK_PRESTEAL=2 ; GHOSTLOCK_W2_SECOND_FRESH=1
```

⇒ **sweep 成功、app 永远失败，差别就在这一处**。app 的 asset 是 `sync.sh` 从源配方
生成的，源没改 ⇒ asset 也没改。

**修法**：把源配方改成实测值，`bash recipe/sync.sh` 重生成 asset，重建 APK。
判据：APK 内 `assets/ghostlock/recipe.env` 含 `GHOSTLOCK_W2_SECOND_FRESH=1` 且
**不含** `realcred`。

顺带核实：设备上当时装的 payload 是**旧的** `ae8c9d84`(2,396,416 B)，
而 jniLibs 里是已验证的 `d42fa491`(2,397,880 B) ⇒ 重装即修复。
（旧的那版还缺本轮之前修的 5 个缺陷。）

### 2b. app 原本**没有可用的探测手段**

- `run-as io.github.ghostlock.dace /data/local/tmp/su -c id` → **Permission denied**
  ⇒ untrusted_app **不能 execve** shell_data_file，app 跑不了 `su`。
- 但 payload 的 **file channel 是纯文件 I/O**（`main.c:2448-2525`）：

  ```
  client : 写 "<nonce>\n<cmd>\n" 到 <home>/.glreq (0666)
  payload: pread 轮询 → sh -c <cmd> → stdout/stderr 进 .glout
           → 发布 .glstate = "<nonce> <rc>"
  ```

  实测从 **app 域**发起：`sn2 0` + `uid=0(root) ... context=u:r:kernel:s0` ✓

**新增 `RootChannel.kt`**：
- `RootChannel.exec(ctx, cmd)` —— 协议客户端；homes = `[deviceFilesDir, /data/local/tmp]`
- `RootProbe` —— 三级证据阶梯 **LIVE（实跑 `id`） > BEACON（`uid_beacon` 的 `lead_uid=0`） > STAGE（自报 token）**

另外修掉一处**两屏互相看不见**的缺陷：Shizuku 路写 `stage=ready`，app 域路写 `done`，
而 `MainActivity` 比 `"ready"`、`JailbreakUiState` 比 `"done"` ⇒ 每个屏只认一条路。
已统一为 `TERMINAL_TOKENS`。

实测（`adb logcat -s GhostLock`）：

```
root-probe: ROOTED (rooted=true) -- beacon(tmp): lead_uid=0 thr_uid=2000
root-probe: ROOTED (rooted=true) -- live: uid=0(root) gid=0(root) ... context=u:r:kernel:s0
```

**稳定显示"已越狱"，不再振荡。**
（中途踩过一次：app 自己 device 目录里那份**旧的 `uid_beacon`** 是垃圾字节，遮蔽了
`/data/local/tmp/uid_beacon`；已改成"解析不出字段就跳过该文件"，并把 LIVE 判据的
TTL 从 5 s 提到 12 s 以跨过 7 s 的轮询间隔。）

---

## 3. 软重启（保留 root）—— 已实测通过

`JailbreakActions.softReboot()`：

```sh
(sleep 1; setprop ctl.restart zygote) >/dev/null 2>&1 &
```

后台化是必须的：重启 zygote 会杀掉调用者自己，所以 `sh -c` 要先答完、重启随后发生。

**同一套测量前后对比**：

| 量 | 前 | 后 |
|---|---|---|
| `boot_id` | `ee360429-…` | **`ee360429-…`（不变）** |
| `sys.boot_completed` | 1 | 1 |
| `uptime` | 64027.58 | 64095.24（内核没重启） |
| `su -c id` | `uid=0` | **`uid=0 context=u:r:magisk:s0`** |
| file channel | — | `soft2 0` / `uid=0 … u:r:kernel:s0` |
| 三个 payload 进程 | 11184 / 16746 / 16747 | **同样三个 PID，全在** |
| 蓝牙 | ON / crashed 0 | ON / crashed 0 |

⇒ 内核与 `setsid()` 出去的 listener 都不受 zygote 重启影响，**root 会话原样保留**。

**app 内新增**：
- Root 会话区：「刷新 root 状态（实测）」「**软重启（保留 root）**」
- 设置项：「**越狱后自动软重启（保留 root）**」「失败自动重试（最多 3 次开机）」

---

## 4. 复现率：实测 1/4

批次 `work/sweep-2026-10-07_214323/`（`BIN=gl218` d42fa491，`VALUES=40`，`n=5`，
**不传 EXTRA_KV** —— 这样测的就是**修好的配方本身**）：

| # | boot | 判定 | writes | route_won | settled | pc |
|---|---|---|---|---|---|---|
| 1 | `09d70e3f` | PANIC | 2 | 1 | 137 | `+0x4b8` |
| 2 | `a1497ddf` | PANIC | 0 | 0 | 120 | `+0x1b0` |
| 3 | `4508d21d` | PANIC | 4 | 3 | 0 | `+0x1b0` |
| **4** | **`ca803ed8`** | **DOORS-OPEN (t=10 s)** | **4** | **4** | 14 | — |

**单发命中 1/4 = 25%**（第 4 发成功，sweep 自行停止，第 5 发没跑）。
**这一批不带 EXTRA_KV 也能成 ⇒ 修好的源配方本身是完整的**，之前的成功不是靠 sweep
的运行时覆盖撑起来的。

### ★★★★★ 新发现：**成功之后仍会延迟崩溃**

DOORS-OPEN 之后设备又自己重启了（`ca803ed8` → `0fd548d6`），
`ro.boot.bootreason=kernel_panic,brk_hoomder:_fatal_exception`。
该 boot 的 pstore：

- `t=139.17 s` T8389：`WARNING lib/refcount.c:25 … rt_mutex_adjust_prio_chain+0xe88`
  与 `lib/refcount.c:28 +0x13fc`（refcount_inc 打在 0）
- `t=232.73 s` **T2956 `Comm: gl218`**：
  `Internal error: BRK handler: fffffffff2005512`
  `pc : queued_spin_lock_slowpath+0x308`，`lr : do_notify_parent+0x1a8`，
  `x0 = x8 = ffffff8058636938`（正在抢的锁）

sweep 脚本在 DOORS-OPEN 之后**只做 cat/归档、不重启**（已逐行核对脚本尾部）
⇒ **这次重启不是脚本造成的**。

⇒ 与 `+0x1b0` **同一类根因**：注入的伪造对象在成功后仍留在 PI 树里，
后续任意内核路径（这里是**进程退出通知** `do_notify_parent`）走到它就崩。

### 这意味着什么（把话说清楚）

- "3/3 稳定复现" **没有达到**。单发 25%，和历史档位（A/B 里 mode 2 完整 3/6、更早 1/5）一致。
- 而且**瓶颈不只是"落不落地"，还有"落地后能活多久"**。
- 已交付的杠杆是**有限次跨启动自动重试**（`Jailbreak.KEY_RETRY_BUDGET`，默认 0；
  BootReceiver 只在"上一 boot 的 stage 非终结"时消耗一次预算并重新 arm，成功即清零）。
  p=0.25 时的算术：4 次尝试（预算 3）≈ 68% 单次成功；7 次（预算 6）≈ 87%；
  要让"连续 3 次运行都成功"到 ~90%，需要 ≈11 次尝试/次运行（约 30 分钟，含每次 panic+重启）。
  **这是把抽签摊开，不是把抽签变好。**
- 真正的下一研究项应写成：
  **"让伪造对象活过整条 PI 链以及后续遍历"**（HackTricks 判据：*a malformed waiter
  normally crashes before the useful erase operation*），而**不是**继续调回收参数。
  回收那条线（`+0x4b8`）已经把"每发必现"降到偶发，剩下的两个出口都指向同一件事。

---

## 5. 收尾状态

- 设备：`boot_id=0fd548d6`，`enforce=1`，**未 root**（用户已同意本轮验证会丢 root 会话）。
- `ro.boot.verifiedbootstate=green`、`ro.boot.flash.locked=1` ⇒ **BL 仍锁定**。
- 蓝牙 `crashed 0`；未写任何分区（除 `/data`）。
- 本地 git 快照：`work/GhostLockApp` `fc55263`；根仓库 `8af6085`、`f461e23`。

## 附：本轮踩到的新环境地雷

- **主机上同时挂了两个 adb 设备**（手表 `C101X36101815` + 一台 `RMX6688` 手机）
  ⇒ 所有 adb 命令必须 `-s C101X36101815`。
- **跑 `presteal-sweep.sh` 前必须先 `adb start-server` 预热**：否则第一条 `adb shell`
  的输出里混进 `* daemon not running… / * daemon started successfully` 两行，
  设备的 `dace` 断言直接 `REFUSING: not dace`（白跑一次，无破坏）。
- Shizuku 可授予的权限名是 **`moe.shizuku.manager.permission.API_V23`**
  （manifest 里 uses 的 `moe.shizuku.privileged.api.permission.API_V23` 不是可授予的）。
