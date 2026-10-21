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

## 7. 反汇编定案（本机完成，`llvm-objdump` NDK 27）

`rt_mutex_adjust_pi` @ `0xffffffc00973965c`：

```
965c  paciasp
9684  mov  x19, x0                ; x19 = task（唯一入参）
968c  add  x20, x0, #0x884        ; &task->pi_lock
96d8  casa w8, w2, [x20]          ; raw_spin_lock_irqsave(&task->pi_lock)
96e8  ldr  x21, [x19, #0x8b0]     ; waiter = task->pi_blocked_on
96ec  cbz  x21, <unlock+ret0>     ; 空则直接返回  ← 我们的 stamp 让它非空
96f0  ldr  w8,  [x19, #0x7c]      ; task->prio
9708  ldr  w11, [x21, #0x44]      ; waiter->prio
9724  ldr  x8,  [x19, #0x358]     ; task->deadline
9728  ldr  x9,  [x21, #0x48]      ; waiter->deadline
971c/9730 b.ne 9764               ; rt_mutex_waiter_equal() 不成立
9768  ldr  x21, [x21, #0x38]      ; waiter->lock   ← 注意：lock 在 +0x38
9778-978c 递减 preempt_count、恢复 DAIF
9790  add  x8, x19, #0x38         ; 原子操作地址 = task + 0x38
      → b __ll_sc_atomic_inc_not_zero
```

`Code:` 中带括号的故障指令 `880b7d0a` 解码为 **`stxr w11, w10, [x8]`**，
配套 `885f7d09` = `ldaxr w9,[x8]`、`1100052a` = `add w10,w9,#1`。
⇒ 确实是 `atomic_inc_not_zero(task + 0x38)`，地址寄存器 `x8 = task + 0x38`。

### 这句反汇编改变了对根因的描述

`task` 是**入口参数**，不是 walk 中途算出来的。函数一进门就用它做三件事：
`+0x884` 上锁、`+0x8b0` 读 `pi_blocked_on`、`+0x7c` / `+0x358` 读 prio/deadline。
这三步全部成功，说明 `task` 在 `+0x884`（同页）是**可写的**、`+0x8b0` 读得通。

⇒ 交给 `rt_mutex_adjust_pi()` 的那个 `task` 是一个**"伪装成 task 的既有对象"**：
它首部（含 `+0x38`）落在只读页，而偏移到 `+0x884` 时落进了可写页。
这不是"指针随机踩进 .rodata"，而是**调用方传错了对象**——
传进来的东西是 `struct rt_mutex_waiter` 语义的对象，被当成了 `task_struct`。

### 与 payload 的对应关系

payload 的 compact stamp 写的是：
`W0_OFF+0x30 = waiter_task`、`W0_OFF+0x38 = fake_lock`。

而 `rt_mutex_adjust_pi` 读的是：
`waiter->lock` 在 waiter 的 **+0x38**、`waiter->prio` 在 **+0x44**、`waiter->deadline` 在 **+0x48**。

⇒ **`+0x38` 在我们的 stamp 里是 `fake_lock`，在 `rt_mutex_adjust_pi` 眼里是 `waiter->lock`；
而它最后要 `atomic_inc_not_zero(task + 0x38)` 的对象是"task 的 +0x38"。
两者对同一个偏移的语义完全不同。** 需要核对的正是：
调用者从哪个字段取出了那个被当成 `task` 的值，以及它是否本应是 `waiter->task`（`+0x30`）。

这一步核对需要崩溃时刻的 `x0`（`rt_mutex_adjust_pi` 的入参）与调用者栈帧，
即寄存器组 / `Call trace`。仍受第 6 节的阻塞限制。

## 8. `task + 0x38` 是 refcount_t（不是普通字段）

`rt_mutex_adjust_pi` 的 out-of-line 原子体 @ `0xffffffc009739880`：

```
9880  bti j
9884  prfm pstl1strm, [x8]
9888  ldxr  w9,  [x8]
988c  add   w10, w9, #0x1
9890  stxr  w11, w10, [x8]
9894  cbnz  w11, 9888            ; LL/SC retry
9898  cbnz  w9,  <成功路径>
989c  mov   w10, #-0x40000000    ; = 0xC0000000 REFCOUNT_SATURATED
98a0  adrp  x9,  <static_key>
98a4  str   w10, [x8]            ; 把计数写成 SATURATED
98a8  ldrb  w8,  [x9, #0x247]
98ac  tbnz  w8, #0, <already-warned>
98b0  adrp  x0,  <warn msg>
98c0  bl    __warn_printk
98c4  brk   #0x800               ; WARN
```

`str #-0x40000000` + `__warn_printk` + `brk #0x800` 是
`refcount_warn_saturate(r, REFCOUNT_ADD_NOT_ZERO_ON_ZERO)` 的唯一形态。
⇒ 语义确定为 **`refcount_inc_not_zero(&task-><字段@0x38>)`**。

**结论：这台机器的 `task_struct` 在 `+0x38` 处有一个 `refcount_t`（引用计数）。**
原版 5.15 的该字段在 `+0x20`，偏移后移 0x18，与 `pi_lock=+0x884`、
`pi_blocked_on=+0x8b0`、`prio=+0x7c`、`deadline=+0x358` 的实测值同源于一份带
vendor 字段的头部布局。

### 对 exploit 的直接含义（下次发射前必须核对）

1. **fake task 的 `+0x38` 必须是非零的合法 refcount。** 若 stamp 把这块 memset 成 0，
   `refcount_inc_not_zero` 会走 SATURATED + WARN 分支（`brk #0x800`），
   在 `panic_on_warn` 下同样致命；引用计数也拿不到，链条直接断。
2. 本次崩溃不是这条分支（那是 permission fault，不是 WARN），说明传进来的对象
   `+0x38` 落在只读页 ⇒ **不是我们的 fake task，也不是任何 direct-map 对象**。
3. 因此"fake task +0x38 的 refcount"与"task 指针来源"是两个独立缺陷，
   需分别核对；前者可在 payload 源码里静态确认，不需要设备。
