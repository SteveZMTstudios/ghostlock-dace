# round148 — CVE-2026-52933 移植：**filp 同一性判据修好 + dace arm64 终局就位**

日期：2026-10-11 21:3x–22:xx（自主模式）· 设备全程安全（boot_id 不变、无 panic）

---

## 0. 一句话
移植版此前"升级步必然 miss"的**真根因**不是 PFNMAP、不是分配器，而是 **`same_file()` 判据是错的**：
dace 无 `kcmp`，移植时用 `/proc/self/fdinfo/<fd>` 的 `ino:` 代替 `KCMP_FILE`，但
**所有 `anon_inode` 文件（eventfd / io_uring / perf_event）共享同一个 inode** ⇒ `ino` 全部相同
⇒ `same_file()` 恒真、`victim` 恒为 0 ⇒ 我们**从未 close 到真正的 alias fd**，被释放的 filp
从未被真正释放。修好判据后整条链才可能继续。

## 1. 决定性证据（device 实测，只读探针 `work/iou_ino_probe.c`）
```
eventfd1 fd=3 ino=7872 | eventfd-id: 309
eventfd2 fd=4 ino=7872 | eventfd-id: 311
iounng1  fd=5 ino=7872 | UserFiles: 0
iounng2  fd=6 ino=7872 | UserFiles: 0
perf     fd=7 ino=7872
devnull  fd=8 ino=9    | (mnt_id 16)
regfile  fd=9 ino=251719
```
⇒ **eventfd / io_uring / perf 三者 ino 全 = 7872**（共享 anon inode）⇒ 原来的 `same_file` 无效。

## 2. 正确的同一性判据：`F_SETSIG` / `F_GETSIG`（per-file、安全）
- `f_owner.signum` 是 **`struct file` 内的字段**，`F_SETSIG` 可写、`F_GETSIG` 可读，
  **只读内存、不做任何指针解引用** ⇒ 即使 stale fd 指向已释放/异类对象也**不会 oops**（安全）。
- 实测（`work/iou_fsig_probe.c`）：io_uring / eventfd 上 `F_SETSIG(42/43/44)` → `F_GETSIG` 各自回读，
  `F_SETOWN(<本进程 pid>)` → `F_GETOWN` 回读本 pid。**均成功**（`F_SETOWN` 只接受真实 pid）。
- 用法：spray 时给 fd i 打 `F_SETSIG = i+1` + `F_SETOWN(self)`；触发后读 `F_GETSIG(target_fd)`
  ⇒ 落在 `[1..N]` 且 `F_GETOWN == self` 才认命中，`victim = tag-1`；否则判 miss（不推进、不写内核）。

## 3. 几何修正（已做）
- io_uring ring 由 `io_mem_alloc()`（`__get_free_pages(..., __GFP_COMP)`）分配 ⇒ **order = log2(rings_size) 的复合页**。
  1024 槽 → order≥3；释放后由 buddy 拆分给 order-0 PTE，**中签页未必是头页**，只查 `uaf[0]` 会误判。
- ⇒ 改用 **单页 ring**（`io_uring_setup(16)`，`rings_size=896`，pages=1），映射页 == 复合分配本体，消除歧义。
- 结论：单页 ring 仍 miss（见 §4），**证明几何不是根因**，是 §1 的判据错。

## 4. 单页 ring 复测（已证伪"几何假设"）
`NEBUSEC_RECLAIM=iou NEBUSEC_PTE_CHECK=1` →
`[.] iou ring sq=16 cq=32 ring_size=896 (pages=1)`；
`[+] dangling filp reclaimed by perf event 0`（**注意：此句旧代码硬编码，判据是错的 ino**）；
8 轮 sweep 后 `uaf[0..2]` 恒 0 ⇒ PTE reclaim miss。因为**真正 alias fd 从未被 close**（§1）。

## 5. 源码核对（`work/src515/io_uring.c`, 5.15）
- `io_uring_mmap()` → `remap_pfn_range()`（**PFNMAP**，与 smaps `pf io` 一致），**mmap 不持 ctx 引用**。
- `io_ring_ctx_free()` → `io_mem_free(ctx->rings)`：`virt_to_head_page`+`put_page_testzero`+`free_compound_page`
  ⇒ **PFNMAP 映射不持页引用 ⇒ release 即把 ring 页还给 buddy**（前提：ctx 真被释放）。
- `percpu_ref_kill_and_confirm()` = "**drop the initial ref**"（`lib/percpu-refcount.c:365`）⇒
  `io_uring_release → io_ring_ctx_wait_and_kill → percpu_ref_kill` 之后 refs 归零 ⇒ `io_ring_exit_work` 推进 ⇒ 页释放。
  ⇒ **只要文件真被 release，ring 页必然回收。** 之前 miss 是因为文件根本没 release（§1）。

## 6. dace arm64 终局（已编入 `exploit.c: dace_endgame()`）
无物理 KASLR（`_text` phys = **0x40000000**，delta=0；来源 `src/kernels/5.15.144-.../offsets.h` + `work/fw/nm.txt`）：
- `phys = 0x40000000 + (kallsyms_VA - 0xffffffc008000000)`
- `selinux_state`      → phys **0x42D240F8**（offset 0x2D240F8，与 offsets.h 一致）
- `modprobe_path[256]` → phys **0x42A3C20**（VA 0xffffffc00aaa3c20）
- `core_pattern[256]`  → phys **0x42B54DA0**（VA 0xffffffc00ab54da0）
- 只读自证：`init_task.comm`（phys 0x42BC2E68）必须是 `"swapper/0"`，否则**不写任何东西**直接退出。
- 链：PTE 重占命中 ⇒ 校验 ⇒ 写 `selinux_state.enforcing=0` ⇒ 写 `modprobe_path=/data/local/tmp/x`
  ⇒ 造 `\xff\xff\xff\xff` 未知 binfmt 触发文件并 `exec` ⇒ 内核以 **root** 跑 `/data/local/tmp/x`（自写脚本，落 `root_proof.txt`）。

## 7. 修正后的完整链实测（三次）
命令：`NEBUSEC_RECLAIM=iou ./exploit_dace 1073741823 2 direct exploit`（无 PTE_CHECK ⇒ 命中即进终局）

| 轮 | 判据修复 | 结果 |
|---|---|---|
| A | 仅 ino（原始） | `dangling filp reclaimed by perf event 0`（**假阳性**）+ PTE miss |
| B | F_SETSIG（64 fd，1s 睡眠） | `getsig=0 getown=0` ⇒ **未命中** + PTE miss |
| C | F_SETSIG（256 fd，即时 + 每开一个即查） | `F_GETFL(now)=0x802`、`after spray=0x802`、`getsig=0 getown=0` ⇒ **未命中** |

## 7b. 直接判据：目标 poll 只完成一次
加了"统计带 `target_tag` 的 CQE 数"诊断（双次完成应给 2）：
```
[.] poll-request CQEs tagged=1 (2 => double completion)
[+] target CQEs=32770
[.] target_fd F_GETFL(now)=0x802 F_GETOWN=0 F_GETSIG=0
[.] target_fd after spray: F_GETFL=0x802 getsig=0 getown=0
[-] filp reclaim missed (no sprayed fd owns target_fd)
```
⇒ **poll 请求只完成 1 次** ⇒ 双次完成**未发生** ⇒ filp 未释放。与 §8.1/§8.2 完全一致。

## 8. ★★ 决定性结论：**该 bug 在 dace 上不成立（不是移植问题）**

### 8.1 最硬的判据：`F_GETFL` 前后不变
轮 C 里在 spray 前、后两次读 `target_fd` 的 `F_GETFL`：
```
[.] target_fd F_GETFL(now)=0x802 F_GETOWN=0 F_GETSIG=0        <- spray 前
[.] target_fd after spray: F_GETFL=0x802 getsig=0 getown=0    <- spray 后（256 个 fd 全开完）
```
`0x802 = O_RDWR|O_NONBLOCK` 正是 eventfd 的 `f_flags`（io_uring 文件是 `0x2`）。
**前后完全一致 ⇒ `target_fd` 始终指向活的 eventfd ⇒ 事件根本没被释放两次 ⇒ 双次完成没发生。**

### 8.2 内核代码：dace 的 poll ownership 是**非漏洞代次**
反汇编 dace vmlinux 的 `io_poll_get_ownership_slowpath`（`work/fw/vmlinux.elf` @ 0xffffffc008991174）：
```
mov  w9, #0x40000000          ; 标志位 = BIT(30)   —— 不是漏洞版的 IO_POLL_CANCEL_FLAG=BIT(31)
ldsetal w9, w9, [x8]          ; atomically set BIT(30)
tst  w9, #0x3fffffff          ; 计数掩码 = 低 30 位（不是 16 位）
```
- 漏洞版（round147 所述）：`IO_POLL_CANCEL_FLAG = BIT(31)`，`atomic_read(poll_refs) >= IO_POLL_REF_BIAS`
  用**有符号**比较 ⇒ 置 BIT(31) 后计数为负 ⇒ 比较恒假 ⇒ 慢路径永不进入 ⇒ 双次完成。
- dace 版：计数占低 30 位、标志位 = **BIT(30)**（**无法置符号位**）⇒ 该有符号比较的前提**根本不存在**。
  ⇒ **dace 的 Android io_uring 已经是不受此 bug 影响的代次**（这也是它 features=0x7ff、
  `IOSQE_CQE_SKIP_SUCCESS` 语义怪异的同一来源：这是被 Android 大改过的 io_uring）。

### 8.3 结论
- **CVE-2026-52933 在 dace 上不可用**（既不是"我们触发器写错"，也不是"分配器不配合"）：
  1. 判据错（ino）→ 已修（F_SETSIG），修好后仍 miss；
  2. 硬判据 `F_GETFL` 证明 filp 从未被释放；
  3. 内核反汇编证明 ownership 逻辑不含该有符号比较。
- 三条独立证据一致 ⇒ **这条原语出局**（比 round147 的乐观判断更准确）。
- 教训（对 Steve 的"每次失败要能指到哪不对"）：**当初用 `ino` 冒充 `kcmp` 时就应该做一次
  "两个不同 anon_inode 的 ino 是否相同"的对照探针**——一步就能证伪。已在本轮补做并固化。

## 9. 仍活着的资产
- `F_SETSIG/F_GETSIG` = dace（无 `CHECKPOINT_RESTORE`）上**通用、安全、per-file** 的 filp 同一性判据
  —— 任何后续"拿到悬挂 fd 需要定位它"的漏洞研究都可复用。
- `dace_endgame()`（写 `selinux_state` + `modprobe_path` → root）**已就位且带只读自证**，
  一旦有任何原语能给出"任意物理读写"，可直接复用。
- dace 符号/物理基址表（无物理 KASLR）：`_text`=0x40000000；`selinux_state`=0x42D240F8；
  `modprobe_path`=0x42A3C20；`core_pattern`=0x42B54DA0。

