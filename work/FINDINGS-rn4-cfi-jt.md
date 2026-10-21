# rn4 定案：PI walk 把 CFI 跳转表槽位当成 task_struct，写进只读 .rodata

## 1. 故障地址 → 物理页 → 镜像符号（可复算）

LAST KMSG（`work/br-rn4.zip`，行 78338–78363）：

```
Unable to handle kernel write to read-only memory at virtual address ffffffee7ab09110
  ESR = 0x9600004f | EC = 0x25: DABT (current EL) | FSC = 0x0f: level 3 permission fault
  CM = 0, WnR = 1
  [ffffffee7ab09110] pgd=10000000af7ff003, p4d=..., pud=...,
                     pmd=10000000af7fd003, pte=0050000041709f83
  Code: d503249f f9800111 885f7d09 1100052a (880b7d0a)
  Kernel Offset: 0x2e71400000 from 0xffffffc008000000
  PHYS_OFFSET: 0x40000000
  msm_watchdog f017000.qcom,wdt: Causing a QCOM Apps Watchdog bite!
```

PTE `0x0050000041709f83` 解码：

| 字段 | 值 | 含义 |
|---|---|---|
| bits[1:0] | `0b11` | L3 页描述符，有效 |
| bits[4:2] | `0b000` | AttrIndx = 0 |
| bits[7:6] | `0b10` | **AP = EL1 只读** ← 权限故障成因 |
| bit[10] | 1 | AF = 1（页确实被访问过） |
| bits[47:12] | `0x41709` | **物理页 = 0x41709000** |

物理 → 镜像换算（`kernel_phys_load = PHYS_OFFSET = 0x40000000`，两者一致）：

```
phys 0x41709110 - 0x40000000 = 镜像偏移 0x1709110
镜像 VA = 0xffffffc008000000 + 0x1709110 = 0xffffffc009709110
```

用 vmlinux 符号表（`work/fw/vmlinux.elf`，`.kernel` @ `0xffffffc008000000`）落符号：

```
x19        = 0xffffffee7ab090d8  →  arch_get_unmapped_area_topdown.cfi_jt @0xffffffc0097090d8
                                    (下一个符号 thp_get_unmapped_area.cfi_jt @0xffffffc0097090e0)
x19 + 0x38 = 0xffffffc009709110  →  mbox_request_channel.cfi_jt           @0xffffffc009709110
                                    (下一个符号 mbox_controller_unregister.cfi_jt @0xffffffc009709118)
页基址      0xffffffc009709000  →  vhost_add_used_and_signal.cfi_jt, __typeid__ZTSFiP4fileE_global_addr, …
```

**结论：`x19 + 0x38` 是 CFI 跳转表里的一个 8 字节槽位，位于 `.rodata`。**
这张表是密集的函数指针数组，内核正常路径永不写入 ⇒ 权限故障是必然的，不是运气。

## 2. `Code:` 逐字节相同 ⇒ 确定性，不是竞态

rn-u3 与 rn4：`d503249f f9800111 885f7d09 1100052a (880b7d0a)`、ESR `0x9600004f`、
FSC `0x0f`、WnR `1` 全同；落点低 16 位同为 `0x90d8`（rn-u3 `x19 = 0xffffffeaeb9090d8`）。
按项目纪律（上游 ~95% ⇒ 一次失败必须指到"哪里不对"），这是系统性错误；
继续连发只会反复撞同一条指令。

## 3. 这次崩溃的正面价值

- `pi_lock` 的 `casa` 成功 ⇒ **PI boost walk 真的跑起来了**（rn-u2/rn-up2 止于 `heap spray done`，从未进 route）。
- `rt_mutex_adjust_pi` @ `0xffffffc00973965c`，故障 `+0x138` ⇒ 走的是 walk 主体的原子引用计数那条路径。

## 4. 已判死的假设（不要重走）

**「`data_alias` 漏加 `phys_offset`」—— 错。**
`src/core/memory/address_space.cpp:119-127`：

```
physical = kernel_phys_load + offset
alias    = (physical - phys_offset) | P0_PAGE_OFFSET
```

dace 上 `kernel_phys_load == phys_offset == 0x40000000`，公式退化为
`alias = PAGE_OFFSET + offset`。而 arm64 的 `PAGE_OFFSET` 对应的物理地址正是
`phys_offset`，所以 `init_task = 0xffffff8002bc26c0` **是正确的**
（真实物理 `0x402bc26c0`）。`slide_logger` / `bootid_data` / `root_tg` /
W1 target `0xffffff8002d240f8` 同理，全部无误。**地址换算这一层无罪，不要再查它。**

## 5. 仍未定案（这才是现在的阻塞）

`x19` 的值 `0xffffffee7ab090d8` **不在线性映射里**：

```
线性映射别名应为 PAGE_OFFSET + (phys - phys_offset) = 0xffffff8001709110
实际值                                             = 0xffffffee7ab090d8
```

两者相差 `0x3EE14000`（注意：这一差值本身尚未解释）。这个 VA 属于内核里
**另一处把同一物理页映射进来的区域**，`.rodata` 在那里同样只读。

⇒ 关键问题变成一句话：**是谁把 `0xffffffee7ab090d8` 这个值放进了 walk 当作
"task 指针"的那个字段？** 它不可能来自我们 stamp 的 fake task / fake lock
（那些都在 direct map `0xffffff8…`，可写）。它只能来自 walk 从内存里读出的一个
既有值 —— 而 `.rodata` 的 CFI 槽位正是函数指针的落点。

## 6. 需要什么才能继续

要定案"谁写入了这个指针"，必须有崩溃时刻的寄存器组（`x0`–`x30`、`pc`、`lr`、
`Call trace`）。当前设备为 user build：`adbd cannot run as root in production builds`，
`/sys/fs/pstore`、`dmesg` 在 shell 域 `Permission denied`，`adb bugreport` 的
LAST KMSG 中这些行已被截断（`br-rn4.zip` 实证：`pc :`/`lr :`/`Call trace:` 均不存在）。

任选其一即可解锁：

1. 提供 **userdebug/eng 构建**或已解锁 BL 的设备，`adb root` 后读 pstore 的
   `console-ramoops`（完整 oops 含寄存器组）；
2. 允许安装一个**能读 pstore 的特权 helper**（行为仍由 app 进程发起）；
3. 否则只能在无寄存器组的前提下，用"两发落点同低 16 位"这一约束去反推
   `x19` 的来源字段，靠推理收敛 —— 这与"禁止推理代替证据"的纪律冲突。
