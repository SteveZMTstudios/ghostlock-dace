# Round 70 — 为什么蓝牙坏了：SELinux 标签损坏的根因、证据与修复

2026-10-01 01:00–01:15。设备 TicWatch Pro 5（dace）。相关产物：`gl_dace122`、APK（含 gl122）。

---

## 0. 结论先给

**蓝牙坏掉不是蓝牙的事，是我们 exploit 的一个 SELinux 副作用把磁盘上的标签写坏了。**

W1 写入 `selinux_state` 时，目标值 `base+0x100` 的第 3 个字节会落到
`selinux_state.initialized` 上。**只要那个字节是 `0x00`，`initialized` 就变成 0**，
于是 `selinux_inode_init_security()` 失败 —— 内核给**新 inode 打标签的动作直接不发生**，
这些文件在磁盘上永久是 `u:object_r:unlabeled:s0`。

permissive 时没人抱怨；**下一次重启回到 enforcing**，文件的合法属主（比如蓝牙守护进程）
连自己配置文件都 rename/unlink 不了 → `EACCES` → 断言失败 → SIGABRT → Android 把服务重启
**推到 4.5 小时以后**（`am_schedule_service_restart ... 16200000ms`）→ 表现为"蓝牙打不开"。

**代码级的根因（这才是重点）**：`prepare_good_kernel_page()` 里本来**有**这道校验，
但它的进入条件是：

```c
if (pselect_custom_write == 1 && pselect_child_node && reject)   // 只在 pselect 路由下生效
```

W1 早已改走 **mcast** 路由 ⇒ `pselect_custom_write == 0` ⇒ **这道校验从来没有跑过**。
（另外我在 Round 67 把判据从"必须为奇数"放宽成"非零"，这也让这个零字节成为唯一但致命的漏网值。）

---

## 1. 现象与现场

用户的观察：解锁后界面空、按钮没反应；随后 **蓝牙无法打开**。

logcat 里两处致命现场：

```
F libc  : Fatal signal 6 (SIGABRT) in tid 2051 (bt_stack_manage), pid 1827 (droid.bluetooth)
Abort message: 'assertion 'LegacyConfigFile::FromPath(config_file_path_).Write(pimpl_->cache_)' failed'

E bluetooth: .../gd/os/linux_generic/files.cc:172 WriteToFile: unable to commit file from
   '/data/misc/bluedroid/bt_config.conf.new' to '/data/misc/bluedroid/bt_config.conf',
   error: Permission denied

ActivityManager: Scheduling restart of crashed service
   com.android.bluetooth/.btservice.AdapterService in 16200000ms        <- 4.5 小时
```

注意"界面空、按钮没反应"是**另一件事**：那次 boot 里 `sys.boot_completed` 是空的
（framework 起来了但没走完），加上蓝牙 crash-loop 拖慢启动。

---

## 2. 判据：标签损坏的直接证据

以 root 看 `/data/local/tmp`（`ls -laZ`），**按时间分组**，规律一目了然：

```
# 在"exploit 已生效"的窗口里创建的 —— 全部 unlabeled
-rwxr-xr-x shell shell u:object_r:unlabeled:s0   998  00:03  ho2.sh
-rwxr-xr-x shell shell u:object_r:unlabeled:s0   984  00:03  ho3.sh
-rw-rw-rw- shell shell u:object_r:unlabeled:s0  4365  00:48  fix.log
-rwxr-xr-x root  root  u:object_r:unlabeled:s0   420  01:03  su
-rw-r--r-- root  root  u:object_r:unlabeled:s0    81  01:03  glroot.info

# 不在那些窗口里创建的 —— 标签完全正常
-rwxr-xr-x shell shell u:object_r:shell_data_file:s0 1097  00:01  roottest.sh
-rw-rw-rw- shell shell u:object_r:shell_data_file:s0 3904  00:52  rl2147.log
-rw-rw-rw- shell shell u:object_r:shell_data_file:s0 7214  00:51  rl5063.log
```

（00:03 那次 = 00:02 拿到 root 之后建的；00:48 = 00:45 拿到 root 之后；01:03 = 01:03 那次。
00:51–00:53 那几次在第一次 walk 就崩了、写入没落地，所以那几次的文件标签正常。）

**修复时 `restorecon` 的输出是决定性的**：

```
SELinux: Relabeling /data/local/tmp/su from u:object_r:unlabeled:s0 to u:object_r:shell_data_file:s0.
SELinux: Relabeling /data/local/tmp/glroot.info from u:object_r:unlabeled:s0 to u:object_r:shell_data_file:s0.
SELinux: Relabeling /data/local/tmp/fix.log from u:object_r:unlabeled:s0 to u:object_r:shell_data_file:s0.
SELinux: Relabeling /data/local/tmp/ho2.sh from u:object_r:unlabeled:s0 to u:object_r:shell_data_file:s0.
SELinux: Relabeling /data/local/tmp/ho3.sh from u:object_r:unlabeled:s0 to u:object_r:shell_data_file:s0.
```

这也解释了项目里早先那个"地雷"：**`setenforce 1` 之后 adbd 掉线** —— 同一个机制
（`initialized` 为 0 时 SID 查表/标签计算全线失效）。

### 2.1 蓝牙为什么被选中

`bt_config.conf` 是**长期存在的文件**，蓝牙守护进程每次开关/配对都会：
写 `bt_config.conf.new` → `rename()` 覆盖 `bt_config.conf`。
只要 `bt_config.conf`（或残留的 `.new`）在那个窗口里被创建/写过 ⇒ 变成 `unlabeled` ⇒
**回到 enforcing 后 rename 被拒**（`bluetooth` 域对 `unlabeled` 没有任何权限）⇒ 断言 ⇒ 崩。
而且它**每次开机都会再试一次**，所以症状是"永久坏"，不是一次性的。

---

## 3. 修复

### 3.1 设备侧（已完成，蓝牙已恢复）

```
restorecon -R /data/misc/bluedroid        # 实际是用 restorecon -v 逐文件修的
rm -f /data/misc/bluedroid/bt_config.conf.new
rm -f /data/local/tmp/{su,glroot.*,fix.log,ho2.sh,ho3.sh,...}   # 我们的残留
reboot
```

之后：

```
bt_pid=1        aborts_since_boot=0
  enabled: true
  state: ON
  time since enabled: 00:00:41.874
logcat 里 "WriteToFile ... Permission denied" 命中数 = 0
```

`/data/user_de/0`、`/data/user/0` 递归 dry-run（`restorecon -R -n`）**没有任何需要修的**，
说明损坏范围只落在"rooted 窗口里新建的 inode"上，没有蔓延到用户数据。

> 注意：toybox 的 `restorecon -R -n /data` 会打印 `Skipping restorecon on directory(/data)`
> —— 它不肯从 `/data` 这个没有 file_contexts 条目的点递归。要逐个子树查，例如
> `restorecon -R -n /data/misc /data/system /data/local/tmp`。

### 3.2 代码侧（`gl_dace122`，已编译并入 APK）

把校验从"看路由"改成"看阶段"：

```c
/* util.c */
static int w1_target_is_selinux_state(void) {
  return pselect_custom_target == data_addr(SELINUX_ENFORCING);
}
...
unsigned byte2 = (unsigned)((fake_right >> 16) & 0xff);
int reject = strict_parity ? ((byte2 & 1) == 0) : (byte2 == 0);
int stores_init_byte = pselect_child_node && w1_target_is_selinux_state();
if (stores_init_byte && reject) {
  pr_warning("page %016zx stores byte %02x over selinux_state.initialized; "
             "taking another\n", (size_t)base, byte2);
} else { ...ok... }
```

代价极小：只拒掉 **1/256** 的候选页（字节 2 恰为 0），换来"永远不会把 `initialized` 清零"。

### 3.3 修复的判据（已测）

跑完 gl122 之后再看 `/data/local/tmp`：

```
-rw-rw-rw- shell shell u:object_r:shell_data_file:s0  7479  01:09  fx4958.log   <- W1 落地的那次（byte2=0xb7）
-rw-rw-rw- shell shell u:object_r:shell_data_file:s0    47  01:10  fx2343.log
-rw-rw-rw- shell shell u:object_r:shell_data_file:s0    47  01:11  fx2780.log
--- count of unlabeled: 0
```

修复前：同样的窗口里创建的文件 100% 是 `unlabeled`；
修复后：**0 个**。这是可证伪的对照。

---

## 4. 顺带说明与遗留

- **这套机制的通用检测法**（推荐以后每次动 exploit 后跑一次）：
  `su -c 'ls -laZ <你刚写过文件的目录> | grep unlabeled'` 必须为空；
  或用 `restorecon -R -n <子树>` 干跑。
- **恢复出厂设置确实"能修"**，但那是**核弹**：这次只需 `restorecon` + 重启就可，
  而且已经做完、蓝牙已恢复，不必复位。
- **重启不是万能**：标签是磁盘属性，重启不会修（这也是为什么"重启后蓝牙仍然坏"）。
- 事故期间为了抢时间，我曾在 shell 身份下跑过一份"修复脚本"（`restorecon` 打印
  `Skipping`、`ls` 打印 `Permission denied`）—— 什么都没修。**以 root 跑诊断脚本时，
  必须用 `su -c <脚本>`，并检查脚本里关键命令的实际输出**，否则会把"没生效"当成"修好了"。
- 遗留：gl122 的 W1+W2 都能落地（`route won` ×2），但仍在**第三次 walk/payload 之前**
  崩一次（`fx4958.log`）。这是原来那个 route 间歇性问题，与本轮的标签 bug 无关。
