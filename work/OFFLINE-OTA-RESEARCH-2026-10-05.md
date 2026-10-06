# 离线研究：根目录三个卡刷包 → 内核实验室（2026-10-05，设备未到）

> 范围：只做**只读**离线取证 + 可机械复核的结论。设备未接入，**没有做任何真机写入**。
> 所有数字都能用本文件列出的脚本在本地重跑复现。

---

## 0. 一句话结论

三个包不是「同一版本的重复」，而是**三台不同世代机器的出厂镜像**；其中 `2269bd24` **就是设备当前构建**，
它的 `boot.img` 与 `work/fw/boot.img` **逐字节相同** —— 即整个 exploit 标定所依赖的那份内核，
出处已在包内锁死。另外两包：一个是 **Android 11 / userdebug / dev-keys 的工厂包（ARM32 内核）**，
另一个是**只差一个 build 号的孪生 A13 核（ab150）**。

**用这两点做掉了两个悬而未决的问题**：

1. **ab150 vs ab151 是纯编译位移，漏洞路径没有任何语义改动** ⇒ 不存在「换个包就绕开」的退路（机械判据见 §4）。
2. **W3「写 0」的互斥论断只对形状 A 成立；形状 B 是一次干净的 NULL 写** —— 并且发现
   **调用方内联的 `rb_leftmost = rb_next(node)` 修正**会把「写完的树状态」变成**我们假节点内容的函数**，
   这正是 `+0x4b8` 崩点的可取证机制（前人模拟器漏掉了这一段，§5.3）。

---

## 1. 包身份（第一手，含哈希）

| 包（根目录） | post-build | 类型 | SPL | 内核 | 架构 |
|---|---|---|---|---|---|
| `93218ef3…zip` | `RMDB.221009.001/264` **Android 11** | **userdebug / dev-keys** | 2022-11-01 | 32 位 ARM zImage | **ARM32** |
| `1fb29e34…zip` | `TMDB.240809.001/432` Android 13 | user / release-keys | 2024-09-05 | `5.15.144-…-gc8ae98590581-**ab150**` | arm64 |
| `2269bd24…zip` | **`TMDB.240925.002/379`** Android 13 | user / release-keys | 2024-11-01 | `5.15.144-…-gc8ae98590581-**ab151**` | arm64 |

三个包同 device=`dace`，`ota-type=BLOCK`，SignApk 签名。文件清单与 `META-INF/com/android/update-script`
已核对（用 7-Zip 只读列出，见 §7 脚本）。

**boot.img 哈希（关键取证）**

```
A11  (93218ef3)  36951fd6932c26c05c86d0b8916637c248c59c75be4cbea660f7a9e3be11c31f
A13a (1fb29e34)  a3255be09e0276e5696432d39616ebb2841c9314fa907201b80bbf2d09936660
A13b (2269bd24)  251412139ac66fa20d6d93f0a65f95239f9f888b35dae20c866e92acc7daecac
工作区核对物     work/fw/boot.img = 251412139ac6…ecac        ← 与 A13b 相同
```

⇒ **`work/fw/kernel.bin` / `nm.txt`(155,921 符号) / `full.txt` / `vmlinux.elf` 全部源自设备当前构建那个包。**
出处可复现、可审计。

---

## 2. 包结构：能得到什么

- `boot.img`(96 MB, header v4)：**内核 raw arm64 Image**（46,959,104 B，`ARM\x64` 魔数 @0x38），未压缩。
  `kernel_size` 与实际一致 ⇒ 可直接 `dd` 出来给 `vmlinux-to-elf` / BTF 解析器。
- `init_boot.img`(8 MB, v4)、`vendor_boot.img`(96 MB) 仅 A13 有；A11 是 header **v2**（ramdisk 在 boot.img 内）。
  ⇒ A11/A13 的**启动流程不同代**，不能拿 A13 的收尾脚本套 A11。
- 动态分区：A13a/A13b 是 `*.new.dat`（未压缩 sparse），**A11 是 `*.new.dat.br`（brotli）** ⇒ 解包工具链不同。
- 固件分区：`abl/bluetooth/devcfg/dsp/dtbo/keymaster/modem/rpm/tz/xbl` 三包齐（A11 无 `vendor_boot`）。
- `vbmeta.img` / `vbmeta_system.img`：见 §6。

`abl.img` 是 **32 位 ARM ELF**（Qualcomm UEFI），但 `.text` 段内容是加密/压缩的
（`strings` 只能吐出随机字节）⇒ **离线读不出解锁能力**，不要在这上面浪费时间。

---

## 3. A11 工厂包：**平时不可用；解锁只作应急**（按 Steve 2026-10-05 的定位）

**锁定态下它进不来，这是确定的，不是"没试过"：**

- 设备在 `TMDB.240925.002`（A13 / user / **release-keys**）；A11 包是 **dev-keys**。
  recovery `verify_package` 用 `/system/etc/security/otacerts.zip` 校验 ⇒ **dev-keys 签名必被拒**。
- 就算绕过签名，updater-script 有版本门：
  `(!less_than_int(<pkg ts>, ro.build.date.utc)) || abort("E3003…")`。
  A11 ts=1665391341（2022-10-10）远旧于设备 ⇒ **确定性 abort**。
- `vbmeta` 三包 `flags=0`（**verification 未禁用**）⇒ 锁定 bootloader 下只认正确签名的镜像。

**应急（允许解锁）时它才是一个杠杆，值得记清"买什么 / 花什么"：**

| 项 | 内容 |
|---|---|
| 买到的 | `userdebug` + `dev-keys` + `ro.debuggable=1` ⇒ **`adb root`**（无需 exploit）；A13 若回到 `user` 则没有 |
| 代价 | `fastboot flashing unlock` **会擦 userdata**（不动 `persist`）；`verifiedbootstate` 变 `orange`；金融/DRM 类不可用 |
| 可逆性 | A13b 包在手 ⇒ 可刷回 `TMDB.240925.002` 再 `flashing lock`，但 **userdata 已擦**，且需要密钥恢复 |
| 前置 | `rollback_index` 三包全为 0（§6）⇒ AVB 不抬降级下限，**降级多半不被拒**；这一条仍须设备确认 |

⇒ 定位：**A11 是"变砖/需要干净基线"时的应急通道与对照物**（ARM32 内核 + userdebug 用户空间），
**不是**锁定态 root 的路径。锁定态唯一路线就是 `work/GhostLockApp` 那条（§7）。

---

## 4. ab150 → ab151：到底改了什么（机械判据）

**方法**：两核同为 46,959,104 B，且已证明 **file offset = VA − 0xffffffc008000000**
（`0xa45748` 读出 `3f 23 03 d5` = `paciasp`，与 `full.txt` 的 `rb_erase` 首指令一致）。
于是可逐符号比对字节，并把差异按**指令类别**分类（同 opcode 只改立即数 = 重定位；换 opcode = 语义）。

| 函数 | 差异字/总字 | 语义差异 | 判定 |
|---|---|---|---|
| `rb_erase` | 0 / 205 | — | **逐字节相同** |
| `rb_next` | 0 / 25 | — | **逐字节相同** |
| `rb_first` | 0 / 11 | — | **逐字节相同** |
| `rb_insert_color` | 0 / 89 | — | **逐字节相同** |
| `futex_wait_requeue_pi` | 0 / 702 | — | **逐字节相同** |
| `rt_mutex_adjust_prio_chain` | 28 / 1328 | **0** | 纯重定位 |
| `futex_lock_pi` | 4 / 810 | **0** | 纯重定位 |
| `remove_waiter` | 1 / 325 | **0** | 纯重定位 |
| `task_blocks_on_rt_mutex` | 1 / 458 | **0** | 纯重定位 |
| `futex_requeue` / `do_futex` / `__sched_setscheduler` | 1,2,1 | **0** | 纯重定位 |

**结论**：`ab151` 相对 `ab150` 在整条 futex PI / rtmutex / rbtree 路径上**没有任何语义改动**。
⇒ (a) 漏洞在 ab151 上**未被修补**；(b) 用 ab151 推出的所有几何/偏移对 ab150 同样成立，
反之亦然 —— 两个 A13 包在 exploit 视角是**同一份代码**。

（副作用：`rb_erase` 逐字节相同这件事，也让下面 §5 的模型对两个 A13 包同时有效。）

---

## 5. 写入原语：把 `rb_erase` 钉到指令（这是本次最硬的部分）

### 5.1 `rb_erase` @ `0xffffffc008a45748`（真码，非源码推理）

```
ldp  x8, x9, [x0, #0x8]        ; x8 = node->rb_right(+0x8)   x9 = node->rb_left(+0x10)
cbz  x9, 0x798                 ; 无左孩子 → 分支 P
cbz  x8, 0x7c4                 ; 只有左孩子 → 分支 Q   ← 形状 A 走这里
```

**分支 Q（只有左孩子）**，逐条语义：

| 指令 | 效果 |
|---|---|
| `ldr x10,[x0]` | `pc = node->__rb_parent_color` |
| `ands x8,x10,#~3` | `parent = pc & ~3` |
| `str x10,[x9]` | **`*(node->rb_left) = pc`** ← 这就是「值写」 |
| `b.eq 0x880` | `parent == 0` ⇒ `*(root) = rb_left` |
| `ldr x10,[x8,#0x10]!` | 读 `parent->rb_left`（判断挂在哪一边） |
| `csel` + `str x9,[x8]` | **`*(parent+0x10 或 +0x8) = rb_left`** ← 连带重连 |
| `mov x11,xzr` | `rebalance = NULL`（**永不做颜色修复**） |

**分支 P（无左孩子，形状 B 走这里）**：
`pc = node->__rb_parent_color`；`parent = pc & ~3`；`*(link∈{parent+8, parent+0x10}) = node->rb_right`。
当 `rb_right == 0` 且 `pc` 为偶（红）时，**rebalance 也为 NULL**。

### 5.2 两种形状的实际副作用（模型输出，`gl_writemodel.py`）

| 形状 | 字段 | 目标写 | 连带写 | 存活条件 |
|---|---|---|---|---|
| **A**（现用于 W1/W2） | `{pc=V, right=0, left=T}` | `*(T) = V` | `*(V+0x8 或 V+0x10) = T` | **V 必须是可写内核地址** |
| **A'**（`V=0x100000000`） | 同上 | `*(T)=V` | **fault @ `0x100000010`** | ☠ |
| **B**（零写） | `{pc=T-8, right=0, left=0}` | `*(T) = 0` | **无** | 只需 `*(T+8) != node` |

⇒ **修正结论**：配方 §2d 写的「写 0 两头堵 ⇒ 互斥」**只对形状 A 成立**。
形状 B 是**一次干净的 8 字节 NULL 写，没有任何连带写**；`;*(T+8)==node` 这个唯一分支
在 `T = task+0x860`（seccomp）时几乎不可能命中 ⇒ **实质上确定性**。
所以 W3「不落地」**不是形状问题**，要往"走查是否真的走到那个节点"去查。

### 5.3 ★ 新发现：`rb_leftmost` 修正让"写完的树"变成我们内容的函数

`rb_erase` 本身不动缓存。但 `rt_mutex_adjust_prio_chain` 里**内联**的两个调用方都做了：

```c
/* rt_mutex_dequeue(lock, w)        @+0x5a0  → cmp [lock+0x10], node ; bl rb_next ; str [lock+0x10] */
/* rt_mutex_dequeue_pi(task, w)     @+0xa38  → cmp [task+0x8a0], node ; bl rb_next ; str [task+0x8a0] */
if (rb_leftmost == node) rb_leftmost = rb_next(node);
```

反汇编实证（call site 2，`0xffffffc0097380f4`）：

```
ldr  x8, [x19, #0x8a0]     ; task->pi_waiters.rb_leftmost      （pi_waiters@0x898，leftmost@0x8a0）
cmp  x8, x28               ; == &waiter->pi_tree ?
b.ne skip
bl   rb_next
str  x0, [x19, #0x8a0]     ; rb_leftmost = rb_next(node)   ← 用【我们的假节点】算
add  x1, x19, #0x898
bl   rb_erase
str  x28, [x28]            ; RB_CLEAR_NODE
```

而 `rb_next(node)` 在我们的形状下返回 **`pc & ~3`**：

- 形状 A ⇒ `rb_leftmost = V`（= 我们那页的地址）→ 下一次 `rt_mutex_top_waiter()` 读 `*(V+0x38)`：
  **落在我们的页上 ⇒ 可控**；
- 形状 B ⇒ `rb_leftmost = T-8`（task_struct 内部的垃圾，例如 `child_task+0x858`）；
- **miss（回收到的不是我们的页）⇒ 假节点内容是页面残留** ⇒ `rb_leftmost` 变成任意值。

`rt_mutex_top_waiter()` 会对它做 `ldr x8,[x0,#0x38]` —— **这正是 `+0x4b8`**。
日志里那一发的 `x0 = 0000007fc19fcf87`（**用户态 VA**）与"页面残留曾属用户空间"完全自洽。

⇒ **`+0x4b8` 的可取证判据**：崩时若 `x0 ∈ [0, 0x0000_ffff_ffff_ffff]`（非内核 VA），
则 `rb_leftmost` 来自**非我们内容的页**；若 `x0` 落在我们页范围内，则形状 A 的 `V` 被正确传播。

### 5.4 `+0x1b0` 的语义（真码）

```
+0x1a0: ldr  x27, [x28, #0x38]   ; x27 = waiter->lock
+0x1b0: ldar w8, [x27]           ; raw_spin_lock(&waiter->lock->wait_lock) 的首指令
        cbnz w8, …   /  casa w8,w2,[x27]
```

⇒ 不是"读 NULL"，而是**在 `waiter->lock` 指向的 `rt_mutex_base` 上取自旋锁**；
`x27 == 0` 只是其中一种（NULL）。**可执行要求**：假 waiter 的 **`+0x38` 必须指向一个我们控制的
`rt_mutex_base`，且其 `wait_lock`（+0）为 0（未上锁）**。这一条此前没有被写成硬约束。

---

## 6. vbmeta / 回滚

| 包 | avbtool | rollback_index | flags | verification disabled |
|---|---|---|---|---|
| A11 | 1.1.0 | **0** | 0 | 否 |
| A13a | 1.2.0 | **0** | 0 | 否 |
| A13b | 1.2.0 | **0** | 0 | 否 |

三个包 `rollback_index` 均为 0 ⇒ 镜像本身**不抬高回滚下限**（Mobvoi 未用 AVB 回滚）。
但**降级是否被拒取决于设备 RPMB 里存的值**，离线测不到 —— 设备到了才能一次问清（见 §8 第 4 步）。

---

## 7. 与 `work/GhostLockApp` 的接口（锁定态唯一路线）

当前链条（读 `work/GhostLockApp/README.md` + `app/src` 现状）：

```
untrusted_app (32-bit, 无特权)
  └─ libghostlock.so (JNI shim)  ──posix_spawn──▶  libghostlock64.so (64-bit static PoC)
                                                     ├─ W1  SELinux enforcing → permissive
                                                     ├─ W2  cred = init_cred  → 子进程 uid 0
                                                     └─ W3  seccomp 摘除      ← ★ 总闸
  └─ Magica (zygotePreloadName → AppZygote, PLT-hook capset) ── setresuid(0,0,0) → 进程 uid 0
  └─ Magisk 30.7 (armeabi-v7a) 资产：会话内 su 通道
```

**W3 为什么是总闸**：Magica 的 `setresuid(0,0,0)` 走的是**我们这个 app 进程自己**；
而 app 域进程全部报 `Seccomp: 2` ⇒ `setresuid` 在 filter 下会取 `SIGSYS`。
`magica.cpp` 装了 `SIGSYS` handler，但**是否足够未验证**（README 的 "Open risk" 原文）。
⇒ **W1/W2 成功但 W3 没摘掉 ⇒ Magica 这条路仍然是死的**。这与 RESULTS-2026-10-04 的
"W3 完整走完 = 0/59" 是同一件事的两个面。

**本次内核分析给这条链的三条可执行接口**：

1. **形状语义表（§5.2）直接替换掉配方 §2d 的推理**。配方说"写 0 与存活互斥"——
   **只对形状 A 成立**；形状 B 是干净零写。若不更正，后续每次会话都会重新推错一次约束。
   W3 保持 `GHOSTLOCK_W3_MODE_VALUE=0`（= 形状 B）是**正确**的。
2. **把 `rb_leftmost` 变成观测而不是抽签**。写完一笔后读：
   - `task->pi_waiters.rb_leftmost` @ `task+0x8a0`（`rt_mutex_dequeue_pi` 用）
   - `lock->waiters.rb_leftmost` @ `lock+0x10`（`rt_mutex_dequeue` 用）

   离线可预测值 = **`pc & ~3`**（形状 A ⇒ `V`；形状 B ⇒ `T-8`）。
   实测吻合 ⇒ `+0x4b8` 从"KERNEL-PANIC-01 类抽签"降级为**可预测的确定现象**。
3. **假 waiter 的 `+0x38` 必须指向我们控制的 `rt_mutex_base`，且 `wait_lock`(+0)=0**（§5.4 的 `+0x1b0`）。
   这是此前没被写成硬约束的一条。

**约束（Steve 2026-10-05 明确）**：bootloader 保持锁定（解锁仅应急）；不写 `persist`；设备必须仍可用。
⇒ 一切留在内存里（Magica 本身即如此），这条路线与约束相容，**应继续在 `work/GhostLockApp` 上推进**，
不要另起工作树。

---

## 8. 本次产出的脚本（可复跑）

| 脚本 | 作用 |
|---|---|
| `work/fwota/unpack_boot.py` | 解析 boot header v0–v4，抽出 `kernel.img`，判压缩、抓 `ARM\x64` 魔数 |
| `work/fwota/ota_forensics.py` | 内核字节差集 + 逐符号映射；vbmeta 头/描述符解析 |
| `work/fwota/symdiff.py` | 按 kallsyms 符号统计差异字节（定位"哪些函数变了"） |
| `work/fwota/instrdiff.py` | 把差异按**指令类别**分成「重定位 / 语义」——§4 的判据 |
| `work/fwota/gl_writemodel.py` | `rb_erase` + **调用方 `rb_leftmost` 修正**的形状模型（补上了前人漏掉的一段） |

> 前置素材（前人已建，出处本次已证实为 A13b）：`work/fw/vmlinux.elf`、`nm.txt`、`full.txt`、
> `rb_erase.txt`、`remove_waiter.txt`、`emulate_rb_erase.py`（**该模拟器只建模了 `rb_erase` 本身，
> 未含 §5.3 的 leftmost 修正**，其"形状 B 只写一个 0"的结论与本次一致）。

---

## 9. 设备到时按这个顺序做（每步都可判真假）

1. **只读固件核对**：`sha256` 设备 `/proc/version` 与 `ro.build.fingerprint`；确认 = A13b。若不是，
   用对应包重抽内核再跑 `symdiff.py`（同一套脚本，不依赖设备）。
2. **把 §5.3 变成观测**：在 payload 里把 `rb_leftmost` 修正后的值也打出来（或由 witness 读
   `task->pi_waiters.rb_leftmost` @`+0x8a0`），**验证** `rb_leftmost == pc & ~3`。
   这一条一旦成立，`+0x4b8` 的成因就从"抽签"变成"可预测"。
3. **W3 改查节点可达性，而不是改形状**（形状 B 已证明是干净零写）：
   判据 = 写前后读 `child_task+0x860` 的 `mode` 是否从 2 → 0。若不变，说明走查没落到该节点，
   去查 spray/reclaim 的落点，而不是继续调 value。
4. **（仅在决定启用应急解锁时）** `fastboot getvar` 全量（`unlocked`、`current-slot`、rollback 相关）、
   `ro.boot.verifiedbootstate`；用来判定 A11 工厂包这条应急道是否真的通。**平时不做这一步。**
5. **冷机门禁**照上游（同构建复跑 N 次记率），不要用单发结果归因代码 —— 这一条本项目已违反过两次。

---

## 10. 未做 / 未决（诚实注记）

- 未接入设备，**未做任何写入**；§5 全是静态结论。
- **A11 的 `new.dat.br` 未解包**（brotli），因此没进 A11 的 `system/vendor`；
  目前不需要（A11 已判定不可刷）。
- `abl/xbl` 加密，**未判定解锁能力**。
- BTF 未重新完整导出（前人 `offsets.h` 已给出全部需要的字段，且已与本次反汇编交叉一致：
  `task_pi_waiters=0x898`、`rb_leftmost@0x8a0`、`task_pi_blocked_on=0x8B0` 与 §5.3 的真码逐项吻合）。
- `rb_erase` 的**双孩子分支**未建模（我们的形状不触发），未当结论用。
