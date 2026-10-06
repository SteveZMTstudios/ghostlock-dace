# Round 55 — 内核 cmdline 结论 + 上游权威实现（Round 55）

日期：2026-09-29 23:xx ｜ 设备：TicWatch Pro 5 (dace) `C101X36101815` ｜ 状态：Enforcing、无持久化

---

## 一、内核 cmdline（用户要求「固定点 cmdline」，此处指**内核 command line**）

### 1.1 怎么读到的（shell 读不到）
```
/proc/cmdline     : -r--r----- root radio  → shell 打开 Permission denied
/proc/bootconfig  : -r--r----- root root   → 同样拒绝
```
绕过方式：**pstore 控制台里必然有引导日志的第一行**
```
adb shell "cat /sys/fs/pstore/console-ramoops-0 | grep -m1 -i 'Kernel command line'"
```

### 1.2 实际 cmdline（原文）
```
stack_depot_disable=on kasan.stacktrace=off kvm-arm.mode=protected cgroup_disable=pressure
console=ttyMSM0,115200n8 loglevel=6 log_buf_len=256K kpti=off kernel.panic_on_rcu_stall=1
msm_rtb.filter=0x237 rcupdate.rcu_expedited=1 rcu_nocbs=0-3 ftrace_dump_on_oops
fw_devlink.strict=1 printk.console_no_auto_verbose=1 irqaffinity=0-2
cpufreq.default_governor=performance slub_debug=- lpm_levels.sleep_disabled=1
video=vfb:640x400,bpp=32,memsize=3072000 service_locator.enable=1 swiotlb=noforce
cgroup.memory=nokmem,nosocket loop.max_part=7 bootconfig
qcom_geni_serial.con_enabled=0 androidboot.hardware=dace bootconfig buildvariant=user
msm_drm.dsi_display0=qcom,mdss_dsi_rm69090_amoled_178_cmd: dsi_pannel_id:0x00000400
silent_boot.mode=nonsilent
Unknown kernel command line parameters "dsi_pannel_id:0x00000400 buildvariant=user", will be passed to user space.
```

### 1.3 与本研究相关的解读
| 项 | 值 | 含义 |
|---|---|---|
| `androidboot.selinux` | **不存在** | 没有从 cmdline 请求 permissive ⇒ user 版默认 enforcing（init 决策） |
| `slub_debug=-` | 关闭 | 没有 redzone/poison 干扰 ✔（利好利用） |
| `irqaffinity=0-2` | 中断绑定 CPU0-2 | **CPU3 给用户态独占** —— 对我们「双核隔离」是利好 |
| `rcu_nocbs=0-3` | 全部 nocb | |
| `log_buf_len=256K` | **环形缓冲很小** | 解释了我们 AVC/dmesg 经常「查不到」（会被 spray 日志冲掉）→ **取证优先用 pstore** |
| `ftrace_dump_on_oops` / `kernel.panic_on_rcu_stall=1` | — | oops 即 dump；Android init 另把 `panic_on_oops=1` 打开 ⇒ 每次失败=一次重启 |
| `kpti=off` `swiotlb=noforce` | — | 无关紧要 |
| `buildvariant=user` | — | user 版 ⇒ `ro.debuggable=0`、`ro.secure=1` |

### 1.4 能否「固定/修改」cmdline
设备侧启动属性：
```
ro.boot.flash.locked        = 1
ro.boot.vbmeta.device_state = locked
ro.boot.verifiedbootstate   = green
ro.boot.bootloader          = dace-dev-34.14.06.07.09.07     ← 注意是 dev bootloader
ro.debuggable=0  ro.secure=1
```
- **运行时改不了**：cmdline 在 `boot_command_line[]` / bootconfig 里；SELinux 的初始状态是**启动时**由 init 读 `ro.boot.*` 决定的，事后改内存副本无意义（`/proc/cmdline` 也只是只读视图）。
- **持久改需要动 boot 分区**：给 cmdline 加 `androidboot.selinux=permissive` ⇒ 每次开机即 permissive ⇒ **不再需要 W1 占用「每 boot 那次 route」**，死锁自动消失（见第四节）。
- 因为「TicWatch Pro 5 没有安全启动」+ dev bootloader，两条物理路径都存在：
  1. `fastboot boot <patched_boot.img>`（**不落盘、不持久**，只影响本次启动）—— 最符合我们既有约束；需要先拿到 boot 分区镜像
  2. `fastboot flashing unlock` → 刷改过的 boot 分区（**会清 data**，会删掉 /data/local/tmp 下的全部产物与 APK）
- 主机 `fastboot` 可用：`/e/Program Files/Android/platform-tools/fastboot`
- **需要用户决策**：走哪条、是否接受 unlock 清数据。未获明确同意前不执行。

---

## 二、上游权威源码（本次最大收获）

上游仓库 tarball 已落地：`work/upstream/repo/ghostlock-app-main/`（codeload，非 API，避开限流）。
关键文件：
```
src/core/route/multicast_waiter_route.cpp     ← 官方 MCAST 实现
src/core/route/select_stack_route.cpp         ← pselect 实现（22KB）
src/core/route/tcp_zerocopy_route.cpp         ← tcp 实现
src/core/memory/payload_builder.{h,cpp}       ← 权威节点编码器
app/src/main/assets/kernel_profiles/5.15-template.conf
app/src/main/assets/kernel_profiles/5.15.167-android13-8-00017-gb1f32b310a30-ab12826353.conf
app/src/main/assets/kernel_profiles/5.15.189-android13-8-00016-g51bba4309aac-ab14546557.conf
```

### 2.1 ★ 官方节点形状（`encode_compact_waiter`）
```cpp
if (layout.right) {                       // preserve_child（=W2）
    store64(waiter, 0x18, layout.right);  // pc   = value
    store64(waiter, 0x20, 0);             // rb_right = 0
    store64(waiter, 0x28, request.target);// rb_left  = target
} else {                                  // W1
    store64(waiter, 0x18, layout.parent); // pc = target-8
    store64(waiter, 0x20, layout.right);  // 0
    store64(waiter, 0x28, layout.left);   // 0
}
```
配合 `payload_write_layout()`：
```cpp
if (request->preserve_child)
    layout.right = (mode == WriteMode::Credential) ? init_cred_alias : page_base + 0x100;
if (mode == WriteMode::Credential) { layout.fops = credential_fops; layout.needs_credential_copy = true; }
layout.parent = request->target - 8;
```

⇒ **W2 的形状是 `{pc=value, right=0, left=target}`（走 `rb_erase` 的 arm B，主写入 `*(target)=value` 无条件）**，
而 **W1 的形状是 `{pc=target-8, right=0, left=0}`，`WriteMode::Zero` 写入的就是字面 0**。

这与我本轮从反汇编独立推出的 arm A/arm B 语义完全一致（`ref/dis/rb_erase.txt`）。

### 2.2 ★★ 官方 W2 之后必须有一步 `W2b` 修复
```cpp
bool MulticastPolicy::w2_fast_repair_prebuild(session) {
    WriteRequest repair = WriteRequest::make(
        addresses.data_alias(init_cred_image_addr()) + 8, WriteMode::Zero, 1);
    heap.current.base = support::prepare_good_kernel_page(repair);
    support::stash_prebuilt_page();          // 提前把页备好
}
bool MulticastPolicy::w2_fast_repair_activate(session) {
    support::activate_prebuilt_page();
    pr_info("W2b: firing prebuilt init_cred+8 repair\n");
    race.fast_repair.store(1);
    Status repaired = race::run_main_route_threads(repair);
}
```
**arm B 的 relink 会把 `target` 写进 `value+8`；当 value = 真 init_cred 时就是 `init_cred+8`（gid/suid，应为 0）。上游立刻用第二次写入把它抹回 0。**

⇒ 我们从来没有做过 W2b。**这解释了本轮 shape B + `value=live init_cred` 一跑就 panic。**
⇒ 同时它也证明：**「每 boot 只能一次 route」不是上游的性质** —— 上游在一个 boot 里跑两次 route（先 W2，再 W2b），靠的是「提前备页 + activate」这条快路径。我们树里的第二次 route 必败，是移植缺口，不是物理限制。

### 2.3 其它移植细节差异
| 上游 | 我们树 | 影响 |
|---|---|---|
| `memcpy(stamp + 8, &family /*AF_UNSPEC=0*/, 2)` | **无** | stamp 偏移 8..9 的语义/长度字段差异 |
| `cred.copy_size = 176 (0xB0)` | `GL_INIT_CRED_QWORDS=24` = **192 (0xC0)** | 副本长度不同 |
| `cred` 有完整模板：`caps_offset=48, caps_count=3, caps_value=0x1FFFFFFFFFF, usage_value=256, ref0..3_offset=128/136/144/152, ref_count=4` | 仅逐字节拷贝 + 合成 security | 上游对 cred 内的 4 个「引用字段」做显式校验/修复 |
| 路由选择：只有 `tcp`（`compact_waiter`）与 `select_stack`，`fallback` 显式声明 | 多了 `multicast_route_selected()` 且**优先级最高**、恒为真 | **我们从未真正跑过上游的 tcp/pselect 路径**（见 2.4） |
| `mcast` 成功判据：`stamp_result == 0 || consumer_success > 0` | 只看 `consumer_calls/success` 增长 | 上游认为 `setsockopt` 返回 0 本身就是成功 ⇒ 我们的成功判据可能过严/过误 |

### 2.4 我们的 `multicast_route_selected()` 抢走了 tcp/pselect
```c
int multicast_route_selected(void) { ... return active_offsets && active_offsets->mcast_waiter_off != 0; }
int tcp_route_selected(void)       { ... return active_offsets && active_offsets->compact_waiter; }  // =1
```
`main.c` 里 `if (multicast_route_selected()) ... else if (tcp_route_selected()) ... else pselect`。
我们设备 `mcast_waiter_off = 96` ⇒ **永远走 mcast**。实测把 `GHOSTLOCK_ROUTE=tcp` 后：`tcp route enter attempts=128`、`seq=1..16`、phase 始终 0、**消费者从未触发**（16 次后放弃）。⇒ tcp 载体在本设备没被调通（大概率也是几何/参数没按上游 profile 配）。

### 2.5 官方 5.15 profile 与我们的 dace offsets 对照
两个独立 5.15 内核（.167 / .189）给出**完全相同**的几何：
```
multicast_waiter { buffer_size=264, waiter_off=96, task_offset=48, lock_offset=56, compact_waiter=1 }
kernelsnitch     { collisions=8, mm_struct_sz=1024 }
task_struct      { cred=1944, real_cred=1936, comm=1960, seccomp=2144, pi_lock=2180, pi_waiters=2200,
                   pi_top_task=2216, pi_blocked_on=2224, prio=124, normal_prio=132, tasks=1232,
                   pid=1496, tgid=1500, atomic_flags=1432, sched_task_group=1024 }
```
与我们的 dace offsets 对齐情况：
- `waiter_off=96`(=0x60) ✔ 我们 `mcast_off=96`
- `lock_offset=56`(=0x38) ✔ 我们 `off+0x38`
- `task_offset=48`(=0x30) ✔ 我们 `off+0x30`
- `buffer_size=264` ✔ 我们 `MCAST_STAMP_LEN=264`
- `cred=1944`(=0x798) ✔ / `real_cred=1936`(=0x790) ✔ / `comm=1960`(=0x7A8) ✔
- **`empty_zero_page` 是 multicast 路由必填字段，我们缺**（W2b/修复页需要）
- **没有 5.15.144-android13-8-gc8ae98590581-ab151 的现成 profile** ⇒ 需要按 5.15 家族模板补一份

---

## 三、本轮实测记录（都是「首 route、干净 boot」的新数据）

| 实验 | 配置 | 结果 |
|---|---|---|
| A | `GHOSTLOCK_W2_TARGET=off:798` + mode2 + 首route + 自关SELinux | `route won`、comm 未变、**uid 未变、enforce 仍 1**、无 AVC |
| B | `GHOSTLOCK_ROUTE=tcp` + mode2 + 首route | `tcp route enter attempts=128`、seq 到 16、**phase 恒 0、消费者未触发**、无写入 |
| C | `GHOSTLOCK_MCAST_SHAPE=b` + mode2(value=live init_cred) + 首route | `route won` 但**随后 panic**（relink 往只读 `init_cred+8` 写） |
| D | `GHOSTLOCK_MCAST_SHAPE=b` + `W2_MODE=1` + `INIT_CRED_COPY=1` + 首route | **`route won`、零 panic、`pc=page+0x100`、`left=target`**，但 uid 未变、enforce 仍 1、无 AVC |

### 由此确立的因果
- `rb_erase` 的两条 arm 语义（反汇编 + 上游源码双向确认）：
  - **arm A**（`rb_left==0`，我们的 shape A 走这条）: `if (*(target+8)==node) *(target+8)=value; else *(target)=value;` —— **有条件**
  - **arm B**（`rb_right==0`，上游 shape B 走这条）: `*(node->rb_left)=node->__rb_parent_color` ⇒ **`*(target)=value` 无条件**，随后 relink 把 `target` 写进 `value+8`
- 这解释了全部历史怪象：同一个 task_struct 上 `+0x7A8`(comm，其 +8 处是 ASCII) 能写、`+0x798`(cred，其 +8 处是 `cached_requested_key`=0) 走成 arm A 的另一条分支。
- shape B 是本设备上**唯一无条件**的写法，但它要求 `value` **不能是真 init_cred**（relink 会打到只读页）⇒ 必须配 `value = 页内地址`，且**页内必须是一份可用的 cred**，并且（上游的做法）W2 之后还要 W2b 修复。

### 新增/变更的工具
- `build_gl.sh`（固定构建命令行 + 源码/产物 SHA256 记账）→ `build_gl.log`
- `GHOSTLOCK_MCAST_SHAPE=a|b`（fops.c）：切换 mcast stamp 节点形状，并打印 `mcast shape=… pc/right/left`
- `GHOSTLOCK_W2_MODE=1|2`（main.c）：W2 的 value 形态（1=页内 `base+0x100`；2=live `init_cred`）
- 子进程 `root_watchdog` 现在**发现 uid==0 会先自己写 `/sys/fs/selinux/enforce` = "0"**（CAP_MAC_ADMIN 可做），再写信标/管道/fork sh
- 产物：`gl_dace71`（自关SELinux）、`gl_dace72`（+shape B）、`gl_dace73`（+W2_MODE 覆盖）

---

## 四、死锁与出路（更新版）

```
W2 要写 child->cred
  · shape A 会因 *(target+8) 的内容走到错误分支 ⇒ cred 写不上
  · shape B 无条件 ⇒ 必须 value=页内地址，否则 relink 打到只读 init_cred（panic）
value=页内地址 ⇒ 页内需要一份完整可用 cred（uid=0 + caps + 有效 security）
且 shape B 的 relink 需要 W2b 收尾（上游做法）
permissive 只能靠 W1，而 W1 又占掉「每 boot 首 route」……
```

**出路（按优先级，全部有上游依据）**
1. **把 cmdline 变成 `androidboot.selinux=permissive`**（`fastboot boot` 一个改过 cmdline 的 boot 镜像，不落盘）
   ⇒ 开机即 permissive，W1 不再需要，「首 route」整条留给 W2 ⇒ 死锁直接消失。
   *需要*：boot 分区镜像（可向用户索取/从固件包取）+ 用户同意。
2. **照上游补两条**：`W2 = shape B + value=页内 cred 副本` 之后，**加 `W2b`（写 0 到 `init_cred+8`，或直接写回页内副本的 +8）**；
   同时把「第二次 route」修好（上游用 `prepare_good_kernel_page` 预建页 + `activate`），复现上游「一个 boot 两次写入」的能力。
3. **页内 cred 副本按上游 `cred` 模板补全**：`copy_size=176`、`caps_offset=48`、`caps_count=3`、`caps_value=0x1FFFFFFFFFF`、`usage_value=256`、`ref0..3` 四个引用字段，
   并把 `security` 指向页内合成 `task_security_struct`（sid 取 **shell** 的 numeric sid，让子进程保持可用 fd 的域）。
4. **mcast stamp 补齐 `memcpy(stamp+8, &family=0, 2)`**；成功判据放宽为 `setsockopt 返回 0 || consumer_success>0`（上游口径）。
5. 给 dace 补一份 `5.15.144-…-ab151` 的 profile（照 `5.15-template.conf`），把 `empty_zero_page` 等 multicast 必填项填上。

---

## 六、Round 56 补记（约束确定 + 语义补齐）

### 6.1 约束（用户决策）
**保持 bootloader 锁定、systemless / partitionless** —— 不动 boot 分区、不 fastboot。
⇒ 第五节里的「出路 1（改 cmdline）」封存；只做纯内存方案。

### 6.2 权威语义（`src/core/memory/payload_builder.h`）
```cpp
enum class WriteMode { Disabled = 0, Zero = 1, Credential = 2 };
struct WriteRequest { uintptr_t target; WriteMode mode; bool preserve_child;
    static constexpr WriteRequest make(uintptr_t t, WriteMode m, bool leaf)
        { return {t, m, !leaf}; } };          // ← 第三参是 leaf，preserve_child = !leaf
inline constexpr std::size_t kCompactWaiterBytes = 0x30;
/* "Encode the route-neutral compact waiter write arm. Value writes always use
 *  {pc=value,right=0,left=target}; leaf writes use {pc=target-8,0,0}." */
```
- ⇒ `make(x, Zero, leaf=1)` ⇒ `preserve_child=false` ⇒ 节点 `{pc=target-8, right=0, left=0}`
  ⇒ arm A 存 `right`=0 ⇒ **写入字面 0**。这就是官方 `W2b`（`make(init_cred+8, Zero, 1)`）的语义：
  把 0 写回 `init_cred+8`（gid/suid），修复 W2 relink 造成的污染。
- ⇒ 官方「一个 boot 两次写入」靠 `support::stash_prebuilt_page()` / `activate_prebuilt_page()`：
  把第一次的页（**reclaim socket 不关**）移到 `heap.prebuilt`，第二次 activate 复用同一页，
  **完全不需要重新 spray**。我们树里只有 `prepare_good_kernel_page`，**stash/activate 缺失**。

### 6.3 我们的 payload 层本来就是规范语义，发散的是 mcast stamp
`main.c do_one_write()` 原文：
> *"Both transports write `*(target) := value` through the erase left-only relink: waiter words
> are `{pc = value, right = 0, left = target}` and the node is RED so no color fixup runs.
> leaf=1 is the value=0 payload."*

而 `fops.c`（mcast）的 stamp 写的是 `{pc=target-8, right=value, left=0}` —— 一个依赖条件分支
（`*(target+8)==node`）的 hack。**这就是 comm/W1 能写、cred 不能写的全部原因所在。**

### 6.4 三元组偏移 A/B（`GHOSTLOCK_MCAST_TRIPLE_OFF`，gl_dace74）
| tri | 位置 | 结果 |
|---|---|---|
| **0** | waiter+0x00 = `tree_entry` | **W1 落地，enforce 1→0** ✔ |
| 0x18 | waiter+0x18 = `pi_tree_entry`（上游 `encode_compact_waiter` 的位置） | **oops**：`virtual address 0000007fdf4de029`、`FSC=0x05 level 1 translation fault`、`Comm: gl74`、uptime 73s（`pstore/dmesg-tri18.txt`） |

⇒ **mcast 这条路径读的是 `tree_entry`（waiter+0x00）**，我们的 tri=0 正确；上游 0x18 属于 pi_waiters 那棵树。

### 6.5 本轮实测
- **shape B + 页内 value + `W2_MODE=1` + `INIT_CRED_COPY=1`（gl_dace75）**：
  `route won` 3/3、`pc=page+0x100`、`left=target`，但随后设备**干净重启**
  （`bootreason=reboot`、uptime≈60s、pstore 无新条目——干净重启不落 pstore），
  dmesg/pstore 均无探针 ⇒ shape B 在本树里「不落地且不稳定」。
- **`/dev/kmsg` 探针通道**：`crw--w---- root system`，shell（uid/gid 2000）被 DAC 拒绝
  （`can't create /dev/kmsg: Permission denied`）；但 **uid=0 的子进程是 root owner，可写**
  ⇒ 探针设计对「已 uid 0」成立（本轮未触发 ⇒ 本轮确实没变成 uid 0）。
- **numeric SID**：`/sys/fs/selinux/context` 恒 `EBUSY`（`exec 3<>` 同 fd 也不行）
  ⇒ 暂时无法合成「shell 域」的 `task_security_struct`。
- **`work/dev.sh`**：健壮的 adb 助手（`dwait` 先 `adb wait-for-device` 再 `-s` 再轮询
  `sys.boot_completed`；`dreboot` 带 `|| true`）——修掉「设备不在场时裸调 reboot 导致整串错位」的坑。

### 6.6 下一步（按证据强度）
1. **忠实移植上游 `select_stack_route.cpp` / `tcp_zerocopy_route.cpp`**。
   `compact_waiter=1` 说明这套 offsets **本来就是给 tcp 路由用的**，而我们实测 tcp 载体
   「消费者从未触发」（seq 到 16、phase 恒 0、16 次后放弃）——这是与上游行为差得最远的一处。
2. **补 `stash_prebuilt_page` / `activate_prebuilt_page`** ⇒ 拿到「一个 boot 两次写入」
   ⇒ 才能照上游跑 `W2`（shape B + live init_cred）+ `W2b`（写 0 修复）。
3. 让 mcast 的 stamp 与 payload 同形，并查明为何它不落地（应与 consumer/punch 逻辑配套）。
4. 另找途径拿 shell 的 numeric SID（自写小程序，对 context 节点同一 fd 内 write→read）。

### 6.7 新增产物
```
work/dev.sh                       健壮 adb 助手
work/tools/ghostlock-app/gl_dace74  +GHOSTLOCK_MCAST_TRIPLE_OFF
work/tools/ghostlock-app/gl_dace75  +/dev/kmsg 探针（uid==0 时）
work/T18.log T00.log K1.log        本轮三份实测日志
work/pstore/dmesg-tri18.txt        tri=0x18 的 oops
```

## 五、文件索引
```
work/upstream/repo/ghostlock-app-main/          上游整仓（含官方 mcast/pselect/tcp 路由与 profile）
work/upstream/up/                               早前按 API 取的若干上游源文件（REF=50d2b72）
work/build_gl.sh, work/build_gl.log             固定构建命令行 + 记账
work/ARCHIVE-2026-09-29/ref/dis/rb_erase.txt    内核 rb_erase 反汇编（本轮的语义底稿）
work/X1.log, Y1.log, W1.log, Z1.log             本轮四次实测日志
work/tools/ghostlock-app/gl_dace71..73          本轮新增二进制
```

---

## 七、Round 57 补记（stamp 归属判定 + tcp 定性）

### 7.1 上游 mcast stamp 只写两个字段
`src/core/route/multicast_waiter_route.cpp`：
```cpp
encode_multicast_waiter({stamp, stamp_size}, waiter_off, task_off, lock_off, fake_task, fake_lock);
uint16_t family = AF_UNSPEC;  memcpy(stamp + 8, &family, sizeof(family));
```
`encode_multicast_waiter()` **只写 `waiter+task_offset` 与 `waiter+lock_offset`**，其余全 0。
⇒ **上游 stamp 里没有节点三元组**；节点在**页**里（`payload_builder` 的 `{pc=value,right=0,left=target}`），
walk 通过 `lock->waiters.rb_leftmost`（同样是页内容）取到它。

### 7.2 但照搬到本树会崩 ⇒ stamp 三元组在本树是承重的
`gl_dace77`（stamp = 上游语义）：`./gl77 --w1-only` → route 未完成、设备掉线。
⇒ 本树的**页装配**与上游不同（rb_leftmost 没指向页内节点），walk 实际读的是 stamp 上的节点。
⇒ **上游最小 stamp 必须与上游页装配一起移植**，不能单独替换。
已回退（`GHOSTLOCK_MCAST_STAMP=upstream` 只作 A/B，不可用），`gl_dace78` 复测：`route won` + `enforce=0` ✔。

### 7.3 tcp 载体定性：消费者开火 ⇒ NULL 解引用 oops
`TCP_ROUTE_ATTEMPTS` 128 → **2000**（上游 `execution-tcp-zerocopy.conf` 权威值），`gl_dace76`，首 route：
```
seq 1..16 zc ret=0 errno=0 len=64
seq=16 released consumer
→ oops: Unable to handle kernel read ... at virtual address 0000000000000000
        pc : rt_mutex_adjust_prio_chain+0x1b0/0x14c0
        Comm: gl76   bootreason=kernel_panic,oops:_fatal_exception
```
⇒ 消费者开火后 walk 读到 **0**（`waiter->lock` 未落），即 5.15.144 的**栈重叠几何与 tcp 假设不符**。
⇒ 这解释了为什么**上游自己的 5.15 profile 只用 `multicast_waiter`，`fallback = none`**（tcp 属 6.x）。
**⇒ 本设备上 tcp 是死路，mcast 才是正确载体，与上游 5.15 的选择一致。**

### 7.4 唯一正解方向：移植上游的页装配
1. 页内放节点 `{pc=value, right=0, left=target}`（本树 payload 层已是此形状）；
2. **让 `fake_lock` 区的 `lock->waiters.rb_leftmost` 指向页内那个节点**；
3. 之后 stamp 才能退化为上游的两字段（+ `stamp+8 = AF_UNSPEC`）。
⇒ 这样同时得到「arm B 无条件写入」+「value 为页内地址（relink 无害）」+「无需 W2b」。
4. 配套补 `stash_prebuilt_page()` / `activate_prebuilt_page()`，才能一个 boot 写两次。

### 7.5 权威调优（`execution-*.conf`）
| 文件 | 内容 |
|---|---|
| `execution-tcp-zerocopy.conf` | `attempts = 2000`、`arm_sequence = 16`、`post_receive_hold_iterations = 20000` |
| `execution-select-stack.conf` | `enter_delay_us=50000`、`timeout_us=200000`、`consumer_max_calls=1`、`consumer_burst_calls=1` |
| `execution-tuning.conf` | `recommended_cpus{main=0,consumer=1}`、`heap.prepare_max_attempts=4`、`prepare_timeout_ms=240000`、`race.route_done_timeout_ms=300000`、`stages{w1=15,w2=15,w3=6}` |
