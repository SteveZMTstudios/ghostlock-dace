# round104 — 修掉"重启循环"与"锁屏完全无感知"

2026-10-03 13:50–14:15。用户在锁屏状态下观察到两个症状，都实测复现并修好了。

---

## 1. 重启循环（用户："设备似乎会循环崩溃"）

### 现象与取证

用户报告时设备状态：bootid 又变了（`eee47b36…`）、**uptime 只有 71 秒**、
`enforce=0 checkreqprot=1`、`payload=5`。往前数还有 `991bd592…`、`354dd873…`、`832d6857…`。

### 因果链（每一环都有日志）

1. app 域的 W1 落地 ⇒ **SELinux 变 permissive**（这是设计内的）。
2. app 域的链子**走不完**：seccomp 挡 `setresgid`(149)/`setgroups`(159) ⇒ 凭据归一化失败 ⇒ runner `FAULT sig=11`
   ⇒ **payload 自带的 SELinux 恢复需要 root，此时没有任何可用的 root 通道** ⇒ 恢复失败，
   payload 自己打印 `SELinux restore through root FAILED … REBOOT NOW`。
3. permissive 下**没有任何自动重启**，但审计洪水把 system_server 拖死 ⇒ **Android 自己重启**。
4. 重启 ⇒ `BootReceiver` 看到 `armed` **仍然为 true** ⇒ **又点一次火** ⇒ 回到第 1 步。

第 4 步是我上午引入的：为了让"失败后可重试"，我把 `done_this_boot` 改成按 `boot_id` 失效。
它单看是对的，但它与"`armed` 直到运行结束才清除"组合起来，就把**一次武装**变成了**每次开机自动重试** ——
正是项目铁律里明令禁止的"无人看管批量点火"。

### 修法（一把改到位）

**在 `BootReceiver` 里、做任何事之前就消费掉 armed**：

```kotlin
Jailbreak.setArmed(ctx, false)   // 一次性：把这次武装花掉
Jailbreak.markBootHandled(ctx)
```

语义改成"armed = 用户要**一次**越狱，而不是永远重试"。`ExploitService` 结束时再 disarm 只是双保险。
于是**运行中途重启是惰性的**，重试必须用户重新、显式武装。

### 验证

```
14:12:50.946  boot: LOCKED_BOOT_COMPLETED locked=true armed=true
14:12:51.080  boot: firing (dry=true bundle=app:com.topjohnwu.magisk) -- arm consumed
14:12:51.163  boot: ExploitService started
（90 秒后）bootid 未变 / uptime 213s / enforce=1 / payload=0   ← 没有第二次点火
```

**止血过程**（当时设备正在循环）：`am start --ez disarm true`（logcat: `disarmed by intent`）→ 循环的燃料断掉 →
按 payload 判决重启恢复 → 新 bootid `354dd873…`、`enforce=1`、`payload=0`。
permissive 期间查过标签：`/data/local/tmp` 无 unlabeled、新建文件标签正确 ⇒ **奇偶守卫守住了，无损坏**。

---

## 2. 锁屏下"没有前台运行、屏幕不亮、完全无法感知"

### 先证伪：**全屏意图（FSI）在这台 Wear 上不生效**

我先把 FSI 做对了——而且能证明它是对的：

* 频道 `ghostlock-wake`，`importance=4 (HIGH)`；
* `dumpsys notification --noredact` 里 `fullscreenIntent=PendingIntent{… startActivity …}`，**非 null**；
* BootReceiver 里 `boot: MainActivity started`，`ActivityTaskManager: Displayed`。

**但 `mWakefulness` 始终是 `Dozing`。** 原因在 dumpsys 里也看得见：Wear OS 把通知包进了一个
`ranker_group` 记录（那条记录 `fullscreenIntent=null`），**把 FSI 降级掉了**。所以"未解锁时靠通知点亮屏幕"
这条路在这台设备上不存在。

> 附带踩到的一个坑值得记下：**Android 不允许事后修改已存在频道的 importance**。
> 第一版复用了旧代码用 `IMPORTANCE_LOW` 建的 `ghostlock` 频道，于是 importance 一直是 2，
> 系统直接把 FSI 丢掉（`fullscreenIntent=null`）。**必须换新频道 id 才能拿到 HIGH**。

### 再证实：**旧式亮屏唤醒锁有效**

```
14:07:0x  熄屏 → mWakefulness=Dozing
14:07:2x  持有 FULL_WAKE_LOCK|ACQUIRE_CAUSES_WAKEUP → +2s 采样: mWakefulness=Awake
          释放后 +8s 仍 Awake
```

`ACQUIRE_CAUSES_WAKEUP` 就是关键：普通唤醒锁只能"保持屏幕亮"，这个标志让**获取动作本身**把屏幕点亮。
`FULL_WAKE_LOCK` 虽然 deprecated 但内核/框架仍照做——闹钟类应用一直靠它。

### 落地

新增 `ScreenWake.kt`：`turnOn(ctx, holdMs = 60s)` / `release()`，并在
`BootReceiver`（开机最先）、`ExploitService`（跑到结束）、`MainActivity`（试跑/武装时）三处调用；
activity 另加 `FLAG_KEEP_SCREEN_ON`（用户既然打开界面看日志，就别让它灭）。

**保持时长刻意有界（60 s，且 service 结束即释放）**：交互态屏幕要花 CPU/GPU，
而 exploit 的头几秒对负载敏感（`round79`：安静 > 窗口长度）。够用户看见，然后让开。

### 验证（熄屏 + 试跑武装 + 重启）

```
（重启前）mWakefulness=Dozing
+10s:  Awake      ← ★ 屏幕被点亮
+20s:  Awake
+30s:  Awake
+40s:  Dozing     ← 持有期结束，按设计让开
开机日志：screen: wake lock acquired for 60000ms
          notify(wake, fullScreen=true)
          boot: MainActivity started
          exec …libghostlock64.so --dry-run → runner finished rc=0
（全程）enforce=1 checkreqprot=0   ← 零内核写入
```

---

## 3. 顺带做出来的东西：**试跑（dry-run）模式**

新增 `ExploitService.MODE_DRY` + `Jailbreak.dryRun`：整条链路照跑
（receiver → 通知 → 唤醒屏 → 前台 service → exec runner → 状态回写），但 runner 拿的是 `--dry-run`
（"offsets/geometry only, no kernel writes"）。两个入口：

* UI 的「试跑: ON」+「立即试跑（不重启）」，大按钮随之变成「重启以试跑（安全）」；
* `adb shell am start … --ez dryrun true`。

这一轮的两个验证都是用它做的——**这是唯一能在不动内核的前提下、端到端看见锁屏行为的方法**。
实测输出：`[+] dry-run: target recognised; no kernel writes attempted`，`enforce` 保持 1。

## 4. 设备收尾

`enforce=1`、`checkreqprot=0`、bootid `bad662ef…` 稳定、`payload=0`、无残留。
界面从 2 行小按钮变成 4 行：`[来源][保护boot] / [SELinux][唤醒屏幕] / [试跑][立即试跑] / [自检]`。

**待办/注意**：
1. `MainActivity` 是 exported，`--ez arm true` 等调试开关任何应用都能发。PoC 阶段可接受
   （武装本身还要重启才生效，且会亮屏+弹通知），但要发布就得收紧或加签名校验。
2. 真实越狱时屏幕保持 60 s 交互态会带来额外负载，可能影响命中率；若观察到变差，把
   `ScreenWake.DEFAULT_HOLD_MS` 调小或默认关掉「唤醒屏幕」。
3. app 域 seccomp(149/159) 未解决 —— 它才是"app 形态能否成功"的关键。
