> 历史研究记录（2026-10）。当前状态与构建步骤见根目录 `README.md`。

# 故障诊断：SELinux 策略门控失效（`selinux_state.initialized` bit0 = 0）

设备：TicWatch Pro 5（dace / SW5100），内核 `5.15.144-android13-8-gc8ae98590581-ab151`
时间：2026-10-23，本 boot 起于 **14:49:41**（由 `date` 与 `/proc/uptime` 反算）
状态：**框架已死、无法软重启、SELinux 只认 bootstrap SID**

原始材料（同目录）：
- `evidence.txt` —— 本报告引用的每一条命令与输出
- `logcat-1548.txt` —— 损坏当刻（14:55:51 – 14:56:31）的完整 logcat

---

## 1. 结论（一句话）

内核的 SELinux **策略门控位**（`struct selinux_state` 偏移 `0x2` 的 `initialized`，按 **bit0** 判定）
现在是 **0**。此后：

- 只有 bootstrap SID 还能被转成字符串（pid 2 → `kernel`），**任何策略 SID 一律 `EINVAL`**；
- 因此 `property_service` 对**所有**属性写入统一拒绝 → system_server 的亮度属性写入抛异常 → FATAL → SIGKILL → zygote 按设计退出；
- init 无法把 `init.svc.*` 写回状态机、`sys.powerctl` 写不进去 → **`adb reboot` 变成空操作**；
- 新建 inode **落盘没有 security xattr**（`ls -Z` 显示 `?`），这份污染**重启也不会消失**。

这不是硬件故障，不是 panic，不是文件系统损坏。它是 **W1 那 8 字节 store 的已知副作用**，
而唯一的设计修复（root 侧 `load_policy` 重载）没有跑完。

---

## 1.5 先把一件事说死：**permissive 不是故障**

这一条必须先排除，否则后面全是错的。

**（a）permissive 是受支持的状态。** 大量出厂就 `enforce=0` 的 Android 广告机/投影仪，
常年跑得好好的：属性照写、文件照贴标签、 zygote 照起重启。`enforce=0` 只表示
"`avc_has_perm()` 在拒绝时返回 0 而不是 -EACCES"，**它不参与上下文转换**。

**（b）本机自己的反例就在四小时前。** s6/s7 两发都是在 `enforce=0` 下跑完的，
`s7` 拿到的是：
```
id=[uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0]
```
`u:r:magisk:s0` 是**策略域**。要走到它，内核必须能
`sid → 上下文`、`上下文 → sid`、`security_transition_sid()` 三件事全通。
⇒ 那一发的 `initialized` 是 **1**，而且整发都在 permissive 里。**permissive 没拦任何东西。**

**（c）机制上也对不上。** permissive 下的属性写入是"检查→记 AVC→放行"，
`dmesg` 里就留着这种放行记录（已归档在 `evidence.txt`）：
```
avc: denied { ioctl } for comm="sh" … ssid=1188 tsid=1188 tclass=unix_stream_socket permissive=1
```
注意 `ssid=1188` —— AVC 用**数字 sid** 工作，不需要转换成字符串。
本机坏掉的恰恰是**转换**：`security_sid_to_context(1188)` 直接 `EINVAL`。
于是 `property_service` 第一步 `getpidcon()` 就失败，它不是在"拒绝"，是**问不出调用方是谁**，
只能统一打回。这就是"permissive 放行"和"连问都问不出来"的区别，也是本机与
"出厂即 permissive 的广告机"的唯一区别。

**（d）为什么"这几天只有这一次"。** 不是发生频率，是**第一次没能在它咬人之前重启**。
W1 走 mcast 臂时 `initialized` **每次都被清零**（§4：存下去的是 `target-8`，
其中第 3 个字节恒为 `0xd2`，偶数）。区别只在之后：

- 跑到 root 的发次 ⇒ restore 的 `load_policy` 把它修回来（s6 / s7）；
- 没跑到 root 的发次 ⇒ 我们在几十秒内 `adb reboot`，内存态随重启消失（今天 a49–a57）；
- 本次 ⇒ 没跑到 root，又没来得及重启，26 秒后 system_server 写属性撞上，直接打死。

---

## 2. 判据：为什么确定是 `initialized`，而不是别的

### 2.1 布局来自设备自己的内核二进制（不是猜）

`work/fw/vmlinux.elf` 里 `selinux_state = 0xffffffc00ad240f8`（与 profile 的
`off_selinux_enforcing = 0x02D240F8` 一致）。反汇编三个直接读它的函数：

| 函数 | 指令 | 结论 |
|---|---|---|
| `sel_read_enforce+0x60` | `ldarb w8, [x8]` + `and w3, w8, #1` | `enforcing` @ **0x0** |
| `sel_read_checkreqprot+0x64` | `ldarb w8, [x8, #0x1]` + `and w3, w8, #1` | `checkreqprot` @ **0x1** |
| `security_sid_to_context_core+0x48` | `add x8, x0, #0x2` / `ldarb w8, [x8]` / `tbnz w8, #0x0, …` | **`initialized` @ 0x2，按 bit0 判** |

位 0 为 0 时，控制流落到 `cmp w22, #0x1b` + 一张 28 位的 bootstrap SID 位图 —— 即
"只认建策略之前就存在的初始 SID"，其余全部报错。**这与现场行为逐项吻合**：

### 2.2 现场实测（`evidence.txt`）

```
pid 1  (init)           cat /proc/1/attr/current   → Invalid argument
pid 2  (kthreadd)       cat /proc/2/attr/current   → kernel          ← bootstrap SID，仍可转换
pid 1042(surfaceflinger) cat /proc/1042/…          → Invalid argument
self                    cat /proc/self/attr/current→ Invalid argument
```

这一对 (pid 2 成功 / 其余全部 EINVAL) **排除了"per-task 凭据被写坏"**，
只剩"全局门控位为 0"这一种解释 —— 因为 `selinux_getprocattr()` 对 sid==0 返回 EINVAL 是
per-task 的，而 pid 1 的 sid 从来不为 0。

### 2.3 内核自己说了原因

```
$ adb shell dmesg | grep -c 'called before initial load_policy'
47                                  （上一轮环形缓冲里是 183 条）
[  454.875149] SELinux: security_sid_to_context_core:  called before initial
               load_policy on unknown SID 1188
```

这条串就在 `security_sid_to_context_core` 里，正是 2.1 那个 `tbnz` 的失败分支。

### 2.4 其余 selinuxfs 读数（作为旁证，不作为判据）

```
enforce=0   checkreqprot=0   policyvers=33   mls=0
status 页（od -tx4）：version=1 sequence=0 enforcing=1 checkreqprot=0 policycap[0]=1
```

`status` 页是**开机时生成**的快照（`enforcing=1` 与实时 `enforce=0` 矛盾即为证），
只能当历史，不能当判据；`policyvers` 读的是全局变量，不代表策略仍可用。

---

## 3. 因果链（每一环都有现场证据）

| # | 环节 | 证据 |
|---|---|---|
| 1 | 14:56:01.078 phase **B** 重新点火 W1：`=== W1: SELinux === target=0xffffff8002d240f8 mode=1 leaf=0` | logcat-1548 |
| 2 | 该 store 是 8 字节写，落在 `selinux_state+0`；**字节 2 = `initialized`** | 2.1 反汇编 |
| 3 | 同一次点火里闸门连拒 8 页（`f2 60 28 44 6e 3e 54 f2`，全是偶数），接受的页 byte2 为奇数 | logcat-1548 |
| 4 | 14:56:27.546 起，**0.3 秒内三个互不相关的进程**的属性写入同时失败：<br>`system_server: debug.tracing.screen_brightness`<br>`surfaceflinger: service.sf.present_timestamp / service.bootanim.exit / ctl.start`<br>`init: init.svc.audioserver="stopping"` | logcat-1548 |
| 5 | 14:56:27.547 `FATAL EXCEPTION IN SYSTEM PROCESS: PowerManagerService` → `java.lang.RuntimeException: failed to set system property` | logcat-1548 |
| 6 | 14:56:27.841 `Zygote: Process 1478 exited due to signal 9`；.853 `Exit zygote because system server has terminated`（按设计） | logcat-1548 |
| 7 | init 随后写 `init.svc.zygote="restarting"` **也失败**（同一错误码）⇒ 服务永远停在 `running`，框架不再拉起 | 上一轮 logcat（本 buffer 已回绕） |
| 8 | 现状：`magiskd / system_server / zygote` 进程数 = **0**；`setprop` 任意属性 rc=1；新建 file/dir/symlink 全部 `?` | evidence.txt |

**关键点**：第 4 步"三个互不相关的进程在 0.3 秒内同时失败"是**统一拒绝**的指纹，
只有"调用方上下文解析失败"能解释（`property_service` 用 `getpidcon()` 取调用方域，
而 `getpidcon` 读的正是 `/proc/<pid>/attr/current`）。

---

## 4. 触发点：落地的不是"准备出来的那个值"，而是 `target - 8`

### 4.1 闸门是好的，但它验的对象从来不会落地

`prepare_good_kernel_page()` 的奇偶闸门**确实在工作**，日志里可以逐条配对：

```
14:56:01.080  store bytes: 00 81 3e   → 拒（3e 偶）
14:56:01.080  store bytes: 00 81 73   → prepare_kernel_page ok attempt=6
14:56:01.082  store bytes: 00 c1 9b   → prepare_kernel_page ok attempt=1
14:56:01.084  store bytes: 00 81 54   → 拒（54 偶）
14:56:01.084  store bytes: 00 c1 f2   → 拒（f2 偶）
14:56:01.084  store bytes: 00 41 93   → prepare_kernel_page ok attempt=3
```

**放行的三页 byte2 = 0x73 / 0x9b / 0x93，全是奇数。** 闸门没有任何一次放过偶数页。

问题在另一头：闸门校验的是 `fake_right`（pselect 臂的值 `base+0x100`），
而 **mcast 臂真正落到 `*(target)` 的是节点的 `__rb_parent_color`，也就是 `target - 8`**
（`rb_erase` case 1：`x8 = node->__rb_parent_color`，`str x8,[x11]`，`x11 = target`）。
两者根本不是同一个数 —— 闸门守的是门，store 走的是窗。

### 4.2 用算术就能证明：`target - 8` 的每个字节都命中现场

```
target        = ffffff8002d240f8        （selinux_state 的 direct-map 别名）
stored word   = ffffff8002d240f0        （= target - 8）
bytes         = f0 40 d2 02 80 ff ff ff
```

| 偏移 | 字节 | 字段 | 判据（bit0） | 现场实测 |
|---|---|---|---|---|
| 0 | `f0` | `enforcing` | **0** → permissive | `enforce=0` ✓ |
| 1 | `40` | `checkreqprot` | **0** | `checkreqprot=0` ✓ |
| 2 | `d2` | **`initialized`** | **0** → 策略门控关闭 | 47 条 `called before initial load_policy` ✓ |
| 3..7 | `02 80 ff ff ff` | `policycap[]` | 垃圾 | （restore 注释里"stale policycap"就是在说这个） ✓ |

**三个可读字节，三个全中。这不是巧合能解释的。**

### 4.3 于是结论是确定性的，不是概率

`0xd2` 是**内核自己地址算出来的常数**（`selinux_state - 8` 的第 3 个字节），
**它永远是偶数**。所以：

> **只要 W1 走 mcast 臂，`initialized` 每一次都会被清零 —— 概率 100%，与运气无关。**

之前"`base+0x100` 的 byte2 是随机、靠闸门筛"这套模型，对 pselect 臂成立，
对 mcast 臂**从来就不成立**：闸门筛的那个数不参与这次写。

这也解释了我在 §2 之前那个读不懂的读数：`checkreqprot` 落地后应读 1，实际读 0 ——
因为它压根不是 `base+0x100` 写的，而是 `0x40` 写的。

### 4.4 那为什么 s6/s7 没事、这几天"只有这一次"

因为**修它的步骤确实存在，而且那两次都跑到了**：
`restore_selinux_through_root()` 的脚本第一条 `echo 0 > checkreqprot`、第二条
`load_policy`（打完 policy 第 23 字节的 netlink 标志位再 load），
`security_load_policy()` 成功时才把 `initialized` 置回真。
代码注释里写得很清楚："this reload is also what repairs selinux_state.initialized
(and the stale policycap)"。

于是真实分布是：

| 情形 | 结果 |
|---|---|
| W1 后跑到 root，restore 的 `load_policy` 成功 | 设备被修回，看不出问题（s6 / s7 / 之前多数发次） |
| W1 后没到 root，但我们在几十秒内 `adb reboot` | 内存态随重启消失，看不出问题（今天 a49–a57 那些"死在 W2 准备期"的发次） |
| W1 后没到 root，且在重启前有进程写了属性 | **system_server 被打死 → zygote 退出 → init 写不进状态 → 重启失效**（本次 14:56） |

⇒ "这几天只有这一次"不是发生频率，是**我们第一次没能在它咬人之前重启**。

---

## 5. 为什么不能自愈、为什么连重启都不行

- `initialized` 只能由 `security_load_policy()` 置回真；**没有任何路径会自动复位它**。
- 复位手段 `/sys/fs/selinux/load` 是 0600 root —— 我们此刻**没有 root**（magiskd 随上次重启消失）。
- `adb reboot` 要 adbd 以 shell(2000) 写 `sys.powerctl` → 属性服务 → 调用方上下文解析失败 → 拒绝。
  `setprop` 直接测过：rc=1。**重启请求根本到不了 init**，不是"卡在某一步"。
- `sysrq-trigger` 同样是 root-only 文件。

⇒ 只剩物理长按电源键。**这不是建议，是唯一通路。**

---

## 6. 影响面：会话级 vs 持久级

| 项 | 性质 | 说明 |
|---|---|---|
| `initialized = 0` | **会话级** | 在内存里，重启后 `init` 重新 `load_policy` 即复位 |
| 新 inode 无 security xattr（`?`） | **持久级** | 落在 `/data`，重启后仍是 `u:object_r:unlabeled:s0` |
| 已污染路径 | — | 14:56:01–14:56:31 之间所有新建 inode：`/data/local/tmp/*`、app 的 `files/jailbreak/*`、socket、`$P = /data/local/tmp/.gl_policy_fix` |
| 属性写全废 | 会话级 | 同一根因 |

**为什么持久污染危险**：重建后即使 `initialized` 恢复，那些 inode 仍是 unlabeled；
它们的所有者（同 uid 的 app）可能无法 rename/unlink 自己的文件。修复要 `restorecon -R`，
而那需要 root —— 也就是说**必须在拿到 root 的同一个 boot 里做**。

### 6.1 已实测确认（重启后 16:34）

物理重启后 `initialized` 已复位（`attr=u:r:shell:s0`、`enforce=1`），但污染窗口里造的 inode
**留在原地且连 stat 都不给**：

```
$ adb shell "touch /data/local/tmp/z1"        → touch: '/data/local/tmp/z1': Permission denied
$ adb shell "rm -f  /data/local/tmp/z1"       → rm: /data/local/tmp/z1: Permission denied
$ adb shell "ls -lZ /data/local/tmp/z1"       → ls: Permission denied
$ adb shell "mkdir /data/local/tmp/glw"       → rc=0        ← 新 inode 正常，证明坏的只是那几个旧 inode
```

`z1 / zd / zl` 是 16:00 我在故障态下建的探针，现在**不可读、不可删、不可覆盖**，
连 owner(shell) 自己都不行 —— 因为 enforcing 下 `unlabeled` 没有任何策略授权。
（`/data/local/tmp` 目录本身 `drwxrwx--x shell shell u:object_r:shell_data_file:s0` 是好的。）

⇒ 这三个文件必须在**一次 root 会话**里用 `restorecon -R /data/local/tmp` 修掉；
在此之前，以 `/data/local/tmp` 为 HOME 的 shizuku 域流程会被它们挡住（同名文件不可复用）。

---

## 7. 恢复步骤（按顺序，不可跳）

1. **物理长按电源键 ~10 秒**（软件通路已断，见 §5）。
2. 起来后立刻四条核验（**基线已实测，见下表**，任一不过就不许开火）：
   ```sh
   cat /proc/self/attr/current          # 必须是 u:r:shell:s0，不能是 Invalid argument
   cat /sys/fs/selinux/enforce          # 1
   touch /data/local/tmp/glprobe && ls -Z /data/local/tmp/glprobe   # 必须是 shell_data_file
   setprop debug.glprobe 1 && getprop debug.glprobe                 # 必须 rc=0 且读回 1
   ```
   **实测基线（2026-10-23 16:34，重启后健康态 vs 故障态）**：

   | 探针 | 健康 | 故障 | 可用作判据 |
   |---|---|---|---|
   | `cat /proc/self/attr/current` | `u:r:shell:s0` | `Invalid argument` | **是** |
   | `setprop debug.glprobe 1` | rc=0，读回 1 | rc=1 | **是** |
   | `setprop log.tag.x VERBOSE` | rc=0 | （未测，机制同上） | 可用 |
   | `touch && ls -Z` | `shell_data_file` | `?` | 是，但**会留下一个 inode** |
   | `setprop service.adb.tcp.port 5555` | **rc=1（健康态也失败）** | rc=1 | **否 —— 不能用** |
   | `setprop persist.* / ctl.start` | **rc=1（健康态也失败）** | rc=1 | **否** |

   ⚠️ 我在第一版报告里把 `service.adb.tcp.port` 当判据，是错的：shell 本来就没有这个属性的写权限，
   健康态同样 `rc=1`。**能用的只有 `debug.*` / `log.tag.*`。**
3. 若第 2 步 `?` 仍出现 ⇒ `/data` 里有 unlabeled inode 残留，需要一次 root 会话跑
   `restorecon -R /data/local/tmp /data/user_de/0/io.github.ghostlock.dace`。
4. `rm -f /data/local/tmp/z`，并清理 `.gl_policy_fix*`、`glroot*.info` 等中间产物。

---

## 8. 防复发（三条硬判据，写进流程而不是记忆）

0. **重启后先跑一次基线（健康态），把两条探针的"好"值钉下来**（已实测，见 §7 表）：
   ```
   健康 boot（enforce=1）：
       cat /proc/self/attr/current     → u:r:shell:s0        ← 好
       setprop debug.glprobe 1 ; echo $? → 0，读回 1          ← 好（必须用 debug.*，不是 service.*）
       cat /sys/fs/selinux/enforce     → 1
   只跑 --w1-only，然后立刻重测同样三条：
       cat /proc/self/attr/current     → Invalid argument  ⇒ 门控位已死（§4.2 的 0xd2 是常数）
       setprop debug.glprobe 2 ; echo $? → 1               ⇒ property_service 已废
   ```
   - 两条都坏 ⇒ **本报告成立，且不是运气**：W1 每一次都打死门控位；
   - 两条都好 ⇒ 落地的不是 `target-8`（我的模型错），回 §4 重查。
   注意 `checkreqprot` **不是**判据：`0x40` 的 bit0 与开机默认同为 0，前后都是 0。

2. **把 `/proc/self/attr/current` 当 W1 的见证**（不是 `checkreqprot` —— 见上一条）：
   每次 W1 之后 100 ms 内读一次。**返回 `Invalid argument` ⇒ 门控位已死，立即停手**，
   不要再进 W2。这条判据的好处是：只读、不需要 root、**不创建 inode**（`touch && ls -Z`
   会亲手制造一个永久 unlabeled 的文件）。
2. **同一 boot 内禁止把设备留在 `enforce=0`**：一旦某发结束而 `enforce` 仍为 0，
   立刻 `adb reboot` —— 此时属性写可能还没坏，reboot 仍有效。**已坏就只能长按。**
3. **不许 SIGTERM 驱动进程**（`hot.sh` 同时是 logcat 搬运工和 restore agent 的宿主）。
   今天的 14:51 就是这么把设备留在 permissive 的。
4. **取证要流式**：`dmesg` 环形缓冲只保留几分钟（本次 183 条已被冲成 47 条），
   必须 `adb shell dmesg -w >> pc 文件` 与 logcat 并行，否则故障窗口一过就再也取不到。

---

## 9. 定性：这是结构性缺陷，不是运气

（我先前两次改口都改错了方向，这一节的结论只依赖 §4.2 那张字节表。）

**W1 一落地，`initialized` 就已经是 0 了 —— 每一次，没有例外。** 因为落地的字是
`target - 8`，它的第 3 个字节是内核地址算出来的常数 `0xd2`。闸门拦不住它，因为闸门
校验的是另一个数（`fake_right`）。这不是概率事件，是算术。

那么"系统平时能用"靠的是什么：**靠 restore 的 `load_policy` 把它修回来**，
而那个步骤在整条链的**最后**：W2 → W3 → root channel → 才轮到 restore。

于是设计上的暴露面是：

> **从 W1 落地到 restore 成功，设备处于 `initialized=0` 状态，且这段窗口的长度由攻击链
> 后面所有阶段决定，我们无法控制。**

窗口里的任何一次属性写入都会打死 system_server；任何新建 inode 都会永久 unlabeled；
一旦在窗口内被打断（本次就是），设备进入**不可修复且不可重启**的状态 ——
因为修复需要的 root，正是这一发还没走到的阶段。

正确的修法只有两条，都不是"再调一次参数"：

1. **让 W1 不要打坏 `initialized`**：mcast 臂的落地值由 `target - 8` 决定，所以要么改走
   pselect 臂（`fake_right` 可控），要么把 `selinux_state` 的三字节目标换成一个
   自身地址满足"byte2 为奇数"的写法（例如改用 `selinux_state+3` 之类的落点组合，
   使被覆盖的 8 字节窗口里 `initialized` 落在可控位置）。**这一条需要先在
   `--w1-only` 上验证，不许直接开火。**
2. 做不到 (1)，就在 W1 之后**立刻**用用户态可读的见证（§8.0）判定，若已坏则立刻
   中止并把设备重启（此刻 reboot 还能用），绝不允许带着坏掉的门控位去跑 W2/W3。

---

---

## 10. 修复与验证（2026-10-23 23:15，shizuku 域）

**补丁 0015 —— 把 W1 的目标下移 4 字节。**

mcast 臂的落地字是 `target - 8`，所以只要动 target，就能让 8 字节窗口整体平移：

```
旧：target = selinux_state+0   → 窗口 [0..7]   → f0 40 d2 02 80 ff ff ff
                                                      ^^ initialized = 0xd2（偶）→ 门控关闭
新：target = selinux_state-4   → 窗口 [-4..3]  → ec 40 d2 02 80 ff ff ff
                                                             ^^ offset+2 = 0xff（奇）→ 门控保持
                                                             ^^ offset+0 = 0x80（偶）→ 仍 permissive
```

| 偏移 | 旧值 | 新值 | 含义 |
|---|---|---|---|
| `-4..-1` | （全零 padding） | `ec 40 d2 02` | 已核实为 linker padding：`llvm-nm -n` 在 `0xffffffc00ad23c00..0xffffffc00ad240f8` 之间无符号，vmlinux 镜像里这 4 字节是 `00 00 00 00` |
| `+0` enforcing | `f0` | `80` | bit0=0，permissive 不变 |
| `+1` checkreqprot | `40` | `ff` | restore 第一条本来就会清 0 |
| **`+2` initialized** | **`d2`（偶→关）** | **`ff`（奇→开）** | **修复点** |
| `+3` policycap[0] | `02` | `ff` | 由 restore 的 `load_policy` 复位 |

两种落地模型下都成立：若落地的是准备好的页值 `base+0x100`，其字节 4..7 同样是
`80 ff ff ff`（所有 direct-map 地址都是 `0xffffff80…`），offset+0 与 +2 结果一致。

**验证（hot.sh，ROUTE=shizuku，键 `GHOSTLOCK_CORE=3`，payload gl269）**

```
[*] === W1: SELinux === target=0xffffff8002d240f4 mode=1 leaf=0     ← 移位确实生效
[T+7038ms] Write 1 complete
enforce sample 1/5 … 5/5: permissive
SELinux stayed permissive across 5 samples                            ← W1 的目的仍然达到
```

**判定不用探针，用这次崩溃自己的 dmesg（pstore）**：

```
$ adb shell "cat /sys/fs/pstore/dmesg-ramoops-0 | grep -c 'called before initial load_policy'"
0
$ … | grep -c 'Unable to set property'        → 0
$ … | grep -c 'SELinux'                       → 0
```

⇒ 整段 permissive 窗口里**一条 SID 转换失败都没有、一次属性写失败都没有**，
设备活了 60 秒才因别的原因崩溃。**`initialized` 全程为 1，修复成立。**

（设备侧轮询探针这次不可靠：它 23:12:12 就停止写入，而 fire 在 23:12:41 ——
以后一律用 pstore 那三行 grep 当判据。）

**仍然存在的、与本次修复无关的问题**

```
[414.548371][T13426] Internal error: BRK handler: fffffffff2005512
[414.549197] CPU: 0 PID: 13426 Comm: libghostlock64.
[414.549197] pc : queued_spin_lock_slowpath+0x308/0x3a0
[414.549212] lr : try_to_wake_up+0x404/0x8b4
[414.549224] x27: ffffff8043ebbb30      ← 正是同一发里 mcast walk#2 的 lock
```

这是 W2 的 mcast PI walk 里的自旋锁损坏，与 a49–a57 那批"死在 W2 准备期/walk"同签名。
0015 只改 W1 的落点，且本次全程无任何 SELinux 报错，所以不是它引入的 —— 但它是下一道墙。
**不构成回滚理由**（回滚只会让 `initialized` 重新每次被清零）。
