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
