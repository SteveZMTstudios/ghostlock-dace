# 会话级全功能 Magisk：zygote 软重启路线评估 + 分区写保护

日期：2026-10-05 · 设备 `C101X36101815`（dace / TMDB.240925.002 / 内核 ab151 / BL 锁定 / Enforcing）

---

## 一、你的方案：`起环境 → 杀 zygote → post-fs-data → 重启 zygote → 标准启动事务`

### 判断：**形状是对的，而且有一个成立条件我已经在真机上证实了。**

**成立条件（已证实）**：magiskd 在 init 的挂载命名空间里挂模块，app 进程的 ns 是 zygote 的副本 ——
所以"app 能不能看见模块"完全取决于 **init 的 ns 是否向 zygote 传播**。实测：

```
init   根挂载: ... shared:1
zygote 根挂载(pid 831): 98 97 254:6 / / ro,nodev,relatime master:1 - ext4 /dev/block/dm-6
```

`master:1` ⇒ **zygote 是 init 那个 peer group 的从属**。挂载从 master(init) 流向 slave(zygote) 是成立的
⇒ 在 init ns 里做的挂载**会**进入 zygote ns，新 fork 的 app 因此继承它。
**这就是"杀 zygote"能生效的原理**——已经存在的 app 进程不会补挂，所以要让它们全部重来，就得让 zygote 重来。

### 顺序要修正一处

真正内核里 `post-fs-data` 是**在 zygote 起来之前**跑的（这正是它叫 post-fs-data 而不是 post-zygote 的原因）。
所以正确次序是：

| # | 步骤 | 为什么是这个位置 |
|---|---|---|
| 1 | exploit → root（permissive 窗口） | 唯一能让 kernel 域进程 exec 东西的窗口 |
| 2 | `magiskpolicy --magisk --live` | **没有这一步就没有 `magisk` 域**，magiskd 无处落脚 |
| 3 | label + `runcon u:r:init:s0 magisk --daemon` | 域迁移规则是 `init_daemon_domain(magisk)`，父进程必须是 init |
| 4 | `magisk --post-fs-data` | 挂模块 + 跑 `post-fs-data.d`，**必须在 zygote 起之前** |
| 5 | 恢复 enforcing | magiskd 已在 `magisk` 域 ⇒ 它活着 |
| 6 | 杀 zygote（init 会自动重启它） | 新 zygote 继承已挂载的 ns，所有 app 重新 fork |
| 7 | `magisk --service` | late_start 事务 |

你原来的写法把「post-fs-data」放在杀 zygote 之后 —— 这是对的；只是"重启 zygote"不该由我们去做
（我们做不了），而是**杀掉之后 init 自己拉起来**。第 7 步才是你写的"magisk 标准启动事务"。

### 三个必须先在设备上验证的前提（按风险排序）

1. **magiskd 的域必须是 `u:r:magisk:s0`，不能是 `u:r:kernel:s0`。**
   判据：`cat /proc/<magiskd pid>/attr/current`。
   为什么这是头号前提：payload 的 root 子进程继承的是 **kernel 域**，而 kernel 域在 enforce 下**连 `tr` 都 exec 不了**
   （已实测：`sh: <stdin>[1]: tr: inaccessible or not found`）。magiskd 若落在这里，enforce 一恢复就是死的，
   杀不杀 zygote 都拿不到全局 magisk。**这一条就是我们正在打的那一发要回答的。**

   **怎么给它正确的域（先猜错、再被设备推翻，一并记下）**：
   我先做了一次离线推断：拆 `magiskpolicy` 二进制数标识符，只数到
   `magisk` / `magisk_file` / `magisk_log_file` / `magiskpriv_app`，没数到 `magisk_exec`，
   于是断言"没有 `magisk_exec`、没有 `exec_type`，所以不能靠迁移、只能 `runcon`"。
   **这个推断是错的**。真机上一次 `chcon u:object_r:magisk_exec:s0 /data/adb/magisk/magisk`
   **rc=0**，且 `ls -Z` 立刻显示 `u:object_r:magisk_exec:s0` —— 类型存在。
   原因是我抓的那段可打印串只是**语句解析器的关键字表**（`transfer/lnk_file/open/read/mmap/…`），
   不是策略规则表；规则是编译进二进制的裸 `sepolicy` blob，类型名不以那种形式成串。
   ⇒ **教训：`strings` 上做"某类型不存在"的否定判断不可信**；只有真机的 `chcon`/`ls -Z` 算数。
   （好在结论方向没变——见下条，`runcon` 仍然是对的。）
2. **杀 zygote 不能产生双 `system_server`。**
   本机 zygote 是带 `--start-system-server` 起的（`init.zygote32.rc:1`），新 zygote 会尝试再拉一个。
   判据：`ps -A -o NAME | grep -c '^system_server$'` 必须恒为 **1**。
3. **模块挂载要真的可见**。判据：zygote 重启后在任意新起 app 进程里
   `grep <模块路径> /proc/<pid>/mountinfo` 必须命中。

### 已知风险 / 代价

- `init.zygote32.rc` 的 `onrestart` 只重启 `audioserver/cameraserver/media/media.tuner/netd/wificond`，
  没有 `class_restart`、**不写任何分区** ⇒ 杀 zygote 是软重启，不变砖。但会**杀掉所有 app 进程**，
  包括蓝牙栈 ⇒ 按既定纪律，**之后必须过健康门（蓝牙 `state: ON` / `crashed 0`）**。
- 若第 4 步挂载失败，退化成"只有 root、没有模块"——不是不可恢复，只是白重启一次。
- 我不建议第一次就自动化。**先手工 `setprop ctl.restart zygote`，盯住上面 3 条判据**，确认可逆后再脚本化。

---

## 二、分区写保护（已实现，落在 `work/glstage.sh` §1）

### 为什么不能事后补

`blockdev --setro` 需要 uid 0，而且即便设上了，**payload 的 root 子进程在 enforce 下也 exec 不了 `blockdev`**。
所以它只能做在 **permissive 窗口内**。已经把它挂在唯一的那条窗口路径上：
`restore_selinux_through_root()` 里的 `su -c "…"`（`main.c`，最后一次实现，带 `timeout 45` 兜底，
防止 stage 卡住导致 enforcing 永不恢复）。⇒ **每次成功都自动上锁**。

### 保护集合

对 `/dev/block/by-name/*` 逐个 `--setro`，**排除**：

| 排除项 | 原因 |
|---|---|
| `userdata` | `/data`。注意它**不在 `/proc/mounts` 里**（/data 挂在 `dm-12` 上），所以必须显式排除，靠"跳过已挂载"是漏的 |
| `misc` | init 往这里写 `bootloader_message` 决定重启目标；应急的 `fastboot flashing unlock` 要靠它。**不拆这扇门** |
| `frp` `secdata` `storsec` `ssd` `uefivarstore` `swap` `rawdump` | 运行期由 HAL / keystore / bootloader 写的 |
| `mmcblk0` | 整盘 gendisk |
| 所有**当前被挂载**的分区 | 既保护不了（fs 写路径不查该标志），又可能把活着的 fs 弄出 EROFS |

并且**先做作用域探针**：拿一个无用的 `dip` 试 `--setro`，再读 `userdata` 的 `--getro`。
若它变成 1，说明本内核的 `BLKROSET` 是 **gendisk 作用域**而非分区作用域 ⇒ 立刻放弃整个保护并大声记录
（`/data` 在 dm-12 上，探针期间也不会真损坏任何东西）。

### 诚实的能力边界（四条）

1. **是软闸门**：uid 0 一个 `blockdev --setrw` 就解掉。它防的是**误点击**，不是恶意程序。真正的硬闸门仍然是
   "代码里没有那条写分区的路径"。
2. **只挡直接块设备写**（`blkdev_write_iter` → EPERM）。**已挂载文件系统的写路径不查这个标志**
   ⇒ 对 `/mnt/vendor/persist`（实测挂载选项是 **rw**）**无效**。
   ⇒ `persist` 的保护只能靠删掉代码里的写路径（已完成：`main.c:1553` / `:3835` 的 `restorecon` 列表已去 `/persist`）。
3. **标志是易失的**，重启清零。这**恰是好事**：它**不会阻断任何 bootloader 层应急动作** ——
   重启进 fastboot 后 `fastboot flashing unlock` 照常可写 `devinfo`。代价是每次拿到 root 会话要重新上锁（已自动化）。
4. **不覆盖 dm-N**（`system/vendor/product` 本来就是 `ro` 挂载），**也不覆盖 `super`**：
   dm 直接持有它，写会穿透，而误点安装/卸载 Magisk 根本不会碰 `super`，收不到对应的收益。

### 这一条已经能挡住你担心的场景

Magisk 的 install / uninstall 写的是 `boot` / `init_boot`（本机 ramdisk 在 `init_boot`）。
`glstage.sh` 会显式打印这两块的 `--getro` 并给出判据行：

```
[protect] VERDICT: boot+init_boot are read-only at the block layer -- accidental flash is blocked
```

---

## 三、第一次 stage 实测（2026-10-05 19:51 / 19:53 两个窗口）

`gl209` + 钩子生效，stage 在 permissive 窗口内以 root 跑通（全部证据 `work/bench-2026-10-05_stage1/glstage.log.txt`）。

**① 分区写保护：机制成立，方向有效**

```
[protect] probe ok: BLKROSET is partition-scoped (userdata stayed ro=0)
[protect] 55 partition(s) marked read-only, 0 refused
[protect] VERDICT: boot+init_boot are read-only at the block layer -- accidental flash is blocked
```

⇒ `boot/init_boot` 已锁（其余含 `vbmeta/vbmeta_system/dtbo/recovery`），而**承载 `/data` 的 `userdata` 保持 ro=0**。
作用域探针给出的是"分区作用域"，所以本内核上这条路是通的。

**② 我自己的一个过界 bug（必须记下）**：v1 脚本里"跳过已挂载分区"的判定写成

```sh
MOUNTED=" $(mounted_names) "     # mounted_names 返回【换行】分隔
case "$MOUNTED" in *" $N "*) continue ;; esac   # 模式里有空格，永远匹配不上换行
```

⇒ 跳过头失效，`persist` / `cache` / `metadata`（三者都是**已挂载 rw**）也被设成了 ro。
后果有限（文件系统的写路径不走 `blkdev_write_iter`，所以不查这个标志；且标志重启即清），
但这正是"不许碰 persist"那条纪律要避免的动作。**已改为直接委托工具的窄名单**
（`boot init_boot vbmeta vbmeta_system dtbo recovery`），并在脚本里加 `control(must be 0)` 一行做回归判据。

**③ magiskd 没起来 —— 拿到两条硬事实**

```
[magisk] magiskpolicy --magisk --live rc=0
[magisk] chcon magisk_exec rc=0 -> u:object_r:magisk_exec:s0 /data/adb/magisk/magisk
[magisk] runcon init --daemon rc=0
[magisk] NO magiskd process found
```

事后在设备上核实（关闭窗口后）：`ps -A -o PID,USER,NAME,LABEL | grep -i magisk` **零命中**，
`/proc/net/unix` 里**没有** magisk 相关 socket，非内核线程的 root 进程表里也没有任何被改名的可疑进程。
⇒ magiskd **确实没起来**（不是"起来了但没认出来"）。

**④ 新的、有据可依的假设：缺「magisk tmpfs」**

拆 `magisk` 二进制得到：

```
--daemon                  manually start magisk daemon
Start daemon on magisk tmpfs
.magisk/device/socket
/debug_ramdisk
/debug_ramdisk/.magisk
/cache/magisk.log
```

而设备上：`/debug_ramdisk` **是挂载点（在）**，但 `/debug_ramdisk/.magisk`、`/.magisk`、`/dev/.magisk`
**都不存在**。Magisk 的控制 socket 落在 `$MAGISK_TMPFS/device/socket`，那个 tmpfs 是 `magiskinit`
**在开机时**挂的 —— 而这台机器上 Magisk 从来没被 boot-integrated，所以它**从来没存在过**。
⇒ 一个非常省事的候选解释：`magisk --daemon` 是被"没有 magisk tmpfs / 无处放 socket"卡死的。

**下一发（`gl210`）同时验两条**：先 plain `--daemon`（无 tmpfs，复现基线失败），
再 `mount -t tmpfs` 建出 `/debug_ramdisk/.magisk/device` 后重试，
最后 `runcon u:r:magisk:s0` 版本 —— 并且全程挂 `logcat -s Magisk` 抓 daemon 自己的报错
加上 `/cache/magisk.log`。**一个窗口换三个假设的答案。**

---

## 四、当前在跑

`gl210`（`sha256 2a6dc2c01768243d…`）已推到设备，`hunt.sh` 正在重复点火直到命中。
命中后 `/data/local/tmp/glstage.log` 会有上面全部判据的实测值 + `logcat` 里 Magisk 自己的报错。

