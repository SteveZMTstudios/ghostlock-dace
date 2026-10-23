# 分支存档：设备进入"无法响应 reboot"之后的诊断分支（2026-10-23 16:10）

本分支的**分叉点**：设备已经进入"系统框架已死、`adb reboot` 是空操作、只剩物理长按"的状态。
从那一刻起本分支只做一件事：**把这个状态诊断清楚**，不碰设备（没有可开火的余地）。
下面的内容是这条分支的全部产出，下一支不需要重做，也不要重吵。

---

## 1. 结论（一句话，可直接引用）

设备不是"被 permissive 弄坏的"，也不是 panic：**内核的 SELinux 策略门控位
`selinux_state.initialized`（偏移 0x2，按 bit0 判）现在是 0**，
所以内核处于"策略从未加载"的语义里：只认 `sid <= SECINITSID_NUM(27)` 的静态表，
其余所有 sid 一律 `EINVAL`。

## 2. 已确立的判据（不要把这几条再推翻一遍）

| 事实 | 证据 | 位置 |
|---|---|---|
| `enforcing` @0x0 | `sel_read_enforce+0x60`: `ldarb w8,[x8]` + `and w3,w8,#1` | `vmlinux.elf` 反汇编 |
| `checkreqprot` @0x1 | `sel_read_checkreqprot+0x64`: `ldarb w8,[x8,#0x1]` | 同上 |
| `initialized` @0x2，**bit0** | `security_sid_to_context_core+0x48`: `add x8,x0,#2` / `ldarb` / `tbnz w8,#0x0` | 同上 |
| 全局门控为 0，不是 per-task | `pid2(kthreadd) → "kernel"` 成功，`pid1/pid1042/self → Invalid argument` | `evidence.txt` |
| 内核自述 | `security_sid_to_context_core: called before initial load_policy on unknown SID 1188` ×47（上一轮缓冲里是 ×183） | `evidence.txt` |
| 后果：属性写全废 | 0.3 秒内 system_server(`debug.tracing.screen_brightness`) / surfaceflinger / init(`init.svc.audioserver`) 同时失败 | `logcat-1548.txt` |
| 后果：框架死 | `FATAL EXCEPTION IN SYSTEM PROCESS: PowerManagerService` → signal 9 → zygote 按设计退出 | 同上 |
| 后果：inode 无标签 | file/dir/symlink 全部 `?`；旧的仍有 `shell_object`/`system_file` 标签 | `evidence.txt` |
| `selinux_state` 地址 | `0xffffffc00ad240f8`（= KIMAGE_TEXT_BASE + 0x02D240F8） | `work/fw/vmlinux.elf` 符号 |

## 3. 已撤回 / 作废的结论（下一支不要再用）

1. **"permissive 导致 system_server 自杀"** —— 错。permissive 是受支持状态；本机 s6/s7
   都在 `enforce=0` 下拿到 `u:r:magisk:s0`（需要 sid↔context + transition 全通）。
   permissive 下 AVC 用**数字 sid**工作（`ssid=1188 … permissive=1`），坏的是**转换**。
2. **"pstore 读不到"** —— 错。`ls /sys/fs/pstore/` 被拒，但
   `cat /sys/fs/pstore/dmesg-ramoops-0` 直接给（291 KB）。**永远用 cat，不要先 ls。**
3. **"0x18 = ENOSPC / 属性区被亮度写塞满"** —— 错。24 不是 ENOSPC(28)；
   且 init 那次是**对已存在属性的更新**，槽位固定。
4. **"payload 的 survivable log 从未生成"** —— 错。路径是
   `/data/user_de/0/<pkg>/files/jailbreak/payload.log`，一直在写，只是会中途停。
5. **"从 W1 到 root 之间设备必然 `initialized=false`"** —— 错。它**偶发**为 0；
   s6/s7 是反例。
6. **"栈帧 0x2580 是原因"** —— 不充分。gl267 帧已回到 0x2580 仍死在 W1 后；
   a55 复跑 gl263 也死。4/4 存活是运气。

## 4. 未闭合的一处 + 关门实验

现场 `checkreqprot = 0`，但 W1 落地的值里字节 1 恒为奇数（日志 `store bytes: 00 41/81/c1 xx`），
落地后本应读 **1**。它读 0 ⇒ 之后被谁清零过（唯一写入路径是 root 的
`echo 0 > /sys/fs/selinux/checkreqprot`，正是 restore 脚本第一条），或落地值不是 child-node 值。

**关门实验（90 秒，健康 boot，不开火也能证伪整份报告）**：
```
健康 boot：setprop service.adb.tcp.port 5555 成功；attr/current=u:r:shell:s0；checkreqprot=0
只跑 --w1-only，然后立刻：
   enforce          应为 0
   setprop service.adb.tcp.port 5556      ← 仍成功 ⇒ permissive 无害，判据成立
   cat /proc/self/attr/current            ← 仍正常 ⇒ 同上
   cat /sys/fs/selinux/checkreqprot       ← 见证字节：变 1 = child-node 值落地
```
若 `setprop` 立刻失败 ⇒ 这台设备上 W1 是**确定性**破坏 `initialized`，闸门从未真正保护，
app 域在修好落地值之前根本不许开火。

## 5. 闸门的真实缺陷（一句话）

`prepare_good_kernel_page()` 的偶数页闸门**工作正常**（日志里连拒 8 页：`f2 60 28 44 6e 3e 54 f2`），
但它验的是**准备出来的页面指针**，而 store 是 `rt_mutex_adjust_prio_chain` 走到的那个节点执行的。
两者不一致时闸门全绿、内存照样是偶数。**缺的是"落地值校验"**：
`checkreqprot`（偏移 1，无 root 可读）就是那个见证字节。

## 6. 设备当前状态与唯一通路

```
magiskd / system_server / zygote = 0 个
setprop 任意属性                  = rc 1
sys.powerctl                      = 写不进（不是权限：属性服务统一打回）
adb reboot                        = 空操作
pstore / dmesg                    = 可读，但 dmesg 环形缓冲只留几分钟（183 条已被冲成 47 条）
```
⇒ **只能物理长按电源键**。起来后按报告 §7 的四条核验，再按 §8.0 做 90 秒实验。

## 7. 本分支的产物清单

```
work/diag-2026-10-23/DIAGNOSIS.md     诊断报告（含 §1.5 permissive 三条反驳、§8.0 实验）
work/diag-2026-10-23/evidence.txt     现场命令与输出（37 行，逐条可复现）
work/diag-2026-10-23/logcat-1548.txt  损坏当刻 14:55:51–14:56:31 的完整 logcat
work/devdump/                         故障态全量导出（logcat/props/ps/pstore + bugreport 尝试）
work/pstore-2026-10-23/               s6 拿到的上一轮 pstore（含 sysrq: Kill All Tasks）
work/libc32.so / init32               从设备拉下来的属性链路二进制
work/fw/vmlinux.elf                   selinux_state 布局的唯一权威来源
```

## 8. 下一支建议的起点（按顺序，别跳）

1. 物理长按 → 起来后四条核验（attr/current / enforce / touch+ls -Z / setprop）。
2. §8.0 的 90 秒实验 —— 它同时关掉 §4 的未闭合点，并决定"W1 是否确定性破坏"。
3. 若确认偶发：给 W1 加落地值校验（`checkreqprot` 读一眼，0 就停手），再谈 W2/W3。
4. 若确认确定性：先修落地值（或放弃 mcast 的 W1 形状），再开火。
5. 取证纪律：`adb logcat -v time > PC` **与** `adb shell dmesg -w >> PC` 必须并行流式；
   环形缓冲按分钟回绕，事后 `logcat -d` / `dmesg` 基本取不到故障窗口。
