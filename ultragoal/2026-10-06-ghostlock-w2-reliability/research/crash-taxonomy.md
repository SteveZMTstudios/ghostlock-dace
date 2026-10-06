# 崩点分类（指令级核实）

工具（项目内已有符号化内核，**以后直接用**）：
```bash
NDK=/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/windows-x86_64/bin
"$NDK/llvm-nm"       fw/vmlinux.elf | grep -w rt_mutex_adjust_prio_chain   # ffffffc0097376bc (长 0x14c0)
"$NDK/llvm-objdump"  -d --start-address=0xffffffc0097376bc --stop-address=0xffffffc009738580 fw/vmlinux.elf
```
交叉校验：`rb_erase` = `0xffffffc008a45748`（与旧记录一致）⇒ ELF 与设备内核同源。

## `rt_mutex_adjust_prio_chain`

调用栈恒为 `rt_mutex_adjust_prio_chain ← rt_mutex_adjust_pi ← __sched_setscheduler ← __do_sys_sched_setattr`（consumer 线程的 `sched_setattr`）。

| pc | 指令（原始码） | 语义 |
|---|---|---|
| `+0x4b8` | `f9401c08 ldr x8,[x0,#0x38]`，`x0 = [x27,#0x10]` | 取"下一个 waiter"的 `->lock`；`x0` 是**用户栈地址** ⇒ 那一页不是我们的 |
| `+0x1b0` | `88dfff68 ldar w8,[x27]`，`x27 = [x28,#0x38]`（`waiter->lock`） | `raw_spin_lock/trylock(&lock->wait_lock)` 的第一步；`waiter->lock == 0` ⇒ NULL 解引用 |
| `+0xe88` | `d4210000 brk #0x800`（`BUG_BRK_IMM`） | 内联 `refcount_inc()`：`+0xe04 ldxr w9,[x8]` → `+0xe24 cbnz w9` → `+0xe28 str #REFCOUNT_SATURATED` → `__warn_printk` → `brk`；报文 `refcount_t: addition on 0; use-after-free`（`lib/refcount.c:25`）= `get_task_struct(owner)` 的 owner 已死 |

`struct rt_mutex_waiter` 布局（**由指令验证，不是猜测**）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `prio`@0x44 / `ww_ctx`@0x48。
依据：`+0x150` 读 `[x28,#0x44]` 做 prio 比较、`+0x178` 读 `[x28,#0x48]` 与 `[x19,#0x358]` 比较（ww_ctx）。

## 关键寄存器证据（`work/sweep-2026-10-06_205534/presteal40-a5.ramoops.txt`）
```
pc : rt_mutex_adjust_prio_chain+0x1b0/0x14c0
x27: 0000000000000000   ← waiter->lock == 0（故障地址也是 0）
x28: ffffffc01b3dbb18   ← ★ vmalloc 区 = 内核栈 ⇒ 这是某个任务【栈上】的 waiter
x26: ffffff8041ce3600   x21: ffffff8041ce3610 (= x26+0x10)
x19: ffffff8040d93600   x0 : ffffff8040d93600   x5 : ffffff8040d93600
sp : ffffffc01b3ebbe0
```
`x28` 在 vmalloc（栈）而不是 direct map ⇒ **任何"我们那一页"的检查都抓不到这类失败；它与回收无关。**

同批 a1/a3 是 `+0x4b8`，故障地址 `0000007ffbf2b028` / `0000007fe5490028`（用户 VA）。

## 仪器地雷（本轮新增，已犯过）
1. **pstore 里第一条 `WARNING:`/`pc :` 不是致命项。** 每发 pstore 会先出现一条**无关的**分配失败告警：
   `WARNING: CPU: … at mm/page_alloc.c:5255 __alloc_pages_slowpath+0xa68/0xc1c`，而 `+0xa68` 反汇编是 **`brk #0x800`**（即那是个普通的 `WARN_ON_ONCE_GFP`）。
   我最初把它当成致命项，得出"Shizuku 5/6 死在分配器"的结论 —— **错**。按顺序重解析后：**本轮 6/6 致命项全是 `+0x4b8`**。
   ⇒ 判据必须取**最后一条** `pc :`（或 "Internal error:" 之后那条），不能取第一条。
2. **summary 的 `panicsite` 会读到上一发的记录**：它读的是设备上**活的** `/sys/fs/pstore/dmesg-ramoops-0`，若本发没 panic（timeout/died），拿到的是**上一次**的记录（本轮 attempt 1–5 打出了同一条 `T1458 / 200.570002`）。
3. `shizuku-hunt.sh` 的 summary 里 `t=0s` 恒不变 ⇒ 该字段无用。
