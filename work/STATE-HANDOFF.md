# STATE-HANDOFF — dace root + 会话级 Magisk "一键流程"

> **接手者先读本文件，再读 `../.workbuddy/memory/MEMORY.md`。**
> 写于 2026-10-12 19:0x。所有"判据"都注明证据来源；凡是**没注明证据的，别当事实**。

---

## 0. 任务与验收

- 目标：TicWatch Pro 5（Mobvoi `dace` / SW5100），**BL 锁定**（`ro.boot.flash.locked=1`），
  AFU 下取 root + **会话级 Magisk**。
- 交付形态：**一键流程**——用户在表上点**一次**应用主按钮，之后 exploit → root 通道 → Magisk
  全自动串下去（**不是**第二个按钮、**不是**单独再点一下）。
- **adb 只允许用于两件事**：① 授权（启动 Shizuku server + 权限）；② 安装 APK。
  触发与执行必须在设备上（应用自己的 UI 被真实点击）。
- Steve 的验收口径：**app 侧"连续 3 发成功"**，不是"N 发出率"。
- 失败代价：`panic_on_oops=1` ⇒ 一次 miss 常等于一次重启，**没有重试余地**。

---

## 1. 现在到哪了（19:0x）

**已通**：
- 一键的**机械化**通了：表上点击 → `Shizuku UserService`（**uid 2000 / `u:r:shell:s0` / Seccomp 0**）
  → `exec libghostlock64.so` → settle → W1 → …
- **Magisk 交接本身已被验证**（15:23 与 16:22 两次）：跑到 `doors open` 后自动交接成功，
  外部取证 `magiskd` 在 `u:r:magisk:s0`、`magisk -v=30.7:MAGISK:R`、裸 `su -c id` 回
  `u:r:magisk:s0`、inode `12==12`、su policies `2000→Allow` 与 `管理器 10096→Allow`。

**未达成**：app 侧**连续 3 发**。当前每发落在 {W1 落地但第二笔 `routed=0`（无 panic）、
`+0x14ac` panic} 之间摆动。

**设备当前**：boot `cb027feb…`；`magiskd` 未在跑（重启后需重跑）；屏幕可能已锁。

---

## 2. ★ 唯一的技术阻塞（已用反汇编 + 内核现场钉死）

**签名**：`kernel BUG at kernel/locking/rtmutex_common.h:118`，
`pc = rt_mutex_adjust_prio_chain+0x14ac/0x14c0`；
调用栈 `sched_setattr → __sched_setscheduler → rt_mutex_adjust_pi+0x174 → rt_mutex_adjust_prio_chain`。

- `rtmutex_common.h:118` = `rt_mutex_top_waiter()` 的 `BUG_ON(w->lock != lock)`。
- **成功条件（`fw/vmlinux.elf`，`+0x1364` 反汇编钉死）**：`*(lock+0x10) == 0`（即 `rb_leftmost`）。
  `struct rt_mutex_base` 布局：`wait_lock@0 / waiters.rb_root@8 / rb_leftmost@0x10 / owner@0x18`。
- **现场寄存器（两次一致）**：`x27 = x25 = 0xffffffc01d53bb60`（**栈 / VMAP 地址**），
  而**我们摆的锁**是 `0xffffff8056d35730`
  （`mcast … lock=` 与 `lock override: fake_lock=` **一致**）。
  ⇒ **皮链读到的 `lock` 不是我们那个** ⇒ **不是"锁放在哪"的问题**，而是
  **stamp 没把 waiter 的 `lock` 字段（`waiter+0x38`）覆盖成我们的值**
  （家族：既有的 `+0x1b0 = stamp 没送到`）。
- **已排除、别再走**：
  - ❌ "把锁改到 init_mm 能修好"：改成默认 init_mm 后崩溃签名**完全不变**（仍 `+0x14ac`）。
    已回退：默认 = **泄露的 mm**，`GHOSTLOCK_LOCK_SRC=initmm` 才用 init_mm。
  - ❌ "调 `LOCK_MM_DELTA` / 换锁地址"：错层。
  - ❌ "分配器旋钮"（PAIRS / FLUSH / drain / breadth…）：Steve 已明令禁止。
  - ❌ "CVE-2026-52933"：已出局。
- **另一条并存的失败（非 panic）**：`second shot (fresh page) routed=0` ⇒ 子进程
  `beacon lead_uid=2000`（未 root）。成功发里它是 `routed=1 (verified=1)`。

---

## 3. 下一步（按优先级）

1. **查 stamp 为什么没落到 `waiter+0x38`**。
   入口：`tools/ghostlock-app/src/core/fops.c`（stamp 构造、`S_W0 + 0x38`、`FAKE_WAITER_LOCK_OFF`）
   与 `util.c` 的 `S_LOCK_EFF`（`lock_mm_addr()` 的唯一消费者）。
   **可证伪判据**：崩溃时 `x27/x25` 应等于 `mcast … lock=` 的值 —— 现在**不相等**。
2. 复核第二笔（fresh page）失手：为什么 `routed=0`。
3. 只在 §4 的 A/B 通道上做实验（**免重编**）。

---

## 4. 关键脚本 / 入口（都在 `work/`）

| 脚本 | 用途 |
|---|---|
| `sim3.sh N MAX` | 设备侧一键循环，**连续 N 发中才停**；**已加 pidfile 单实例锁** |
| `find_chip.py` | 从截图按**颜色**（`#1976D2`）定位主按钮 |
| `verify-onetap.sh` / `verify-onetap-retry.sh N` | 重启清场 + 一次触发 + 外部取证 |
| `app-verify-interface.sh` | 应用接口核对（root 通道 / status / payload.log / Magisk） |
| `glc.sh` | 走 payload 文件通道执行（绕过 `su` shim） |
| `set-env.sh 'K=V;K2=V2'` \| `--show` \| `--clear` | 改 device-protected prefs 的 `runner_env` ⇒ **免重编 A/B** |
| `shizuku-start.sh` | 执行 manager 的 `lib/arm/libshizuku.so` 起 `shizuku_server` |

**必须单实例跑 `sim3.sh`**：并存实例会互相 force-stop 对方，并把行交错写进同一个
`sim3-results.tsv`，把 streak 计数彻底搞乱（已发生过）。
**`set-env.sh` 的边界**：FGS 自己设的键（`HOME/STATUS_FILE/PAYLOAD_LOG/MAGISK_*/HANDOFF`）
会被它最后覆盖；只适合 A/B 其它 `GHOSTLOCK_*`。

---

## 5. ★ 陷阱（都踩过；每条都花掉过时间）

1. **`adb install` 的 `Success` ≠ 构建成功**。Gradle `BUILD FAILED` 时它照样装**上一次**的 APK。
   永远核对 APK / `.so` 的 mtime 与内容（`strings`）。
2. **日志文案会过期**：改了 `lock_mm_addr()` 的函数体却忘改它打印的 `(= init_mm…)`，
   据此差点把责任定错。**看数值，不要看文案**。
3. **产物 ≠ 证据**：`/data/local/tmp/magisk-handoff.log` **跨重启残留**；曾把上一 boot 的成功
   当作本轮（magiskd pid 相同即露馅）。触发前删。
4. **两个 `shizuku_server` 并存** ⇒ 应用报 `UserService did not connect after 3 attempts`（rc=-2），
   但界面仍显示 "Shizuku: 就绪"。`sim3.sh authorize()` 现在先 `pkill` 再起一个。
5. **`uiautomator dump` 被 OOM 杀**（设备 1.8GB，应用在前台）⇒ 改用截图找控件。
6. **采样竞态**：`adb reboot` 后必须等 **`boot_id` 变化**，不能只看 `boot_completed`。
7. **别在 Bash 调用里 `sleep` >120s**（会被自动转后台，输出丢失）。

---

## 6. 设备 / 构建常量

- 内核 `5.15.144-android13-8-gc8ae98590581-ab151`；A13 user/release-keys；**32 位用户空间 + arm64 内核**。
- 屏幕 **466x466**；`adb exec-out screencap` 的 raw 头是 **16 字节**（w,h,format,colorspace）。
- 应用 `io.github.ghostlock.dace`（`MainActivity` 是 LAUNCHER；主按钮文案 `一键越狱 shell 域 (不重启)`，
  色 `#1976D2`；其余动作：`打开 Magisk` 绿 / `运行中…` 橙 / `取消武装` 红 / `武装 + 重启` 灰）。
- Shizuku `moe.shizuku.privileged.api`；权限 `moe.shizuku.manager.permission.API_V23`。
- 构建：`bash work/build_runner.sh --rebuild` →
  `~/.gradle/wrapper/dists/gradle-9.1.0-bin/*/gradle-9.1.0/bin/gradle assembleDebug --offline`。
- 解锁：`224` → `82` → `wm dismiss-keyguard` → `input text 8848` → `66`；判据 `dumpsys user` 的 `Unlock time:`。
- 应用侧日志/状态：`/data/user_de/0/io.github.ghostlock.dace/files/jailbreak/{payload.log,status}`
  （**应用私有目录**；`run-as` 可读）。载荷侧：`/data/local/tmp/.ghostlock_native.log`。
- 通道产物（app 路由）：`/data/local/tmp/{su,glroot.sock,glroot.info,.gllive,.glstate,.glreq,.glout,.glpid}`。
- Magisk 交接：`MagiskHandoff.kt` 是**唯一实现**；运行时由**用户装的** `com.topjohnwu.magisk` 30.7 APK
  组装（`from_app.sh`，armeabi-v7a）；**APK 路径与管理器 uid 必须由 app 域解析后传入**
  （内核域 root 够不到 `package` binder：`cmd: Can't find service: package`）。
- Magisk 会话的**关键一步**：`magiskpolicy --magisk --live`（dace 原厂策略**没有** `magisk` 域）。
