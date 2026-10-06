# Round 97 — 为什么这次 AVC 洪水没炸掉 system_server？

用户提问（2026-10-03 03:0x）：这次没有炸掉 system_server，你的洪水似乎没冲烂它，那之前是怎么回事？

**结论先行（并且其中一条是自我更正）**：

> 本次没炸，**不是因为"洪水无害"**，而是因为**我们这次没有待在那个致命状态里**。
> 而"之前那个致命状态 = AVC 风暴"这个说法，**至今未被证明**，且我当初拿来做证据的
> dropbox 指纹**是错的**（见 §3）。真正变化的变量是「在 permissive 里停留多久」与
> 「`checkreqprot≠0` 一直没修」，这两个都还没做对照实验。

---

## 1. 本次实测：4,400+ 条 AVC、持续 ~25 分钟 —— system_server 活着

| 项 | 值 |
|---|---|
| 洪水来源 | PID 22283 `ghostleaf_01234`（**kernel 域**、root），文件通道轮询 `open("/data/local/tmp/.glreq")` |
| 内容 | `avc: denied { search } for name="tmp" ... scontext=u:r:kernel:s0 tclass=dir permissive=0` |
| 速率 | ~10–20/s（两次采样：10/s；PID 存在期间累计 4,452 条） |
| 时长 | ≥25 分钟（boot_id 59088172，uptime 2,773 s） |
| 当时状态 | **enforce=1 / checkreqprot=0** |
| 本 boot 内核侧计数 | `called before initial load_policy` = **0**；`rate limit exceeded` = **0**；kernel buffer 里 `avc: denied` = **0** |
| system_server / zygote | **1,466 / 815 —— 全程存活** |

**→ AVC 的“条数/速率”本身不足以杀死 system_server。** 这条是干净的实测。

（附带一个我自己的错：`kill -9 22283` 无效 —— shell 无权 signal root 进程，我当时的
“已停”判断是错的，洪水又跑了十几分钟。清场只能重启。）

---

## 2. 唯一稳定的相关量：W1 写入的 **byte2 奇偶**（= `selinux_state.initialized`）

`store bytes:` 那行会打印多次，**W1 是第一次**（我先前误取了 `tail -1`，那是第二发 real_cred 的值）。

| run | W1 写入 `enforce/checkreqprot/initialized` | byte2 | initialized | 后续 |
|---|---|---|---|---|
| **fire4**（10-02 首次全链成功） | `00 41 **bc**` | 偶 | **false** | 设备留在 permissive（当时还没有内建恢复）→ system_server + zygote 死 → 硬重启 |
| **fire8**（10-02 第二次全链成功） | `00 c1 **10**` | 偶 | **false** | 同上（第三次事故） |
| fire7 | `00 81 **4e**` | 偶 | **false** | —（该轮 panic） |
| fire3 | `00 41 76` | 偶 | false | — |
| fire20（10-03 修蓝牙那次） | `00 41 **21**` | 奇 | true | permissive 窗口里开了蓝牙，system_server 存活 |
| fire17 / fire5 / fire_surplus / gl160 | `00 01 e9` / `5f` / `2f` / `00 81 99` | 奇 | true | 存活 |

**两件事同时变化**（这是为什么还不能定案）：
1. `initialized` 的真假（偶=假）—— 已知会让内核进"未初始化"分支。
2. **在 permissive 里停留的时间**：fire4/fire8 时**工具还没有内建恢复**（`gl149` 才加），
   设备在 permissive 里待了**分钟级**；而 gl162/gl164/gl165 都在拿到 root 后**几秒内**
   就跑完 `SELinux restored through root (enforce=1 checkreqprot=0)`。

**→ 诚实的说法**：「permissive 停留时长」与「byte2 奇偶」在这一批数据里**完全共线**，
现有样本无法区分。二者都必须做单变量实验。

---

## 3. ★ 自我更正：我 10-01 用的那条 dropbox 指纹是错的

我 10-01 写下「dropbox 里 AlarmManager + 5×SystemServiceRegistry + system_app_wtf 这一簇
= system_server 重启指纹」。今天查实：

```
2026-10-03 02:11:37..40  system_server_wtf ×5 + SYSTEM_TOMBSTONE ×3   ← boot 于 ~02:11
2026-10-03 02:14:03..05  system_server_wtf ×5 + SYSTEM_TOMBSTONE ×3   ← boot 于 ~02:13
2026-10-03 03:01:47..49  system_server_wtf ×5 + SYSTEM_TOMBSTONE ×3   ← boot 于 ~03:00
```

**这一簇每次开机都出现**，而且内容就是 BFU 的正常噪声：

```
android.util.Log$TerribleFailure: SysUI package not found!
    at com.android.server.alarm.AlarmManagerService.onStart(AlarmManagerService.java:1935)
    at com.android.server.SystemServer.startOtherServices(SystemServer.java:1561)
...
android.util.Log$TerribleFailure: No service published for: appwidget
    at android.app.SystemServiceRegistry.onServiceNotFound(SystemServiceRegistry.java:1992)
```

`SysUI package not found!` 是因为**未解锁时 `com.android.systemui` 属于 CE 应用、拿不到**；
`appwidget` 同理。所以它只证明「system_server 刚跑过 `startOtherServices()`」，
**不能区分「正常开机」与「重启」**。我 10-01 把「簇的时刻落在我的操作窗口里」当作
「我们把它弄死了」的证据 —— **这条不成立**（当时也确实不会去数"这段时间有没有开机"）。

同理，`dumpsys dropbox` 里唯一保留的 `SYSTEM_AUDIT` 条目（10-03 00:17，`isPrevious: true`）
内容是**一次普通开机的审计日志**（init lockdown debugfs、ssr_setup、bootstat、atrace、
storaged 各一两条），**没有 `rate limit exceeded`、没有 unknown SID 风暴**。

以及归档里那份"坏状态" pstore（`work/pstore/ram0.txt`，09-30，`initialized=false`）：
`called before initial load_policy` 只有 **24** 条、`rate limit exceeded` **0** 条、
`avc: denied` 41 条。**也不支持"内核消息风暴"这个描述。**

**⇒ 「permissive → AVC 风暴 → system_server 被 watchdog 打死」这条链，至今没有直接证据；
它当初的支撑之一（dropbox 簇）今天是错的。**

---

## 4. 那么之前到底怎么死的？—— 现在能站得住的只有这些

**确定的事实**：
- 那些事件里 `pidof system_server` 空、`pidof zygote` 空、`dumpsys` 无输出、`adb reboot` 假成功。
  **注意 `init` 当时还在**（`init=1 139`），而 `adb reboot` 是走 `init` 的 property 触发的 ——
  **它假成功，说明卡住的第一现场可能是 `init` 本身，system_server/zygote 是"没被拉起来"而不是"被杀死"。**
  这条我以前没分开看。
- 共现条件：**长时间 permissive** + `checkreqprot≠0`（**每一次运行都成立，从未修过**）
  + `policycap` 被写坏（需要 policy reload 才修）。

**候选机制（都还没验）**：
1. **`init` 阻塞在某个 syscall**（`audit_log_start()` 的 `wait_for_auditd()` 会睡最长 60 s；
   init 也写日志/做文件操作）→ 不能 respawn → 表象就是 UI 消失 + 假 reboot。
   **可测**：读 `/proc/1/wchan`、`/proc/1/stack`、`/proc/1/status` 的 `State`。
2. **`checkreqprot=1` 的系统级语义改变**：内核按「请求的 prot」而非「实际 prot」判权，
   `mmap/mprotect` 的判定对所有进程都变了；permissive 下都是"记录"，但**记录量随
   全系统 mmap/mprotect 速率走**（Android 每秒上万次）——这才是唯一能"随系统活动放大"的量。
   **可测**：同样 permissive 静置，臂 A 保留 `checkreqprot=0xc1`、臂 B 立刻写 0，比较 AVC 速率。
3. **不是日志，而是 exploit 自己留下的内核损伤**（悬空的 `rt_mutex_waiter`、mm_struct spray）
   在后续某次 futex PI 操作里发作 —— system_server 是重 futex 用户。
   这条与"permissive/enforcing"无关，但与"payload 是否在跑"有关；
   而今天 gl165 的 payload 跑了 25 分钟且 system_server 健在 ⇒ 至少"payload 在跑"**单独不足以致死**。

**决定性实验（一次性、约 15 分钟设备时间，我在场）**：
拿到 root 后**故意**留在 permissive，两臂各 5 分钟，每 5 s 采样：
`pidof system_server|zygote|init`、`/proc/1/wchan`、`/proc/1/status` 的 State、
`logcat -b kernel -d` 的 avc/rate-limit 增量、`/proc/vmstat` 的 pgalloc、
CPU idle、`dmesg` ring 溢出计数。
- 臂 A：保持 W1 留下的 `checkreqprot=0xc1`；
- 臂 B：立刻 `checkreqprot=0`（其余不变）。
**判据**：若臂 A 死、臂 B 活 ⇒ 元凶是 `checkreqprot`（且修法=W1 值改 `page_base+0x000`，
让 byte1 天然为 0，这正是 round95 §3 提过、尚未验证的那条）；
若两臂都活 ⇒ 原来那些死亡另有原因，"permissive 会死"也不成立。

---

## 5. 顺带两个必须修的工程项（今天暴露）

1. **文件通道的轮询本身就是一个洪水发生器**：50 ms 一次 `open()`，在 kernel 域被拒时
   就变成 ~20 AVC/s 的永久噪声源，且**我杀不掉它**（root 进程）。必须改成
   **fd 常驻 + 限速/自适应**（open 一次、之后只用 fd 读写；SELinux 只在 open 时判权）。
   我已在 gl164/gl165 的改造里动手，但还没跑通验证。
2. **root payload 会跨运行残留且 shell 杀不掉**（本次残留 gl160/162/164/165 共 5 个进程）。
   必须给 payload 加**自过期**（例如 root 通道空闲 N 分钟后自杀），否则：
   设备上永远堆着 root 进程，且每次测量都被它们污染（今天 10/s 的噪声就是这种污染）。
   点火前的体检项要加一条：`ps -A -o USER,NAME | grep -E "^root.*gl"` 必须为空，否则先重启。
