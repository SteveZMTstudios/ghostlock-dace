# round121 —— W3 这堵墙：它到底卡在哪，以及一条**绕开它**的路

日期：2026-10-08 上午 ｜ 设备：TicWatch Pro 5（`dace`），BL 锁定
触发本轮的判断（Steve）：**打通的链路目标一直是"设备本体自举 + AFU 拿到 root"，Shizuku 有点超出了目标。**

---

## 0. 我先把范围错误认下来

我前面几个会话的目标被我自己搞偏了：

- `presteal-sweep.sh` 走的是 **adb / shell 域**，而交付路线是 **app 域自举**（`ExploitService` →
  `ProcessBuilder(nativeLibraryDir/libghostlock64.so)`，以 app 自己的 uid 跑 payload）。
- 于是 **AFU 的 0/16 全部是"代理工况"的数**，而 app 域这条路**近期一次都没测过**。
- 更要紧的是：**shell 域 `Seccomp: 0`，app 域有 seccomp 过滤器** ⇒ 两条路需要的阶段**根本不同**
  （shell 域可直接跳过 W3）。

所以"一直在试跑"的毛病和"范围偏了"是同一件事：我在同一个载体、同一个域上做率的测量，
而没去碰结构性变量（域 / 载体 / 阶段）。

---

## 1. W3 到底是什么，以及它卡在哪（这次定位到了一条指令级性质）

W3 = 用写原语把子任务的 **`seccomp.mode` 清成 0**（必要时再清 `TIF_SECCOMP`），
让 root 子进程**不受 app 的 seccomp 过滤器约束**（否则 Magisk 的 `ksud` late-load /
`finit_module` 会被 `SECCOMP_RET_TRAP` 掉）。

### 墙 = **这个写原语写不出 0**。代码自己写下了这条（`main.c`，"W3 MODE VALUE (gl182)"）：

> `value != 0` → 走**无条件** arm `{pc=value, right=0, left=target}`，其 store 是 `*(target) = value`；
> `value == 0` → 退化成 PeronGH 的**有条件** arm，**只在 `*(target)` 恰好等于节点地址时**才落到
> `target`，否则落到 `target-8`。
> **这正是 W1（value = base+0x100）和 W2（value = init_cred）能落地、而 W3（需要 0）从来没落地过的原因。**

`do_one_write(target, desc, mode, leaf)` 里 `pselect_child_node = leaf ? 0 : 1;` —— **`leaf=1` 就是 value=0 那条**。
所以 `GHOSTLOCK_W3_MODE_VALUE=0`（**app 的配方现在就是这个值**）＝ 选中已知不能落地的那条路。

### 历史证据（这次全量枚举过，不是抽样）

| 事实 | 数字 |
|---|---|
| 归档里 `W3_MODE_VALUE` 的取值 | **`=0` × 65**，`=0x100000000` × **1** |
| 归档日志里的 W3 执行记录 | 几乎全部是 `no app seccomp filter (adb/shell flow); skipping W3` |
| W3 唯一的数据点 | 2026-10-03（gl181）：**W3 route 12/12，孩子 beacon 三发全 `seccomp=2`** |

⇒ **gl182 写的修法（`0x100000000`：非零⇒无条件 arm；低 4 字节 0⇒`mode` 变 0；同时把 `filter_count` 写成 1）
从来没被真正验证过，而 app 的配方到现在仍然写着 `=0`。** 这是 5 天卡点的**实际状态**：
不是"试了 5 天都不行"，而是**这条修法几乎没有被跑过** —— 因为 shell 域会跳过 W3，而项目后来搬到了 shell 域。

### 所以我做的第一件事：给 W3 造一个**能跑起来的受控工况**

新增仪器 **`GHOSTLOCK_FAKE_SECCOMP=1`**：payload 自己装一个
`return SECCOMP_RET_ALLOW` 的过滤器——**它什么都不挡**，但它是一个真的过滤器，
于是 `/proc/self/status` 报 `Seccomp: 2`，且**每个 fork 出来的孩子都继承它** ⇒
`process_has_seccomp()` 返回真 ⇒ **W3 真的会被执行**。

判据用 app 流程自己的那条：**孩子自己写的 beacon 里的 `lead_seccomp`**。

```
arm A = FAKE_SECCOMP=1 + W3_MODE_VALUE=0            （正对照：应该 MISSED，lead_seccomp=2）
arm B = FAKE_SECCOMP=1 + W3_MODE_VALUE=0x100000000  （gl182 的修法：应该 LANDED，lead_seccomp=0）
```
放在 **BFU** 跑（`AFU=0`）：W3 是**写原语**的性质，与 regime 无关，而 W1/W2 在 BFU 才落地。
脚本 `work/w3-fakeseccomp-ab.sh`，交错 A/B，每发独立判定（`no-w3` 的发**不计入**结论）。

---

## 2. ★ 但更值得做的是**绕开这堵墙**，而不是撞它

我们自己的源码里（`main.c`，gidprobe 段）早就写下了一条 AOSP 行为：

> AOSP 在 zygote 里缓存 `g_is_security_enforced = security_getenforce()`，而 `SetUpSeccompFilter()`
> **在它为 0 时直接 return** —— 所以 **permissive 启动时，任何 app 都不会被装上 seccomp 过滤器**。
> 我们的 W1 是运行时翻转 enforcing 的，晚于 zygote 的快照，所以 **W1 本身不会去掉 seccomp；
> zygote 必须在 enforce==0 的时候重启**。

**上 AOSP 源码核实（2026-10-08），两处独立来源都一致，连日志字符串都对上：**

```cpp
// frameworks/base/core/jni/com_android_internal_os_Zygote.cpp
static void SetUpSeccompFilter(uid_t uid, bool is_child_zygote) {
  if (!gIsSecurityEnforced) {
    ALOGI("seccomp disabled by setenforce 0");
    return;                                   // <-- 直接不装过滤器
  }
  if (uid >= AID_APP_START) { ... set_app_seccomp_filter(); }
  else                      {   set_system_seccomp_filter(); }
}
```

### ⇒ 这给出了一条**不需要 W3 的流程**

1. **app 域跑一次 exploit，只做 W1 + W2**（拿 permissive + 把子任务 cred 换成 init_cred）。
   这两步**不需要任何被 app 过滤器挡住的系统调用**（被挡的是 `finit_module`/`mount` 这类，
   属于最后交给 Magisk 的那一段）⇒ **在过滤器下也能跑完**。
2. **趁 `enforce == 0` 重启 zygote** —— 就是本项目的**软重启**，
   2026-10-07 已实测：`boot_id` 不变、`uptime` 只 +68 s、`su -c id` 仍是 `uid=0 context=u:r:magisk:s0`、
   三个 payload PID 原样存活、BT `crashed 0`。**root 会话不丢。**
3. 重启后**新起的 app 进程不再有 seccomp 过滤器**（`gIsSecurityEnforced == 0` ⇒ 不装）
   ⇒ 再由 app 跑完整链条（包括 Magisk handoff）⇒ **W3 从关键路径上消失。**

**这条路的每一块都是本项目已经验证过的零件**（W1/W2 能落地、软重启保 root），
只是**从没有人把"AOSP 在 permissive 下不装过滤器"这条事实接进来**。

### 待核实的三个点（诚实列出，别当成已成立）

1. **`gIsSecurityEnforced` 会不会被 live 的 SELinux callback 更新**——如果会，那 `setenforce 0` 之后
   *不重启* zygote 也生效，第 2 步可以省掉（更好）。需要看 `nativeSecurityInit` 是否注册了
   `selinux_android_set_callback`。**两种情形都不影响流程成立**，只影响要不要软重启。
2. **handoff 到底需不需要被挡的系统调用**：代码的判断是"需要"（`ksud` late-load / `finit_module`），
   所以 W3 或者"无过滤器"二者必居其一。这个要用实测确认（跑一次 handoff 看 SIGSYS）。
3. **超出的依赖没变**：app 域在 AFU 下的 W1/W2 仍然受 **AFU 的 stamp 老化**问题影响（round120）。
   那是**另一个**独立问题，不会因为 W3 被绕开而消失。

---

## 3. 顺带的第二个 app 域缺陷（便宜的、非破坏性的）

同一段注释里记着 app 域的另一个卡点：

```
[!] SIGSYS: syscall 159 blocked by the seccomp filter; skipping it   (setgroups)
[!] SIGSYS: syscall 149 blocked by the seccomp filter; skipping it   (setresgid)
[-] payload could not normalise creds: uid=0 gid=978702224
```
即 **W2 换了 uid 但 gid 没换，而用户态修正被 `SIGSYS` 掐死**。
注释自己指出：`setregid(143)` / `setgid(144)` / `setfsgid(152)` **"nothing in the tree has ever
probed for them"** —— 三个都是**没有被过滤的** gid setter 的可能性。
`--gidprobe` 模式可以做这件事，**非破坏性、不用 root、不用爆发 walk**。若其中之一被允许，
app 域的 cred 归一化就是一行的事。**（若走通第 2 节的无过滤器路线，这一条也自动消失。）**

---

## 4. 实测（2026-10-08，BFU，全程 `GHOSTLOCK_FAKE_SECCOMP=1`）

| 时间 | 臂 | 结果 | W3 执行 | W3 判据 |
|---|---|---|---|---|
| 12:03 | A（`=0`） | PANIC `+0x13fc` | **是**（walk#5 route won；第 2 笔崩在 spray） | — |
| 12:14 | B（`0x100000000`） | PANIC | 是（`w3_ran=3`） | 没走到判定行 |
| **12:20** | **A（`=0`）** | **DOORS-OPEN（机器存活）** | **是（4 轮）** | **见下** |
| 12:22 | B | DOORS-OPEN | 未知 | **日志在 adb 掉线中丢失（42 B）⇒ 不可用** |
| 12:28 | B | PANIC `+0x4b8` | 否（W1/W2 没落地） | — |
| 12:31 | B | 中止 | — | 设备掉线（`boot_id unreadable`，安全退出） |

**12:20 那一发的现场（本轮最有价值的数据）**：
```
[GLROOT] payload: doors open
[GLROOT] shell up
[*] W3: TIF_SECCOMP+mode attempt 1/6
[*] === W3: TIF_SECCOMP === target=child_task+0x88 mode=1 leaf=1
[*] witness[W3: TIF_SECCOMP]: ... -> MISS(buddy → 拒绝点火，重新喷洒)
[*] W3: TIF_SECCOMP+mode attempt 2/6
[*] === W3: TIF_SECCOMP === ...      -> witness ... HIT     ← 页是我们的
[*] === W3: seccomp mode === target=child_task+0x8e8 mode=1 leaf=1
[*] witness[W3: seccomp mode]: ...   -> HIT                  ← 也是我们的
[*] W3 beacon line after 1s: thr_seccomp=2 lead_uid=0 lead_seccomp=2 lead_filters=1
[*]   -> leader uid=0 seccomp=2: W3 is NOT in effect on the task we write
```

### 本轮**能站得住**的三条结论
1. **W3 现在可执行、可观测**（仪器生效，本树首次真正跑 W3）。
2. **墙的机制被正面证实，且排除了回收：** 那一发里 `witness` 报 **HIT**（页确实是我们的，
   kpageflags 的 slab/buddy/chead 三个标志都指向我们），**两次写都 HIT**，而孩子的 beacon 仍然
   **`lead_seccomp=2`**（同时 `lead_uid=0` ⇒ W2 cred 已落地）。
   ⇒ **失败不是"没拿到页"，而是"写没有落到 `target` 上"** —— 与"`value == 0` 走有条件 arm"**完全一致**。
   这是对 gl182 那段分析的一次**独立正面验证**。
3. **W3 失败不 panic**：那一发照常跑完 `doors open` + `shell up` ⇒ **W3 可以廉价迭代**
   （不需要每次都赌 panic 预算）。

### ★★★★★ 12:33 那一发（arm B，可读）把两条性质都钉死了

日志（`w3-1008_123206-B/gl.log`，37 828 B）：
```
[-] W3 mode value = 0x0000000100000000 -> UNCONDITIONAL arm; its low 4 bytes 0x00000000 land in seccomp.mode (0 = disabled)
[*] === W3: TIF_SECCOMP === target=child_task+0x88  mode=1 leaf=1   -> witness ... HIT
[*] === W3: seccomp mode === target=child_task+0x8e8 mode=1 leaf=0   -> witness ... HIT   ← 无条件 arm
<日志到此为止>   （机器随后死亡；`doors open` 在 W3 之前，所以试跑轮询看不见这次崩）
```
ramoops：
```
Unable to handle kernel WRITE to read-only memory at virtual address 0000000100000000
Internal error: Oops: ... PREEMPT SMP     CPU: 1 PID: 504 Comm: gl223
pc : rb_erase+0x140/0x334      lr : rt_mutex_adjust_prio_chain+0x5a4/0x14c0
```

**故障地址就是我们要写的那个值（`0x100000000`）。** ⇒ **`value` 在 erase 的重链接里是当"指针"用的。**
W1 之所以安全，是因为 `value = base + 0x100` **指向我们自己喷洒的页**；而 `0x100000000` 指向空处 ⇒ 崩。
⇒ **gl182 的"写一个低 4 字节为 0 的非零值"这条路是死路**（不是"没落地"，是把内核写崩）。

### ★★★★★ W3 的真实问题（两条测量合起来给出解）
1. **零写不会落在它标称的目标上**：arm A 那发里 `witness` 两次都报 **HIT**（页确实是我们的），
   而 `seccomp.mode` **没变**（`lead_seccomp=2`）⇒ 写落在了字段**旁边**（gl182 注释说 `value==0` 的 arm
   落在 `target-8`）。**代码里本来就有针对这件事的补偿**（`w3_context.leaf_to_target8`），
   但它**只在 `!tcp_route_selected()` 时才做探测**，而本机 `tcp_route_selected()` 为真 ⇒ **探测被跳过**
   ⇒ **W3 每次都瞄偏 8 字节**。
2. **非零值是死路**（上面 12:33 那条）。

**⇒ 解法 = 保留零写，去掉 `TIF_SECCOMP` 那一笔（注释自己说它不必要，而且它是往
`thread_info.flags` 打零写、更危险），然后把瞄准点整体挪 ±8 字节。** 已实现成两个新开关：
`GHOSTLOCK_W3_MODE_ONLY=1`、`GHOSTLOCK_W3_AIM_DELTA=±8`（payload `gl224`，`af8b585b`）。

### ★★★★★ 然后 arm C 把这个解释也否掉了 → **领先假设改成"写对了地址、写错了 task"**
arm C（`MODE_ONLY=1` + `AIM_DELTA=+8`）拿到一个可读数据点（`w3-1008_124659-C`）：
```
[-] W3 aim delta +8 -> flags=child+0x90 mode=child+0x8f0
[-] W3 mode-only: TIF_SECCOMP write skipped
[*] === W3: seccomp mode === target=child+0x8f0 mode=1 leaf=1   -> witness ... HIT
[*] W3 beacon line after 1s: thr_seccomp=2 lead_uid=0 lead_seccomp=2 lead_filters=1
[*]   -> leader uid=0 seccomp=2: W3 is NOT in effect on the task we write
```
**两次测量的交点把它否掉了**：arm A 的 nominal 是 `child+0x8e8`，arm C 的 nominal 是 `child+0x8f0`；
若零写落在 `nominal-8`，则 arm C 恰好应该打到 `child+0x8e8` 而生效 —— **没有**。
两边都 `witness HIT`（页是我们的，回收没问题），两边 `lead_seccomp` 都是 2。

⇒ 排除"瞄偏 8 字节"。**剩下最站得住的是：写对地址、但清错了 task。**
`seccomp.mode` 与 `TIF_SECCOMP` 都是 **per-task（每线程）** 的，而 `fork()` 会复制父线程的 seccomp。
payload 写的是 **`child_task`**（W2 那个孩子），而 beacon 量的是 **leader**；
真正要跑那个不限 syscall 的 root shell 的，是**实际执行 fork+exec 的那个线程**（leader，或文件通道的
服务线程）。**这与 payload 自己 1911-1920 行的疑问完全一致**（"`seccomp` are PER-TASK, not
per-process. W2/W3 write to `child_task`, which ..."）。

**下一格要测的**（按优先级）：
1. **★ 先判定"leaf（值=0）那一笔到底有没有 store"** —— 这是把剩下两个假设分开的唯一办法，
   而且**不需要任何新知识**：把 W3 的**零写**瞄到一个**我们能读回来的字段**上——
   payload 自己就在打印 `lead_comm=[ghostleaf_01234]`，而 `TASK_COMM_OFF = 0x830`。
   一次零写打到 `child_task+0x830` 就会把 comm 前 8 字节清零 ⇒ **beacon 里 `lead_comm` 立刻可见**。
   - 若 `lead_comm` 被清零 ⇒ **leaf 写是好的**，问题在"task 不对 / 地址不对"；
   - 若 `lead_comm` 不变 ⇒ **leaf（值=0）这一笔根本不 store**，W3 的形状设计本身有问题
     （而 W1/W2 用的是非 leaf 形状，所以它们能落地）。
2. 若 1 判定 leaf 写是好的：把 W3 目标从 `child_task` 换成 **leader / 真正 fork+exec root shell 的线程**；
   或让 root shell 由被清过滤器的那个 task 自己 fork（fork 复制父线程的 seccomp）。
3. 兜底：`AIM_DELTA=-8`。

### ★ 顺带发现：`task_seccomp` 这个偏移在树里有**四个值**，而内核只认 `0x860`
反汇编 `copy_seccomp`（`fw/vmlinux.elf`）直接给出答案：
```
ldr x8, [x20, #0x868] ; str x8, [x19, #0x868]   ; parent->seccomp.filter -> child
ldr x8, [x20, #0x860] ; str x8, [x19, #0x860]   ; parent->seccomp{-mode,-filter_count}
add x8, x19, #0x860 ; ldr w8, [x8] ; cbz w8, ...; mov w8,#0x800 ; stset x8, [x19]
```
⇒ **`task->seccomp` 在 `+0x860`**（`filter` 在 `+0x868`），**TIF_SECCOMP = `[task+0x00]` 的 bit 11**（`0x800`）。
而树里：`src/kernels/offsets.h` 三个条目分别是 **0x900 / 0x9C8 / 0x8E8**，
`target.h:116` 静态兜底 **0x8E8**（它自己第 163 行的注释却写 0x860），
`runtime_struct_offsets.h:76` 的兜底 **0x9C8**；
只有 `src/kernels/5.15.144-android13-8-gc8ae98590581-ab151/offsets.h:109` 是 **0x860**（= 内核的真值）。
本机 profile 恰好匹配上，所以这次是瞄对的（日志里的 `child+0x860` 也证实了）；
但**任何一个兜底/换 profile 的路径都会让 W3 瞄偏 0x88（或 0x168）字节而毫无声息**。
**建议**：把 `target.h` / `runtime_struct_offsets.h` 的兜底统一改成 **0x860**，并在注释里注明出处是反汇编。





## 5. 本轮已落地的改动

| 改动 | 文件 | 说明 |
|---|---|---|
| `GHOSTLOCK_FAKE_SECCOMP=1` | `src/core/main.c` | W3 的受控仪器（上面第 1 节）。装 `SECCOMP_RET_ALLOW`，什么都不挡，只为让 W3 真的执行 |
| restamp 计数移到 stamp **之前** | `src/core/fops.c` | 修 round120 的仪器缺陷：`restamps=` 原先只在路线**跑完**时打印，崩溃的发读不到 ⇒ 现在放进 `mcast route enter` 与 `mcast route seq` 两行 |
| env 登记表补齐 | `src/core/main.c` | 补 `FAKE_SECCOMP` / `W3_MODE_VALUE` / `WITNESS_GATE`（`g_knob_names` 只服务 `--env-dump`，不是过滤器） |

payload：`dfef1075` → **`16b01501`（2,401,440 B）**，设备上 `/data/local/tmp/gl223` 已核对 sha。
