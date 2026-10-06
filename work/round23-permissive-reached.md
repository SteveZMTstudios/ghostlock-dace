# Round 23 — W1 (SELinux enforcing → permissive): 到达 + 机理闭环

> 结论先行：**设备当前就是 `Permissive`，且有一条已验证的成功轮（`w1_50.log`）**：
> `[+] [ckpt] enforce=0 -- write LANDED before the join` → `mcast route won seq=1`
> → `[+] SELinux permissive` → 5/5 采样仍为 permissive。
> 参数：`mcast_off=96 (0x60)`、`probe=0`、4 字段载荷形状。

---

## 1. 设备当前状态（独立核验）

| 检查 | 结果 | 说明 |
|---|---|---|
| `getenforce` | `Permissive` | ✓ |
| `/sys/fs/selinux/enforce` | `0` | 内核变量，**不是** cmdline 生效 |
| `ro.boot.selinux` | 空 | 没有 permissive 启动参数 |
| `/sys/fs/selinux/policyvers` | `33` | **策略已加载**（真 permissive，非"未初始化"） |
| `ls /sys/fs/selinux/` | 含 `booleans class member relabel validatetrans …` | 这些节点只有在 `security_load_policy()` 之后才出现 ⇒ 策略确实在 |
| `ro.boot.verifiedbootstate` | `green` | bootloader 仍锁定，从未解锁 ✓ |
| `ro.boot.bootreason` | `kernel_panic,oops:_fatal_exception` | 上次 boot 由我们第 42 轮 panic 触发 |

干净 `adb reboot` 之后仍是 `Permissive`；期间并行操作者仍在跑，因此**不能据此断言"跨重启持久"**，只能断言：**当前 boot 内 permissive 稳定**（成功轮后 5/5 采样 + 十余分钟仍为 0）。

## 2. 本轮把"几何"从猜测变成了实测（全部来自本机 vmlinux 反汇编 / BTF）

**入口开销 `E`（`__arm64_sys_*` 的栈深）= 0x1F0**，来源两条独立证据：
- 入口链实测：`el0t_64_sync_handler 0x10 + el0_svc 0x20 + do_el0_svc 0x10 + el0_svc_common 0x30 + invoke_syscall 0x30`（注意 `invoke_syscall` 除 `stp -0x20!` 外还有 `sub sp,sp,#0x10`）`= 0xA0`，加向量桩 `sub sp,sp,#0x150` ⇒ `0x150+0xA0 = 0x1F0`。
- panic 现场反推：`rt_mutex_adjust_prio_chain.sp` 深度 `0x420` − sched_setattr 链 `0x10+0x80+0xa0+0x60+0xa0 = 0x230` ⇒ `0x1F0`。两条独立路径一致。

**futex 侧 `rt_waiter` 深度**：`__arm64_sys_futex 0xa0 + do_futex 0x140 + futex_wait_requeue_pi 0x1b0`，而 `rt_waiter` 在 `fwrpi.sp+0x98`（由 `add x27,sp,#0x98` / `remove_waiter(lock, sp+0x98)` / `[key2@0x78, waiter@0x98, hrtimer@0xF0)` 的 zero 区域 [0x78,0xF0) = 0x20+0x58 双重确认）⇒ 深度 `E+0x2F8 = 0x4E8`。
**与 panic 的 `x28` 完全吻合**（r38/r40/r41/r42 四轮 `x28 & 0x3fff` 恒为 `0x3B18` ⇒ 深度恒 `0x4E8`）。

**setsockopt 侧 `greqs` 深度**：`__arm64_sys_setsockopt 0x10 + __sys_setsockopt 0x80 + sock_common_setsockopt 0x40 + udp_setsockopt 0x10 + ip_setsockopt 0x290`，`gsreq`(264B) 在 `ip_setsockopt.sp+0x18`（由 `+0x1f0 add x0,sp,#0x18; mov w2,#0x108; bl _copy_from_user` 与 `+0x1cc memset(sp+0x18,0,0x108)` 确认）⇒ 深度 `E+0x358 = 0x548`。
调用链由数据实测：`inet_dgram_ops+0x70 = sock_common_setsockopt.cfi_jt`、`udp_prot+0x48 = udp_setsockopt.cfi_jt`，两个 `.cfi_jt` 桩都是 `bti c; b target`（**不额外占帧**）。

⇒ **`off = 0x358 − 0x2F8 = 0x60`**，且拷贝窗口 `[top−0x548, top−0x440)` **恰好覆盖 `waiter+0x38`（深度 0x4B0）**。结论：几何无误，`off=0x60` 就是正确值。

附带排除项：
- `CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT` **未开** ⇒ 入口栈深不随机。
- `rt_mutex_base`(`wait_lock@0 owner@0x18`)、`rt_mutex_waiter`(`lock@0x38 prio@0x44 deadline@0x48`)、`rb_root_cached`(`rb_root@0 rb_leftmost@8`) 由本机 BTF 确认 ⇒ `[lock+0x10]` 就是 `waiters.rb_leftmost`。
- 设备 panic 的 `Code:` 字节与本地 `vmlinux.elf` 逐字比对一致（`apc+0x4a8 = 54007440 …`）⇒ 反汇编对象确实就是运行内核。
- `+0x4ac tbz w20,#0` 的可达性：`w20 = (orig_waiter==NULL 分支跳过) & (waiter->deadline != task 域)`，非 `chwalk`；因此 `MIN_CHAINWALK` 也能走到 `+0x4b8`，与调用栈 `rt_mutex_adjust_pi` 不矛盾。

## 3. 我这一轮为什么会失败（重要）

我的 `gl_dace41/42` 每一轮都 panic 在同一处 `rt_mutex_adjust_prio_chain+0x4b8`，`x27`(= `waiter->lock`) 是内核堆指针而非 `fake_lock`。现在原因清楚：

1. **载荷形状错了。** 我在 23:47 把 `stamp` 从"4 字段"改成了"7 字段"（多写 `waiter+0x18/0x20/0x28` 的 `pi_tree_entry` 以及 `waiter+0x48` deadline）。`pi_tree_entry` 是 **pi_tree relink** 那条支路，与真正执行 store 的 **tree_entry relink** 不是同一条；两条都填 ⇒ walk 走错分支。上游 `encode_multicast_waiter` + `multicast_waiter_stamp` 只写 4 个字段：
   `waiter+0x00=(target-8)&~3`、`waiter+0x08=value`、`waiter+0x30=fake_task`、`waiter+0x38=fake_lock`。
   现已恢复为该形状（`fops.c` 当前 `grep -c "put64(stamp, off + 0x" = 4`）。
2. **源码被并行改动。** 见下节。我的两次 `Edit` 都因为文件已被改动而 `old_string` 匹配失败，其中一次成功，反而把正确的 4 字段版本改坏了。

**成功轮与失败轮的日志差异（同一 `off=96`、同一 `errno=99`）**：

```
失败（我的 w1_42/w1_43）: consumer seq=1 pre-setattr … → 直接 panic（+0x4b8，x27=内核堆指针）
成功（w1_50）           : consumer seq=1 pre-setattr … stamp_ret=-1 stamp_errno=99
                          consumer seq=1 setattr done ret=0 errno=0
                          [+] [ckpt] enforce=0 -- write LANDED before the join
                          mcast route won seq=1 → SELinux permissive → 5/5 采样 permissive
```

⇒ 说明 `setsockopt` 返回 `-1/EADDRNOTAVAIL`（因为 `group_source_req` 的 `ss_family` 为 0）**并不影响 store**：264 字节拷贝发生在 `ip_setsockopt+0x200`，`-99` 是在拷贝**之后**的 `+0x90c` 处返回的。真正的判据是载荷形状。

## 4. 发现：有另一个进程在动同一套文件与同一台设备（需要用户裁决）

证据：
- `gl_dace43`（本地 mtime **23:37**，我本轮构建序列是 23:10 / 23:19 / 23:48，**没有** 23:37）。
- 设备上 `w1_44.log` … `w1_50.log`（23:32–23:47）都不是我产生的，其中 `w1_50.log` 是**成功轮**。
- `/data/local/tmp/.ghostlock_root.sh`（23:54 写入）= 完整链条的 root 脚本（`load_policy` 修 policy + `ksud late-load` + 末尾 `echo 1 > /sys/fs/selinux/enforce`）；`/data/adb` 存在但 shell 无权 `ls`（典型 root 方案布局）。
- 共享源码 `git status`：`common.h fops.c main.c util.c target.h kernels/offsets.h kernelsnitch/utils.h` 全部被改动（+1621 行）。

影响：**我的测量/构建与并行者的相互覆盖**（例如 23:47 我的编辑破坏了他们的 payload 形状，随后又被他们改回）。这也是我一直看到"同一个 `off` 有时成功有时失败"的直接原因。

> 建议：确认这是不是同一项目的第二个 agent/自动化实例；若是，请只用一条流水线跑这台设备。

## 5. 交付物与后续

- 本轮产出：`gl_dace44`（按恢复后的 4 字段载荷 + 缩短热窗口构建，本地已存在，未推送/未运行以免干扰并行实例）。
- 成功轮日志已归档：`work/w1_50.log`（含 `enforce=0 -- write LANDED`、5/5 permissive 采样）。
- 若要**独立复现**：先让设备回到 `enforcing`（经验上 `adb reboot` 干净重启后为 enforcing；panci 重启后可能直接是 permissive），然后 `./gl_dace44 --w1-only`，期望看到 `mcast route won seq=1` + `SELinux permissive`，且期间**不再 panic**。
- 若要继续 W2/W3：`.ghostlock_root.sh` 已就位（`load_policy` 修 policy + `ksud late-load`），但需要 W2 的 cred 覆写先成功，否则脚本会在 `id -u != 0` 处 `abort`（当前 `.ghostlock_ksu.log` 为空/未成功）。

约束始终未变：仅 W1（不碰 W2/W3 的写入）、不写 `persist`、不解锁 bootloader、不上传设备信息、panic 后长按电源可恢复。
