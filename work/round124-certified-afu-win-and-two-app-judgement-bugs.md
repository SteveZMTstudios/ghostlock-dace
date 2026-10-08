# round124 —— 认证的 AFU 成功、两个 App 缺陷（判据绑 boot / SELinux 三值）

日期：2026-10-08 14:40–19:30
设备：TicWatch Pro 5 `C101X36101815`（dace），BL **始终锁定**（`flash.locked=1` / `verifiedbootstate=green`）

---

## 0. 一句话结论

1. **AFU 下拿到并保住了 root**，而且是本项目**第一条「认证」的 AFU 成功**（工况证据 `regime.txt` 落盘、可事后审计），
   用的就是**交付配方原样**。
2. **App 的两处显示缺陷都修好了，且都是「两个判据互相矛盾 / 判据没绑生命周期」这一类**，不是显示层问题：
   - 「已越狱」在一个**没有 root** 的设备上出现 ⇒ 判据读了**上一个 boot 的产物**；
   - 「SELinux: ?」 ⇒ 同一事实有**两处实现**，UI 信了错的那一处。
3. 同时挖出**第三个仪器缺陷**：驱动**硬写 `PRESTEAL=2` 覆盖配方** ⇒ 我上一轮那条
   「交付配置干净 1 胜 1 负」**作废**（那一负测的是另一个配置）。

---

## 1. App 缺陷一：「已越狱」而设备没有 root

### 复现（device-driven，证据来自 app 自己的日志通道）
```
$ adb shell am force-stop io.github.ghostlock.dace && adb shell am start -n io.github.ghostlock.dace/.MainActivity
$ adb logcat -d -s GhostLock
I GhostLock: root-probe: ROOTED (rooted=true) -- beacon(tmp): lead_uid=0 thr_uid=2000
```
同时设备上：`/data/local/tmp/su` **不存在**、`ps` 里**没有 payload**、file channel **无应答**。

### 根因
**root 是 per-boot 的，而记录它的产物不是。**

| 判据档位 | 产物 | 生命周期 |
|---|---|---|
| LIVE | 经 file channel 真跑 `id` | 会话级（正确） |
| BEACON | `/data/local/tmp/uid_beacon` | **永不擦除** ⇒ 跨 boot 存活 |
| STAGE | device-protected prefs 的 `stage` | **故意**跨启动存活（BFU 下要能报结果） |

上一轮我在**每一档**上都加了"解析不出字段就跳过"的过滤，但**没有一档问过"这是本次开机的吗"**。
那份 beacon 是 **13:52 那成功的一发**写的（`lead_uid=0` 是真的），但它属于**上一个 boot**
（写入时刻比本次开机早 6 秒）。

### 修法（判据绑 boot）
- 新增 `BootScope`（`RootChannel.kt`）：
  - `bootId()` 读 `/proc/sys/kernel/random/boot_id` —— **实测 app 域可读**（`/proc/uptime` 则是 EACCES，
    所以"开机时刻"用 `System.currentTimeMillis() - SystemClock.elapsedRealtime()` 折算）；
  - `isCurrent(id)` / `fileFromThisBoot(f)`（mtime ≥ 开机时刻−5 s）/ `whyStale(f,id)`。
- **payload 侧**（`main.c` `uid_beacon`）：beacon 增加 `boot_id=<uuid>` 与 `hb=<开机秒数>` 两个字段
  ⇒ 主判据退化成**一个字段的比较**；老 payload 没盖戳则退化为 mtime 比较（正是这条抓住 4 天前那份）。
  **boot_id 读不到时写 `-`，app 视为不可信、绝不当匹配。**
- `setStage()` 同时写 `KEY_STAGE_BOOT`；`token` 档要求在本次 boot 内（statusFile 用 mtime）。
- 阶梯**不再只回 UNKNOWN**：被拒的产物**把原因报出来**（可核对）。

### 双向验证（这是关键 —— 两个方向都测了）
| 场景 | 日志 |
|---|---|
| **root 不存在**（14:47） | `root-probe: UNKNOWN (rooted=false) -- beacon(tmp) is NOT from this boot -- ignored (no boot_id in it, written 3343s ago, lead_uid=0)` |
| **root 存在**（19:22） | `root-probe: ROOTED (rooted=true) -- beacon(tmp): lead_uid=0 thr_uid=2000 (this boot)` 且 `-- live: uid=0(root) gid=0(root) … context=u:r:kernel:s0` |

beacon 实况（新版 payload 写的）：
```
boot_id=39adc874-3941-46b5-8a56-bae0d818ea90 hb=972 thr_uid=2000 … lead_uid=0 …
```
而 app 自己目录里那份 **2026-10-04** 的 151 字节全零垃圾文件被正确跳过。

---

## 2. App 缺陷二：`SELinux: ?`

### 权威事实：三个值**无 root 也能全部判出**

实测（2026-10-08 14:49，从 app 自己的域）：
```
drwxr-xr-x /sys/fs/selinux
-rw-r--r-- /sys/fs/selinux/enforce        <- 0644：DAC 允许任何人读
run-as io.github.ghostlock.dace cat /sys/fs/selinux/enforce
   -> Permission denied                    <- 所以拒绝只能来自 MAC
grep -c selinuxfs /proc/self/mounts = 1    <- 「有没有加载策略」也可读
```

⇒ 判定表（**不需要 root**）：

| 观察 | 结论 |
|---|---|
| selinuxfs 已挂载 + 读到 `0` | **宽容模式** |
| selinuxfs 已挂载 + 读到 `1` | **强制执行** |
| selinuxfs 已挂载 + 读到 `2` | **已停用** |
| **selinuxfs 已挂载 + 读被拒** | **强制执行**（0644 ⇒ 拒绝是 MAC，而 MAC 拒绝只在 enforcing 下**生效**） |
| selinuxfs 未挂载 | **已停用**（根本没有策略） |

### 根因：**同一事实有两处实现，UI 信了错的那一处**
- `jni_bridge.c`（native）**早就对了**：EACCES → 返回 `1`（ENFORCING），注释写着
  *"in permissive mode the very same denial is only audited and the open succeeds"*；
- 但 UI 渲染的是 `JailbreakUiState.enforce`，它由 `JailbreakState.readEnforce()` 填充 ——
  **在 Kotlin 里直接读文件、把失败吞成 `-2`** ⇒ 渲染成 `?`。

### 修法
新增 **`Selinux.kt` 作为单一权威**：`enum SelinuxMode { DISABLED("已停用"), PERMISSIVE("宽容模式"), ENFORCING("强制执行") }`
+ `Selinux.read()` 返回 `(mode, evidence)`；两个屏（`MainActivity` / `RunActivity`）都渲染它并显示依据。
删掉 `MainActivity` 那个**只写不读**的 `enforce` 死变量（正是它让两份实现悄悄漂移）。

### 验证
```
I GhostLock: selinux: 宽容模式 -- /sys/fs/selinux/enforce reads 0
```
（当前 `enforce=0`，走"可读"分支。）**强制执行分支**由上面那条实测拒绝论证；
它将在**下次重启后**（无 root、enforcing）被实际走到。

---

## 3. 认证的 AFU 成功（第一条）

`work/afu-1008_144817-slot1/`，由新的 `work/afu-ab.sh` 跑出（arm A = **配方原样**）。

```
[verdict] result=DOORS-OPEN  walk_won=4  write_landed=4
          beacon lead_uid=0 -- child_task really is uid 0   hits=1 miss=2
[certified] arm=A certified=1        <- regime.txt 落盘
########## STOP_ON_WIN: arm A reached doors open -- root EXISTS, batch stops ##########
```

**四项硬判据（设备侧现取，同一 boot）**

| 判据 | 实测 |
|---|---|
| uid 2000 经 `su -c id` | `uid=0(root) gid=0(root) context=u:r:kernel:s0` |
| file channel（app 那条路） | `.glstate="ab1 0"` / `.glout=uid=0(root) …` |
| root 域可执行 | ✓ |
| 设备健康 | BT `crashed 0`、**BL 仍锁定**、设备可用 |

**配置**：`GHOSTLOCK_FLUSH=0` + `GHOSTLOCK_PRESTEAL=0` + `PAIRS=48` + `W2_SECOND=realcred` + `W2_SECOND_FRESH=0`
（即 `recipe/dace-5.15.144.env` 原样；驱动这次**没有**再覆盖它）。

**口径（不许混）**：`regime.txt`（闸门时刻）`memfree=13180 kB`；载荷自己的 `state` 行（**开火时刻**）
`memfree=63824 kB`。⇒ 应表述为「**开火时约 64 MB**」。上一轮那句"深水区 11.2 MB 打通"**未认证**（无 regime.txt）
**且配置被驱动覆盖过** ⇒ **已撤回**。样本量 **1**，**不足以谈率**。

**arm B 无样本**：`STOP_ON_WIN=1`（默认）在首胜即停 —— 设计如此，**批次不许毁掉它刚拿到的 root**
（13:15 那次就是被守卫的 `adb reboot` 毁掉的）。事先判据（自由路径是否为约束）**尚未被检验**。

---

## 4. 仪器缺陷三：驱动**硬写**配置，覆盖了配方

`afu-shot.sh` 的覆盖列表里有 `GHOSTLOCK_PRESTEAL=2`（本意"保证基线"），实际是**每次都用 2 覆盖配方**：

| 运行 | 实际跑的配置 |
|---|---|
| 13:52 成功发 | `FLUSH=0 + PRESTEAL=0`（因为 `EXTRA_KV` 排在后面又改回来） |
| `140213`（我当成"重复"） | **`FLUSH=0 + PRESTEAL=2`** ← 第三配置 |
| `142559` / `142923` / `143157`（三发"认证样本"） | **同上，第三配置** |

⇒ 我上一轮报的"交付配置干净 1 胜 1 负"**作废**。

**修法（规则化）**：驱动**只写"臂明确要求的键"**（arm KV + `EXTRA_KV`）；它自己依赖的键**只校验并打印**
（新增 `[config]` 段把生效值写进归档），缺失就报出来。**"测量时改动被测对象" = 没在测量。**

同类前两例：`presteal-sweep.sh` 硬写 `GHOSTLOCK_PAIRS=48`（废掉 10-07 的 `PRESTEAL=0` 臂）；
12:06 宿主配方与设备不一致。

---

## 5. 新工具

| 工具 | 用途 |
|---|---|
| `work/afu-ab.sh` | **认证化交错 A/B**。A = 交付配置；B = 自由路径打开（`FLUSH=1`+`PRESTEAL=2`）。每发委托 `afu-shot.sh`（AFU 闸门 + `regime.txt` + 逐键设备校验），**只有 certified=1 才计入**；`STOP_ON_WIN=1` 默认在首胜即停以保住 root |
| `work/afu-shot.sh`（改） | 不再覆盖配方；新增 `[config]` 生效值归档 |
| `work/unlock-afu.sh` | 稳健解锁（`Unlock time` 真判据），`BOOT_WAIT=0` 可抢窗口 |
| `work/audit-regime.sh` | 逐目录判 `CERTIFIED / GATE-READ / UNVERIFIED` |

**环境坑（APK 构建间歇失败的真因）**：profile 里 `CLASSPATH` 指向带空格的 Windows 路径，且 PATH 上的
`java` 是 **JDK 8**（`JAVA_HOME` 却是 21）⇒ 绕开 `gradlew`：
```bash
unset CLASSPATH; JAVA_HOME="C:/Program Files/Java/jdk-21.0.11" \
"$JAVA_HOME/bin/java.exe" -classpath gradle/wrapper/gradle-wrapper.jar \
  org.gradle.wrapper.GradleWrapperMain assembleDebug --console=plain
```

---

## 6. 下一步（判据事先写死）

1. **拿重复证据**：要谈率必须先有认证样本；`afu-ab.sh` 的 A/B 需要 `STOP_ON_WIN=0` 才能跑满设计
   （代价：首胜即丢 root）。**取舍要 Steve 定**：先要率，还是先保住手上这个 root。
2. **`W2b` 是第三次独立 prepare** —— 链条需要 3–5 次连续回收命中，减一次就是乘一个因子。
   这是目前最直接的"打稳"杠杆。
3. 强制执行分支在下次重启后核对（应显示「强制执行」）。
