# PoC 操作指南 — TicWatch Pro 5 (dace) GhostLock 端口

日期：2026-10-01　|　对应二进制：gl138（源码快照 `ghostlock-dace-src-gl138.7z`）
内核：5.15.144-android13-8-gc8ae98590581-ab151　|　用户空间：**armeabi-v7a only**（无 linker64）

> **一句话状态**：BFU（锁屏）取 root 是**已验证稳态**；AFU（解锁）是**实验性**
> （walk 生存率 ~2/9，修复=页保活移植，见 §7）。MagiskSU handoff（30700）已就位默认关闭。

---

## 1. 产物清单

| 内容 | 位置 |
|---|---|
| 本指南 + 全部报告（round65–74） | `work/*.md` |
| 设备日志归档（53 份） | `work/dace-artifacts-20261001/logs/` |
| 运行脚本归档（12 份） | `work/dace-artifacts-20261001/scripts/` |
| 设备二进制归档（gl130/gl138/magisk 全套） | `work/dace-artifacts-20261001/binaries/` |
| 源码快照（gl138, 68 文件） | `work/dace-artifacts-20261001/ghostlock-dace-src-gl138.7z` |
| 工作源码树 | `work/tools/ghostlock-app/`（origin `YuKongA/ghostlock-app`，参考分支本地 `very-not-stable-dev`） |
| 偏差台账（D1–D5 + 附录） | `work/port-deviations.md` |
| Magisk 30700 armv7 解包 | `work/magisk307_armv7/`（libmagisk.so / libmagiskpolicy.so 等） |
| Magisk Lite 25205 armv7 | `work/magisk252_armv7/`（备选） |

设备上：`/data/local/tmp/`（gl112…gl138、脚本、magisk、日志）。
**注意：`gl131`/`gl132`/`ab_flush.sh` 是 unlabeled 残留**（见 §6.3）。

## 2. 构建

```sh
cd work/tools/ghostlock-app
mingw32-make NDK_ROOT="C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/30.0.16138531" \
  LDFLAGS="-static -pthread -fPIE -pie"
```

* **必须 `-static`**：动态 arm64 需要 `/system/bin/linker64`，本机 32 位平台没有 →
  exec 报 `No such file or directory`。内核本身能跑 arm64 静态 ELF（`uname -m` 的
  `armv8l` 是 32 位 personality 的报告值，别被骗）。
* 改了 LDFLAGS 先 `rm -f ghostlock`，否则 make 认为是最新。
* `make` 不可用，用 `mingw32-make`（`/e/Users/Environments/mingw64/bin`）。
* NDK 必须用 **30.0.16138531**（25.2 没有 android35 前端）。

## 3. 推送与校验

```sh
MSYS_NO_PATHCONV=1 adb push ghostlock /data/local/tmp/glNNN   # 路径转换坑
# 校验：本地与设备 sha256 必须一致
sha256sum ghostlock; adb shell sha256sum /data/local/tmp/glNNN
```

* **每次跑之前 `head -2` 看一眼脚本内容**——曾出现推送时哈希正确、
  两次硬重启后脚本被清零的情况。不能只信推送时的哈希。
* 冒烟：`GHOSTLOCK_CE=locked ./glNNN --dry-run`（无内核写入）。

## 4. 快速路径：BFU 取 root（已验证稳态）

**成品保护原则：BFU 首选 gl130（02:57 端到端 ROOT-OK 的原件）。**
gl138 默认路径与 gl130 逐字节等价（A/B 验证过），但其 BFU 端到端未重跑；
新实验用 gl138，稳定交付用 gl130。

```sh
# T0 体检（必须全绿再跑）
adb shell 'echo "enforce=$(cat /sys/fs/selinux/enforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot)"'
adb shell 'cd /data/local/tmp && ls -la glroot.sock su glroot.info 2>&1'   # 有残留先清（§6.4）
adb shell 'cd /data/local/tmp && for f in gl130 bfuroot.sh; do stat "$f" >/dev/null 2>&1 && echo "$f OK" || echo "$f DAMAGED"; done'

# 运行（BFU 无需解锁）
adb shell 'cd /data/local/tmp && GHOSTLOCK_CE=locked setsid nohup sh ./bfuroot.sh >>bfuroot_$$.log 2>&1 </dev/null &'
# 等 90s 后验收：
adb shell 'cd /data/local/tmp && ./su -c id'      # 期望 uid=0(root)
```

### ⚠️ 判 root 只看 `uid=0`——不要被 `[+] child is root!` 带走

端口的 oracle 是**宽松判据**（`main.c:2528-2534`）：同时接受
`child_uid == 0` 和 `(child_uid >> 24) == 0xFF`（即 `0xffffff80`，
"pointer high half over uid"）。后者**不是 root**，只是"存储落到了 cred 槽、
但值是个指针"。**读日志时必须看 uid 数值本身。**

### ⚠️ BFU 只跑已验证配方（这条纪律 2026-10-01 用一次 panic 换来）

* **已验证（BFU）**：`gl130` + `bfuroot.sh` 的环境（02:57 ✓root、18:20 ✓root；
  19:12/19:13 因 `second write target unresolved` 失败但**不 panic**）。
* **AFU 风味配置（`W2_TARGET=swapcred8` + `W2_SECOND=realcred` + 双写）是实验配置**：
  `swapcred8` 会把 `w2_target` 指向 **init_cred 的镜像地址**
  （`data_addr(g_init_cred_image)`），并额外做一次 second write。
  在 BFU 上跑它会得到 `uid=0xffffff80`（非 root）并随后 panic
  （signature 与历次同址 `(f9401c08)`）。**别把它当 BFU 配方用。**

**⚠️ BFU 配方：不要覆盖 `W2_TARGET`**（2026-10-01 19:4x 定位并复测）

* ❌ **危险配置**：`GHOSTLOCK_W2_TARGET=swapcred8`（AFU 上推导出来的目标）在 BFU 下
  会解析成 **init_cred 自己**（日志特征 `target=…6190 value=…6190`，两者相等）→
  把地址写进 init_cred 镜像 → 内核损伤 → **随后 panic**（bootreason=kernel_panic，
  签名仍是 `(f9401c08)` = Image+0x1737b74）。这是我 19:2x 那轮 BFU panic 的**原因**。
* ✅ **正确（默认 W2 + 必须带 CHILD_EXIT_SECS，已复测无 panic）**：
  ```sh
  cd /data/local/tmp
  GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
    GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
    GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_HANDOFF=magisk \
    setsid nohup ./gl130 >>bfu_root.log 2>&1 </dev/null &
  ```
  日志特征：`second write target=…f390 mode=2 (same page, no respray)` →
  `child is root!` → `exploit complete`，**bootid 不变（无 panic）**。

**⚠️ `GHOSTLOCK_CHILD_EXIT_SECS` 是链路最后一截的开关**（2026-10-01 19:5x 定位）：
payload 是在 `child_exit_on_alarm()`（子进程的 1 秒 alarm tick）里被拉起的，
**只有 CHILD_EXIT_SECS 模式才会武装这个 tick**。漏掉它 ⇒ 子进程不轮询 ⇒ payload 不跑 ⇒
**su / glroot.sock / 恢复 SELinux 全部不发生**，日志停在
`[-] temporary root ready; KernelSU module load pending`（KernelSU 在本机 armv7 用户空间
永远加载不了，本来就必须由 MagiskSU 接手）。
**没有 payload ⇒ 没人恢复 SELinux ⇒ 留在 permissive ⇒ 审计洪水 ⇒ system_server 被
watchdog 每 2–12 分钟打掉一次**——这就是"长时间运行不稳"的完整因果链。

**⚠️ `child is root!` 可能是假阳性**（19:5x 实测）：当 uid 读成
`0xffffff80`（日志会写 `child uid = 4294967168 (0xffffff80) -- cred swap landed
(pointer high half over uid)`）时，那是**指针高半截覆盖到 uid 字段**，进程真实权限没变
（`su` 也不会被创建、`enforce` 不会恢复）。**判根不能只看这句话**，要验：
`./su -c id` 返回 `uid=0`、或 `/proc/<pid>/status` 的 Uid 行、且 `enforce` 最终回到 1。

成功后**立即**做两件事（§6.1/§6.2）：
1. 让 root script 恢复 enforcing（或确认 `enforce=1`）；
2. 收尾清理 `glroot.sock` / `su` / `glroot.info`（root 建的 unlabeled 文件，
   enforcing 下 shell 删不掉——permissive 窗口里删，或让 hook 顺手 restorecon+rm）。

## 5. MagiskSU handoff（30700，会话内，bootloader 锁定不变）

设备上需有 `/data/local/tmp/magisk`（= `magisk307_armv7/libmagisk.so`，**文件名必须是
magisk**——magisk 按 argv[0] 分发 applet）。默认关闭，一行开关：

```sh
GHOSTLOCK_HANDOFF=magisk   # 加到运行命令
```

链路：`'G'` 之后的 root script 内 → 解析 $HOME_DIR/magisk → `magisk --daemon` →
`magisk -V` 轮询（50×0.1s）→ `[+] magisk handoff ready`。
**恢复 enforcing 是 root script 自己的活（`echo 1 > enforce`），Magisk 只接管 su。**
未设此变量时走原 KernelSU 路径，一字节未动。

## 6. 事故恢复手册

### 6.1 跑完留在 permissive 且无 root
**只能重启**（无 root 没有就地恢复；主动 setenforce 在 policycap 被打坏的状态下未验证）：
```sh
adb reboot   # 或 sysrq: echo b > /proc/sysrq-trigger（需 root）
```
重启后核对：`enforce=1 checkreqprot=0`、`unlabeled` 计数（§6.3 的 stat 法）、
`getprop ro.boot.bootreason`。

### 6.2 panic（`Oops: Fatal exception`）
自动重启。核对 `bootreason=kernel_panic,...`、恢复 enforce、
`dumpsys dropbox --print SYSTEM_LAST_KMSG` 留证。**已知签名**：walk 进行中
translation fault = reclaim 没接住目标块（AFU 主病）。

### 6.3 unlabeled 残留（⚠️ stat 法，grep 会假阴性）
`ls -Z | grep -c unlabeled` **会漏掉** getattr 被拒的条目（显示 `???????`）。
正确校验：
```sh
adb shell 'cd /data/local/tmp && for f in *; do stat "$f" >/dev/null 2>&1 || echo "DAMAGED: $f"; done'
```
当前残留：`gl131`、`gl132`、`ab_flush.sh`（03:01–03:05 窗口的产物，无价值）。
修复：拿到 root 的 permissive 窗口里 `rm` 掉即可（数据无价值，无需 restorecon）；
**有价值文件**才 `restorecon <file>`。

### 6.4 glroot.sock 绑不上（"链路成功但拿不到 shell"）
上一轮 payload 留下的 `glroot.sock`/`su`/`glroot.info` 是 root 所有 + unlabeled，
enforcing 下 shell `rm` 会 EPERM。**预防**：每次跑完在 permissive 窗口里删；
**急救**：重启（BFU 下它们仍是障碍）→ 需要 permissive 窗口。

## 6.6 panic 取证：**不需要 root**（2026-10-02 解锁，重要）

`adb shell` 的 `shell` uid **属于 `log` 组**（`id` → `groups=…,1007(log),…`），而

| 文件 | 权限 | 可读 |
|---|---|---|
| `/sys/fs/pstore/dmesg-ramoops-0..N` | `-r--r--r-- root root` | ✅ 全局 |
| `/sys/fs/pstore/console-ramoops-0` | `-r--r----- system log` | ✅ log 组 |

**SELinux 只挡"列目录"，按完整路径直读是通的**（`ls /sys/fs/pstore/` 会 Permission denied）：

```sh
adb shell 'cat /sys/fs/pstore/dmesg-ramoops-0' > dmesg-ramoops-0.txt
adb shell 'cat /sys/fs/pstore/console-ramoops-0' > console-ramoops-0.txt
```

里面有 **dropbox 副本被裁掉的东西**：完整 `x0..x29 / sp / lr`、`Call trace` 全栈、`Code:` 行。
dropbox 的 `SYSTEM_LAST_KMSG` **明显滞后**且缺寄存器——**以 pstore 为准**。

**已用它定案的 walk panic**（19:47，gl130）：
`pc : rt_mutex_adjust_prio_chain+0x4b8`，`x0 = 0x7fcfe20ff0`（**用户 VA**），
`x27 = page+0xe80`（伪造 lock）⇒ `x0 = lock->waiters.rb_leftmost` 读到的是
**残留 mm_struct 里的用户地址** ⇒ **页没被我们回收（reclaim miss）实锤**，
`+0x38` 读到不可读地址 → Oops。详见 `work/pstore_20261002/README.md`。

### 6.5 设备死机但无 panic（bootreason=reboot）
init (pid 1) 卡死时 `adb reboot` 假成功（bootid/uptime 不变）。**长按电源键 10–20s
强制重启**。这是唯一就地无解的情况。
**典型诱因（已实测）**：AFU 上 W1 落地后长时间留在 permissive（>2–3 分钟）→ 审计洪水
→ system_server 被 watchdog 打掉。症状：`dumpsys` 无输出、UI 黑屏、`adb reboot` 假成功。
**预防 = 用 §7 的 `afu_guard.sh` 时间盒（≤90s）**。

## 7. AFU 路径（实验性——当前不要作为依赖）

* **配**：`quiet（关 wifi/BT + am kill-all）+ GHOSTLOCK_SETTLE=1` + gl139 +
  `GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_MOVRECLAIM=512` +
  `GHOSTLOCK_W2_TARGET=swapcred8 GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_HANDOFF=magisk`。
* **⚠️ 必须用时间盒跑**（2026-10-01 18:44 实测教训：W1 落地后 enforce=0 停留 3 分钟
  → 审计洪水 → system_server 被 watchdog 打掉、`dumpsys` 无输出、`adb reboot` 假成功，
  只能长按电源键复位）：
  ```sh
  cd /data/local/tmp && setsid nohup sh ./afu_guard.sh 400 60 afu_guarded.log gl139 \
      GHOSTLOCK_SETTLE=1 GHOSTLOCK_MCAST_SHAPE=b GHOSTLOCK_MOVRECLAIM=512 \
      GHOSTLOCK_W2_TARGET=swapcred8 GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_HANDOFF=magisk &
  ```
  `afu_guard.sh <A段秒> <permissive窗口秒> <日志> <二进制> [env...]`：
  A 段宽松等 settle（enforce 仍为 1，无洪水风险）；**一旦 `enforce=0` 就开始 B 段计时，
  只给 60 秒拿 root，到点没 root 自动 `reboot`**。permissive 暴露被硬限在 60s。
  脚本另强制 `MAX_ATTEMPTS=1`，不在同一窗口反复点火。**不要**绕过它跑 AFU。
* **现实**：walk 生存率在 shape B + MOVRECLAIM 下已见 3/3 存活（round78，且当时安静），
  但 W2 的 cred 交换尚未在任何配置下成功；每次失败仍可能 panic + 重启。
* **⚠️ 决定胜负的是分配安静度，不是窗口长度**（round79 量化）：
  窗口内耗时 pc:512 = 28.6 ms、memfd:512 = 4.2 ms（快 7 倍），
  **但 4.2 ms 的窗口在有噪声时照样 miss**（afu_b.log：无 settle 直接点火 → W1 walk panic）；
  而 28.6 ms 的窗口在安静时（1 page/s）三次 walk 全存活。
  ⇒ 搬进 app 时，「选一个空闲窗口再点火」（settle 门 / JobScheduler / 屏幕熄灭时机）
  是**结构性必需**，不是权宜之计。
* **AFU + root 诊断平台（下一步）**：BFU 取到 root 后**只解锁屏幕不重启**，root 会一直活着
  → 第一次能在真 AFU 状态读 `/proc/pagetypeinfo`、`/proc/kpageblockmigratetype`、
  `kpageflags`，直接查明目标块到底落在哪个 migratetype 的链表上（而不是靠推断）。
* **修复主线**（代码级，见 round74 文档 §5）：
  ① stash/activate prebuilt 页保活移植（消除落点竞态）；
  ② snitch 在 AFU 高进程数下的碰撞误报排查（判别实验：comm 探针 + shape B）。
  两者闭环前，AFU 不作为可用路径。

## 8. 环境变量参考（全部默认关闭/保守，成品保护）

| 变量 | 作用 | 默认 |
|---|---|---|
| `GHOSTLOCK_CE` | 日志标签（locked/unlocked） | 无 |
| `GHOSTLOCK_HANDOFF` | `=magisk` 走 MagiskSU handoff | 未设=KernelSU 原路径 |
| `GHOSTLOCK_SETTLE=1` | 等 churn ≤80 连续 3 样本（上限 600s）再点火 | 关 |
| `GHOSTLOCK_W2_TARGET` | `swapcred8`/`swapcred`/`comm`/`off:HEX`/HEX | 默认推导 |
| `GHOSTLOCK_W2_SECOND` | `cred`/`realcred`/HEX：第二发目标 | 无 |
| `GHOSTLOCK_TASK_LEAK=1` | 泄漏 child task | 关 |
| `GHOSTLOCK_MAX_ATTEMPTS` | prepare 重试上限 | 12 |
| `GHOSTLOCK_FLUSH` | bit0=pre-close burst（**BFU 载重，勿关**）bit1=post | 3 |
| `GHOSTLOCK_PRESTEAL` | 0=关 1=默认 2=种子（已证伪，勿用） | 1 |
| `GHOSTLOCK_PRESTEAL_HOLD=1` | 池保持穿过窗口（AFU 已测，仍 panic） | 关 |
| `GHOSTLOCK_MOVRECLAIM=<n>` | MOVABLE reclaim 流（memfd 一次 write，n 页；窗口内 ~4 ms/512 页） | 0/关 |
| `GHOSTLOCK_MOVRECLAIM=pc:<n>` | 同上但走页缓存 pread 后端（~29 ms/512 页，仅 A/B 用） | 关 |
| `GHOSTLOCK_FORCE_W1=1` | 已 permissive 时仍强制 W1 | 关 |
| `GHOSTLOCK_DIAG=1/2` | 证人/诊断输出（1=root 可用） | 关 |
| `GHOSTLOCK_MCAST_SHAPE` | `b`=upstream 无条件 store（**危险，勿用**） | A |

## 9. 每次运行的监测清单（T0 跑前 / T1 跑后各一遍）

```
enforce / checkreqprot        （收尾后期望 1 / 0）
bootreason                    （期望非 kernel_panic）
dropbox 新增：system_server_wtf 7条簇 / SYSTEM_AUDIT 洪水 / bt native crash
[state] 行 alloc_pages_per_s  （两位数 = 安静）
unlabeled：stat 法逐个验证（不是 grep 计数！）
su -c id                      （期望 uid=0）
```

### 9.1 环境指标也必须记录（2026-10-02 起强制）

**教训**：连续两天的运行里，`MemFree` / 分配速率 / 进程数这些指标**从没被记录**，
于是"昨天能跑今天崩"只能靠猜。设备状态必须当成一等输入：

```sh
grep -E "^MemTotal|^MemFree|^MemAvailable|^Cached|^Slab" /proc/meminfo
# 分配速率（2 秒窗口的 pgalloc_* 增量）
a=$(grep -E "^pgalloc" /proc/vmstat | awk '{s+=$2} END{print s}'); sleep 2
b=$(grep -E "^pgalloc" /proc/vmstat | awk '{s+=$2} END{print s}'); echo $(( (b-a)/2 ))
ls /proc | grep -cE '^[0-9]+$'
```

**一键采样（推荐）**：`work/sample_bfu.sh <样本数> [二进制] [标签]`
（额外配置 `EXTRA="GHOSTLOCK_…"`，窗口 `WIN=<秒>`）——它会自动
记录环境 → 点火 → 定级（ROOT/PANIC/NOROOT_NOPANIC/NORUN）→ **抓 pstore 并解码** →
追加到 `samples/samples.tsv`。**每次改参数都跑 2–3 个样本**，别再单次成败论。

当前环境画像（2026-10-02 实测，用于对照）：`MemFree 36–60 MB`、
`pgalloc 700–3600/s`、`procs 372–464` ⇒ **该状态下 reclaim miss = 100%**（见下）。

### 9.3 ★ 点火前置门（读 `/proc/slabinfo`，不需要 root）— 2026-10-02 新增

**原理**：目标块 = **一个 `mm_struct` slab**（`objsize=1024`、`objperslab=16`、
`pagesperslab=4` ⇒ 16 KB = order-2，与 `ORDER_SIZE` 完全一致）。
slab **只有整页 16 个对象全空**才会还给伙伴系统；只要缓存是满的，我们释放的那个对象
所在页**永远不会归还**，三条 reclaim 流（skb frag / memfd / 页缓存）**都不可能拿到它**。

```sh
grep '^mm_struct' /proc/slabinfo
# mm_struct   224  224  1024  16  4 : ... : slabdata 14 14 0
#              ↑act ↑tot                     ↑act ↑num
```
**判据（可机械核对）**：
* `tot - act > 0`（有空闲对象）**且** `num_slabs - act_slabs > 0`（有空闲 slab）
  ⇒ 有余量，可以点火；
* 否则 ⇒ **不要点火**（必 miss 必 panic，纯粹白崩一次设备）。

**当前实测（2026-10-02 20:2x，BFU）**：`224/224`、`14/14` —— **零余量、24/24 次采样都是零**
⇒ 按此判据**当前状态一次都不该点火**。这也解释了为什么 `PRESTEAL`/`SETTLE`/`MOVRECLAIM`
全部无效：**问题不在我们这一侧的参数，而在目标页压根没被归还。**

**可造的余量**：`fork` + `exec` 真二进制（如 `/system/bin/sleep`）会分配 mm_struct
（实测 64 个子进程 ⇒ +32 对象 / +2 slab）；但**释放后 3 秒内就被别人重新占满**
（`active` 恒等于 `total`）——设备处的**饱和平衡态**就是根因。
（注意：shell 内建的 `sleep` 走 vfork，**不分配 mm_struct**，别用它做加压实验。）

`pc` + `x0`/`x27` 两个寄存器就能判型。当前 100% 复现的签名：

```
pc  : rt_mutex_adjust_prio_chain+0x4b8
x27 : <page>+0xe80            （伪造 lock）
x0  : 0000007f….…ff0          （**用户 VA**，来自残留的 mm/vm 结构）
fault: x0+0x38 → 不可读 ⇒ Oops
```
⇒ `x0 = lock->waiters.rb_leftmost` 读到用户 VA ⇒ **页不是我们的（reclaim miss）**。

## 10. 红线（改代码前必读）

1. **W1→W2 之间一个字节不能动**（攻击窗口）；新步骤一律放 `'G'` 之后的 root script。
2. `sleep(2)`（settle）只能加长不能删——删了就是 dev 注释里那个 init-panic。
3. enforce 轮询保持 200×100ms=20s。
4. 不在 spray/reclaim 之前制造分配压力（推文件/装 Magisk 全放 root script）。
5. `load_policy` 按上游保留；动它走单变量对比实验。
6. **BFU 交付用 gl130**；任何新二进制先 `--dry-run`，BFU 端到端重跑通过后才可替换。
7. 每次只动一个变量；跑完立即恢复 SELinux；日志先归档再清理。
