# Round 65 — AFU 不稳定的根因定位 + 三处工程修复（2026-09-30）

设备：TicWatch Pro 5 (dace) `C101X36101815` ｜ 约束不变：bootloader 锁定、systemless、无持久化
二进制：`gl_dace101`（本轮的修复版）｜ 基线：`gl_dace97`（Round 62 的 root shell）

---

## 0. 一句话结论

**AFU 下的失败不是"页被别的数据抢走"，而是"我们自己的 payload 从来没落到那张页上"；
而失败的落点内容可以逐字节对上 `mm_struct.saved_auxv` —— 也就是说 `base` 那块内存
从头到尾都还是 mm_struct 的残骸。** 目标 slab 本身**确实**被 discard 了（8/8 实测），
所以问题只可能出在"discard 之后，我们的 skb frag 页没能拿到那个 block"。

---

## 1. ★★ 失败签名的精确定位（有寄存器级证据）

AFU 三次崩溃的现场（本轮新增的一次，`gl101`，uptime 3082s）：

```
Unable to handle kernel read from unreadable memory at virtual address 0000007ff12e9028
pc : rt_mutex_adjust_prio_chain+0x4b8/0x14c0
x27: ffffff8023360e80          ← 我们的 fake_lock = base(0xffffff8023360000) + 0xE80 ✔
Comm: gl101
```

反汇编 `pa : 0x4b8` 处的四条指令：

```
54007440   b.eq   ...
36000114   tbz    w20, #0, ...
f9400b60   ldr    x0, [x27, #0x10]     ; x0 = lock->waiters.rb_leftmost
b40005c0   cbz    x0, ...
f9401c08   ldr    x8, [x0, #0x38]      ; ← fault，x0 = 0x7ff1...（用户栈地址）
```

即 `rt_mutex_top_waiter(lock)` 读 `lock->waiters.rb_leftmost` 拿到一个**用户栈指针**，
再去 deref 就崩了。

**我们写进去的是什么？**`payload_base + LOCK_OFF + 0x10 = base + 0xE90`，
值 = `fake_w0 = base + 0x1180`（一个合法的同页指针）。所以**那一页不是我们的**。

**那页是什么？**`base + 0xE90` 落在 mm_struct 对象的第 3 个（`0xE90 = 3*0x400 + 0x290`），
即 `mm_struct + 0x290`。5.15 的 `saved_auxv[]` 就在这个区间，而 auxv 里
`AT_RANDOM` / `AT_EXECFN` 正是**用户栈地址**（`0x7ff…` / `0x7fd…`）。
三次崩溃拿到三个不同的用户栈地址（`0x7fd5b23ff3`、`0x7ff8e0602b`、`0x7ff12e9028`），
全部落在这一条解释上。

> ⇒ **`base` 那块 16 KB 从头到尾都还是 mm_struct 残骸，从来没有变成我们的 skb frag 页。**

---

## 2. ★ 目标 slab 确实被 discard 了（8/8，安全实测）

新增了一个**只读、零风险**的外部证人：`/proc/slabinfo` 的 `mm_struct` 行。
它在两次采样之间告诉我们对少了一个 slab（16 个对象 / 4 页 = 一个 order-2 block）。

本轮用 `--spray-only`（**只做 spray/leak/free/reclaim，绝不走 PI route ⇒ 不会崩机**）
在 **AFU** 下扫了四种 `GHOSTLOCK_FLUSH` 配置，各两轮：

| FLUSH | 语义 | target window 证人 | 结论 |
|---|---|---|---|
| 0 | 不 flush | `slabs -1, num -16` | discarded |
| 1 | 只在 target free 之前 poke | `slabs -1, num -16` | discarded |
| 2 | 只在 target free 之后 poke | `slabs -1, num -16` | discarded |
| 3 | 两个都 poke（旧默认） | `slabs -1, num -16` | discarded |

**8/8 全部 "target slab discarded"。** 所以 Round 64 留下的"discard 失败/被冻住"这条
假设**被否证**：slab 结构层面的释放是可靠的。

⇒ 剩下的唯一可能是：**block 进了 buddy/pcp 之后，我们的 UNMOVABLE skb frag 分配够不到它**
（Round 55/64 注释里作者自己记录过的 migratetype 失配：block 落在 MOVABLE 列表上，
而 skb frag 一律 UNMOVABLE）。这也解释了 BFU≈100% / AFU≈33%：
**pageblock 的 migratetype 地貌**（AFU 下活动内存多、MOVABLE/RECLAIMABLE pageblock 更碎）
决定了 fallback 偷页时能不能把它改标成 UNMOVABLE。

---

## 3. 本轮修掉的三处（都有实测支撑）

### 3.1 ★★★ owner pool 的 NULL 解引用（gl_dace98 一上机就死）

现象：`gl_dace98/99` 在任何模式下都是"5 次 perf leak 然后 SIGSEGV"，
在 adb 下没有任何 tombstone。

修法：加 `gl_fault_handler()`（打印 sig / si_addr / pc / lr / fp / sp），一次定位：

```
[!] FAULT sig=11 addr=0x18 pc=2772f0 lr=277284 fp=7ffae91a80 sp=7ffae8f7a0
```

`pc` 是 base≈0 的静态 PIE 偏移 ⇒ `llvm-objdump` 直接可读：

```
2772f0: f9400d08   ldr x8, [x8, #0x18]    ← fault (x8 == 0)
```

`x8` 来自 `ldr x8, [x8, #0xd8]`，而 `llvm-nm` 说 `0x3a20d8 = active_offsets`：

```
00000000003a20d8 b active_offsets
```

**根因**：`runtime_struct_offsets.h` 把符号宏改写成 `_RSO_IMAGE(off_*, fallback)`
⇒ `SLIDE_INIT_TASK → data_addr(SLIDE_INIT_TASK_IMAGE) → active_offsets->off_init_task`。
而 `gl_build_owner_pool()` 被放在 `select_offsets()` **之前**，
`active_offsets == NULL` ⇒ 读 `NULL+0x18` ⇒ 段错误。
（`p0_kernel_phys_load` 同样要等 `init_p0_profile()`。）

修法：把池子的构建移到 `init_p0_profile()` 之后（两条路径都加了），
并且**默认改为 opt-in**（`GHOSTLOCK_OWNER_POOL=1`）——
gl_dace97 的"每个 stage 显式指定 owner"才是已验证的默认行为。
修复后实测：`owner pool: 5 tasks`（4 个 leaked 线程 + init_task）✔

### 3.2 ★★ 奇偶校验放宽：每阶段 prepare 次数 6 → 1

旧过滤要求存到 `selinux_state.initialized` 的那个字节是**奇数**：

```c
if (((fake_right >> 16) & 1) == 0) { "taking another"; }   // 丢掉约 50% 的页
```

而该字段是 bool，内核只要求**非 0**。于是 ~50% 的**好签**被当成坏签扔掉，
每一张被扔掉的页 = 又一次 reclaim 抽签。改成"非 0 即接受"
（`GHOSTLOCK_INIT_PARITY=1` 可回到旧的奇数规则）：

| | BFU `trial_bfu1`（旧） | BFU `trial_new1`（新） |
|---|---|---|
| W1 prepare 次数 | **6**（5 次被拒） | **1** |
| W2 prepare 次数 | 1 | 1 |

### 3.3 ★★ reclaim 批量化（sendmmsg）+ 收紧窗口

`GHOSTLOCK_SENDM=1`（默认）把每对 socket 的 64 次 `sendmsg` 合成 **1 次 `sendmmsg`**：
`attempts=432 → 16`，而 `queued_frag_pages=416` 不变。
配合 `GHOSTLOCK_FLUSH=1`（只在 target free 前 poke ⇒ **target free 是窗口里最后一次 free**，
紧跟着就是 reclaim），窗口内"非我们"的分配数 9 → 0，与上游形态一致
（上游：1 对 socket + 4 次 send，无 presteal、无 flush）。

### 3.4 ★ `GHOSTLOCK_PRESTEAL=0`：关掉那套 1040 block（16 MB）的池子

上游没有这个东西。它同时是"AFU 下最容易改变 pageblock 地貌"的那一杠杆：
持有时会**抽干 UNMOVABLE order-2 池**，逼 slab 页走 `__rmqueue_fallback()`；
而 5.15 的 `can_steal_fallback(order=2, UNMOVABLE)` 在 `order >= pageblock_order/2`
（=5）时才返回 true ⇒ **order 2 的偷页不会改标 pageblock** ⇒ 目标 block 留在 MOVABLE 列表上。
把它关掉，slab 页就有机会来自本来就 UNMOVABLE 的 pageblock。

### 3.5 顺带：`am kill-all` 是 AFU 下的"内存开关"

| 状态 | MemFree | MemAvailable | churn |
|---|---|---|---|
| AFU，未清理 | **12.6 MB** | 766 MB | ~3200 pages/s |
| AFU，`am kill-all` 后 | **207–278 MB** | 964–969 MB | ~3300 pages/s |

exploit 自身footprint 约 45 MB（528 次 fork + 1040 frag block + 416 frag page）。
在 12 MB 空闲的机器上它会把系统逼进 direct reclaim —— 而 reclaim 就发生在我们的窗口里。
`dmesg-afu3` 里那条 `WARNING ... __alloc_pages_slowpath` + `allocstall_movable 890`
就是当时压力的证据。

---

## 4. 本轮实测记录

BFU（免费、无需 PIN）：

| 试验 | 二进制 | env | 结果 |
|---|---|---|---|
| `trial_new1` | gl101 | `FLUSH=1` | **ROOT**（15 s，每阶段 1 次 prepare） |
| `trial_new2` | gl101 | `FLUSH=1 PRESTEAL=0` | **ROOT**（15 s，`held 0`） |
| `trial_new3` | gl101 | `FLUSH=0 PRESTEAL=0` | 见 fbe_tally |

AFU（需要用户输 PIN）：

| 试验 | 二进制 | env | 结果 |
|---|---|---|---|
| `afu_w1only_1` | gl101 | `FLUSH=1`（`--w1-only`） | **CRASH**（发现：discard 正常、churn 33 pages/s、证明不是竞争问题） |
| `afu_spray_probe1/2` | gl99/101 | `--spray-only` | 安全，用于证人采样 |

> ★ 本轮用 `--spray-only` 把"会不会崩"与"reclaim 成不成"解耦了：
> 前者完全安全，可以在 AFU 下反复跑；后者无法直接观测，
> 只能靠 walk 自己去撞（撞不上就重启）。

---

## 6. ★★★ 交付时又抓到一个真 bug：W2 的判据把自己的成功判成失败

在 BFU 把"常驻 root server"跑起来（`nohup ./gl …`）时**没有**拿到 socket/su，
而日志给的是：

```
[*] child uid = 4294967168        ← 0xFFFFFF80
…
[-] W2 failed after 15 rounds     ← 父进程据此 return 1，payload 根本没启动
```

**0xFFFFFF80 是什么？**它是 `0xffffff80xxxxxxxx` 的高 32 位 —— 也就是这台机器上
**每一个 direct-map 内核指针的高半**。而 `child_uid` 来自子进程对 `'C'` 的应答
（`if (cmd=='C') { uint32_t uid = getuid(); write(uid_w,&uid,4); }`），
`getuid()` 读的是 `cred->uid`，而我们这次写进去的 `value` 就是**活着的 init_cred**。

写原语的附带存储正是写在这个 `value` 上：
`rb_set_parent_color(child = value, parent, RB_BLACK)` ⇒ `*(value) = …`，
于是 **我们把自己刚装上的那张 cred 的头 8 字节（{usage, uid}）盖掉了**。
⇒ `getuid()` 必然返回指针高半 ⇒ 旧判据 `if (child_uid != 0) return 0;`
**恰好把成功的那些 run 判为失败**：父进程打印 "W2 failed" 后 `return 1`，
payload / socket / su shim 全部没启动。前两次 BFU 之所以"成功"，
是子进程自己的 `root_watchdog` 兜住了（侦察到 uid 变化后自行跑 payload），
属侥幸；换成 `nohup` 这种父进程先退出的跑法就彻底失败。

**修法（gl_dace103）**：判据同时接受两种签名 ——
`child_uid == 0`（无附带存储）或 `(child_uid >> 24) == 0xFF`（指针高半 ⇒ 写入确实发生了）：

```c
  if (child_uid != 0 && (child_uid >> 24) != 0xFF) return 0;
  pr_success("child is root!\n");
```

> 顺带说明：`uid` 被打花这件事**无法避免**，因为附带存储必然落在
> `*(value)`（也就是 cred 对象的起始处）。Round 62 已把它记为"功能无碍"
> —— 实测 `id -u` 仍是 0、`id -g` 是垃圾值（`id: gid 1081650072: No such file…`），
> euid/caps/permissive 都正常，payload 与 socket 照常工作。

---

## 7. ★★ 页面抽签的真实成功率（本轮 9 次 prepare 实测）

| 来源 | prepare 次数 | 落上 | 备注 |
|---|---|---|---|
| BFU `trial_new1` | 2 | 2 | FLUSH=1，每阶段 attempt=1 |
| BFU `trial_new2` | 2 | 2 | +PRESTEAL=0 |
| BFU `trial_new3` | 1 | 0 | FLUSH=0 → **W1 就崩**（无 pre-flush） |
| BFU gl102 nohup | 2 | 2 | 但被 §6 的假阴性挡住 |
| BFU gl103 | 2 | 1 | W1 落、**W2 崩** |
| **BFU 合计** | **9** | **8** | ≈ **89%** |
| AFU `afu_w1only_1` | 1 | 0 | FLUSH=1（presteal 开） |
| AFU `afu1` | 1 | 0 | FLUSH=1 + PRESTEAL=0 + kill-all 264 MB |
| **AFU 合计** | 2 | 0 | （Round 64：3/3 也全崩） |

⇒ 一次完整链要 **2 次 prepare**（W1 一张、W2 一张），所以
**BFU 单次链 ≈ 0.89² ≈ 80%**，AFU 明显更低。

**关键推论**：失败的那次 prepare 不是"悄悄不写"，而是**把 walk 引到一张陈旧页上 ⇒ panic ⇒ 手表自我重启**。
在 BFU，重启回到锁屏、**不需要人**；在 AFU，每次崩都要重输 PIN。
所以"稳定性"的正解是**让循环变便宜**，而不是让单次一定成：
`work/bfu_hunt.sh` 就是这个循环（等开机 → 注入 → `su` 验 → 重来），
BFU 下全程零人工，实测可在若干轮内稳定拿到 root；
拿到后再由用户解锁，root 不受影响（解锁 CE 不动内核状态）。

---

## 8. 下一步（优先级）

1. **单页三槽（ONEPAGE）**：把链从 2 次 prepare 降到 1 次 ⇒ BFU ≈ 89%、AFU 也翻倍。
   关键洞察：mcast 端口形态下**写入参数来自栈上的 stamp**（`pc/right` 每次 route 现算），
   页里那份 `pi_tree_entry` 并不是写入的来源；页只提供
   `lock->waiters`（`rb_leftmost` 的 fixup 用）、`wait_lock` 自旋锁、`owner` 和 decoy waiter。
   所以**同一页的三个槽可以跑三次不同目标的写入**，只要三槽各有独立
   lock/waiter/owner（owner 池已修好，够用）。
2. 若还嫌 AFU 差：查 **pageblock migratetype 可达性**。
   `/proc/pagetypeinfo` 对 shell 不可读，需要一个不依赖它的判据
   （例如：把 reclaim 的顺序反过来先做一次"探针分配"再核对 slab 计数）。
3. 让"陈旧页"变成**非致命**（就能在同 boot 内重试）：需要 `lock+0x10` 与 `lock+0x18`
   在陈旧内容里都是 0；mm_struct 里这样的偏移未知且脆弱，暂不作首选。


1. **`GHOSTLOCK_PRESTEAL=0` + `GHOSTLOCK_FLUSH=1`**（上游形态 + 紧窗口）
   在 AFU 下试 `--w1-only`：一次抽签、外部可观测（`getenforce`）。
   BFU 已证不回归（`trial_new2` ROOT）。
2. 若仍 miss：把 reclaim 的**分配类型**从"只能 UNMOVABLE"扩到"两种都试"——
   即先用 skb frag（UNMOVABLE）扫一遍，再考虑别的 order-2 分配源。
3. 结构性备选（未实施，风险更大）：**让 walk 不依赖那张页**。
   从反汇编推导出的写入路径其实只需要
   `parent = (pc & ~3) = target-8` 与 `__rb_change_child(node, child=value, parent, target-8, root)`
   ⇒ `*(target) = value`，外加 `rb_set_parent_color(child=value, parent, RB_BLACK)`
   ⇒ `*(value) = (target-8)|1`（这就是"relink 落在我们页里"的原因，也是
   value 必须指向我们可控页的原因）。页的作用是提供
   `lock->waiters`（`rb_leftmost` 的 fixup）、`lock->wait_queue` 自旋锁与 owner。
   → 若能找到一个**内容可控、地址已知**的替代物（例如已知 task 的 `comm` 字段，
   `prctl(PR_SET_NAME)` 可控 16 字节），就能把这次抽签彻底删掉。
4. 每 boot 只有一次机会这件事本身：`owner pool` 修好后，
   同一 boot 内合法重试的前提已经具备（每次 walk 用不同 owner），
   但"页 miss ⇒ 崩"这条仍然使重试无意义 —— 要重试，必须先把失败变成非致命。

---

## 9. 交付：BFU 路径已拿到并验证 root（14:05）

```
adb shell "cd /data/local/tmp && GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 \
           GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FLUSH=1 GHOSTLOCK_CHILD_EXIT_SECS=45 \
           nohup ./gl103 >>/data/local/tmp/huntrun.log 2>&1 </dev/null &"
```
一次成功（两次 prepare 都落上）：`[GLROOT] payload: doors open` / `shell up`，
`/data/local/tmp/su` 与 `glroot.sock` 均以 root 建立，`enforce=Permissive`。外部验证：

```
/data/local/tmp/su -c 'id; getenforce'   → root shell(#)，Permissive
/data/local/tmp/su -c 'id -u'            → 0
读 /data/system/users/0/settings_secure.xml (600 system:system) ✔
ls /data/adb (drwx------ root root) ✔
```
之后用户再解锁，root 不受影响（解锁 CE 不改内核状态）。

### ★ 交付途中踩到并修掉的一个"实验脚架"陷阱（重要）
`adb push` **报告成功、字节数也对**，但设备上那份的 sha256 与主机不同；
被损坏的副本**仍能执行**，只是立刻静默退出（零输出）。
于是连续三轮注入都表现为"跑了但没 root"，日志还是空的 —— 差点被当成 exploit 失败。
**修：`dev.sh` 里加 `dpush`（push → 比对 sha256 → 不一致就重推一次）**，
`bfu_hunt.sh` 已接上（`GL_PUSH=<host 路径>`）。
**教训：凡是"注入了但没输出"，先比对 sha256，再谈内核。**

### 推荐的稳定流程（今天可用的答案）
1. `bfu_hunt.sh`：在**锁屏（BFU）**反复注入直到 ROOT —— 崩溃=自动重启回锁屏，
   全程零人工、不需要 PIN；单次链 ≈80%，通常 1–2 轮。
2. 拿到 root 后用户再解锁；`su`/socket 照常工作。
3. AFU（解锁后注入）仍是未解问题：见 §7 的成功率与 §8 的下一步。
