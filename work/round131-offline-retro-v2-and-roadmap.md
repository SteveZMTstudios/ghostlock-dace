# round131 — 第二轮脱机复盘（v2）与路线图

> 本轮没有开火、没有改任何代码。全部结论来自三处**可核对**来源：
> ① 设备自己的 BTF（`work/fw/vmlinux.elf`，新写的 `work/fw/btf_dump.py`）；
> ② **认证成功归档** `work/afu-1008_144817-slot1/gl.log` 的原文；
> ③ payload 源码（`work/tools/ghostlock-app/src/core/`）+ 逐函数反汇编（`work/fw/*.txt`）。
>
> 上一版（`round130-*.md`）里我给出的 P1（"让 W2b 排在最后 ⇒ 省掉 normalise"）**被本轮的归档原文否掉**，
> 原因写在 §3。诚实的修正比好看的结论重要。

---

## 0. 一句话结论

**app 域自举与 AFU 认证成功跑的是同一条链、同一份配置；两者唯一的差别是"孩子继承到的 seccomp 过滤器"。**
AFU 的孩子 `Seccomp: 0` ⇒ 凭据 userspace 归一化（`setresgid/...`）成功 ⇒ 通道起；
app 域的孩子继承 zygote 的过滤器 ⇒ `setresgid` 被 trap ⇒ gid 留着连带写的垃圾 ⇒ **通道拒客**。
而 W3（清 `seccomp.mode`）**代码自己写着它一直瞄偏 8 字节**，且**免重编的补偿旋钮已经存在**。

⇒ **下一步不是改代码，是把 W3 的瞄准点用现成旋钮修正并实测。**

---

## 1. 权威结构布局（BTF，一次核定）

`work/fw/btf_dump.py`（新；前一位研究者的 `btf_selinux.py` 把 BTF 成员的 `type`/`offset` 两个 u32 读反了，
所以它打印的每个 offset 都是 type id —— 例如 "uid off=0x0010" 是噪声）。

```
struct cred  size=0xb0(176)
  +0x00 usage            +0x04 uid      +0x08 gid      +0x0C suid
  +0x10 sgid             +0x14 euid     +0x18 egid     +0x1C fsuid
  +0x20 fsgid            +0x24 securebits
  +0x28 cap_inheritable  +0x30 cap_permitted +0x38 cap_effective
  +0x40 cap_bset         +0x48 cap_ambient
  +0x50 jit_keyring      +0x58…0x70 *_keyring
  +0x78 security  ★（不是 0x80）  +0x80 user  +0x88 user_ns
  +0x90 ucounts          +0x98 group_info

struct task_struct size=0x1200
  +0x000 thread_info     +0x598 atomic_flags  +0x5D8 pid
  +0x790 real_cred       +0x798 cred          +0x7A8 comm
  +0x860 seccomp         +0x884 pi_lock       +0x898 pi_waiters
  +0x8A8 pi_top_task     +0x8B0 pi_blocked_on
```

与内核 profile（`kernels/5.15.144-…-ab151/offsets.h`）**逐项吻合**（cred 0x798 / real_cred 0x790 /
comm 0x7A8 / seccomp 0x860 / atomic_flags 0x598）。

### 顺手查出的**陈旧常量**（`core/target.h`，其值属于另一个内核族）
| 宏 | target.h | 本机真值 | 谁在用 |
|---|---|---|---|
| `CRED_UID_OFF` | 8 | **4** | **无人使用**（全树只在定义处出现） |
| `CRED_SECURITY_OFF` | 128 (0x80) | **0x78** | **无人使用** |
| `CRED_CAPS_OFF` | 48 | **0x28** | **无人使用** |
| `TASK_CRED_OFF` 等 | 0x820/0x818/0x8E8 | 0x798/0x790/0x860 | 有：但被 `runtime_struct_offsets.h` 的 `#undef`+`_RSO()` **覆盖成 profile 真值** ⇒ 运行时正确（日志里的 `+0x798` 就是证据） |

⇒ 结论：**当前不失配**，但这四个 `CRED_*` 是**地雷**（一旦有人用，全部错位）。建议标注或删除（不属于本轮改动范围）。

---

## 2. ★ 连带写的精确算式（field-level，已与两处设备读数对上）

payload 源码自述（`main.c:5564-5572`）：
> "The cred swap leaves a collateral store inside the GLOBAL `init_cred` (the pi_tree arm relinks through
> `parent=init_cred`, landing `target` at **`init_cred+8`**)."

把它与 BTF 布局相乘：8 字节 store，**地址 = `init_cred+0x08`，值 = `target`（一个内核指针 `0xffffff80_XXXXXXXX`）**：

| 字段 | 偏移 | 被写成 | 结果 |
|---|---|---|---|
| uid | +0x04 | 不动 | **0（干净）** |
| **gid** | **+0x08** | `target` 低 32 位 | **垃圾** |
| **suid** | **+0x0C** | `target` 高 32 位 = `0xffffff80` | **垃圾** |
| 其余 | — | 不动 | 0 |

两处设备读数**逐位吻合**：
- 残留 root 进程（`ghostleaf_01234`）的 `/proc/<pid>/status`：`Uid: 0 0 4294967168 0`（第 3 位=suid=`0xFFFFFF80`）、
  `Gid: 1162558872 0 0 0`（第 1 位=gid=`0x454B3D98`=target 低半）；
- payload 自打：`payload could not normalise creds: uid=0 gid=1147228048`（`0x44614F90` = **real_cred target** 的低半，
  正是"最后一次连带写来自第二发"的必然结果）。

⇒ **孩子本来就是 uid=0、euid=0、fsuid=0。唯一脏的是 gid（和 suid）。**
而 payload 的判据是 `if (getuid() != 0 || getgid() != 0)` ⇒ **只因 gid 而进入 normalise 段**。
W2b 的修复目标 `init_cred+8`、8 字节零写 ⇒ **恰好覆盖 gid+suid**，方向完全正确（这一点我上一条判对了）。

---

## 3. ★★ 时间窗：W2b 永远救不了这一次 normalise（推翻我上一条的 P1）

**认证成功归档的原文顺序**（`afu-1008_144817-slot1/gl.log`，行号即文件顺序）：

```
 194  [-] second write routed=1                                  ← 同页第二发“返回”
 189? ...（同页第二发开始，见下）
[+] payload creds normalised to uid=0 gid=0                      ← ★ 孩子在这里完成 normalise
212  [*] W2b: repairing init_cred+8 (the cred swap's collateral) ← ★ 修复在那之后
217  [*] === W2b: repair init_cred+8 === target=0xffffff8002b7cac0 mode=1 leaf=1
```

更关键的相邻三行：
```
[*] second write target=0xffffff80670d4f90 mode=2 (same page, no respray)
    waited 300ms for the cred pair (cred/real_cred now match)     ← 孩子发现 pair 闭合并继续
[+] payload creds normalised to uid=0 gid=0                       ← 孩子立刻 normalise
```

⇒ **孩子的 normalise 一旦 pair 闭合就执行；而 parent 的 W2b 还在后面排队**（那一发 W2b 前两次
`MISS(buddy)`、第 3 次才 `HIT`，耗时秒级）。
**所以我上一条的推论"把 W2b 排到最后 ⇒ 孩子继承的 gid 已是 0 ⇒ normalise 段被跳过"是错的**——
不是顺序问题，是**时间窗**：修复到达时，孩子早已过了那个判据。
（`main.c:5565` 自己写着"the repair simply runs first, right after the cred pair is written and **before anything
else touches the child**" —— 归档证明这个设计意图**没有实现**。这是一条可证伪的**实现-设计偏差**。）

⇒ **P1（免除 normalise 依赖）作废。**
⇒ 同时得到一条副产品：**`W2b` 修的是"下一次触碰 init_cred 的人"，不是"这一次的孩子"。**

---

## 4. ★★★ 为什么 AFU 通、app 域不通（唯一变量 = 孩子的 seccomp 继承）

| | 认证 AFU 成功 | app 域深链（E7/E8/030550/032611…） |
|---|---|---|
| 父进程域 / Seccomp | shell(uid 2000) / **0** | untrusted_app / **2** |
| 孩子 cred | `init_cred`（SID = `u:r:kernel:s0`） | 同 |
| 孩子继承的 Seccomp | **0** | **2**（zygote 装的 App 过滤器） |
| normalise | **成功**：`payload creds normalised to uid=0 gid=0` | **失败**：`payload could not normalise creds: uid=0 gid=…` |
| 通道 | `rc=0`，`.glstate/.glout` 可用 | `NO root channel reachable (file channel rc=5…)` |

`setresgid(149)`/`setgroups(159)` 在 app 域被过滤器 trap（源码 `main.c:3030-3045` 自述，且三个 fallback
`setregid(143)`/`setgid(144)`/`setfsgid(152)` **在 app 域全部失败**——日志里从未出现
`payload gid normalised via fallback setter`）。

⇒ **整条因果闭合：**
```
W2 的 pi_tree 连带写 → 全局 init_cred+0x08 = {gid=垃圾, suid=0xFFFFFF80}
  → 孩子 uid=0 但 gid≠0 → payload 进 normalise 段 → setresgid/setgroups 被 app 域 seccomp trap
  → gid 永远不干净 → 通道拒客 + `sh` 相关路径也活不下来
```
**⇒ app 域的唯一真堵点 = "孩子的 seccomp 没被清掉"。这就是 W3。**

> 一处必须修正的旧口径：孩子最终 `context=u:r:kernel:s0`（AFU 归档原文），却**照样跑起了程序**
> （`uid=0(root) gid=0(root) …` 是 `id` 的输出）。所以"kernel 域不能 exec `/system/bin/sh`"**只在 enforcing 下成立**；
> W1 落地后是 permissive，exec 是通的。**先前"seam 哑掉是因为 SID"的说法要降级为待判。**

---

## 5. ★★★★ W3 的真实根因（代码自证 + 免重编旋钮已存在）

`main.c:5829-5846` 原文（2026-10-08 两次实测）：

> **(1) A ZERO write does not land on its nominal target.** `W3_MODE_VALUE=0, leaf=1` 直瞄
> `child_task+TASK_SECCOMP_OFF`，kpageflags witness 报 **HIT**（页确实是我们 的），**可孩子的 beacon 仍说 `lead_seccomp=2`**。
> ⇒ 存储落在字段**附近**而非**字段内** —— 与 `gl182` 的注释一致："the `value==0` arm stores at **`target-8`**"。
> 补偿逻辑（`w3_context.leaf_to_target8`）**已经存在**，但它**只在 `!tcp_route_selected()` 时被探测**，
> 而本机 `tcp_route_selected()==1` ⇒ **探测被跳过 ⇒ W3 永远瞄偏 8 字节。**
> **(2) A NON-ZERO value 也不是出路**：`0x100000000` 会崩在 `rb_erase+0x140`（故障地址就是 value 本身，
> 说明 value 在 relink 里被当**指针**用）⇒ 非零 trick 是死路。

⇒ **W3 从来不是"机制不通"，而是"瞄偏 8 字节"，而且是**一个从未被正确设置的开关**。**
免重编的判决工具也已在树里：
- `GHOSTLOCK_W3_AIM_DELTA=<±N>`：把两个目标整体平移，用**测量**而不是论证定方向（+8 / −8 是候选）；
- `GHOSTLOCK_W3_MODE_ONLY=1`：**跳过** `thread_info.flags` 那笔（更危险的一笔），一次只动一个变量；
- `GHOSTLOCK_FAKE_SECCOMP=1`：给无过滤器的流程造一个过滤器的测试台；
- W3 失败**不 panic** ⇒ 可以廉价迭代。

**方向的理论预期 = `+8`**（零写落在 `target-8`，故把 target 抬到 `seccomp+8` 才能落进 `seccomp+0x00`）。
但按纪律，**用一发实测把它钉死**，不用嘴。

### 5.1 上游的独立佐证（`src/core/session/backend/cve_2026_43499_backend.cpp:250-292`）
```cpp
/* tcp stamps *(target) exactly, so aim straight at thread_info.flags
 * (task+0) / seccomp.mode; only the pselect fallback needs the comm
 * probe to tell [target] from [target+8]. */
constexpr bool exact_target = M::w3_exact_target;
w3_context.leaf_to_target8 = !exact_target;
if (!exact_target) { /* W3-0: leaf dir —— 用 comm 当“目录叶子”**实测**方向 */ }
uintptr_t flags_target = leaf_to_target8 ? child_task - 8
                                         : child_task + TASK_THREAD_INFO_FLAGS_OFF;
uintptr_t mode_target  = leaf_to_target8 ? child_task + task_seccomp_off() - 8
                                         : child_task + task_seccomp_off();
```
⇒ 上游的补偿语义 = **"若原语把值写到 `target+8`，就把 target 传成 `期望地址-8`"**；
本移植的实测是**反方向**（零写落 `target-8`）⇒ 补偿应当是 **`期望地址+8`** ⇒ **delta `+8`**。
**两个独立来源（我方 `main.c:5829` 的实测 + 上游的补偿模式）指向同一个答案。**

另一条上游原文同样重要：成功文案是 **"child seccomp fully bypassed (forked workers run filter-free)"**
⇒ 上游把"清 seccomp"**排在 fork 之前**。**本移植的孩子在 W3 之前就把 file channel 起好了**
（日志顺序：`file channel: fds ready` → 通道失败 → 才 `W3: TIF_SECCOMP+mode attempt`）
⇒ 即使 W3 修好，**这一发的孩子也已经过了那个点** ⇒ 这是 §S3 必须存在的理由（上游是设计上就避开了）。

---

## 6. 上游对照（`work/upstream/repo`，逐项）

| | 上游 | 本移植 | 含义 |
|---|---|---|---|
| W2 写几个字段 | **只写 `cred`** | `cred` **+ `real_cred`** | 上游不闭 pair |
| 凭据 userspace 归一化 | **完全没有**（全树无 `setresgid/setuid/setgid/setgroups`），只查 `getuid()!=0` 就 `execl("/system/bin/sh")` | `uid==0 && gid==0` + 4 条 syscall + 3 个 fallback | **本移植新增**的依赖 |
| 连带写处理 | **预建修复页**（`w2_fast_repair_prebuild → stash_prebuilt_page`），在 cred 落地**瞬间**激活 | `W2b` 排在 stage 返回前（实测**晚于**孩子的 normalise，§3） | 上游解决的是**同一个竞态**，且解决了 |
| W3 | `ops.hpp:47-63`：**"app 流有 zygote 的过滤（挡 `finit_module`）；adb/shell 流 `Seccomp: 0` 所以 W2 孩子不需要 W3"**；W3 = flags + **`seccomp.mode` 必须清零**（`fork()` 凭 mode≠0 重挂 TIF_SECCOMP）；**pselect 路径要用 comm 探针分辨 `[target]` vs `[target+8]`** | 同两笔，但**一直瞄偏 8 字节** | **上游给了正解的坐标：comm 探针判别 `[target]`/`[target+8]`** |

⇒ **W3 是上游为 app 流设计的必经一步**，与我方本轮结论一致；而且上游还给了"怎么判 `[target]` vs `[target+8]`"的具体方法。

---

## 7. 我这几轮的判据错误（留档，勿再犯）

1. **拿"我记忆里的字段布局"当推理起点** ⇒ 先后得出"uid=0xFFFFFF80"（其实是 **suid**）与"gid=低半"两个互斥结论。
   本轮用 BTF 结束争论。**判据必须来自设备/镜像，不能来自记忆。**
2. **`owner pool: 6 tasks` 当"W1 落地"的独立证据** —— 不充分（那只证明 `perf_event_open` 通了）。
   权威判据是 `[ckpt] … write LANDED`，以及 root 侧读回 `enforce=0` + 孩子 `getuid()==0`，
   且 `checkreqprot=1` 是 W1 store 的**固有副作用**、不是失败。
3. **`route won` / `witness HIT` 当"store 落到 target"** —— 纪律明写 `route won ≠ store 落到 target`
   （`W3` 那条 2026-10-03 的 12/12 routed + witness HIT，字段仍是 2，就是反例）。
4. **观测落点选在 `/data/local/tmp`**（app 域写不进）⇒ 4 发深链被误读成"seam 不成立"。
5. **`hooks[]` 顺序查找** ⇒ "两处都放"实际只测了 `hooks[0]`。
6. **把"设计意图"当"已实现"** ⇒ P1 就是这么来的（§3）。
7. **P1 依赖的顺序我没有先核代码**（本轮才核）：同页第二发在 `do_one_write` **内部**（W2 之前），FRESH 在 `W2b` **之后**。
   顺序本身没错，错在**孩子的 normalise 比两者都早**（时间窗）。

---

## 8. 路线图（按"能否免重编"和"成本"排序）

### S1 ★ 最高优先：把 W3 的瞄准点用测量钉死（免重编，AFU 路，1–2 发）
- **臂**：`afu-shot.sh slot1` + `EXTRA_KV="GHOSTLOCK_W3_MODE_ONLY=1;GHOSTLOCK_W3_AIM_DELTA=8"`
  （第二臂 `-8`；两臂都是**只加键、不写配方**，AFU 路本来就用 `run.sh` + `recipe.env`，harness 会校验）。
- **为什么在 AFU 路**：W1 命中率高、能走到 W3 的概率大、且 `/proc/<pid>/status` 与 `dmesg` 可直接由 adb 读（不需要 `run-as`/AFU 二次操作）。
- **预言（可证伪）**：孩子 beacon 由 `lead_seccomp=2` → **`lead_seccomp=0`**；且日志不再出现
  `leader uid=0 seccomp=2: W3 is NOT in effect on the task we write`。
- **判据（单一字段）**：`beacon … lead_seccomp=` 的值；辅判据：`W3 aim delta +8 -> flags=… mode=…` 回读 + `W3 mode-only` 回读。
- **成本**：低（W3 失败不 panic；AFU 命中率高）。**放弃条件**：`+8` 与 `-8` 都不动 `lead_seccomp` ⇒ 转 S2b。

### 8.1 S1 第一次执行：**战场选错**（教训留档）
- 我按"AFU 命中率高、`/proc` 好读"选了 AFU 路，**但没有先核实"AFU 流会不会跑到 W3"**。
- 归档判决：`afu-1008_144817-slot1/gl.log` 只有一行 W3 相关的字 ——
  **`[+] no app seccomp filter (adb/shell flow); skipping W3`**；本次 S1 的 4 发同样 0 条 W3 行。
- payload 自己写着（`main.c:4457-4463`）：
  > "W3 ... is the one stage the shell/adb flow **can never exercise**: `process_has_seccomp()` reads THIS process's own
  > `/proc/self/status`, sees `Seccomp: 0` and **skips** the stage. **Every archived run says exactly that**, so the ...
  > **`GHOSTLOCK_FAKE_SECCOMP=1`** ... a W3 testbed for flows that have no filter."
- ⇒ **S1 改用 `GHOSTLOCK_FAKE_SECCOMP=1`**（文档指定的测试台），或改到 app 路。
- **附带（如实记，不作交付结论）**：S1 第一臂（`+8`，AFU，slot1）出现 **`[GLROOT] payload: doors open`** ⇒ 自 10-08 以来**又一次 AFU DOORS-OPEN**
  但 `hits=0`，且**该发之后设备 panic 掉线**（下一条臂 push 即 `device not found`）⇒ **不是一项经认证的成功**。
  同批另 3 发 `PANIC(offline) walk_won=0` ⇒ **今日 AFU 的 W1 命中率 ≈ 1/4**（样本 4，仅登记）。
  该发还带 `GHOSTLOCK_KEEP_PERMISSIVE=1` 的收尾行（"SELinux left PERMISSIVE ON PURPOSE"）与
  `slot1 owner == slot0 owner … set GHOSTLOCK_TASK_LEAK=1` 警告 —— 后者**不是 app 域独有**（AFU 也有），与我此前的联想不符。
### S2 把胜出的 W3 臂搬进 app 域（免重编）
- **臂**：`bfu-try.sh 'GHOSTLOCK_MCAST_TRIPLE_OFF=0x18;GHOSTLOCK_MAX_ATTEMPTS=1;GHOSTLOCK_W3_MODE_ONLY=1;GHOSTLOCK_W3_AIM_DELTA=<胜出值>'`
- **预言**：`leader uid=0 seccomp=0`。
- **注意（重要）**：即使 W3 清了 seccomp，**本次的 normalise 已经跑过了**（§3 的时间窗）。
  所以本步的判据只能是 `lead_seccomp`，**不能**要求 `creds normalised`。见 S3。

### 8.2 S1' 执行（AFU + `FAKE_SECCOMP=1`，±8 交错 6 发）：**`-8` 被否；`+8` 仍未测**
测试台确认可用：每一发都打印
`fake seccomp: installed (blocks nothing) -> Seccomp: 2 -- the W3 stage will now run in this flow` ✓

| attempt | delta | 结局 | 是否到 W3 |
|---|---|---|---|
| 1 | +8 | `PANIC(offline) walk_won=0` | ✗ |
| 2 | −8 | `PANIC(offline) walk_won=0` | ✗ |
| 3 | +8 | `PANIC(offline) walk_won=0` | ✗ |
| **4** | **−8** | **`DOORS-OPEN walk_won=4 write_landed=4 beacon lead_uid=0 hits=1`** | **✓**（唯一一发） |
| 5,6 | +8 / −8 | 无 verdict（未起或未捕获） | ✗ |

唯一到 W3 的那发（`afu-1009_160512-slot1`）原文：
```
[-] W3 aim delta -8 -> flags=0xffffff803a4c6bf8 mode=0xffffff803a4c7458
[-] W3 mode-only: TIF_SECCOMP write skipped
[*] W3: TIF_SECCOMP+mode attempt 1/6
[*] === W3: seccomp mode === target=0xffffff803a4c7458 mode=1 leaf=1
（日志到此为止，没有 filter-free / seccomp fully bypassed）
```
**验算（可机械核对）**：`task = flags + 8 = 0xffffff803a4c6c00` ⇒ `task + 0x860 = 0xffffff803a4c7460`；
而 delta=−8 把目标放到 `task+0x858`，零写再落 `target-8 = task+0x850` ⇒ **离 `seccomp.mode` 更远 8 字节**。
⇒ **`-8` 方向错（n=1，与 2026-10-08 那条"零写落 target-8"的实测自洽）**；**`+8` 是唯一可能的方向，但本批 3 发 `+8` 全部死在 W1 ⇒ 假设仍未测**。
⇒ 今日 AFU 的 W1 命中 ≈ 2/10（S1 4 发 + S1' 6 发）⇒ **AFU 已不是廉价测试台**；W3 的判决应改到 **app 路**（那里 W3 在 E7/E8/030550 共 3 次被执行过）。

### S3 让"seccomp 已清"能被这一发的孩子用上（**需要你点头：payload 改动**）
两条候选，都**改 payload 哈希 `d252add5`**：
- **S3a（上游做法，最优）**：把 W2b 从"stage 末尾再跑一次"改成 **预建修复页 + 在 cred 落地瞬间激活**
  （上游 `stash_prebuilt_page/activate_prebuilt_page` 的语义）⇒ 孩子在 pair 闭合后的**几十毫秒内**就看到 gid=0 ⇒ **normalise 段整体被跳过** ⇒ 完全不依赖被 trap 的 syscall。
- **S3b（一行级）**：在 W3 成功之后**再跑一次 normalise**（或把 normalise 挪到 W3 之后）。
- 也可考虑 S3c：删掉 `gid==0` 要求（上游保真），但与本移植 2026-09-30 的注记冲突（enforcing 下 `sh` 会死），**需要一次 enforcing/permissive 的判别实验**才能定谁对。

### S4 seam（app 域最后的 root 执行通路）判别（免重编）
- **现状**：`.gl_pwned` 两次被写成 `root:root`、内容 = 我们的 hook 路径 ⇒ **"载荷找到并调用了 `gl_run(hook)`"已证**；
  但 hook 体从未执行（无 marker、v3 的 `sleep 20` 未出现，gap 恒 6.1s）⇒ **"调用"≠"执行"**。
- **判别实验**：把 v3 hook（含 `sleep 20` 的免写入判据）放到 **AFU 深链**上跑。
  - AFU 上 gap≈26s ⇒ seam 可执行 ⇒ app 域的问题在**域相关**（seccomp/标签/路径可见性）；
  - AFU 上 gap 仍 6.1s ⇒ seam 的 `gl_run` **整体**哑掉（与域无关）⇒ 换交付形态。
- **成本**：低（一次深链；AFU 命中率更高）。**这条决定 app 域最终交付形态是 hook 还是别的。**

### S5 率（总瓶颈）
- 现状：app 域 W1 命中 ~12/21；深链（pair 闭合）~1/5（FRESH 臂 1/5）。
- 两条正交杠杆：
  1. **同页第二发在 app 域为何不闭合 pair**（E7/E8/030550 = 3/3 `second write routed=1` 但 pair 未闭合；
     AFU 同一臂闭合）。这是**唯一还没解释的域相关差异**，且它直接决定"能不能不靠 FRESH"。
  2. **`owner pool exhausted -- rebuilding`**：`MAX_ATTEMPTS=1` 只是诊断（绕过），真正的修法是把 walk 数与池容量解耦。
- 回收配置（`FLUSH=0`/`PRESTEAL=0`）是**AFU 专属**结论；app 域是否该另配，**登记为未研究**。

### S6 自举端到端（离线确认，需要你拔线 + 长按电源）
- 只有在 S1–S3 有结果之后再谈；否则只是重复"死在 W1/W2/or 通道"。

---

## 9. 未决问题（各自一句判决实验）

| # | 问题 | 判决实验 | 判据 |
|---|---|---|---|
| O1 | app 域通道 `rc=5`(EIO) 的**确切**成因（gid？标签？seccomp？`HOME_DIR` 路径？） | 修好 W3 后重跑；同时对比 AFU 的 `g_home_dir` 与 app 域的取值 | `root channel USABLE` 行 |
| O2 | seam 为何"被调用却不执行" | §S4 的 AFU/深链判别 | `pair-wait → fds ready` 的 gap |
| O3 | app 域同页第二发为何不落 `0x790` | **见 §9.1（加了混淆项）** | `cred pair never closed (cred=… real=…)` |
| O4 | W3 `+8` 还是 `-8` | §S1 | `lead_seccomp` |

### 9.1 ★ O3 的嫌疑混淆项：`tri`
`afu-shot.sh` 的头部写明：**认证成功那一发是 arm `slot1` = `W2_SECOND=realcred; FRESH=0`（同页第二发）**，
而它当时用的是**默认 `MCAST_TRIPLE_OFF=0`**；app 域的深链发用的是 **`tri=0x18`**。

| | tri | 第二发 | pair 闭合？ | 出处 |
|---|---|---|---|---|
| AFU 认证成功 | **0** | 同页 slot1 | **闭合**（`waited 300ms`） | `afu-1008_144817-slot1/gl.log` |
| app 域 E7/E8/030550 | **0x18** | 同页 slot1 | **未闭合**（`never closed (cred=0 real=10089)`，n=3） | `bfu-shot-1009_02*` |
| app 域 032611 | 0x18 | **FRESH**（独立页） | **闭合** | `bfu-shot-1009_032611` |
| app 域 005702/012225 | **0** | 同页 slot1 | 未走到（W1 的 consumer 崩 `+0x1b0`） | 早期发 |

⇒ 两条互斥假设，**一次 A/B 可分开**：
- H1「app 域的同页复用路径本来就坏」（源码 2026-10-03 记过：`calls=0 success=0`）⇒ 那么 AFU 能闭合就说明**它是域相关的**，O1/O3 同源；
- H2「`tri=0x18` 把第二发的落地条件改掉了」（三元组进 `pi_tree_entry` 后，第二发的 `*(target+8)` 条件读到的内容不同）
  ⇒ 那么 app 域应当试 **`tri=0x18` + `FRESH=1`**（已知可闭合）以及 **`tri=0` + `FRESH=1`**，看 W1 是否还活。

**判决臂**（app 域，各 n≥2）：
1. `tri=0x18; MAX_ATTEMPTS=1; FRESH=1`（已知：闭合 ⇒ 控制臂）
2. `tri=0;    MAX_ATTEMPTS=1; FRESH=1`（新：W1 会不会像 005702 那样死在 `+0x1b0`）
3. `tri=0;    MAX_ATTEMPTS=1; W2_SECOND=realcred; FRESH=0`（新：AFU 认证配置原样搬进 app 域）
判据 = `walk_won` 计数 + `cred pair never closed` 的有无。**这三条决定"app 域到底该配哪套"**，成本低（不起新机制）。

---

## 11. ★ 路线选择与"率"的机制结论（本轮新增）

### 11.1 选 **Shizuku + AFU**（不是 BFU+W3）
| | 载荷域 | Seccomp | 需要 W3 | normalise | 已认证 | 剩余未验证项 |
|---|---|---|---|---|---|---|
| **Shizuku + AFU** | **shell (uid 2000)** | **0** | **否** | 成功 | **是（1 发，四项硬判据）** | 率（+ 谁触发 Shizuku） |
| BFU 自举 | app (untrusted_app) | 2 | **是** | 失败 | 否 | W3 瞄准、清完 seccomp 后被本发用不上、seam、率 |
理由：① 它是**唯一有认证成功**的路线；② 它是**你定下的交付口径**（"交付路径 AFU + shell(uid 2000)；前提 Shizuku AND AFU"）；
③ Shizuku 的 UserService 本来就把载荷跑在 shell 域 ⇒ **与 `afu-shot.sh` 代理路同域同 uid** ⇒ 代理路上的所有结论可直接搬用；
④ BFU+W3 是"**完全不用 Shizuku**"的进阶变体，多背 4 件未验证的事，而认证路线一件都不需要。

### 11.2 ★★ 率的机制结论：**每发的"第一次写"没有见证 ⇒ miss 直接 panic**
今天的 AFU 失败**全部**是"第一次写"(`walk_won=0`) + `+0x4b8`（页不是我们的 = 回收 miss）。
源码逐字确认（`main.c:822-834`）：
> "it can only speak once the child is **ROOTED**, i.e. **after W2 landed**. **W1 and W2's first write still ignite unverified** --
> before that there is no privileged process able to read `/proc/kpageflags` (the parent is uid 10089 …)."
> "* a MISS costs one respray, never the run: if every attempt misses, the stage ends exactly as it does today."

⇒ **`WITNESS_GATE` / `MAX_ATTEMPTS` / respray 全都只对"第二次以后的写"生效。** 一个 run 的成败 **≈ 第一次写的单发回收命中率**。
⇒ 这也解释了 AFU 今日 `door=2/7`：与状态量无关（成功/失败的内存区间**互相重叠**：27100 崩、30004 成；13476 崩、13120 成）。

### 11.3 由此得到的"率"的候选杠杆（按成本）
1. **`GHOSTLOCK_MCAST_ATTEMPTS`（配方=3）** —— 只在"页是我们的、盖章/时机飘"时才可能有用；对"页不是我们的" miss **必然无效**。
   验证它 = 一次**否证**实验，但便宜，且 `MCAST_ATTEMPTS` **不在**项目的"已否证"清单里。
2. **CPU pcp 链表**：项目自己的 2026-09-29 记录已把"目标块落在哪条 pcp 链表"列为最脆处，并实现了 `pin_to_core_other()`
   （上游没有）；今天每发都是 `cpu pair: main=0 consumer=1`、`route cpu=0`。
3. **给第一次写一个见证**（机制改动）：需要 W2 之前就有能读 `/proc/kpageflags` 的进程 —— 现有证据是**没有**
   （uid 2000 无 `CAP_SYS_ADMIN`）⇒ 属于研究项，不是旋钮。
4. **回收几何**（`SENDS`/`SENDM`/`BALLOON_*`）：未见 A/B；上游的 `HeapContext` 用 `prepare/spray/pre/post` 四组 + `prebuilt`/`quarantine` 页，
   与我们的单页+重跑不同 ⇒ **值得逐项对照**。

### 11.4 W3 账本的最后一块（app 路，delta=+8，`bfu-shot-1009_161838`）
```
=== W3: seccomp mode === target=0xffffff804b4d6268 mode=1 leaf=1
witness[W3: seccomp mode]: page=… pfn=65f54 flags=0x8000 chead=1 -> HIT     ← 页是我们的、点火成功
W3 lost the child (status=0x300)                                            ← status=0x300 = exit code 3
W3 seccomp clear failed; chain will retry
```
`0x300` = 载荷自己的 `cred pair never closed → _exit(3)` ⇒ **那一发的 pair 没闭合（`lead_uid=10089`）⇒ 孩子在 W3 之前就死了**
⇒ **W3 在给一个死 task 写**。再叠加代码核实：`tcp_route_selected()` 为真 ⇒ 探测被跳过 ⇒ base = 名义值 ⇒ **`+8` 恰好把零写送进 `task+0x860`**（算术正确）。
⇒ **app 路的 W3 实测被 O3（pair 不闭合）先卡住**：必须先用 `FRESH=1` 拿到 pair 闭合的一发，W3 的判决才有效。

### 11.5 ★★ 上游回收序列 vs 我方（率的最终对照，`upstream/repo/src/core/support/util.cpp:600-720`）
**上游 `prepare_kernel_page()` 的顺序**（逐行）：
1. `snitch.scan()` 泄漏一个 mm_struct → `base = leaked & ~(ORDER3_SIZE-1)`（**对齐到 order-3 块**）
2. 按该 base 造好 payload；
3. 建 **reclaim socketpair**（`SO_SNDBUF=1MiB`、`O_NONBLOCK`）与 **`pcp_shaping` socketpair**，先 **`sendmsg(pcp_shaping_sv[0])` 一次**做形状；
4. **`pin_to_core(main_cpu)` + 4× `sched_yield()`**；
5. 关掉 `pre_ctx`/`post_ctx` 的 memfd，并按 **`mm_objs_per_slab` 步长**关掉 `spray_ctx` 的 memfd ——
   即 **每个 slab 关一个**（制造一次 full→partial，把 slab 推到 node partial 表）；
6. 关掉 pcp_shaping 两端 + 4× `sched_yield()`；
7. 关掉 snitch 的 `leak_memfd`（注释原文：**"closing it is what drops the mm_struct reference the spray depends on"**）；
8. `SKB_RECLAIM_SENDS` × `sendmsg(reclaim_sv[0], MSG_DONTWAIT)` —— 真正的回收。

**★ 三处结构性差异（都可核对）：**
| | 上游 | 我方 |
|---|---|---|
| 页归属验证 | **完全没有**（`ops.cpp` 全树无 `kpageflags`/`pagemap`/`not ours`/`refuse`）⇒ **靠回收本身可靠** | `witness_check()`（kpageflags）**是我方独有的补丁**，且**只覆盖第二次以后的写** |
| 回收确定性 | 泄漏 → 释放 → **紧接着在同一（钉核）CPU 上取回同一块** ⇒ **目标块"按构造"是我们的** | AFU 交付配置 **关掉了自己的 pcp 塑形**（`FLUSH=0`、`PRESTEAL=0`，项目记为"D1/D2 净伤害"）⇒ 少了那层确定性，只剩 `PAIRS=48` 的回收发送 |
| 每 slab 一 poke | 显式（按 `mm_objs_per_slab` 步长关 memfd） | 有自己的等价物（`util.c` "pokes one object out of a still-full prepare slab"），但被 `MOVRECLAIM` 等开关控制，且 **`MOVRECLAIM` 被否证** |

⇒ **可检验的假设 H1**：AFU 第一次写的 miss 率高，是因为**交付配置把回收确定性那层关掉了**，而用"拒绝点火"去补——
而"拒绝"在第一次写上根本不可用（§11.2）。⇒ **下一步的机制项应优先"把上游那套确定性补回来"**，
而不是继续在重试次数上加码。

### 11.6 率电池结果 + **我自己的 H1 被否** + 唯一的未解释结构矛盾
**电池（A=交付配置 / B=+`MCAST_ATTEMPTS=12`，各 4 发）**：完成 8 次调用，**有效只有 5 发**：

| | A（交付配置） | B（attempts=12） |
|---|---|---|
| r1 | `won=0 landed=0 doors=0` `+0x4b8` | `won=0 landed=0 doors=0` `+0x4b8` |
| r2 | `won=2 landed=3 doors=0` `+0x1b0` | `won=5 landed=6 doors=0` `+0x4b8` |
| r3 | **`won=4 landed=4 doors=1 `（`hits=1`、`beacon lead_uid=0`）** | —（被纪律挡） |
| r4 | —（被纪律挡） | —（被纪律挡） |

⇒ **无效的 3 发不是失败**：归档只有 `recipe.env`+`regime.txt`、日志停在 `[recipe]` 行 ⇒ 是 `afu-shot.sh` 的
**`exit 8`（存在 root 残留 ⇒ 拒绝测量、绝不重启）**。因此**成功会阻塞后续测量**，而 panic 会自行重启设备
⇒ **一个 session 只能拿到"直到第一次成功"为止的样本**（n=3 vs 2 ⇒ **本次 A/B 不确定**）。
顺带两条：**AFU 单发只要 ~1 分钟**（10 分钟跑完 8 次调用）；**今日 AFU：12 发 → 3 次 DOORS-OPEN（2 次有 `lead_uid=0` 独立见证）**。

**★ H1 被否（我自己提出、我自己验掉）**：我方 `util.c:31` 的注释逐字写着
`sendmsg(pcp_shaping_sv[0]) -> pin_to_core -> close pre/post/spray memfds`
⇒ **上游那套塑形序列我们本来就有**（D1–D4 变体齐全），而 AFU 交付配置是**按测量**把它们关掉的
（"D1/D2 在 AFU 下是净伤害"）。所以"我方缺回收确定性"**不成立**。

**★ 唯一的未解释结构矛盾（今天最后的产出）**：
```c
int tcp_route_selected(void)      { … return active_offsets->compact_waiter; }        // 本机 = 1
int multicast_route_selected(void){ … return active_offsets->mcast_waiter_off != 0; } // 本机 = 1
```
两者**同时为真**，而实际派发走 **mcast**。可核对的后果：`tcp_route_selected()` 决定
① **W3 的 `W3-0: leaf dir` 探测是否跳过**（跳过了 ⇒ 假设"tcp 精确落 target"）；② payload 布局（TCP 版偏移）。
⇒ 一半几何按 TCP 配、写却由 mcast 执行 ⇒ **W3 的瞄准假设必然是错的**（与实测 8 字节偏差自洽）。
建议：用**记录在案的 regime/n** 重测一次 `GHOSTLOCK_MCAST=0`（= 让派发真正走 TCP 路，且**不改 payload 布局**），
因为它是今天唯一没有解释的结构差异；注意这等价于此前被记作"否证"的 `ROUTE=tcp`（那条否证**没有留下 regime/n**）。

## 12. ★★★★ 设备当前状态：一个**活的、经四项判据验收的 root**（2026-10-09 16:44 起）
交付配置（`afu-shot.sh slot1` + AFU + `BALLOON`/`FORCE_W1`/`KEEP_PERMISSIVE` 原样）跑出 `afu-1009_164255-slot1`：
```
[+] root channel USABLE via the file channel (/data/local/tmp/.glreq -> .glout); `su` will work in this and the enforcing state
[+] W2 witness: beacon lead_uid=0 -- child_task really is uid 0 (independent of the route)
[+] [GLROOT] payload: doors open
```
**独立性验收（只读，2026-10-09 17:0x 现取）**：
| 判据 | 证据 |
|---|---|
| ① root 域可执行 | `su -c id` → **`uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0`** |
| ② file channel 应答 | `.glreq`/`.glout`/`.glstate` 均在（`root:root` 0666） |
| ③ root 能力 | `glroot.info` = `pid=10470 uid=0 euid=0 gid=0` + `/bits/bit0=root bit1=enforce-open bit2=enforce-write` |
| ④ 设备完整 | `boot=7011567c`、**BL `locked=1`**、`Bluetooth crashed 0`、`enforce=0`（`KEEP_PERMISSIVE=1` 的有意选择） |
另：`/data/local/tmp/su`（`root:root` 0755、420 B，**未被 withdrew**）= 通道 shim，末行 `exec /data/local/tmp/gl225 --connect "$@"`；
3 个 `root` 所有的 `gl225` 进程存活；`uid_beacon` 记 `boot_id=7011567c … lead_uid=0 lead_seccomp=0 lead_filters=0 lead_ok=1`。
⇒ **`gid=0`**：在 AFU/shell 域里 userspace normalise 成功（正是 app 域拿不到的那一步）。

**纪律动作：设备上存在活的 root ⇒ 立即停止一切设备操作（不重启、不杀、不再测量）** —— `afu-shot.sh` 的
`exit 8` 也是同一纪律。**注意**：载荷自己的收尾行提醒 `KEEP_PERMISSIVE=1` 会留 permissive（audit flood 风险）
⇒ 本 session 结束后应 `adb reboot`（由 Steve 决定时机）。

**今日 AFU 率（可核对）**：12 发 → **3 次 DOORS-OPEN**（`155242`/`160512`/`164255`），其中 **2 次有 `lead_uid=0` 独立见证**，
**1 次（本次）`su -c id` 实测通过且至今存活** ⇒ **≈17–25%**（样本 12，仅登记）。失败全部是"第一次写"的回收 miss（`+0x4b8`）。

## 13. ★★★★ 经活 root 的只读勘测（`work/root-survey-1009_170728/`，2026-10-09 17:08）
取证：`survey.txt`（7246 B）+ `dev-su` / `dev-glroot.info` / `dev-.glstate` / `dev-.glreq` / `dev-.glout` / `dev-uid_beacon`。
勘测者 = 那个内核域（`u:r:kernel:s0`）uid 0 的通道孩子 —— **这正是率的瓶颈里缺的特权读者**。

### 13.1 ★ 连带写的 field-level 真值（此前只有 BTF 算术）
```
pid=13327（未 normalise 的孩子）: Uid: 4294967168 0 4294967168 0    Gid: 1678383512 0 0 0
pid=13412 / 13413（已 normalise）: Uid: 0 0 0 0                      Gid: 0 0 0 0
```
按 BTF（`uid@0x04 gid@0x08 suid@0x0C`）与 `/proc/status` 的字段序（uid, euid, suid, fsuid）反推：
**连带写是两笔** —— `*(init_cred+0x00) = T1`（⇒ `usage` 与 **`uid`**(+0x04) 被写脏）与 `*(init_cred+0x08) = T2`（⇒ `gid`(+0x08) 与 `suid`(+0x0C) 被写脏）。
高半恒 `0xFFFFFF80` ⇒ 两笔存进去的都是**内核指针**。
⇒ **`W2b` 只清 `init_cred+8` 那 8 字节 ⇒ 修不到 `uid`(+0x04)** ⇒ 这就是 `getuid()!=0` 的来源；
⇒ 正确的修复应当覆盖 **`init_cred+0x04`（uid+gid 一起清零，且不碰 `usage`）**；若只补 +8，`uid` 永远是 `0xFFFFFF80`。
（⇒ 也解释了 app 域为何必须靠 `setresuid` 才能把 uid 弄回 0。）

### 13.2 ★★ 一条免重编、有物理根据的率杠杆：把 route 挪出 IRQ 核
`/proc/cmdline` 含 **`irqaffinity=0-2`** ⇒ **CPU 3 无 IRQ**；而每发的日志都是 **`cpu pair: main=0 consumer=1`**
⇒ route / 盖章 / pcp 会合**全在 IRQ 核上**，恰好对应两类失败：`+0x4b8`（块被抢走）与 `+0x1b0`（盖章被踩）。
⇒ **`GHOSTLOCK_CORE=3`（main 落 IRQ-free 核、consumer 仍自动选另一核）** 是可直接 A/B 的假设；两者**都不在**项目否证清单里。

### 13.3 其他关键读数（备查）
- **`kptr_restrict=2`** ⇒ `/proc/kallsyms` 对**任何人**都归零 ⇒ 符号表只能靠 boot.img 恢复（我们已做）。
- `dmesg_restrict=0` ⇒ dmesg 可读（已拿到本 session 的 AVC：`avc: denied … scontext=u:r:kernel:s0 … permissive=1` 一片）。
- `randomize_va_space=2`、`panic_on_oops=1`、`panic_on_warn=0`、`kpti=off`、`slub_debug=-`、`cgroup.memory=nokmem,nosocket`、`panic_on_rcu_stall=1`。
- `slabinfo`：**`mm_struct 1024/16 per slab`（order 2）** 与 profile 一致；`task_struct 4608`、`cred_jar 192`、`kmalloc-1k 1024/16`。
- 挂载：**`/data`(f2fs,dm-12) 与 `/cache`(ext4) 都是 `nosuid,nodev`** ⇒ 从 /data 放 setuid 二进制**不会生效**（持久化要另想）。
- 通道孩子：`Seccomp: 0`、`NoNewPrivs: 0`、`CapEff=000001ffffffffff`、`PPid: 1`、`u:r:kernel:s0`；`.glstate=1791535470.4216 0`、`.glout=0`。
- `su` shim 末行 `exec /data/local/tmp/gl225 --connect "$@"`（会优先让给真正的 root manager，如 MagiskSU/KernelSU）。

## 14. ★★★★★ 率的杠杆找到了：settle 闸门"在洪峰里开火"（代码自证 + 我们自己的 n=14 数据）
**代码自证**（`core/util.c:795-880` 的闸门注释，项目自己测的）：
> "the gate usually never satisfied its own test, burned its 20 s cap, and fired anyway — **during exactly the churn it exists to avoid**.
> The cost is visible in the logs: **runs whose settle did reach the absolute threshold hit the first walk 6/7, runs that fired on the cap hit it 27/57.**"
> 而 `GHOSTLOCK_SETTLE_MINMS` 的语义（同一注释）：**"the 'wait a few hundred seconds after unlock' knob"** ——
> "the watch goes quiet about 20 s after unlock, but the things that make AFU fail (deferred app starts, sync, services coming up) **can land later than the first quiet window**"。

**我们的独立复现（n=14，全部今日归档 + 认证那发；判据 = `[settle] firing: cpu-kwork-ji/s=N`）**：
| 开火 kwork | 结局 |
|---|---|
| **6 / 24 / 25 / 37（10-08 认证）** | **3/4 到达 doors**（25 那发 won=5） |
| 67 / 128 / 129 / 130 / 143 / 154 / 166 / 180 / 186 | **9 发只有 1 发 doors** |
⇒ **≤37 ⇒ 3/4；≥67 ⇒ 1/9** —— 与代码注释里的 6/7 vs 27/57 同向。

**为什么闸门选不出安静窗口**：`settle_calm()` 对 `cpu-kwork-ji/s` 度量返回 **0 = 无绝对下限**（注释说明：idle 时约 4 jiffies/s，
任何"看起来合理"的绝对阈值都会变成不可达 ⇒ 他们改用**相对**判据 = "与本 run 自己的最优值比"）。
⇒ **一台一直 128 的机器，闸门会"很满意地"在 128 开火。**

**配方现状**：`SETTLE=1`、`MINMS=3000`、**`MAXMS=20000`**、`QUIET=3`、`WINDOW=5000` ⇒ 20 秒上限。
**⇒ 下一步臂（免重编，可证伪）**：`GHOSTLOCK_SETTLE_MINMS=90000` + `GHOSTLOCK_SETTLE_MAXMS=180000`
（把"等"拉过解锁洪峰；`MINMS` 就是官方的"多等一会儿"旋钮）。
**预言**：开火 kwork 落到 ≤40，doors 率向 6/7 靠；**若开火 kwork 仍高而 doors 率不升 ⇒ 本假设作废。**

---

## 10. 资产 / 设备

- 新增离线仪器：`work/fw/btf_dump.py`（正确的 BTF 成员解码器）。
- 本文件：`work/round131-offline-retro-v2-and-roadmap.md`。
- 认证归档（本轮全部证据来源）：`work/afu-1008_144817-slot1/gl.log`（含 §3/§4/§5 的每一行原文）。
- 设备：本轮**未开火、未改动**。上一轮终态：多次 panic 重启、**BL 全程仍 `locked=1`**、无 root 残留、可用。
