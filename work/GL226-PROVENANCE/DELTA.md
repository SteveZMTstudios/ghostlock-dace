# gl226 源码：已还原到什么程度（含全部证据）

**一句话**：gl226 的源码 = `62374ed` + 两个有日期、有出处的补丁。
用这套源码重新构建，**行为指纹 170/170 与 gl226 完全一致（0 缺失、0 多余）**，
13 个自有函数里 **9 个的编译尺寸与 gl226 逐字节相同**。

---

## 1. 交付物

| 文件 | 是什么 |
|---|---|
| `src-gl226-reconstructed/` | **还原出来的源码树**（可直接编译） |
| `gl226.delta.patch` | 相对 `62374ed` 的**全部改动**（82 行，51 行新增）——这就是"当年没提交的那部分" |
| `rebuild.sh` | 一键重建 + 双重验收（指纹 / 函数尺寸） |
| `build-62374ed.bin` | 纯基线构建（2,401,440 字节） |
| `build-patch1.bin` | 基线 + dedup（2,401,632） |
| `build-patch2.bin` | **基线 + dedup + W3**（2,401,952）← 即还原版 |
| `gl226` | 真品（2,483,440，sha `d583e926…`） |
| `src-10c50c7/` | 10-15 快照（补丁文本的出处） |
| `STRINGS-behaviour.txt` | gl226 的行为指纹 170 条（验收基准） |

---

## 2. 两个补丁（都有日期，不是我猜的）

### ① owner-pool dedup — **2026-10-10 00:39**（gl226 那一夜）
gl226 的成品说明原文就是 `payload gl226 (owner-pool dedup)`。
源码在 `10c50c7:src/core/main.c` 的 `gl_build_owner_pool()`：

> `perf_find_task() can hand the SAME task to more than one leaker (measured 2026-10-10 00:39, afu-1010_003950: … owner[0]==owner[1]==owner[2]==0xffffff8030a4d980) … Keep the FIRST occurrence`

外加 `memset(g_owner_pool, 0, sizeof(g_owner_pool));`。

**验证**：打上后 `gl_build_owner_pool` 编译尺寸 **1060 = gl226 的 1060**（基线 844）。

### ② W3 aim-delta / mode-only — 注释标注 **2026-10-08**
`run_exploit()` 里两段：`GHOSTLOCK_W3_AIM_DELTA`、`GHOSTLOCK_W3_MODE_ONLY`。
**验证**：打上后构建里出现全部 4 条相关字符串；gl226 有、基线一条没有。

---

## 3. 验收结果（`bash rebuild.sh` 可复现）

**指纹**：`gl226` 170 条 vs 还原版 170 条 → **缺失 0，多余 0**。

**自有函数编译尺寸**（gl226 是判据）：

| 函数 | gl226 | 还原版 | |
|---|---|---|---|
| `do_one_write` | 3096 | 3096 | OK |
| `run_main_route_threads` | 1736 | 1736 | OK |
| `witness_worker_loop` | 1580 | 1580 | OK |
| `gl_build_owner_pool` | 1060 | 1060 | OK |
| `owner_thread` | 624 | 624 | OK |
| `prepare_good_kernel_page` | 800 | 800 | OK |
| `select_route_slot` | 196 | 196 | OK |
| `consumer_thread` | 1616 | 1616 | OK |
| `kernelsnitch_find_collisions` | 664 | 664 | OK |
| `prepare_kernel_page` | 14536 | 14396 | −140 |
| `waiter_thread` | 10628 | 10552 | −76 |
| `retry_write_stage` | 968 | 972 | +4 |
| `child_root_payload` | 4684 | 4680 | −4 |

**后 4 个的差异不是源码差异**：`waiter_thread` 在 `62374ed` 与 `10c50c7` 两棵树里的**文本完全相同**，
编译尺寸却差 732 字节 ⇒ 这是 **LTO 内联决策**受全局代码量影响的结果，不是这 4 个函数本身不同。

---

## 4. 为什么不能"逐字节相同"

gl226 2,483,440 vs 还原版 2,401,952，差 81,488 字节，分布：

| 段 | gl226 | 还原版 | 差 |
|---|---|---|---|
| `.debug_line` | 291,690 | 257,113 | **+34,577** |
| `.strtab` | 74,717 | 61,693 | **+13,024** |
| `.debug_loclists` | 301,296 | 292,710 | +8,586 |
| `.symtab` | 153,792 | 149,472 | +4,320 |
| `.text` | 162,816 | 156,736 | +6,080 |

差异函数全是 libc：`__vfprintf` 11,088 vs 10,564、`bionic_trace_end` 1,092 vs 192、
`__init_cpu_features_constructor` 1,436 vs 684。`.comment` 里能看到**两套 clang（18.0.0 / 18.0.1）
和两套 bionic 组件** ⇒ gl226 是用另一个 NDK 链接的。
**这不是源码缺失，是构建环境差异。**

---

## 5. 唯一还没闭合的一处（可选）

`child_root_payload` 在 gl226 里 **4684**，还原版 **4680**：10c50c7 里那处
**"UPSTREAM-ALIGNED EARLY-OUT (2026-10-10, round140)"** 的早期版本仍未移植
（10-15 快照里的是最终版 4796，比 gl226 更大，不能整体搬）。
影响：只在"kernel repair 已让 getuid() 读 0、而 real_cred 仍是原 cred"这一分支上的行为，**本次成功路径没走到**。

---

## 6. 怎么用

```bash
bash rebuild.sh                      # 重建 + 双重验收
# 或复跑真品（推荐，bin 才是唯一权威）：
adb push gl226 /data/local/tmp/gl226
```
