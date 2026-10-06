# 第 22 轮：对照两个参考实现，定位工作树相对上游的三处漂移

用户给了 `PeronGH/ghostlock-selinux-disabler`，并提示偏移与操作应以上游
`YuKongA/ghostlock-app` 的 dev 分支为准。本轮的工作就是**把我们的实现和参考
实现做逐字对照**，而不是继续盲推反汇编。

---

## 1. 结论速览

| 项 | 结果 |
|---|---|
| 本地仓库身份 | `YuKongA/ghostlock-app`（`work/tools/ghostlock-app`），HEAD `10001ae` |
| dace 偏移表 | **我们自己造的，上游没有** `src/kernels/5.15.144-.../`（untracked） |
| W1 载荷 | 工作树**漂移了三处**，已全部恢复到上游/参考形状 |
| 载荷正确性 | 上机逐字节核实通过（`00 01 xx`，`initialized` 奇偶守卫生效） |
| **W1 仍未拿到 permissive** | panic 与**写值、写点、载荷形状都无关** |
| 长期误判的"adb push 坏了" | 真因是 **MSYS2 路径转换**，一条环境变量解决 |
| 设备文件消失 | **f2fs 回滚**（panic 前未 checkpoint） |

---

## 2. 三处漂移（本轮核心）

`git diff HEAD` 显示 `util.c` 有 776 行差异、`main.c` 有 320 行。其中与 W1
直接相关的只有三处，全部是我们历轮自己改出来的：

### 2.1 `leaf` 参数被写成 `1`

```c
// 上游 HEAD（正确）
selinux_ok = retry_write_stage(
    "W1: SELinux", data_addr(SELINUX_ENFORCING), 1, 15, 100000,
    verify_selinux_stage, NULL, 0);          // <= leaf = 0
// 我们的工作树
    verify_selinux_stage, NULL, 1);          // <= leaf = 1
```

`leaf` 决定 `pselect_child_node`（`main.c:376  pselect_child_node = leaf ? 0 : 1;`），
进而决定 `fake_right`：

```c
if (pselect_child_node)  fake_right = base + 0x100;   // child-node：写 base+0x100
else                     fake_right = 0;               // leaf：写 0
```

`leaf=1` 把 W1 从"写一个低字节为 0 的页地址"降级成"写 0"，而写 0 恰好落到
`rb_erase` 的"无父节点"分支——这正是前几轮反复 hang 的那条路。

### 2.2 `fake_parent` 赋值整个丢失

上游：

```c
fake_parent = pselect_custom_target - 8;
```

我们的工作树里 `grep "fake_parent *="` **无任何结果**，于是 `write_pc = fake_parent = 0`。
后果：leaf 形状下 `pi_tree.rb_parent_color = 0` → `parent = 0` → `*(root) = rb_left`，
把伪造节点地址写进等待树根。

### 2.3 compact 载荷写错了节点

```c
// 上游 HEAD（正确）
put64(p, W0_OFF + 0x00, 1);                       // tree_entry = {pc=1, right=0, left=0}
put64(p, W0_OFF + 0x08, 0);
put64(p, W0_OFF + 0x10, 0);
if (write_right) {
  put64(p, W0_OFF + 0x18, write_right);           // pi_tree.rb_parent_color = base+0x100
  put64(p, W0_OFF + 0x20, 0);                     // pi_tree.rb_right = 0
  put64(p, W0_OFF + 0x28, pselect_custom_target); // pi_tree.rb_left  = target
} else { ... }

// 我们的工作树（错误）
put64(p, W0_OFF + 0x00, write_val);   // 写进 tree_entry
put64(p, W0_OFF + 0x08, 0);
put64(p, W0_OFF + 0x10, write_dst);
put64(p, W0_OFF + 0x18, 0);           // pi_tree_entry 全清零
put64(p, W0_OFF + 0x20, 0);
put64(p, W0_OFF + 0x28, 0);
```

**`tree_entry` 里那个 `pc = 1` 不是随手填的**：`parent = 1 & ~3 = 0`，于是
erase 走 `0x...860` 做 `*(root) = rb_right = 0`——这是"我是唯一节点，把树清空"的
正确写法。我们的版本把 `tree_entry` 当成写路径，结果 `pc=0` → 往树根塞指针。

---

## 3. `selinux_state` 布局：三重独立验证

参考实现的注释是 `fake_right = base + 0x100 -> byte0 = 0 (enforcing), byte1 = 1`，
并且要求 **byte2 必须是奇数**。这在我们的 5.15.144 内核上逐项核实：

**(a) BTF（从设备内核 `kernel.bin` 解析）**

```
struct selinux_state   size=136 (0x88)   members=11
   +0x000  enforcing                 type=1538
   +0x001  checkreqprot              type=1538
   +0x002  initialized               type=1538
   +0x003  policycap                 type=17436
   +0x00b  android_netlink_route      <- Android 特有，确认同源布局
   +0x00c  android_netlink_getneigh
   +0x010  status_page
   +0x018  status_lock
   +0x048  avc
   +0x050  policy
   +0x058  policy_mutex
```

（`sizeof` 与 `nm` 里 `GKI_struct_selinux_state` − `selinux_state` = `0xad24180 − 0xad240f8`
= **0x88** 互相印证。）

**(b) 机器码：enforcing 是单字节**

```
<sel_read_enforce>:                       <sel_write_enforce>:
  ... f941e508  ldr  x8, [x8, #0x3c8]       ... 08dffea8  ldarb w8, [x21]
      f9402508  ldr  x8, [x8, #0x48]           12000116  and   w22, w8, #0x1
      08dffd08  ldarb w8, [x8]      <- 单字节   ... 390002a8  strb  w8, [x21]  <- 单字节写
      12000103  and  w3, w8, #0x1
```

**(c) 编译配置**

```
# CONFIG_SECURITY_SELINUX_DISABLE is not set    <- 结构体里没有 disabled 字段
CONFIG_SECURITY_SELINUX_DEVELOP=y              <- enforcing 字段存在
```

→ 结论：`selinux_state+0x00` 就是 `enforcing`，写 `0x00` 即 permissive。
`base + 0x100` 的字节展开 `00 01 <base[2]>` 恰好覆盖 `enforcing / checkreqprot /
initialized` 三个相邻字段。**参考实现的数字在我们内核上不需要任何修改。**

我们的 `off_selinux_enforcing = 0x02D240F8` 就是 `selinux_state` 符号地址本身
（`genoffsets.py: "off_selinux_enforcing": off("selinux_state")`），即字段 0，
所以目标地址也是对的。

---

## 4. 本轮改动

| 文件 | 改动 |
|---|---|
| `src/core/util.c` | 恢复 `fake_parent = pselect_custom_target - 8`；compact 分支恢复上游 arrangement；新增 `upstream_shape` 开关，**默认改用 PeronGH 形状**（`pi_tree={pc=target-8, right=value, left=0}`，`rb_left=0` 使节点在两棵树里都是叶子，遍历不会离开它）；诊断改为如实回显两个节点的三字与 store 字节 |
| `src/core/main.c` | W1 的 `leaf` 改回 `0`；`GHOSTLOCK_W1_LEAF=1` 可选回 leaf 做 A/B；perf 任务泄漏改为**默认关闭**（`GHOSTLOCK_TASK_LEAK=1` 开启），与上游 Write-1-only 一致 |
| `common.h` | 移除上一轮的 `w1_leaf_lite` 残留 |
| 新增 | `work/ref-perongh/` 保存参考实现源码；`push_via_stdin.sh` |

构建：

```bash
CC="/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/30.0.16138531/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android30-clang.cmd"
"$CC" -O2 -flto -static -Wall -Wno-unused-parameter -Wno-unused-function \
  -Wno-sign-compare -Wno-trigraphs -Isrc/core -Isrc/kernels \
  -DTARGET_CONFIG_H=\"target.h\" -fPIE -pthread -flto \
  src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c -o gl_dace34
```

产物 `gl_dace33`（上游形状）/ `gl_dace34`（PeronGH 形状）。

---

## 5. 上机结果

### 5.1 载荷已逐字节正确

```
payload waiter@ffffff8057c19180 compact=1 child=1 value=ffffff8057c18100 target=ffffff8002d240f8
  tree_entry = {pc=1 right=0 left=0} -> 0x...860 *(root)=0
  pi_tree    = {pc=ffffff8057c18100 right=0 left=ffffff8002d240f8} -> 0x...7c4 *(target)=value
  store bytes: 00 81 c1   (enforcing=0x00, checkreqprot=0x81, initialized=0xc1 奇数)
```

PeronGH 形状（`gl_dace34`）：

```
  pi_tree = {pc=ffffff8002d3fb89 right=ffffff80360e0100 left=0000000000000000} -> 0x...798
```

`initialized` 守卫确实在工作：page 尝试 1 的 byte2 = `0x0e`（偶数）被拒，
尝试 2 的 byte2 = `0x75`（奇数）才采用。

### 5.2 panic 与写无关（判定性对照）

| 实验 | 结果 |
|---|---|
| 真实目标 `&selinux_state`，上游形状 | panic，设备复位 |
| **无害目标 `sysctl_bootid`，上游形状** | **照样 panic** |
| **无害目标，PeronGH 形状** | **照样 panic** |

另外：`route seq=1..15` 在载荷装填前 walk 跑得好好的，**seq 16 装填后立刻 panic**。
所以是我们的伪造节点让 walk 崩，但**不是写值、也不是写点**。

设备复位用 `cat /proc/uptime` 判定（复位后只有几十秒），比看 `getenforce` 可靠。

---

## 6. 环境根因（两个长期误判）

### 6.1 "Git Bash 下 `adb push` 是坏的" —— 真因是 MSYS2 路径转换

之前所有诡异现象都是同一个原因：**Git Bash 会把以 `/` 开头的参数改写成
Windows 路径**再交给 `adb.exe`。

```
$ adb shell "/data/local/tmp/gl_dace33 --help"
/system/bin/sh: C:/Users/stevezmt/.workbuddy/binaries/PortableGit/versions/1.2.0/data/local/tmp/gl_dace33: inaccessible or not found
```

`MSYS_NO_PATHCONV=1` 一条解决，`adb push` 和 `adb shell` 全部恢复正常：

```bash
export MSYS_NO_PATHCONV=1
"$ADB" push ./gl_dace34 /data/local/tmp/gl_dace34
"$ADB" shell "/data/local/tmp/gl_dace34 --dry-run"
```

`adb push` 报的 `remote secure_mkdirs failed` 是**无害告警**，文件其实已经正确落地
（size 与 md5 都吻合）。上一轮把它当成 blocker，是误判。

### 6.2 设备上的文件会消失 —— f2fs 回滚

`gl_dace34` push 完成、md5 正确；一次 panic 之后文件**从 `/data/local/tmp` 消失**
（同批的 `gl_dace26`/`gl_dace31` 也没了），而 `/data` 是 f2fs：

```
/dev/block/dm-12 on /data type f2fs (rw,lazytime,seclabel,nosuid,nodev,noatime,background_gc=on,...)
```

panic 前未 checkpoint 的写入被回滚。**push 之后必须 `sync`**，否则下次跑的可能
是一个不存在的（或半截的）文件。这同样解释了上一轮那次"md5 漂移 +
`Illegal instruction`"。

---

## 7. 仍未解决

W1 没拿到 permissive。已排除：写值、写点、载荷形状、`sched_setattr` 构造
（与上游逐字一致）、perf 任务泄漏。剩下的候选：

1. **dace 的 compact waiter 布局在 walk 语义下的正确性** —— 我们只核过
   `remove_waiter` 用到的三个偏移（从机器码 + BTF 双向确认），walk 用到的
   `task->pi_blocked_on / pi_waiters / pi_top_task` 只经 BTF 单源确认。
2. **路由**：PeronGH 与上游非 compact 路径都用 pselect，dace 被我们的偏移表
   引到 TCP（`tcp_route_selected()` 是我们自己加的函数）。pselect 那次跑没有输出
   （缓冲被 SIGTERM 丢掉），实验无效，需要重做并强制 `fflush`。
3. 观测通道仍然缺失：panic 类故障拿不到 `dmesg`/`last_kmsg`。

## 8. 下一步（按代价排序）

1. **重做 pselect 路由对照**，跑之前把 stdout 设为无缓冲或在每步 `log_sync()`，
   避免缓冲丢失；先用无害目标。这是最可能出结果的一步。
2. 若 pselect 也不通：用 BTF 把 walk 用到的 `task_struct` 偏移全部做成双源核对
   （机器码 + BTF），尤其是 `pi_blocked_on`。
3. 找一条不依赖内核日志的观测通道：例如把 store 指向一个用户态可读的内核变量，
   用"值变了没有"反推 walk 到底有没有走到 erase。

## 9. 约束遵守

仅 W1；未碰 W2/W3；未写 `persist`；未解锁 bootloader；无 brick；
崩溃后设备均自行恢复（30 秒 ~ 60 秒）；未上传任何设备数据。
