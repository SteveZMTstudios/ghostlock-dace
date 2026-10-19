# round125 —— 先攻哪条路：AFU+shell；以及"自举"的物理边界

日期：2026-10-08 19:40–20:15

---

## 1. 回答"你先攻哪个"：**AFU + shell（Shizuku）**，不碰 BFU+untrusted+W3

| | AFU + shell(uid 2000) | BFU + untrusted(app 域) |
|---|---|---|
| 今天的实证 | **认证成功**（`work/afu-1008_144817-slot1`，四项独立判据） | **崩**：`Comm: libghostlock64.`、`pc : rt_mutex_adjust_prio_chain+0x14b0`、`bootreason=kernel_panic,bug` |
| W3 | **不在关键路径** —— shell 域 `Seccomp: 0`，payload 自己打 `skipping W3` | 只有 **Magisk handoff** 才真需要 |
| 额外障碍 | 无 | `libmagica` 缺库（AppZygote 那条路是死的） |

**并且要更正一个前提**：**W3 不是 app 域的墙**。今天 app 域那次崩溃发生在 **PI 链**（`+0x14b0`），
与 shell 域是**同一类**失败（+0x14b0 / +0x4b8）。W3 只拦"把 root 交给 Magisk"这一步，
不拦"拿到 root"本身。所以两条路的**底层难点是同一个**（PI 链稳定性），
而 shell 域**额外没有 W3、没有 app 域的障碍赛**，且**已有认证成功** —— 这就是选它的理由。

**Shizuku 不是"退而求其次"**：adb shell 与 Shizuku 给的是**同一个域（uid 2000）**。
今天那次成功的意义是"app 该做的事，我用 adb 代做了"。

---

## 2. ★ 自举的物理边界（Steve 的纠正，我接受）

原话：**"如果你只有通过外部 adb 的方式才能到 BFU，那就不叫自举。"**

这推翻了我当时正在做的动作：我用 adb 把设备弄成 BFU 再去测 app 的 app 域路。
**自举的 app 在任何重启后面对的都是 AFU**（用户在用机时的状态），它无法把自己变成 BFU。
⇒ **不要再为 BFU 设计，也不要用 BFU 当 app 路的测试条件**；app 的评价工况一律 = **AFU**。
（与既有结论一致：交付前提 = Shizuku **AND** AFU。）

---

## 3. Shizuku 服务端：怎么起来（★ 本节 20:38 已更正，原结论是错的）

**原结论（错）**："服务端只能由 manager 启动，手工起被拒（`unable to find token`），`StarterActivity` 不 exported ⇒ 第三方起不来。"

**错在哪**：我把"**服务端类**"（`rikka.shizuku.server.ShizukuService`）拿来手工 `app_process` 起，还自己编了个 token —— 那当然被拒。
**正解**：APK 自带一个 **starter 可执行文件**，就在 apk 旁边：

```
/data/app/~~<hash>/moe.shizuku.privileged.api-<hash>/lib/arm/libshizuku.so
```

**它就是拿来"当程序跑"的**（uid 2000，adb shell 即可）：

```
$ adb shell /data/app/.../lib/arm/libshizuku.so
info: starter begin
info: killing old process...
info: apk path is /data/app/.../base.apk
info: starting server...
info: shizuku_server pid is 2893
info: shizuku_starter exit with 0
```

之后 `shizuku_server` 以 **Uid 2000 / PPid 1**（自 reparent）运行。**没有 token、没有广播、没有 exported activity、
不依赖 `/storage/emulated/0`**。这正是 Shizuku 应用"通过 ADB 启动"页展示的同一条命令。
**token 是 starter 内部的事**，不该由我们手工构造。工具 `work/shizuku-start.sh` 已按此重写（幂等）。

### 3.1 app 侧的**真**门槛不是"谁启动服务端"，而是 **BFU/AFU**

20:38 实测（BFU，`State: RUNNING_LOCKED` / `Unlock time: <unknown>`）：服务端**已在跑**（pid 2893, uid 2000），
app 的 `pingBinder()` 仍为 false，故 `status()=NOT_RUNNING`。服务端自己的日志给出了原因：

```
2893  2906 E Service : provider is null io.github.ghostlock.dace.shizuku 0
```

服务端**主动**来推 binder，但拿不到我们 app 的 `ShizukuProvider`（`dumpsys activity providers` 里也确实**没有**该项）。
`rikka.shizuku.ShizukuProvider` 未声明 `directBootAware` ⇒ **BFU 下建不出来**。
⇒ **结论不变但理由更正**：app 的 Shizuku 路**必须 AFU**（与既有结论"交付前提 = Shizuku AND AFU"一致），
但**卡点不是"服务端起不来"，而是"BFU 下 provider 无法实例化"**。
（若将来要 BFU 也能用，可给该 provider 加 `android:directBootAware="true"` —— 属跨范围改动，先问。）


---

## 4. App 的两个缺陷（都已修、已装、已验）

### 4.1 启动屏白底 → 黑底
`res/values/themes.xml` 原为 `parent="android:Theme.Material.Light.NoActionBar"`（**Light**），
而 Android 12+ 的**系统启动屏取 `windowBackground` 的颜色** ⇒ 黑表上的启动屏是白的。
现改为暗色 parent，并把 `windowBackground` / `colorBackground` / `windowSplashScreenBackground`
全部钉到新增的 `@color/gl_black`。
**验证（结构证据，aapt2 读已构建 APK）**：`style/Theme.GhostLock` 共 7 项，4 个颜色项全部解析为 `@color/gl_black`。

### 4.2 主屏没有实时日志
根因是结构性的：payload 的 stdout **只由 `RunActivity` 渲染**，而运行是**从主屏启动**的
⇒ 启动运行的那个屏只有状态码。现于主屏状态卡内加"实时日志 · 共 N 行"+ 最后 3 行（点卡片进完整日志）。
**验证（uiautomator dump）**：日志行确实在渲染，且包含第 4.3 条新加的提示。

### 4.3 附带：`Shizuku 未运行` 原本是死路
19:50 实测：manager 在跑、权限已授予，但**服务端不存在**，而旧逻辑会静默等 20 s binder。
现在**提前说明并给出该怎么做**（去 Shizuku 应用里启动：ADB / 无线调试）：
```
<s> Shizuku 服务端没有运行（权限已授予也没用）。请在 Shizuku 应用里启动它：
    设置 → 通过 ADB 启动 / 通过无线调试启动。 服务端不在时无法用 shell 域跑载荷。
```

---

## 5. 下一步（需要你的手，一步）

服务端**必须由 Shizuku 自己启动**，所以有一个动作只能你做：

- **方案 A（今天就能通）**：在表上打开 Shizuku → ADB 启动页 → 把命令里的 **token** 给我
  （或你直接执行它）。我用 `shizuku-start.sh <token>` 起服务端，然后**让 app 自己**经 Shizuku 跑一次 ——
  这是第一次"app 自己拿到 root"的验证。
- **方案 B（真正的自举，一次性）**：打开 WiFi + 开发者选项里的**无线调试**，用 Shizuku 的
  「通过无线调试启动」配对一次。之后 Shizuku 可自启服务端 ⇒ **app 全链路自举**。
  代价：手表要开 WiFi（耗电），且无线调试在部分固件上每次重启要重新开。

---

## 6. 设备

本轮 app 域路触发了两次 panic，设备均自动恢复：BL **始终锁定**（`flash.locked=1`/`green`）、
BT `crashed 0`。最终 AFU（`RUNNING_UNLOCKED`，**解锁是我用 PIN 做的**）、无 root、`enforce=1`。
临时改过的 `screen_off_timeout` 已还原为 15000。
