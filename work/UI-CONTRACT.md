# Wear OS 界面契约（UI-CONTRACT）

分工：**你写界面（布局/交互/视觉），我写 payload 与它暴露的接口。**
这份文件是那份接口，以及"改动哪些东西会打断我的测试"。

对应实现：`app/src/main/java/io/github/ghostlock/dace/JailbreakUi.kt`（契约本体）、
`RunActivity.kt`（**可运行的最小骨架，可直接丢掉的占位布局**）。

---

## 1. 你要的两个入口（全部 UI 只需要这两个）

```kotlin
// 状态：唯一数据源。Activity.onStart() 里 JailbreakState.start(this)，
// onStop() 里 JailbreakState.stop()。也可以只调 JailbreakState.read(this) 自己定时。
val state: StateFlow<JailbreakUiState>            // 收这个就够渲染任何界面

// 动作：唯一操作入口。全部可从任意生命周期状态调用，失败只记日志、不抛异常。
JailbreakActions.runNow(ctx, dry = false)         // 立刻跑（不重启）★ 默认该给用户的按钮
JailbreakActions.armAndReboot(ctx)                // 武装 + 重启（返回 Boolean；见 §4 陷阱2）
JailbreakActions.disarm(ctx)                      // 取消武装
JailbreakActions.stopEverything(ctx)              // 停止（会结束 app 进程，payload 是它的子进程）
JailbreakActions.openMagisk(ctx)                  // 打开 Magisk 管理器
```

```kotlin
data class JailbreakUiState(
    val armed: Boolean,          // 用户已请求一次越狱、还没跑
    val running: Boolean,        // payload 看起来正在跑（日志文件 5s 内有更新）
    val dryRun: Boolean,         // 试跑（不写内核）
    val stage: String,           // "boot: starting"/"preparing"/"done"/"failed"/"dry-run"/""
    val result: String?,         // 人话结果；未知为 null
    val jailbroken: Boolean,     // stage == "done"
    val enforce: Int,            // -2=读不到 0=permissive 1=enforcing  ★ 见 §4 陷阱3
    val status: Map<String,String>,  // payload 的 key=value（magisk_ver 等）
    val logTail: List<String>,   // payload 自己的 stdout 尾部（就是 harness 读的那份）
    val logLines: Int,
)
```

**保证**：`stage`/`result` 能跨越进程被杀（存在 device-protected prefs / payload 的 status 文件）；
`logTail` 与 adb 看到的是**同一份文本**，所以手表屏幕和电脑日志不可能互相矛盾。

---

## 2. 我建议的界面集合（你随意改，只要保住 §3 的三条）

| 屏 | 用途 | 关键点 |
|---|---|---|
| **运行屏**（`RunActivity` 骨架） | 点"越狱"后立刻进入，**就地显示实时日志** | 必须能在 BFU 显示（§3）；失败/成功都在这里看到 |
| 运行中/结果态 | 同一屏的状态区即可（不必单独一屏） | 终态要能"打开 Magisk" |
| 设置（可选） | 试跑开关、是否恢复 SELinux、是否保护 boot 分区 | 这些我都有 accessor：`Jailbreak.dryRun/selinuxRestore/protectBoot/wakeScreen` |

`MainActivity` 现在那个"arm → 重启 → 等重启"的流程**可以降级为次要按钮**：
重启后 BFU 下 Activity 起不来，屏幕必然是空的（这正是"看不到日志"的原因），
而 `runNow` 已经验证过**不需要重启**（见 `round115` §14）。

---

## 3. 三条硬约束（破了我的测试就废）

1. **运行屏必须能在 BFU 显示**，manifest 里这五个属性一个都不能少：
   `directBootAware="true"` `showWhenLocked="true"` `turnScreenOn="true"`
   `launchMode="singleTask"` `excludeFromRecents="true"`（外加 `taskAffinity=""`）。
   运行期再 `setShowWhenLocked(true)`/`setTurnScreenOn(true)` 一次（API 27+）——
   实测真正让 BFU 屏幕亮起来的正是这组，通知的 full-screen-intent 在 Wear 上会被丢掉。
2. **不要自己起 payload、不要改 `ExploitService` 收到的参数**。
   唯一入口是 `JailbreakActions.runNow` / `armAndReboot`；`ExploitService` 的
   `EXTRA_MODE`/`EXTRA_BUNDLE`/`EXTRA_SELINUX_RESTORE` 语义由我维护。
3. **adb 契约必须继续工作**（bench 与我都在用，改名字就会静默打断测试）：
   ```
   am start -n <pkg>/.RunActivity   --ez autorun true --ez dryrun false   # 跑一次
   am start -n <pkg>/.MainActivity  --ez selfcheck true                   # 打印自检
   am start -n <pkg>/.MainActivity  --ez dumplog true                     # 落盘日志
   am start -n <pkg>/.MainActivity  --ez arm true                         # 武装（旧流程）
   ```
   这些 extra 名字与 `RunActivity`/`MainActivity` 的类名请保留。

---

## 4. 四个陷阱（都是踩过的，不是理论）

1. **BFU 下后台 Activity 起不来**。所以"重启后自动弹界面"做不到；
   能可靠显示的方式只有：用户点的按钮、或 adb `am start`。这也是 `runNow`（不重启）值得做主流程的原因。
2. **app 无权重启设备**。`PowerManager.reboot()` 需要 signature 权限；`armAndReboot` 里
   `Runtime.exec("reboot")` 只是 best effort，返回 `false` 时**界面必须提示用户手动重启**。
3. **`enforce == -2` 是正常的**：enforcing 时本 app 域读不到 `/sys/fs/selinux/enforce`；
   只有在 W1 把策略改成 permissive 之后才读得到（并且此时读到 0）。
   所以 **不要把 -2 渲染成错误**，真正有意义的是"从 -2 变成 0"。
4. **不要用 `running` 做自动化判定的唯一依据**：它是"日志 5 秒内有更新"的启发式
   （崩溃后日志会停，但进程可能还在）。终态请以 `stage`/`result`/`jailbroken` 为准。

---

## 5. 我这边继续做什么

* payload：W3 的写原语、页归属证人接成闸门、把审计挖出的假判据一个个换掉（见 `round115` §13.3）；
* harness：`TRIGGER=direct`（默认，省 90–120 s/轮）与 `TRIGGER=reboot` 都保留，基准表按 `trigger` 分列统计；
* 你改完界面我会跑一次 `assembleDebug` + 一次 DIRECT 点火，确认"运行屏能起来且日志在动"。
