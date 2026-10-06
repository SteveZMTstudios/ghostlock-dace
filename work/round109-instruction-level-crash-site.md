# round109 — 把 `+0x4b8` 崩点钉到指令级；round76 的单变量已跑，答案＝**不是它**

日期：2026-10-03 16:58–17:12。方法：`round76` 的「panic `Code:` 字节 → Image 文件偏移 → objdump」，**不点火**。

## 1. 字节序坑（我一开始就踩了）

内核 `Code:` 行里给的是**小端字**。`f9401c08` 在内存里的字节是 **`08 1c 40 f9`**，不是 `08 1c 00 f9`。
我第一次按错拆法在 `boot_dace.img` 里搜 → **0 命中**。`round76` 留下的 `find_walk.py` 里的模式
（`4074005414010036600b40f9c00500b4081c40f9`）**正好就是 run7/run8 的 Code 行**。

```
$ python find_walk.py
pattern hits (Image offsets of faulting ldr): ['0x1737b74']
site(Image off)= 0x1737b74  window= 0x1737a34 - 0x1737bd4
```

⇒ **我们今天崩的地方，就是 round76 分析过的同一个点**（`Image+0x1737b74`）。

## 2. 指令级语义（`walk_window.asm`）

```
1737b54:  add   x8, x27, #0x18
1737b58:  ldar  x8, [x8]                  ; x8 = *(x27+0x18)  ← pi_tree_entry.pc（缓冲/末位清零）
1737b5c:  and   x8, x8, #0xfffffffffffffffe
1737b60:  cmp   x8, x5
1737b64:  b.eq  0x17389ec                  ; 不等即可，无害
1737b68:  tbz   w20, #0x0, 0x1737b88       ; bit0==0 就跳过整段
1737b6c:  ldr   x0, [x27, #0x10]           ; ★ x0 = *(x27+0x10)：被当作 rt_mutex_waiter*
1737b70:  cbz   x0, 0x1737c28              ; ★★ 【生存条件】*(x27+0x10) == 0 就安全 BAIL
1737b74:  ldr   x8, [x0, #0x38]            ; ★ 崩在这里：读 waiter->lock（rt_mutex_waiter.lock = +0x38）
1737b78:  str   x0, [sp, #0x20]
1737b7c:  cmp   x8, x27
1737b80:  b.eq  0x1737c2c
1737b84:  b     0x1738b68
```

**生存条件是单独一个 qword：`*(x27+0x10) == 0`** —— 与 round76 的结论一致
（`tree_entry` 与 `pi_tree_entry` 是 `rt_mutex_waiter` 里相邻的两个 rb_node，各 0x18 字节；
`+0x10` 是 `tree_entry.rb_left`，`+0x18` 是 `pi_tree_entry.pc`）。

**run8 寄存器逐字命中预测**：

```
x0  : 0000007ff6e74f87   ← *(x27+0x10)＝一个【用户栈地址】(≠0) ⇒ 走了 fault 分支
x20 : 0000000000000001   ← bit0=1 ⇒ tbz 不跳
x27 : ffffff806c720e80   ← ★ 等于该次 payload 日志里的 fake_lock（page+0xe80）
x5  : ffffff804719b600 = x19
```

## 3. round76 点名的单变量：**已跑，答案是"不是它"**

`fops.c` 的语义表：

| `GHOSTLOCK_MCAST_TRIPLE_OFF` | 三元写到 | stamp 覆盖 |
|---|---|---|
| `0`（本端口原默认＝基线） | `waiter+0x00/0x08/0x10` | `tree_entry`（**包含生存那一格 +0x10**） |
| `0x18`（上游 `encode_compact_waiter`） | `waiter+0x18/0x20/0x28` | `pi_tree_entry` |

**run9（17:03，`tri=24` 已确认生效：`mcast shape=A tri=24`）结果**：

```
[*] owner pool: 6 tasks (×2)                    ← owner 池健康
[+] W2: cred → W2: real_cred → [GLROOT] payload: doors open
[*] === W3: TIF_SECCOMP === target=0xffffff8048bf0000 mode=1 leaf=1
pc : rt_mutex_adjust_prio_chain+0x4b8   x0 = 0000007fc19fcf87     ← 同一崩点，仍读用户地址
```

**假设证伪**：把三元挪到 `+0x18` 恰恰**留下 `+0x10`（生存那一格）不被 stamp** —— 按代码读它只会更差或等价。
**基线已回退到 `tri=0`**（源码里只留记录，不留设置）。

## 4. 新得的更锐利的事实：同一个 `pc` 有**两条进入路径**

| run | panic 的 `x27` | 与 payload 记录的 `page/lock` 关系 |
|---|---|---|
| run8 | `ffffff806c720e80` | **== fake_lock**（`page+0xe80`）⇒ 崩在我们伪造的对象上 |
| run9 | `ffffffc0080b3d20` | **内核栈地址**（= fp+0xf0）⇒ 崩在局部变量上，**不是**我们的对象 |

⇒ 不能只盯"伪造页的 +0x10"。**至少有两种进入**：一种 x27 = 伪造对象（页面内容已不是我们的 ⇒
+0x10 不是 0），另一种 x27 = 调用者的栈局部（说明传进来的 waiter/lock 本身就是垃圾）。
`x19 = ffffff8002b7cab8 = init_cred`、`x8=x9=0x3550933a741aa700`（像 cookie）也都指向"输入已不干净"。

## 5. 下一步（仍然是单变量，一次一个）

1. **`GHOSTLOCK_MCAST_SHAPE=b`**（`fops.c` 明确记录的另一个旋钮）：shape B 的 store 是**无条件**的
   （`*(node->rb_left) = node->__rb_parent_color`），与 shape A 依赖 `*(target+8)==node` 的条件分支不同。
   **它是本轮之后唯一还没跑过的、有文档的单变量。**
2. 把 panic 的 `x27` 与 payload 日志的 `page/lock/task` **自动关联**（现在靠手工比对）——只要再拿到
   一次 `x27 == fake_lock` 的样本，就能断言"伪造页在 walk 时已经不是我们的内容"，那时问题就从
   "walk 读到垃圾"变成"**页保活/reclaim 丢失**"，与 round76 §16 的 stash/activate 直接对接。
3. 仍然独立的两条（与本节无关，但都是 release 的硬门槛）：**无 adb 的幽灵进程闸门**、
   以及修好后的多轮采样。

## 6. 设备状态

run9 同样 panic 自重启；收尾 `enforce=1`、`checkreqprot=0`、`payload=0`、`magiskd=0`。
当前二进制仍 **gl174**，app 已回退到基线（`tri` 不再设置）。日志 `work/run9-20261003/`。
