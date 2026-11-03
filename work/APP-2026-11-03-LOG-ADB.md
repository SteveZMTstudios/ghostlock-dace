# 2026-11-03 app 改动：日志轮询根因 / ADB 端口开关 / adb 通道

对象：`work/GhostLockApp`（release 变体）。设备上现存的包**未改动、未安装、未覆盖**，
原包存档在 `work/ARCHIVE/device-apk-2026-11-03-dex4c8c47b1.apk`
（sha256 `e1d4a9a9…7feced`，与设备端 `sha256sum` 逐字节一致）。

本次构建：`work/ARCHIVE/app-release-2026-11-03-dex3bd0cc73.apk`
- APK sha256 `9c5310e471bd29c575fe0a09906c890e657258aad1ba2fbdefb88f093b3cc90b`（3 702 766 B）
- classes.dex sha256 `3bd0cc739b9004220743b63d28a3784b60730888`
- `lib/armeabi-v7a/libghostlock64.so` sha256 `7f21e9a7…`（**与设备包相同，exploit 本体一个字节没动**）

---

## 1. 日志不输出：根因是轮询被另一个 Activity 杀掉

### 症状
RunActivity 只显示一行启动参数（`运行中 | starting | 强制执行` + `route=shizuku dry=false`），
日志区空白，之后永不刷新。

### 根因（代码级，可复核）
`JailbreakState` 是**进程级单例**，两个 Activity 都无条件配对调用：

```kotlin
// 修复前
fun start(ctx) { if (job != null) return; ... }   // 有 job 就直接返回
fun stop()     { job?.cancel(); job = null }      // 无条件取消
```

从 MainActivity 点「查看实时运行日志」进入 RunActivity 的真实生命周期顺序是：

1. `RunActivity.onStart` → `start()` → job 已存在 → **直接 return（没有为 RunActivity 启动任何东西）**
2. `MainActivity.onStop` → `stop()` → **把唯一的 job 取消**

⇒ RunActivity 的日志轮询从第一帧起就是死的。屏幕渲染的是打开瞬间那一份快照，
也就是用户看到的「只有启动参数」。日志文件其实一直在写（`emit()` 每次都 append），
只是没人再读它。

### 修复
`JailbreakState` 改为**按 owner 的引用计数**（`Set<String>`，同名 start 去重）：

```kotlin
fun start(owner: String, ctx: Context) { owners.add(owner); if (job != null) return; ... }
fun stop(owner: String) { owners.remove(owner); if (owners.isNotEmpty()) return; job?.cancel() }
```

调用点：`MainActivity` 用 `"main"`，`RunActivity` 用 `"run"`。最后一个 owner 离开才停。

### 附带修的两处（都服务同一个目标：让「运行状态」可读）
1. **`running` 判据**：原来只看日志文件 mtime 是否 < 5 s。payload 在 `[settle]` 阶段
   会静默 65 s，那时屏幕会宣布「空闲」并停掉闪烁点 —— 而「点停」本来是用来表示
   UI 线程冻死的信号。现在改为 `ShizukuJailbreak.isBusy() || fresh`：runner 活着就算运行中。
2. **空态提示**：日志为空时显示一行灰字（「等待日志…」/「暂无日志」），
   空白矩形不再和「轮询死了」无法区分。

### 判据（机器可查）
- 打开 RunActivity 后，标题下状态行里的 `· N 行` **持续增长**（这是新加的计数）。
- 或点「自检」，logcat 里 `self-check: poll ticks=` 两次读数不同：
  `adb logcat -s GhostLock | grep "poll ticks"`。

---

## 2. 「保持打开 ADB 端口」开关

位置：主界面 →「Root 会话」→ `越狱后自动软重启` 的正下方。

- **点按**：写入端口并立即生效。首次用默认 `7272`。
- **长按**：打开编辑器 —— 可改任意 1–65535 端口、`关闭`（unset）、`授权本机`。

### 实际执行的三条命令（缺一不可）
```
setprop persist.adb.tcp.port  <port>     # 重启后仍然生效
setprop service.adb.tcp.port  <port>     # 当前 adbd 读的是这个
setprop ctl.restart adbd                 # 立刻生效（当前 adb 连接瞬断 1–2 秒）
```
`关闭` 时前两条写空字符串。

### 为什么放在软重启下面
`ctl.restart zygote` 会杀掉 Shizuku 的 uid-2000 服务进程，但**不动 adbd**。
端口开着，下一次运行就能自己把 Shizuku server 拉起来（见第 3 节），不需要电脑。

### 执行通道与限制
`ShellExec.run()` 依次尝试 `su` → payload 文件通道 → adb TCP 通道。
**未越狱、且没有任何已授权 adb 通道时，这个开关写不进去**（app 域是 `untrusted_app`，
不能写 `persist.*`）——那种情况下用电脑 `adb shell setprop persist.adb.tcp.port 7272`。

界面显示的是 `persist.adb.tcp.port` 的**真实值**（`SystemProperties.get` 反射读），
不是我们自己存的偏好；写失败会显示「（未生效）」。

### 判据
```
adb shell getprop persist.adb.tcp.port     # -> 7272
adb shell getprop service.adb.tcp.port     # -> 7272
adb connect <手表IP>:7272                   # -> connected
```

---

## 3. 唤起 Shizuku 前先扫 adb 端口（`AdbTcp.kt`）

### 它做什么
Shizuku server 必须由**外部**以 uid 2000 启动。软重启后它没了，以前只能找电脑。
现在两条免电脑路径，按代价从低到高：

1. **已授权的 adb TCP 端口**：app 自己实现 adb 协议（CNXN/AUTH/OPEN/WRTE/CLSE），
   连 `127.0.0.1:<port>`，用自己生成的 RSA key 签名认证；
2. **`su 2000 '<starter>'`**：Magisk 的 su 可以降权到任意 uid。

拿到 shell 后执行 `<shizuku apk>/lib/arm{,64}/libshizuku.so` —— 这是 Shizuku 官方
starter，跑完 `shizuku_server` 以 uid 2000 出现，之后仍走**已验证的** UserService 路线。

入口有两处：主按钮在 Shizuku 未运行时先尝试自恢复（`MainActivity.attemptServerRecovery`），
`ShizukuJailbreak.run()` 的等待循环里也会尝试一次（30 秒内去重，不会重复拉起）。

### 为什么不用这条通道直接跑 payload
`adb shell` 的子进程带 seccomp filter，那正是 W3 存在的场景 —— 而 Shizuku 路线
之所以稳，就是因为 UserService 是 `Seccomp=0`。用 adb 通道跑 payload 等于把
问题退回 app 域。所以它只用于「启动 server」和「setprop」这类一次性命令。

### 授权：唯一必须人工的一步
adbd 不接受陌生 key。第一次必须让手表弹一次「允许 USB 调试吗？」：

- 主界面 → 长按「ADB 端口」→「授权本机」→ 手表上点允许；
- 之后公钥进 `/data/misc/adb/adb_keys`，这条路就是静默的。

**自动探测永不弹窗**：`AdbTcp.probe()` 的 `allowPrompt=false`，
只有用户点「授权本机」才会发公钥。这是刻意的 —— 探测不能打断正在跑的一发。

### 判据
```
adb logcat -s GhostLockAdb
# 未授权: probe: 7272=UNAUTHORIZED
# 已授权: probe: 7272=AUTHORIZED
# 拉起 server: shizuku starter via adb-tcp: info: starter begin / starting server...
```
app 内：越狱日志里出现 `<s> adb 端口扫描: 7272=AUTHORIZED` 与
`<s> 已通过 adb-tcp 启动 Shizuku server，等它出现`。

---

## 4. 安装与验证（需要用户同意才做）

```bash
# 1) 装（会覆盖设备上现有包；同签名、versionCode 未变）
adb install -r work/ARCHIVE/app-release-2026-11-03-dex3bd0cc73.apk

# 2) 验证日志轮询（本次的核心修复）
#    从主界面点「查看实时运行日志」，状态行的 "· N 行" 应当逐秒变大
#    或：
adb logcat -c; adb logcat -s GhostLock | grep -E "poll ticks|self-check"

# 3) 验证 ADB 端口
#    点按「保持 ADB 端口」，随后：
adb shell getprop persist.adb.tcp.port
adb connect <手表IP>:7272

# 4) 验证 adb 通道（先授权）
#    长按「ADB 端口」->「授权本机」-> 手表点允许
adb logcat -s GhostLockAdb
```

## 5. 已知边界
- **未验证**：`AdbTcp` 的 adb 协议实现只在本机编译通过，没有在真机上握手过。
  它被三层 `runCatching` + 短超时包住，失败只会让「免电脑自恢复」这条支路不可用，
  不影响原有 Shizuku 路径；但第一次用请按上面的判据看 logcat。
- 端口开关需要 root / 已授权 adb 通道（见第 2 节）。
- `ctl.restart adbd` 会瞬断当前 adb 连接，这是 adbd 的固有行为。
- 本次 dex 与设备上那份（`4c8c47b1`）不同是预期的：改了 Kotlin 代码。
  payload `.so` 与设备包逐字节相同，exploit 行为不受影响。

---

# 6. 2026-11-03 22:25 补记：需求 3 打通（结论推翻第 5 节第一条）

## 6.1 真正的原因：手写的 adb 客户端，不是设备

同一把 key（`QAAAAFV/SbUD`）在一份成熟实现里**直接通过认证**，adbd 自己打印：

```
adbd    : adbd_auth: loading keys from /data/misc/adb/adb_keys
adbd    : adb client authorized
GhostLockAdb: probe: 7272=AUTHORIZED
GhostLock: self-check: adb scan=7272=AUTHORIZED
```

所以「key 没写进 adb_keys」「always allow 留不住」这些说法全部作废。设备一直是好的。
手写帧层在 3 小时里产出四个真 bug：

| # | bug | 现象 |
|---|---|---|
| 1 | AUTH 从签名到公钥不升级 | 每 60 ms 重发一次签名，45 s 死循环，手表从不弹窗 |
| 2 | `n0inv` 取 `n` 的最低 1 字节 | 应为 `n mod 2^32`；adbd 回 `Invalid base64 key` 并跳过 |
| 3 | `len` 写成 `sizeof(struct)-4 = 520` | 正确值是 modulus 的 32 位字数 **64**；系统里所有 key 都以 `QAAAA` 开头，只有我们的是 `CAIAA` |
| 4 | 客户端写死 `127.0.0.1` | adbd 可能只绑一个回环族；改用名字（`localhost`）后两头都覆盖 |

第 4 条只是健壮性，不是根因：实测 `connected :7272 via 127.0.0.1` 本来是成功的。

## 6.2 现在的实现

- 帧层不再自己写。用 `io.github.muntashirakon.adb`（libadb-android，Apache-2.0 双许可，
  2025-12 仍在提交），源码 vendored 进 `app/src/main/java/io/github/muntashirakon/adb/`，
  唯一的改动：`AndroidPubkey` 里的 Base64 从 BouncyCastle 换成 `android.util.Base64`
  （省掉 8 MB 依赖）。
- 我们的代码只剩：key 放哪（设备保护存储）、试哪些端口、怎么用这条 shell。
- **`setApi(BASE)` 不是随便写的**：announce API 33 时 adbd 接受连接但**永不回 OKAY**，
  `open("shell:...")` 会永久阻塞；换成 legacy banner 后同一调用 40 ms 返回。
- `open()` 没有超时，所以包一层 4 s 看门狗（`Thread.join`），否则一次 hang 卡死调用线程。
- 服务名按 `shell:` → `exec:` → `shell,v2,raw:` 依次尝试。

## 6.3 判据（实测通过）

```
adb shell am force-stop io.github.ghostlock.dace
adb shell "am start -n io.github.ghostlock.dace/.MainActivity --es adbshell 'id'"
adb logcat -d -s GhostLock
# -> adb shell[id] -> uid=2000(shell) gid=2000(shell) ... context=u:r:shell:s0
```

`--es adbshell '<cmd>'` 是本次新加的调试入口，用来在不点屏幕的情况下验证这条通道。

## 6.4 仍然存在的边界

- `setprop persist.adb.tcp.port` 经这条通道**会失败**（`Failed to set property`）：
  shell 身份改不了 `persist.*`。所以「保持 ADB 端口」那个开关的写入路径仍然需要 su
  或已授权的 Shizuku；adb 通道只能读、只能跑普通命令。
- 官方 `com.android.tools.adblib:adblib`（9.5.0）**不能替代**：它是 Android Studio 用来
  跟"已在运行的 adb server"通信的客户端，947 个类里没有 `CNXN`、没有 `AUTH`、
  没有 `adb_keys`、没有 `host::features`，不实现 adbd 握手。
- 这条通道只在 7272 上验证过；5555/5557/5585 仍是"连不上"的正常结果。
