# Round 69 — App 域 seccomp 阻塞修好、su 交接给 MagiskSU、UI 重做（2026-09-30 23:29–23:55）

设备：TicWatch Pro 5（dace，5.15.144-android13-8-gc8ae98590581-ab151，S/N `C101X36101815`）。
bootloader 锁定、systemless / partitionless。产物：`gl_dace118`、`wear/`（新 UI）、APK。

---

## 1. App 域（untrusted_app）阻塞的真正根因，链条闭合

上一轮定位到"`setresgid` 被 app 的 seccomp 过滤器 trap"，这一轮把**谁在调它**找到了：

```c
/* main.c */
static void child_exit_on_alarm(int sig) {          /* 受害子进程的 1 秒 tick */
  if (gl_is_privileged()) child_root_payload();     /* W2 成功后就进这里 */
  ...
}
```

W2 把 cred 换成功后，子进程的下一次 1 秒 tick 立刻进入 `child_root_payload()`，
而它的凭证归一化（Round 67b 为修 `su` 加的）第一句就是 `setresgid(0,0,0)` ——
**被过滤器 trap ⇒ 子进程被杀**。父进程只看到：

```
[-] ORACLE child exit: exited=0 code=-1 signalled=1 sig=31
[-] W2 failed after 15 rounds
```

这两行**看起来像"W2 写失败"，其实是"W2 写成功了、root 进程自杀"**。
（shell 域永远看不到：`no app seccomp filter (adb/shell flow); skipping W3`。）

### 修法（`gl_dace118`）

SIGSYS 容忍 handler **提前安装**，三处：
`run_exploit()` 开头（之后所有 `fork()` 都继承）、`child_main()` 开头、
payload 归一化前。handler 打印 `siginfo.si_syscall` 后**正常返回**，内核会跳过该 syscall。

### 判据（已观察到改善）

App 域 BFU 的日志从"W2 `sig=31` 立刻失败"变成继续往下走：

```
[+]   [ckpt] enforce=0 -- write LANDED before the join
[*] mcast route won seq=1                                  <- W1 落地
[-] W2 mode=2 (1 = value is our page, 2 = value is live init_cred)
[*] W2 owners: 7 fresh tasks from the pool                 <- owner 池工作正常
[*] prepare_kernel_page ok attempt=1 +3312ms
[*] payload waiter@… target=…                              <- 进入 W2 的 route
```

不再出现 `sig=31`。

---

## 2. 把 root 交给 MagiskSU（用户要求）

两处发布点现在共用一份 shim 模板 `GL_SU_SHIM_BODY`，**root manager 优先**：

```sh
#!/system/bin/sh
# installed by ghostlock -- root via the glroot.sock listener
# A real root manager wins when present (MagiskSU / KernelSU).
for c in /debug_ramdisk/su /data/adb/magisk/su /data/adb/ksu/bin/su \
         /sbin/su /system/bin/su; do
  if [ -x "$c" ]; then exec "$c" "$@"; fi
done
if [ -x /data/adb/magisk/magisk ]; then
  exec /data/adb/magisk/magisk su "$@"
fi
exec /data/local/tmp/gl --connect "$@"
```

顺序是有意的：manager 专属路径在前，`/sbin/su`、`/system/bin/su` 在最后 ——
stock 机器上这两个要么不存在、要么不是 root su，选错会静默把用户的 `su` 弄坏。
我们的监听器降级成"这台机器什么都没有"时的兜底。

### 已验（主机侧，跑的就是生成物本身）

把绝对路径改写到沙箱后运行同一份生成物：

```
$ sh -n su_shim_gen                                   → OK: syntax valid
$ sh ho/shim -c 'id -u'        （无 manager）
  FALLBACK-WINS --connect -c id -u                    → 落到兜底，参数正确透传
$ (放入 ho/magisk/su 模拟 MagiskSU)
$ sh ho/shim -c 'id -u'
  MAGISK_SU-WINS args=-c id -u                        → manager 接管，参数正确透传
```

设备侧未验：需要 rooted 设备，而本轮的取 root 尝试都赶上 route 的间歇性 panic
（见 §4）。设备上 `/data/adb` 是 700 root、Magisk 未安装（`/data/local/tmp` 里只有
KernelSU 的 apk），所以交接分支当前会走 fallback。

---

## 3. UI 重做（可滚动 + 按钮整行）

用户要求：内容不够高要能滚动（显示更多信息，不局限一屏），按钮变大（扩展到行）。

- 整页 = **单个 `LazyColumn`**：`status` → 全部日志行 → **三个整行宽按钮**。
  日志不再受屏高限制，表冠直接滚。
- `verticalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterVertically)`：
  内容短时垂直居中 —— 圆屏的可视弦在**中部最宽**，按钮贴顶会被表圈切掉两端
  （见 ui_v4.png 的 `spray (reclaim only)`，实测被切）。
- 新行到达时 `animateScrollToItem(buttonsIndex)`：把"日志尾部 + 按钮"一起钉进视野，
  **自动跟随**与"按钮够得着"不再互斥（往上滚会停在用户放的位置，直到下一行到达）。
- 按钮自绘（`Box` + `clickable` + `RoundedCornerShape(50)` + `colorScheme.primary`），
  高度自定 40dp、`labelLarge`、禁用时 `alpha 0.4`。不用 `CompactButton`：
  圆屏上占满整条弦的行比三分之一宽的小块好按得多，而且不受库 API 变动影响。
- 截图：**ui_v5.png**（`spray (reclaim)` / `W1 (selinux)` / `FULL (get root)`，无裁切）。

---

## 4. 只保留一个 App

```
$ pm list packages | grep -iE 'glwear|ghostlock'
  package:com.stevezmt.glwear
  package:io.github.ghostlock.dace        <- 上游官方 App（2026-09-29 装的）
$ pm uninstall io.github.ghostlock.dace   → Success
$ pm list packages | grep -iE 'glwear|ghostlock'
  package:com.stevezmt.glwear             <- 只剩这一个
```

---

## 5. 本轮实测账本（gl118）

| 场景 | 结果 |
|---|---|
| App 域 BFU `full` | W1 `route won`；W2 `owners: 7 fresh tasks from the pool`、prepare `attempt=1`；**不再 sig=31**；随后 W2 的 route panic |
| App 域 AFU `full` | 卡在 kernelsnitch 的 spray（`early collision screen 10/3 at 37%`）——AFU 内存压力大（MemFree 40 MB 级、zram 300 MB+），app 域比 shell 域慢几个量级 |
| shell 域 BFU（`v18c.log`，116 行） | W1：reclaim `queued_frag_pages=1248`、prepare `attempt=1`、`route won seq=1`；W2：同上、`route won seq=1`、`mcast route done=1 success=1`、`owner holding f_pi_target` —— 然后在第三次 walk / payload 前 panic（bootid 变了、无 `su`） |
| shell 域 AFU | 上一轮已验过 ROOT（gl114），本轮一次 attempt 在 W1 route 处 panic（间歇） |
| su shim 交接 | 主机侧通过（§2） |

**结论：App 路径应当在 BFU 跑**（AFU 下 app 域会被内存压力拖死）；
AFU 仍然推荐 shell 域。route 的间歇性 panic 仍在（单次链约 1/3–1/2 会崩），
`bfu_hunt.sh` 的自动重试仍是拿 root 的可靠方式。

---

## 6. 下一步

1. 用 `bfu_hunt.sh`（gl118）跑到 ROOT，然后在设备上做 **su 交接的真机验证**：
   `mkdir -p /data/adb/magisk` + 放一个 marker `su`，确认 `su -c ...` 被它接管；
   删掉后确认回落。
2. App 域最后一步的 panic：日志停在 `owner holding f_pi_target, chained on…`，
   即 **W2 route 已 win、payload 之前**。下一步用 pstore（root 后）拿现场，
   判断是第三次 walk 还是 payload 的 `setsid`/凭证归一化阶段。
3. AFU + app 域的内存问题：kernelsnitch 的 spray 在 40 MB MemFree 下几乎跑不动，
   可考虑 app 域先用 `am kill-all` 或降低 `pre/post/spray` 的 manifest 数量。

---

## 7. 尾声：设备上真的验到了（00:02–00:05）

`bfu_hunt.sh` 这一轮没能把 root 带到手（自身两个 bug，见 §8），改成手动一次就成：

```
$ /data/local/tmp/roottest.sh
probe=[ROOT-OK]
--- 1) on-device root through the published door ---
uid=0(root) gid=0(root) groups=0(root) context=kernel
Permissive
0
```

### 7.1 MagiskSU 交接 —— 设备侧已证

把一个 MagiskSU 形状的 marker 放到 `/data/adb/magisk/su`，并**临时**把 `/data/adb`
从 0700 开到 0755（因为 0700 时非 root 调用者根本看不见这个路径）：

```
--- baseline: ours ---                  OUR-LISTENER uid=0
--- marker in place, /data/adb opened ---
--- su must now be served by the marker ---
MAGISKSU-TOOK-OVER uid=2000 args=-c true          <- 交接成立，$@ 正确透传
```

随后**从监听器直接**（绕开 shim，因为此时 shim 已经交给 marker 了）清理：

```
$ /data/local/tmp/gl118 --connect -c 'rm -f /data/adb/magisk/su; rm -rf /data/adb/magisk; \
      chmod 700 /data/adb; ls -ld /data/adb'
drwx------ 2 root root 3452 /data/adb              <- 已恢复 0700
$ /data/local/tmp/su -c 'echo FALLBACK uid=$(id -u)'
FALLBACK uid=0                                     <- 回落正常
```

### 7.2 一个必须记住的路径可达性事实

对**非 root 调用者**（uid 2000 的 shell / 普通 App）：

| 路径 | 权限 | 能被非 root 调用者看见？ |
|---|---|---|
| `/debug_ramdisk` | `drwxr-xr-x root root` | ✔（Magisk 24+ 的 `su` 就挂在这里） |
| `/system/bin` | `drwxr-x--x root shell` | ✔（Magisk 把 `su` 挂进来时） |
| `/sbin` | 不存在 | — |
| `/data/adb` | `drwx------ root root` | ✘ |
| `/data/adb/magisk/su` | 0755 但父目录 0700 | ✘（除非调用者是 root） |

⇒ shim 里 `/data/adb/*` 那几项只对 **root 调用者**有意义；真正让"MagiskSU 接管"生效的是
`/debug_ramdisk/su` 与 `/system/bin/su` —— 而 Magisk 自己会把它们挂好。
所以列表顺序（manager 专属在前、`/sbin`+`/system/bin` 在后）是对的，无需调整。

---

## 8. 本轮发现的两个脚架 bug（`bfu_hunt.sh`）

1. **`HUNT: unbound variable`**：`HUNT` 只在 `check_root()` 里赋值，设备在第一次检查前就
   消失（panic）时，`set -u` 直接把整个重试循环打断 —— 也就是**最需要重试的那种情况
   反而退出**。已修（初始化 + `${HUNT:-}`）。
2. **启动等待卡死**：修完之后它进了 `round 1/6 State: BOOTING` →
   `=== device not booted yet; waiting`，而设备当时已经是 `State: RUNNING_LOCKED`，
   十分钟没继续。**这个还没修**，症状明确（等 `sys.boot_completed` 的分支在设备已经
   起来后仍然不满足），下次要用它之前先看这段。
   在这一轮里手动跑（`roottest.sh`）一次就拿到 root，所以手动路径是可靠的。


---

## 9. 追加（00:28–00:48）：`su -i` 没有 tty —— 就是那两行 toybox 警告的来历

你把 `su -i` 的输出贴过来时，那两行不是"缺指示器"，是**监听器给了一个没有 tty 的 shell**：
它把 socket 直接 dup2 到 0/1/2 然后 exec `sh`；`-i`（或任何交互式用法）在这种情况下
toybox 会去找 `/dev/tty`、失败、打两行警告，然后**没有提示符、没有 job control**。

### 9.1 修法（`gl_dace119` 服务端 + `gl_dace120` 客户端）

监听器现在按**握手字节**分流（客户端在连接后先发 1 个字节）：

| 字节 | 模式 | 谁用 | 行为 |
|---|---|---|---|
| `E` | exec | `su -c '...'`、所有内部调用 | 保持原样：plain `sh` 直接挂在 socket 上（**不能**用 pty，否则命令会被回显、污染可解析的输出） |
| `I` | interact | `su`、`su -i` | `posix_openpt()` + `grantpt/unlockpt/ptsname` → fork 出 `sh -i` 挂在 slave 上（`setsid()` + `TIOCSCTTY`，所以 job control 成立），父进程做 socket ⇄ master 中继 |

客户端：没给 `-c` 就走 `I`，并且**如果自己的 stdin 是 tty 就切 raw 模式**（关掉本地 echo 与
行缓冲，远端 pty 才是唯一的终端；退出时恢复），再打一行
`--- ghostlock root shell (pty) ---`。

### 9.2 过程中踩到的一个真 bug（`gl_dace121`）

第一版中继写成"任一侧读到 EOF 就退出"，于是：

```
printf 'id -u\nexit\n' | su -i     -> 什么都没有
```

原因：管道喂完命令立刻 EOF，客户端 `shutdown(SHUT_WR)`，中继把这个**当作挂断**、
关掉 master、给 `sh` 一个 SIGHUP —— 在它打印任何东西之前。
修：中继只在**shell 退出**时结束；调用方不再说话只是停止从 socket 读（`sock_open=0`），
继续把 master 的输出送回 socket。

### 9.3 设备上实测（详见 `su-pty-shell.txt`）

```
su -c 'id -u; getenforce'        -> 0 / Permissive            （exec 模式，无回显）
printf 'id -u\nexit\n' | su -i  -> 提示符 dace:... #，0，无警告   （PASS/PASS）
printf 'tty\nexit\n'   | su -i  -> /dev/pts/0                （远端确实是 pty）
printf '...' | su            -> BARE-SU-OK uid=0             （裸 su 也是交互式）
printf 'sleep 2 &\njobs\nexit\n' | su -i -> [1] + Running    （job control 成立）
```
