# Round 72 — 给链路装上「页归属」证人，并在 BFU 上复现 AFU 故障

日期：2026-10-01 02:39–03:10　设备：TicWatch Pro 5 / dace / 5.15.144-android13-8-gc8ae98590581-ab151

本轮的目标不是"再试一个参数"，而是把**整条链路里唯一没有证人的环节**补上，然后用它把
AFU 的失败在 BFU 上复现出来 —— 这样才谈得上"顺着触发链路往下走"。

---

## 0. 先把上一轮的结论钉死

Round 71 结束时留下的两个候选（`PRESTEAL_HOLD=1`、按上游逐行重写）本轮都没有再盲试，
而是先去补观测量。补上之后发现：**上一轮用来解释 AFU 的那些量，AFU 和 BFU 根本没差别。**

---

## 1. 新增：`[state]` 自述行（`log_machine_state()`）

没有任何一轮日志记录过"这一跑到底是不是 AFU"。Round 71 整轮白跑的根源就在这里。
现在启动横幅会多打一行（`util.c`，实测样本）：

```
AFU: state ce=true  procs=394 memfree=349316 kB zone_free=87329  pcp_sum=997  pcp_max=326 batch=63 high=452 mm_struct=320/23/260
BFU: state ce=?     procs=432 memfree=273176 kB zone_free=68294  pcp_sum=1129 pcp_max=438 batch=63 high=452 mm_struct=224/14/224
```

AFU 判据：vold 属性 `sys.user.0.ce_available`（由外部 shell 用 `getprop` 通过
`GHOSTLOCK_CE` 传入，因为静态 native 二进制拿不到 property area）；数值部分是无条件打的。

> **顺带一个必须记下来的坑**：`/data/local/tmp/afu_seed.sh` 在推送时 `sha256` 校验通过，
> 但设备两次硬重启后变成**全 0 字节**（`seedout*.txt` 全空、`sh -x` 零输出）。
> 所以 `dpush` 的哈希校验只保证"推的瞬间是对的"，**每次跑之前要重新看一眼内容**
> （`head -2`），不能只看推送时的哈希。

---

## 2. 证人的 PFN 换算一直是错的（真 bug，已修）

`verify_payload_page()` 用
```c
pfn0 = (base - DIRECT_MAP_BASE) >> 12;
```
索引 `/proc/kpageflags`。但 arm64 的线性映射不是从物理 0 恒等：

```
__virt_to_phys(va) = (va & ~PAGE_OFFSET) + PHYS_OFFSET      PHYS_OFFSET = memstart_addr = 0x40000000
pfn = ((va - DIRECT_MAP_BASE) >> 12) + 0x40000
```

两条独立证据：

| 证据 | 值 |
|---|---|
| `/proc/zoneinfo` `start_pfn` | `262144` = `0x40000` = 1 GiB >> 12（本机唯一 populated zone）|
| `/proc/self/pagemap`（本进程一个匿名页）| `pfn=0xb8652`（2.88 GiB），而 `MemTotal` 只有 1774 MB |

⇒ 少加 `0x40000` 时读的是**物理上差 1 GiB 的另一页**，这正是早先 pagectl 看到
"连续 11 个 pfn 都是 `0x100000000`" 的原因。**修复后证人第一次真的读到了目标页**：

```
BFU, 正常形态（base 确实被我们 reclaim 到）：
pfn=80f8c * flags=0000000000008000  slab=0 buddy=0 chead=1 ctail=0   <-- 我们的 order-2 compound frag 页
pfn=80f8d   flags=0000000000010000  ...                      ctail=1
pfn=80f8e   ...                                              ctail=1
pfn=80f8f   ...                                              ctail=1
```

`chead + 3×ctail` + `slab=0 buddy=0` = `skb_page_frag_refill(order 2, __GFP_COMP)` 的签名。
**这是整条链路第一次有了"页是我们的"的独立证据。**

---

## 3. BFU 上读到的分配器真值（root，`/proc/pagetypeinfo`）

```
Page block order: 10         <-- 4 MB，不是 2 MB
Pages per block:  1024

Free pages per migrate type at order   0    1    2    3    4   5   6  7  8  9 10
  Unmovable                          2934 2111 1284  594  574 216  54 11  4  5  7
  Movable                            2366 1521  804  396  180  68  20 10  0  1  7
  Reclaimable                           0    1    2    4    1   0   0  1  0  1  0
  CMA                                2607 1873 1253  826  405 226  88 39  9  1  5

Number of blocks:  Unmovable 132 | Movable 294 | Reclaimable 16 | CMA 66
```

**BFU 下 `free_area[Unmovable][2]` 有 1284 页 ≈ 321 个空闲 order-2 块**，而且
order 3..10 也有大块。这解释了两件事：

1. BFU 里 slab 分配**直接**拿 UNMOVABLE 链表 → 目标 slab 的 pageblock **天然是 UNMOVABLE**
   （`free_unref_page_prepare()` 按 *pageblock* 的 migratetype 归档，`order_to_pindex(mt, order)`）。
2. 即使把 UNMOVABLE 抽干，`__rmqueue_fallback()` 也能偷到一个**大块**，而
   `current_order >= pageblock_order(10)` 时 `change_pageblock_range()` 会把**整个 4 MB
   pageblock 改标成 UNMOVABLE** —— 自愈。

---

## 4. 实验：在 BFU 上复现 AFU（成功）

三个新开关（`GHOSTLOCK_PRESTEAL_PAIRS`、`GHOSTLOCK_BALLOON_MB`），加上 `--spray-only`
（本来就存在，且**在 AFU 上跑到底也不会崩**，是一个安全的可重复 AFU 探针）。

| # | 环境 | 配置 | 目标 slab | 证人（kpageflags） |
|---|---|---|---|---|
| 1 | BFU root | 默认 | discarded ✓ | **ours**（chead+3 ctail, slab=0 buddy=0）|
| 2 | BFU root | `PRESTEAL_PAIRS=150`（held 3900 块 ≈ 61 MB）| discarded ✓ | **ours** |
| 3 | BFU root | 2 + `BALLOON_MB=250` | discarded ✓ | **NOT ours：`slab=1`** |
| 4 | **AFU** | `PRESTEAL=0` | discarded ✓ | （无 root，无法读）→ 首步 walk panic |
| 5 | **AFU** | `PRESTEAL=2`（D4 种子）| discarded ✓ | → 首步 walk panic |
| 6 | **BFU** | `PRESTEAL=2`（D4 种子）| discarded ✓ | → **W1 OK，W2 panic**（比默认更差）|

实验 3 的证人输出：

```
[*] [spray] balloon: 250 MB held resident (movable)
[*] [spray] order-2 pool: held 3900 frag blocks across 150 pairs (presteal=1)
[*] [slab] target window: mm 1264->1248 (-16) slabs 79->78 (-1) -> target slab discarded
[verify] pfn=9227c * flags=0000000000010080  slab=1 buddy=0 chead=0 ctail=1
```

**`slab=1` ⇒ `base` 那块页仍然是活的 slab 页 —— 与 AFU 首步 panic 的读到的内容完全同型。**

---

## 5. 由此得到的两条硬结论

### 5.1 `prepare_kernel_page ok` + "target slab discarded" **都不足以证明页是我们的**

实验 3 同时满足"目标 slab 被丢弃"（mm slab 79→78、act -1）**和** "页不是我们的"。
也就是说，**全局 slab 计数掉了 1，只说明有个空 slab 被 `discard_slab()` 了，并不保证
被丢弃的就是 `base` 那一块**（可能是泄漏子进程的 slab 在别处被回收，而 `base` 指向的
页另有归属）。Round 71 把"discarded"当成成功判据，是这次绕远的直接原因。

### 5.2 AFU 的差别**不是**内存多寡、不是负载、不是干扰

`[state]` 行把这条彻底堵死了：

* AFU 失败那一跑：`zone_free=87329`（≈341 MB）、`procs=394`、`pcp_sum=997`
* BFU 成功那一跑：`zone_free=68294`（≈267 MB）、`procs=432`、`pcp_sum=1129`

**AFU 比 BFU 还空闲。** 所以"忙/低内存/射频干扰"三个假设全部出局，剩下来的是
**页在窗口里被第三方拿走的概率**，而它由机器上 `kmalloc-4k`（slabinfo: 8 对象/8 页 = **order 3**）
这类高频 cache 的活动决定 —— 与进程数、空闲内存都不同阶。

---

## 6. 当前最强的根因假说（H3，可证伪）

> 被释放的 order-2 mm_struct slab 块，**在窗口里跟邻居合并成 order-3，然后被
> `kmalloc-4k` 之类 order-3 的 cache 拿走**。于是我们的 order-2 skb frag 无论分配多少次
> 都取不到它 —— 因为那块页**根本不是空闲的**。

支持证据：实验 3 的 `base` 落在 **order-3 复合页（chead 在 pfn 92278，base 在 9227c，即
第 5 页）且 `slab=1`**；`kmalloc-4k` 正好是 8 页/slab。

**判据（下一轮直接测）**：
* 若 H3 成立 —— 在 BFU 的 balloon 试验台上，**把 `close(memfd_leak)` 与第一次 frag 分配之间的
  窗口压到极限**（例如先用 `GHOSTLOCK_SENDS=0` 观察，再改成一进窗口就先做一次 order-2 分配占位）
  应当能让证人翻回 `ours`；反之若反复仍是 `slab=1`，H3 不成立。
* 另一个独立判据：窗口内**没有任何 mm_struct 分配**（不放走 mm 缓存的空 slab 给邻居合并的机会）。
* 反证条件：如果人为在窗口里制造大量 `kmalloc-4k` 分配而失败率不变，则 H3 错。

---

## 7. 被证伪的东西（写下来免得再走一遍）

| 机制 | 结论 |
|---|---|
| **D1 `presteal` 的必要性** | `PRESTEAL=0/1/2` 在 BFU 都能走完 W1；AFU 三种形态全部首步崩 ⇒ 不是 AFU 的杠杆 |
| **D4「在 spray 前播种 UNMOVABLE 池」** | 已实现（`GHOSTLOCK_PRESTEAL=2`）并实测：**AFU 崩；BFU 上 W1 过、W2 崩** ⇒ **有害**，默认不开 |
| **"AFU 因为内存紧张/碎片"** | `[state]` 实测 AFU `zone_free=87329` > BFU `zone_free=68294` ⇒ **否** |
| **"AFU 因为后台 churn/射频"** | Round 71 §9 已否；本轮 `[state]` 再次佐证 |
| **reclaim 广度不够** | 1248 frag 页在 AFU 每次都排满、`last_errno=0`，仍取不到 ⇒ 不是广度问题（与端口原注释一致）|
| **kpageflags 不可用 / 需要校准** | **可用**，只是 pfn 少加了 `0x40000`；修好后直接读出 `chead/ctail/slab/buddy` |

---

## 8. 设备状态

```
BFU / RUNNING_LOCKED，root listener 在位（/data/local/tmp/glroot.sock，gl130 默认形态跑出来的）
/data/local/tmp: gl112..gl132、bfuroot.sh、afu_seed.sh、getroot.sh、chain*.sh、glroot.hook.sh
unlabeled = 0
```

`gl132` = `gl130` + `GHOSTLOCK_PRESTEAL_PAIRS` + `GHOSTLOCK_BALLOON_MB`（试验开关，默认关闭）。
`gl130` = 本轮基线（`[state]` 行 + 证人 pfn 修复 + `PRESTEAL=2`）。

---

## 9. 追加（03:1x）：设备「界面无响应」的真因 —— **init 死了，不是内存**

用户报告屏幕无响应。上一轮（round 71 §8.4）把同一症状归因于"解锁后 `MemFree` 只有 17 MB"。
**这次是 754 MB 空闲照死不误，所以那个归因是错的。**

### 9.1 现场

| 检查 | 结果 |
|---|---|
| `MemFree` / `MemAvailable` | 772 700 kB / 1 386 976 kB（**内存充足**）|
| `SwapFree` | 1 572 348 kB（swap 全空）|
| `top` CPU 行 | `400%cpu 13%user 10%sys 371%idle`（**CPU 空闲**）|
| `dumpsys power` / `window` / `activity` | **全部空输出** |
| `ps -A` | **`system_server`、`zygote`、`systemui` 全都不存在**；只剩 `surfaceflinger` 和 vendor 服务 |
| 内核 `dmesg` | 干净（只有 healthd 刷屏），**没有 oops** |

### 9.2 崩溃链（`logcat -b crash`）

```
10-01 02:58:26.886  2485  2485 F libc : Fatal signal 6 (SIGABRT), code -1 (SI_QUEUE) in tid 2485 (init), pid 2485 (init)
10-01 02:58:27.412  2485  2485 F libc : crash_dump helper failed to exec, or was killed
10-01 02:59:19.479  1453  1528 E AndroidRuntime: *** FATAL EXCEPTION IN SYSTEM PROCESS: PowerManagerService
    java.lang.RuntimeException: failed to set system property
        at android.os.SystemProperties.native_set(Native Method)
        ...
        at com.android.server.power.PowerManagerService.updateGlobalWakefulnessLocked
```

`/data/system/dropbox/`：

```
system_server_wtf@…: android.util.Log$TerribleFailure: No service published for: appwidget
system_server_wtf@…: android.util.Log$TerribleFailure: No service published for: search
system_app_wtf@…   : Data directory doesn't exist for package com.google.wear.services   <- CE 未解锁的正常 BFU 现象
```

**因果链**：`init` (pid 1) `abort()` → **property service 随之消失** →
system_server 每次 `SystemProperties.set()`（`PropertyInvalidatedCache.setNonce`）都抛
`RuntimeException` → `*** FATAL EXCEPTION IN SYSTEM PROCESS` → 崩溃重启循环 →
没有 zygote / SystemUI → **屏幕无反应**。

init 是 pid 1，**没有就地恢复的办法，只能重启**。

### 9.3 时间相关性与当时的 SELinux 状态

* `bfuroot.sh` 的**完整 W1+W2** 在 BFU 上跑完（留下 permissive）约在 02:57；
* `init` SIGABRT 在 02:58:26；
* 死机时：`enforce=0`、**`checkreqprot=1`**（两者都是 W1 那一次 8 字节存储的痕迹）。

**候选机制（未证）**：W1 写的是 `selinux_state` 中 `enforcing` 起始的 8 个字节，值 `base+0x100`
→ `[00][01][base>>16][ff][ff][ff][80][ff]`。也就是 `enforcing=0`、`checkreqprot=1`、
`initialized=<非0>` 之外，**紧接着的 `policycap[]`（5 字节）被写成 `ff ff ff 80 ff`** ——
如果本机布局里 `policycap` 恰好跟在 `initialized` 后面，那就是"所有 policy capability 被打开"。

**判据（下一轮）**：只跑 `--w1-only`（不走 W2、不起 root payload），看 init 是否仍会死。
若是 ⇒ 就是 W1 那次 8 字节存储的邻居字段；若否 ⇒ 是 W2 / root payload 的副作用。
在此之前，**跑完完整链就尽快重启，不要让设备长期停留在 permissive**。

### 9.4 已恢复

`sync; echo s > /proc/sysrq-trigger; echo b > /proc/sysrq-trigger` 硬重启后：

```
boot_completed=1
zygote=823  system_server=1454  com.google.android.apps.wearable.systemui=1877
State: RUNNING_LOCKED   enforce=1   checkreqprot=0   MemFree=266712 kB
```

框架恢复正常，`init` 的损伤（只在内存里）随重启消失。用户需解锁后才能正常使用。

---

## 10. 修正与补充：复现是**低概率**的，`post` burst 其实一直在跑

### 10.1 修正 §4 实验 3 的措辞

§4 只跑了一次就写下"复现成功"。随后在同一配置（`BALLOON_MB=250` + `PRESTEAL_PAIRS=150`）
又跑了 7 次（2 次单独 + 5 次在 A/B 循环里），**全部都赢**（`chead=1 slab=0 buddy=0`）。
所以真实比例是 **1 次失败 / 8 次运行（≈12%）**，而基线（无 balloon）是 0/2。
⇒ **失败模式确实被复现过（签名与 AFU 完全同型），但概率很低，样本量不足以量化。**
要把它变成可用的试验台，每个臂至少需要 ~50 次运行。

### 10.2 `flush_poked(post=8)` —— 端口注释里的"它从不生效"已经过时

现在每一跑都打印：
```
[spray] reclaim: pairs=48 used=48 queued_frag_pages=1248 attempts=48 last_errno=0
                 flush_poked(pre=8 post=8) pool(held=… seed=… rel_pairs=…)
```
即 **`GHOSTLOCK_FLUSH` bit 1（post-close burst）确实在生效**（`util.c` 的 D3 注释和台账
都写着"每次观测都是 post=0"，那是旧观测）。bit1 在 `close(memfd_leak)` **之后**、
第一次 reclaim send **之前**跑，会往临界窗口里塞 8 个 `close()`。

**但**：在 `FLUSH=3` 的 5 次 balloon 加压运行里全部仍然取胜（`flush_poked(post=8)` 照打），
所以"bit1 有害"**目前没有证据**。要判断它，需要 §10.1 说的那种样本量。

判据（下一轮，如果要做）：在**能出现失败**的配置下**用 `GHOSTLOCK_FLUSH=1` 与 `=3` 各跑
≥50 次**，比较失败率；在拿到这个数之前不要动默认值。
