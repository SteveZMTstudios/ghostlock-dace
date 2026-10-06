# dace 端口：把 handoff 从 KernelSU 改到 MagiskSU —— 改动清单与待决问题

日期：2026-10-01 12:4x
起因：Steve ——「我们没有 kernelsu 能用（KernelSU 要求 armv8a，而我们的用户空间是 armv7），
因此需要修改。我们是计划给它套在 magiskSU 接管 root。」

---

## 1. 约束取证（已确认）

| 项 | 实测 | 含义 |
|---|---|---|
| `ro.product.cpu.abi` | `armeabi-v7a` | |
| `ro.product.cpu.abilist` | `armeabi-v7a,armeabi` | **没有任何 64 位 ABI** |
| `uname -m` | `armv8l` | 内核支持 aarch64，**用户态跑 32 位** |
| tombstone `ABI:` | `'arm'` | 崩溃现场同样是 32 位 |
| `ps` 里 | 无 `magiskd`、无 `ksud` | 两个 root 方案目前都没在跑 |
| 常见路径 | 无 `/sbin/su`、`/sbin/magisk`、`/debug_ramdisk/su`、`/dev/magisk` | **本机当前没有 Magisk** |
| `getprop` | 无 magisk / kernelsu / zygisk 属性 | 同上 |
| `/data/adb` | 存在但 shell 不可读 | 无法从这里判定是否装过 |

⇒ **KernelSU 在本机结构性不可用**（它的 `ksud`/模块是 arm64-only）。
⇒ dev 那套「让 `kernelsu_init` 在最后重新 enforcing」**在本机不可能发生**。

**上游对照**：`very-not-stable-dev` 与 `origin/main` 里 `magisk` 出现 **0 次**
（`git grep -i magisk`，两个分支都是空）。
⇒ **MagiskSU 这条路没有上游设计可抄，是我们自己的扩展。**

---

## 2. 端口里 KernelSU 依赖的完整清点（这些都要改）

| 位置 | 现在的行为 | 性质 |
|---|---|---|
| `main.c:976-993` | `KSUD` 解析：`$HOME_DIR/ksud` → `/data/app/**/libksud.so`（4 个包名，**全是 arm64 路径**）→ `/data/local/tmp/ksud` → `/data/adb/ksu/bin/ksud` | 全废 |
| `main.c:1051,1090` | `grep -q kernelsu /proc/modules` 判断模块在不在 | 无对象 |
| `main.c:1086` | `"$KSUD" late-load --kmi "$KMI" --allow-shell` | **Magisk 没有等价动作**（Magisk 是"已安装"，不是 late-load） |
| `main.c:1093-1097` | `[!] KernelSU module not loaded` / `[+] KernelSU module loaded` | 日志标记要换 |
| `main.c:3313` | 轮询 `kernelsu_module_loaded()` 30×100ms | 要换成 Magisk 的存活判据 |
| `main.c:3318-3333` | 扫日志等 `[+] KernelSU module loaded` | 要换 |
| `main.c:3344` | 注释「Module init re-enforces; policy reload keeps it working after enforcing is back」 | **这条理由在 Magisk 下不成立**，要重新推导 |
| `main.c:1030-1112` 的 `load_policy` fixup + `echo 1 > enforce` | 依赖 "模块 init 会重新 enforcing" 这个前提 | 前提没了 |
| `main.c:939-960` `GL_SU_SHIM_BODY` | **已经**优先 `/data/adb/magisk/su` → `magisk su` → 才回落到我们的 listener | **这部分是对的，保留** |

---

## 3. 三个层次的问题，要分开处理

### 层次 A —— 与 Magisk 无关，本来就欠的（dev 有我们没有）

1. **dispatch 前 settle**：dev `exploit_procedure.cpp:419` 先
   `usleep(handoff_pre_dispatch_settle_ms)` 再发 `'G'`，注释写明立刻发会
   *"KernelSU loaded, then **init exited during policy recovery** and the device panicked"*。
   我们**立刻发**。→ 直接对应我们看到的两个 panic 签名。
2. **enforce 轮询窗口**：dev `200×100ms = 20s`，我们 `20×500ms = 10s`。→ 改齐。
3. **`w1_resident_repair()`**（W1 后修 `policycap`）：dev 用
   `kernel5_resident_write(selinux_enforcing()+4, 页地址 & ~0x1fffff)`。
   **我们做不了**：mcast 路由把 value 硬编码成 `base+0x100`，低位由回收到的页决定。
   要么做"value 可控的写原语"，要么在 2 MB 对齐页上放伪对象。**独立设计题。**

### 层次 B —— 把 KernelSU 的职责重新指派给 Magisk

| KernelSU 原来提供的 | dev 里谁在用 | Magisk 下的替代 |
|---|---|---|
| 模块在树里（`/proc/modules`） | `module_poll` | `/proc` 里出现 `magiskd`（`magiskd` 是常驻守护进程） |
| `ksud late-load` 并打印 `[+] KernelSU module loaded` | `log_poll` | `magisk --version` / `/data/adb/magisk/su -c 'id -u'` == 0 |
| **`kernelsu_init` 末尾自动 `enforce=1`** | `enforce_poll` 等它 | **无替代 —— 必须我们自己负责（见层次 C）** |
| 模块带来的 root 持久化 | root shell | MagiskSU：`/data/adb/magisk/su`（shim 已支持） |
| 模块装的 policy 修复 | `load_policy` 兜底 | `magiskpolicy --live`（见层次 C） |

### 层次 C —— 决定性的待决问题：dace 上谁恢复 `enforce=1`，什么时候

事实链：

* 工具的 `enforce_poll` 是**被动等待**——原来等的是 KernelSU 模块 init。**本机没有这个 actor。**
* 所以不主动恢复，设备就会**整场会话停在 permissive**；
  而我们已经证明这会引发 SELinux 审计洪水 → system_server 被 watchdog 反复重启。
* **但主动 `setenforce` 会出事**，这条 Steve 记得，脚本里也有原文（`main.c:1060`）：

  ```sh
  # a reload unlabels running processes, init exits 127 on the stale SID
  load_policy "$POLICY" ...
  ...
  if [ "$(cat /sys/fs/selinux/enforce)" != "1" ]; then echo 1 > /sys/fs/selinux/enforce; fi
  ```

  ⇒ 我读到的**肇事者更像是那条 `load_policy`（重载策略把运行中的进程 unlabeled，init 在陈旧 SID 上 exit 127）**，
  而不是 `echo 1 > enforce` 本身。dev 的注释用的词也是 *"during policy recovery"*。

**⇒ 可证伪的假设 H：** 在本机（没有 KernelSU 模块），
那个 `load_policy` fixup 块的存在理由是"让模块在 enforcing 之后还能用"——
**这个理由在 Magisk 下不存在**，所以整块可以去掉，
时序退化成 W1 → W2 → 起 payload → **直接 `echo 1 > /sys/fs/selinux/enforce`**，不做 reload。

**判据**：在同一台设备上对比两种收尾（带 `load_policy` vs 不带），
看 `ro.boot.bootreason` 与 `dumpsys dropbox` 里的 7 条簇是否出现。
若"不带 reload"那组能进 enforcing 且不产生簇 ⇒ H 成立，且我们连 `w1_resident_repair` 都能省一半心。

**另一条更符合"最佳实现"的路（与 H 不冲突）**：**别用全局 permissive 当大锤。**
Magisk 自带 `magiskpolicy --live "allow ..."`，可以在 **enforcing 下**按需加规则，
而且它加的是**运行时策略**、重启即失（正合我们"一次性会话"的用法）。
但我们只有在 root 之后才能用它，**破 W1 本身仍然需要那一下 permissive**——
所以窗口还是得短，只是**窗口之后的恢复不需要 reload 策略**。

---

## 4. 需要 Steve 定的三件事

1. **Magisk 是打算怎么装的？**
   本机当前没有 Magisk。而 Magisk 要在重启后仍有效，通常要 patch boot 并刷入
   （解锁/可刷 boot）。这决定 handoff 的目标形态：
   * (a) **只在本次会话内** handoff 给 Magisk（重启即无）——那 shim 已经够了，
     我们只需要层次 A + C；
   * (b) **持久化 Magisk**（patch boot / 刷入）——那是另一条工作线，
     得先确认 dace 的 boot 能不能刷。
2. **`enforce=1` 的恢复放在哪一步、由谁做？**
   我的建议：**由 root payload（uid 0，域 `kernel`）在"起 shell 之前/之后立刻"做，
   且不伴随 `load_policy`**；工具侧只做"轮询确认 + 超时报警"，
   并且**不允许把 `left permissive` 当正常退出**。
3. **`w1_resident_repair` 要不要在本机实现？**
   要的话先得做 value 可控的写原语——**这是新一轮的内核工作，不是补丁**。
   不做的代价：`policycap` 整场强制打开（额外的 denial）。
   在"会话用完就重启"的用法下，代价可接受；**但如果会话要长时间留着 root 就不能不做。**

---

## 5. 我建议的落地顺序

1. 先做**层次 A 的 1、2**（settle + 20s 窗口）——小改，且直接消掉 panic 型。
2. 再做**层次 C 的 H 验证**（去掉 `load_policy`，直接恢复 enforce，对比 bootreason/dropbox）——
   这一步决定了整个收尾该长什么样。
3. 然后把**层次 B 的 KernelSU → Magisk 重新指派**做掉（检测、日志标记、轮询对象）。
4. `w1_resident_repair` 单独立项（需要新的写原语）。

---

## 6. Steve 的三个决定（2026-10-01 12:57）与版本取证

1. **Magisk = 单轮会话 handoff**（bootloader 锁定，不 patch boot）。
2. **其余全部按上游路线走**：`settle(2s) → 'G' → load_policy fixup → 恢复 enforce → enforce 轮询`
   这条保持不变，只把 KernelSU 的部分换成 MagiskSU。
3. **版本：用 Magisk 25.2 (25200)，不用"最新最热"**。取证：
   * 一台 32 位 MT6739 / Android 13 的 root 实测指南
     （github `testmonkei/sky-device-elite-d65-root-guide`）：
     **"Magisk v26.4 → recommended, tested, works on 32-bit ✔；
      Magisk v27+ → dropped 32-bit support, will fail"**
     ⇒ 最新（v30.x，单 APK 24 MB）在本机**结构性不可用**。
   * **直接拆包验证**（`work/Magisk-v25.2.apk`，11,278,270 字节，官方 release）：
     `lib/armeabi-v7a/` 全套 5 个二进制都在 ——
     `libmagisk32.so`(154K, 32 位 magisk 主程序/su) / `libmagiskpolicy.so`(218K) /
     `libbusybox.so` / `libmagiskinit.so` / `libmagiskboot.so`。
     已解出到 `work/magisk252_armv7/`。
   * 32 位二进制走 `/system/bin/linker`（存在 ✓），**不受"无 linker64"影响**；
     与 `libmagisk64.so`（arm64，本机跑不了）形成对照。
   * **结论：magisklite 25200 是对的选择**；v26.4 是备选（同样支持 32 位，更新）；
     v27+ 出局。

## 7. 单轮会话的 MagiskSU handoff 形态（上游结构，只换件）

```
上游（KernelSU）:
  W1 → w1_resident_repair → W2 → W3 → settle(2s) → 'G'
     → root script: load_policy → ksud late-load
     → kernelsu_init 重新 enforcing → enforce 轮询 20s

dace（Magisk，单轮）:
  W1 → [policycap 修复，未做] → W2 → W3 → settle(2s) → 'G'
     → root script: load_policy（按上游保留）
        → 起 25.2 的 32 位 magiskd / magiskpolicy --live 授权 su 域
        → echo 1 > /sys/fs/selinux/enforce   ← 脚本里本来就有（上游原文）
     → enforce 轮询 20s
```

**要点**：恢复 enforcing 的那行脚本上游本来就有；**Magisk 不负责 re-enforce，
它负责"接管 su"** —— 这与 shim（`main.c:939-960`）的既有语义完全一致。

## 8. 监测清单（每次跑，前/后各记一次）

| 检查 | 取法 | 正常 |
|---|---|---|
| SELinux | `/sys/fs/selinux/enforce`、`checkreqprot` | 收尾后 1 / 0 |
| system_server 重启 | dropbox 7 条簇（AlarmManager+5×SystemServiceRegistry+wtf） | 无新簇 |
| 审计洪水 | `SYSTEM_AUDIT` 里 `audit: rate limit exceeded` | 无 |
| 机器抖动 | `[state]` 行 `alloc_pages_per_s` | 两位数 |
| 磁盘标签 | `ls -Z /data/local/tmp \| grep -c unlabeled` | 0 |
| 崩溃原因 | `getprop ro.boot.bootreason` | 非 kernel_panic |
| 蓝牙 | dropbox `system_app_native_crash` 新增数 | 0 |
| root | `su -c id` | uid=0 |

## 9. "攻击失效"红线（改 handoff 时必须守住）

1. **W1→W2 之间一个字节都不能动**。攻击窗口在 W1/W2；settle 和一切收尾都在 W2 之后，
   新步骤一律插在 `'G'` 之后的 root script 里。
2. **`sleep(2)`（settle）只能加长不能删**——删了就是 dev 注释里那个 panic。
3. **enforce 轮询保持 20s**；缩短会把"恢复中"误判成永久 permissive。
4. **不要在 spray/reclaim 之前制造分配压力**（推文件/装 Magisk 都放到 root script 里）——
   "AFU 打不中"就是被上一轮留下的抖动抬高的。
5. **`load_policy` 按上游保留**，但记住它的副作用（reload 会把运行中进程 unlabeled、
   init exit 127）；若要验证它在无模块场景是否有害，走假设 H 的对比实验，一次只动一个变量。
6. 每次改动记录 `bootreason` + dropbox 簇数，避免再出现多变量混杂。

---

## 10. 勘误与实机验证（13:0x）：30700 也可用；两代都在本机跑通

**Steve 提供了 `work/app-release.apk` = Magisk Lite 25205，并纠正我：30700 仍可用于
32 位处理器的安卓 9。** 拆包 + 实机验证：

| 项 | Magisk Lite 25205 (`app-release.apk`) | Magisk 30.7 (30700) |
|---|---|---|
| `MAGISK_VER_CODE` | `25205` ✓ | `30700` ✓ |
| `lib/armeabi-v7a/` | libmagisk32.so / libmagiskpolicy.so / libbusybox.so / libmagiskinit.so / libmagiskboot.so | **libmagisk.so**（v26+ 合一）/ libmagiskpolicy.so / libbusybox.so / libmagiskinit.so / libmagiskboot.so / **libinit-ld.so** |
| APK 大小 | 11,509,275 B | 11,613,864 B（apkmirror 那个 24MB 是别的 variant） |
| 设备上可执行 | ✓（`magisk32 --help` 出 usage） | ✓（`magisk --help` 出 usage；`-v/-V` 报 "Cannot connect to daemon" = 还没起 magiskd，符合预期） |
| `magiskpolicy` | 有（未单独验证） | **✓ 已实机验证：`magiskpolicy --help` 直接出** |

**勘误**：我上一节引用第三方指南写的「v27+ dropped 32-bit ⇒ 出局」**被直接证据否了**——
30700 的 APK 里 `lib/armeabi-v7a/` 六件俱全。那条指南说的可能是别的东西（管理器/某个安装路径），
不是二进制本身。**教训：第三方"实测指南"也要拆包复核。**

**实机验证方法**（安全，无内核写入，不需要 root）：
```
adb push magisk307_armv7/libmagisk.so  /data/local/tmp/mg307
adb push magisk307_armv7/libmagiskpolicy.so /data/local/tmp/mgp307
# magisk 二进制按 argv[0] 分发 applet，必须叫 magisk：
cp mg307 magisk && ./magisk --help     # 出 usage ✓
./mgp307 --help                        # MagiskPolicy usage ✓
```
（25205 同法验证 ✓；文件已留在设备 `/data/local/tmp/{magisk,magisk32,mgp307}`。）

**结论（推荐序）**：
1. **30700** —— 更新的 Android 13 兼容与 sepolicy 处理，且已实机验证可跑；
   `magiskpolicy --live` 可用，是"别用 permissive 大锤"的那把钥匙。
2. **25205**（Steve 的 Lite）—— 更老更简单、二进制更小，作 fallback。
两代都不需要 boot patch，单轮会话内手动起 magiskd 即可。

**还差的实机验证**（需要 root，属于 root script 阶段）：
`magiskd` 能否在 permissive 窗口内手动拉起（`magisk --daemon` / 直接跑 daemon）、
`magiskpolicy --live` 能否在 enforcing 恢复后仍授权 su 域、
`su -c id` 是否返回 uid=0。这三步都在 `'G'` 之后的 root script 里做。

---

## 11. 实施记录（13:3x）：MagiskSU handoff 已进 `gl134`（默认关闭）

**Steve 拍板：用 Magisk 30700，开始修 gl。**

### 改了什么（`tools/ghostlock-app/src/core/main.c`，构建产物 `gl134`）

| 位置 | 改动 |
|---|---|
| root script（`write_root_script()` 内） | `load_policy` fixup 之后按 `GHOSTLOCK_HANDOFF` 分支：`=magisk` 走 MagiskSU 单轮 handoff；**否则走原 KernelSU 路径，一字节没动** |
| magisk 分支内容 | 解析 `$HOME_DIR/magisk`（回落 `find /data/adb/magisk /data/local/tmp`）→ `$MAGISK_BIN --daemon` → 以 `magisk -V` 是否连通轮询 daemon（50×0.1s）→ 成功打 `[+] magisk handoff ready` / 失败打 `[!] magisk handoff failed` |
| native 扫描器（~3324） | 同时接受 magisk 的两个 marker（`ksu_log_loaded/failed` 复用同一变量） |
| 收尾提示语 | `KernelSU ready` 等 4 条改为 "root manager …"（magisk 下语义才对；旧日志仍可按旧串 grep） |

**设计要点**：
* 开关走**环境变量**，脚本由 `execl("/system/bin/sh","sh",…)`（main.c:2375）执行、
  继承 `environ`、全程无 `clearenv` ⇒ C 侧零 plumbing、默认路径零风险。
* 新步骤全部在 `'G'` 之后的 root script 里 ⇒ **W1/W2 攻击窗口一个字节没动**（红线 1）。
* `load_policy` fixup 保留（红线 5，按上游）。
* enforce 轮询 20s（上一轮已对齐 dev）保留。

### 已验证（安全路径，无内核写入）

```
构建:  mingw32-make NDK_ROOT=…30.0.16138531 LDFLAGS="-static -pthread -fPIE -pie"
       产物 9,274,912 B，仅一条既有 trigraph 警告
推送:  /data/local/tmp/gl134
dry-run: offsets matched, no kernel writes ✓
--spray-only（会重写 root script，且无内核写入）:
       .ghostlock_root.sh 5818 字节（旧 4628）
       sh -n .ghostlock_root.sh  ->  SYNTAX OK
       magisk 分支在（line 109: if [ "$GHOSTLOCK_HANDOFF" = "magisk" ]）
       kernelsu 分支仍在（5 处）⇒ 默认路径未变
环境链路: execl 继承 environ、无 clearenv ⇒ $GHOSTLOCK_HANDOFF 能到达脚本
设备上待用: /data/local/tmp/magisk（30.7，256,808 B）、mgp307（magiskpolicy）
```

（中间又踩了一次 `grep "a\|b"` 在 toybox 下不支持的假阴性——分开 `grep -c` 才确认。）

### 第一次真实运行（待 Steve 在场）

```
adb shell 'cd /data/local/tmp && GHOSTLOCK_CE=locked GHOSTLOCK_HANDOFF=magisk \
           GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
           GHOSTLOCK_FLUSH=1 nohup ./gl134 >>afu_magisk_$$.log 2>&1 &'
```
前后各记一遍 §8 清单（enforce/checkreqprot、dropbox 7 条簇、SYSTEM_AUDIT、
alloc_pages_per_s、unlabeled 计数、bootreason、蓝牙 native crash、`su -c id`）。

**已知未知（会在第一次运行里给出答案）**：
① permissive 窗口内手动 `magisk --daemon` 能不能起来（它要写 /data/adb）；
② 没有 Magisk 管理器 app 时 `su -c id` 会不会被拒（授权策略问题）；
③ `load_policy` 在无模块场景是否就是那个让 init exit 127 的肇事者（假设 H）。

---

## 12. 第一次真实运行（14:41，AFU，Steve 在场）：handoff 被一个 **AFU 特有的 W2 bug** 挡住

T0：`enforce=1 checkreqprot=0`、unlabeled=0、无残留 socket、BT/WiFi 开（真实条件）、
`memfree=9952 kB`（很紧）。运行 `gl134` + `GHOSTLOCK_HANDOFF=magisk`。

**走通的部分：**
```
[*] === W1 === ... store bytes: 00 c1 8b ... mcast route won seq=1
[+]   [ckpt] enforce=0 -- write LANDED     ← W1 一次过（BT/WiFi 开着、memfree 只有 9.9MB）
[*] === W2: cred === target=0xffffff80412ff398 mode=2
[-] second write target=0xffffff80412ff390 mode=2 (same page, no respray)
[*] mcast route won seq=1 ... second write routed=1
[*] child uid = 4294967168 (0xffffff80) -- cred swap landed (pointer high half over uid)
[+] child is root!
[+] no app seccomp filter (adb/shell flow); skipping W3
[*] [T+26996ms] exploit complete
```
**没有 panic**（与 12:11 / 12:22 的 panic 不同——那两次是另一个问题）。

**卡住的部分：**
```
rootprocs=0  magiskd=0  rootprobe=[]  enforce=0
.ghostlock_ksu.log 不存在     ← root 脚本根本没执行
```

### 根因：AFU 下 W2 的 realcred 写**落点错了**，子进程自己退出

子进程 `'G'` 之后的第一段（`main.c:2355` 附近）：

```c
if (getuid() != 0) { close(p->uid_w); _exit(99); }   /* 静默退出，无崩溃记录 */
```

而孩子的 `getuid()` 读回 **0xffffff80 = 4294967168** —— 这恰好是 W2 写入值
`init_cred = 0xffffff8002b7cab8` 的高 32 位（小端字节 `b8 ca b7 02 | 80 ff ff ff`）。
也就是说 **8 字节 store 落在了孩子 `struct cred` 对象自身**（写穿了 `usage`/`uid`/`gid`），
而不是 `task->cred` **指针槽**上：

* 若落在指针槽：cred 被换成 init_cred ⇒ `getuid()` 应为 **0**；
* 实测 uid=0xffffff80 ⇒ 写的是 cred 对象本身 ⇒ **cred 没被换**，任务仍是 shell 身份；
* 副作用：`cred->usage` 被写成 0x02b7cab8（巨量引用计数）——这解释了为什么没有立刻崩。

**⇒ 端口把 `uid=0xffffff80` 解读成 "cred swap landed (pointer high half over uid)"，
实际是“写偏了、没换成”。孩子随后在 `getuid() != 0` 处 `_exit(99)`，
payload 永远不启动，root 脚本不执行，handoff 无从发生。**

**⇒ 这补全了老谜题：AFU 拿不到 root 不只是 W1 打不中——
`W2_SECOND=realcred` 在 AFU 的落点也是错的（BFU 正确，uid=0）。**
12:05 那次 AFU 的 "child is root!" 之后子进程消失，就是同一个 bug。

### 排队中的修正

1. **修 AFU 的 W2 realcred 落点**：对照 BFU/AFU 两次日志的目标推导
   （BFU：`W2 target=0xffffff8058c57398` → 成功；AFU：`…412ff398` → 失败），
   读 realcred 的 target 解析代码，找出为何 AFU 落在 cred 对象上。
   修好它，MagiskSU handoff 才能第一次真正被执行到。
2. 其余（magisk 分支、marker、enforce 轮询 20s、settle 注释）已就位并验证。

### 设备善后

`adb reboot` → `bootreason=reboot,shell`（干净）、`enforce=1 checkreqprot=0`、框架正常、
`unlabeled=0`。运行日志已归档 `work/afu_magisk_8292.log`。
（期间 adb 掉线是自制底座线松，非 panic——uptime 连续可证。）

---

## 13. comm 探针结果（15:00）＋两次 panic：问题定位到「second write 复用页」

**决定性证据**：stage 写瞄准 `child+0x7A8`（comm），route won，**comm 一字节未变**；
随后 panic。⇒ 目标算术没错（与 offsets.h 的 0x790/0x798 吻合），
**是 store 本身没落在瞄准地址**——W1（slot 0）能中，W2 的 stage/second 写不中且写飞。

**头号嫌疑**：`second write` 复用 W1 的页（"same page, no respray"）。
AFU 下两次 walk 之间那页可能被偷 ⇒ fake node 是垃圾 ⇒ walk 对垃圾状态"赢" ⇒ store 落到任意地址
（14:41 写飞进 cred 的 uid 路径；15:00 写飞到未知处并 panic）。BFU 没有偷页者，所以正常。

**修复方案（下一步）**：second write 之前先 `verify_payload_page()` 复核页归属，
不是我们的就 respray。先改代码 + 设计好一次出结论的实验（comm 探针 + 复核日志），
再上设备。**在拿到"页被偷"的直接证据之前，不再烧 panic cycle。**

---

## 14. 勘误（15:1x）：comm 探针无效——shape A 的 store 是内容条件的

**Steve 质疑**："为什么解锁 FBE 会引起这么大的偏移？这很奇怪。" —— 对。
偏移是编译期常量，FBE 不改变布局。**"AFU vs BFU 偏移不同"是我框错了问题。**

**遗漏的机制（fops.c:463-471 原文）**：mcast route 默认 **shape A**，其 store 是
`__rb_change_child()` 的**条件**分支：
`if (*(target+8) == node) *(target+8) = value; else *(target) = value;`
—— 落点取决于 `target+8` 处 8 字节的内容。只有 **shape B**（`GHOSTLOCK_MCAST_SHAPE=b`，
upstream shape）才是无条件 `*(target) = value`。

**⇒ 我的 comm 探针（shape A）实验无效**：瞄准 comm 时 `*(child+0x7B0)` = "_01234\n"
≠ 节点地址 ⇒ 条件不成立 ⇒ store 走了别的路径 ⇒ "comm 没变"证明不了任何事。
15:00 的 panic 同样可以由这个机制产生，不需要"写飞到随机地址"。
14:41 的 `uid=0xffffff80` 也有了不需要"落点不同"的解释：
`*(real_cred槽) = pc(=target-8)` ⇒ getuid() 读 child+0x794 = 原 cred 指针高半。

**修正后的下一步（一次跑出结论）**：
```
GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_W2_TARGET=off:7A8 GHOSTLOCK_HANDOFF=magisk … ./gl134
```
shape B 无条件 store ⇒ comm 被写入 = "AFU 下 store 本来就能落" ⇒
问题只在 shape A 的内容条件 ⇒ 修法：W2 换 shape B（upstream 本来就是 B），
或 second write 前复核页。comm 仍不中 ⇒ 才轮到页复用假设。

**教训**：用 "route won" 当 "store 落地" 的证据是错的；
跑实验前必须把 primitive 的确切语义从代码读出来。

---

## 15. 死机原因（Steve 要求查清）——两次事件，证据齐全

| 事件 | 证据 | 结论 |
|---|---|---|
| 15:22 崩溃 | LAST_KMSG：`Internal error: Oops: 0000000096000004 [#1] PREEMPT SMP` → `Kernel panic - not syncing: Oops: Fatal exception` → QCOM Watchdog bite；uptime 122 s；run 开头 churn=2208 pages/s | **W1 walk 进行中页被偷走 → walk 对垃圾跑 → translation-fault data abort**。机器状态问题 |
| ~15:30 死机 | bootreason=**reboot**（内核没 panic）＝活锁/hung task；run 正常跑完但孩子 cred 被写坏（uid=0xffffff80）→ `_exit(99)` → `exit_creds()` 的 `put_cred` 对坏 cred 操作 | **W2 写坏孩子的 cred ⇒ 子进程退出时把内核卡死**；叠加 permissive |

**⇒ 修好 W2 落点 = 同时修掉死机。** 下一次设备实验前先做：
① `GHOSTLOCK_W2_TARGET=comm` + shape B 判别跑（一次回答 store 是否到达 slab / child_task 是否正确）；
② 契约：每次跑完立即恢复 enforce，不让设备带伤停留。

---

## 16. stash/activate 移植方案（顺着上游修——已提取上游语义，待实施）

### 16.1 上游真实语义（`very-not-stable-dev`，已核对源码）

**stash 的用途不是"复用 W1 消费过的页"，而是"提前为后续写准备一页并保活"：**

```cpp
/* multicast_waiter_route.cpp:379  w2_fast_repair_prebuild() */
repair_request = WriteRequest::make(init_cred_image_addr() + 8, Zero, 1);
heap.current.base = prepare_good_kernel_page(repair_request);   // 为修复写单独准备一页
if (!base || !stash_prebuilt_page()) { discard_prebuilt_page(); return false; }
// stash_prebuilt_page() = heap.current.move_to(heap.prebuilt, Prebuilt)
//   ⇒ 该页的 memfd + reclaim sockets 原封搬进 prebuilt 槽，保持引用不被回收

/* w2_fast_repair_activate() */
if (!activate_prebuilt_page()) return false;
// activate_prebuilt_page() = if (!prebuilt.has_reclaim()) return false;
//                            close_reclaim_sockets();          // 关掉已消费的那套
//                            prebuilt.move_to(current, Current);
run_main_route_threads(repair_request);                        // 用保活页开火
```

**⇒ 我们端口 "same page, no respray" 复用 W1 消费页，正是上游不做的。**
今天全部 W2 第二次写失效/写飞/死机的形状与此吻合。

### 16.2 C 端口的移植点

| 上游 | C 端口对应 | 改动 |
|---|---|---|
| `PayloadPage current/prebuilt` 状态机 | `prepare_ctx`（memfds/childs）+ `page_base` + reclaim socket 组 | 新增 `g_prebuilt_*` 一组（base + memfds + reclaim fds + 已 stamp 标记）|
| `stash_prebuilt_page()` | prepare 完成后：把当前 ctx 整组**搬进** prebuilt（指针转移，不 close）| 新函数 `stash_prebuilt_page()` |
| `activate_prebuilt_page()` | second write 之前：close 当前已消费 reclaim fds → prebuilt 搬回 current | 新函数 `activate_prebuilt_page()`（无保活页则返回失败，**不**退回复用旧页）|
| `w2_fast_repair_prebuild()` 时机 | **W1 的 prepare 阶段之后、W1 walk 之前**（条件最好的时候准备第二页）| main.c 在 `prepare_good_kernel_page()` 成功后调用 |
| `w2_fast_repair_activate()` 时机 | `W2_SECOND` 分支里，替代 "same page, no respray" | main.c:544 块改造 |

### 16.3 顺序（红线不变）

```
prepare W1 页 → stash（为 W2 second write 预备页）→ W1 walk → enforce=0
→ W2 stage（cred 槽，shape A）→ second write 前 activate（换保活页）
→ shape A 写 real_cred → child uid=0 → payload → root script → magisk handoff
→ enforcing restored
```

### 16.4 验收判据（一次跑）

1. 日志出现 `[prebuilt] stashed` / `[prebuilt] activated`；
2. `child uid = 0 (0x00000000)`（不再是 0xffffff80/2000）；
3. `[+] magisk handoff ready`、`magiskd>0`、`su -c id` = uid=0；
4. `enforcing restored`（20s 内）；
5. 跑后 §8 清单全绿（无新 wtf 簇、unlabeled=0、enforce=1）。

### 16.5 风险

* reclaim fd 的所有权转移若处理不当，会 double-close（fd 复用风险）——
  实施时 move 后必须把原槽置 -1（上游 `move_to` 语义）。
* 第二页的 prepare 会让准备阶段的分配量翻倍——必须在 settle 之后、W1 walk 之前完成，
  且不得改变 W1 页本身的 reclaim 几何（红线：W1→W2 之间语义不动）。

---

## 17. AFU 阻塞点定案（A/B 排除法，16:3x）

**A/B**：gl130（老、shape A、无新改动）vs gl137（全部加固）——AFU 同配方，**行为一致**
（route won ×3 → child uid=0xffffff80 → 进程无声消失）。⇒ 排除回归。
**swapcred**（端口内置方向纠正）也 panic。⇒ 排除方向/shape/泄漏因素。

**定案**：**AFU 下每一次 run 都死在第一次 walk（Oops: Fatal exception）；BFU 下每一次都能走完。**
与偏移/FBE 改布局无关（Steve 质疑成立）；根因 = **AFU 的分配压力（425 vs 210 进程）
使准备好的页在 prepare→walk 之间被偷，walk 解引用垃圾 → oops**。
`verify_payload_page()` 需要 root，walk 前不可用 ⇒ 页所有权保证缺失。

**修复 = 上游的页保活机制**（multicast_resident / stash-activate prebuilt / one-shot 语义）。
**在该机制移植完成之前，不再跑 AFU 实验。**
