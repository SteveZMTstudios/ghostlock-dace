# round149 — dace 能力更正 + 原语筛选结论

日期：2026-10-11 22:3x（自主模式）· 设备安全（boot_id 未变、无 panic）

## 1. ★★ 更正：dace **有 `CONFIG_CHECKPOINT_RESTORE`**
设备实测（`work/prctl_probe.c`）：
```
kcmp(self,self,KCMP_FILE,null,null) rc=0
opendir(/proc/self/map_files)=OK
prctl(PR_SET_MM,PR_SET_MM_MAP,zero)= -1 errno=1 (EPERM)
```
- `kcmp` 可用、`map_files` 存在（仅 `CHECKPOINT_RESTORE=y` 注册）、`PR_SET_MM_MAP` 走通到能力检查（EPERM 而非 EINVAL）
  ⇒ **`CONFIG_CHECKPOINT_RESTORE=y`**。
- 推翻了 round147（及本工作区多处）"dace 无 CHECKPOINT_RESTORE/无 kcmp"的说法。
  错误来源 = 离线文件 `work/dace-kernel.config`（自相矛盾：`# CONFIG_CHECKPOINT_RESTORE is not set` 却 `CONFIG_KCMP=y`）。
- **纪律**：配置类结论必须以**设备实测**为准；离线 config 只作参考。

**含义**：
- `kcmp(2)` 可用 ⇒ 依赖跨对象同一性/`KCMP_FILE` 的技术在 dace 上**不受限**。
- `PR_SET_MM_MAP` 存在，但需 `CAP_SYS_RESOURCE`（shell 得 EPERM）。
  XDA(2026) 称标准 GhostLock 用 `PR_SET_MM_MAP` 回收被释放栈帧放可控 fake `rt_mutex_waiter`
  （`rb_leftmost=NULL` ⇒ 干净出 dequeue），且 5.15 上 pselect 路线坏。
  ⇒ **待评估**：能否以该路线替代 port 的 W1 盲写（若需要 cap，首阶段能否先取得）。

## 2. 原语筛选（本轮新增）
WebSearch（y1）扫 2025–2026 Android/Linux 5.15 LPE：
| 候选 | dace 判定 |
|---|---|
| CVE-2026-0031 / 0032（`mem_protect.c` OOB/整型溢出） | **不可达**：pKVM EL2 代码，需 `/dev/kvm`（dace 无）——与 round147 一致 |
| CVE-2026-0189（Android `init.c` `ac_init_policy` 逻辑错 → 权限绕过） | 无公开 PoC；影响 A14–17，**dace=A13** ⇒ 大概率不适用（需再核） |
| CVE-2026-43499（futex PI UAF，现主力） | 已知：~20%，多设备同样"pselect 路线坏 / `+0x4c0` 停"——**与我们在 dace 观察一致** |
| CVE-2026-52933（io_uring poll） | **已出局**（round148：filp 从未释放；dace ownership 逻辑代次不同） |

**关键旁证（XDA，Moto G Play 2026 / 5.15.189）**：该机**未回滚 CVE-2026-43499 补丁**、
`CONFIG_CHECKPOINT_RESTORE` 开启、`PR_SET_MM_MAP` 可用 ⇒ 作者认为**用 PR_SET_MM_MAP 路线即可 root**，
而"UnPlus 模板用 pselect 路线在 5.15 必败"。⇒ 说明**同一 futex bug 在 5.15 上是可稳定利用的**，
差的是**路线选择**。dace 亦满足 `CHECKPOINT_RESTORE=y`。

## 3. 下一步（建议，按性价比）
1. **评估 `PR_SET_MM_MAP` 路线**：弄清标准 GhostLock 用它做什么、是否真需 `CAP_SYS_RESOURCE`、
   以及 port 的 W1 盲写能否被它替代（若可 ⇒ 直接冲击"单轮 3/3"）。**优先**。
2. 复核 CVE-2026-0189 是否触及 dace（A13 + 该函数是否在 dace 内核）。
3. 继续筛新原语（任意物理读写 ⇒ 复用已就位的 `dace_endgame`）。

## 4. 资产（不变）
- `F_SETSIG/F_GETSIG` = 通用安全 filp 同一性判据（dace 现在也有 kcmp，但该法无需 syscall 白名单）。
- `dace_endgame()`（`work/cve2026-52933/dace/exploit.c`）：任意物理读写 → 写 `selinux_state=0` +
  覆写 `modprobe_path` → 未知 binfmt `exec` → 内核 root 拉起脚本；带只读自证。
- dace 符号表（无物理 KASLR）：`_text`=0x40000000、`selinux_state`=0x42D240F8、
  `modprobe_path`=0x42A3C20、`core_pattern`=0x42B54DA0。

---

## 5. ★★ 标准（Nebula）利用链 vs 我们的 port —— 可靠性差距定位

公开资料（CSDN 深度解析 + cyberpress，均为 CVE-2026-43499/GhostLock）给出**官方链路**，与我们 port 的路线**不同**：

**官方链**（Google kernelCTF，**97% 稳定**）：
1. UAF 是**内核栈上的 `rt_mutex_waiter`**（`task_struct->pi_blocked_on` 悬垂指向已销毁栈帧），**不是堆**。
2. **栈帧回收** = 让"受控数据落在同等栈深"：官方用 `prctl(PR_SET_MM, PR_SET_MM_MAP, ...)`，
   其内部把 auxv `copy_from_user` 进一个固定栈缓冲 `user_auxv[AT_VECTOR_SIZE]`（≈44 项，
   足以放一个完整 fake waiter）。PoC 注释也列了多种**非特权**栈踩踏系统调用
   （`setsockopt(MCAST_JOIN_SOURCE_GROUP)` / `getsockopt(TCP_ZEROCOPY_RECEIVE)` / `pselect6` /
   `keyctl` / `process_vm_*` / `timerfd+F_DUPFD` / `futex`）。
3. 用 fake waiter 做 `rt_mutex_dequeue → rb_erase` **受限写** `*(target+off)=value`。
4. **KASLR 靠 prefetch 时序侧信道**（不需要泄露原语）。
5. 劫持 `inet6_protos[IPPROTO_UDP]` → **CPU Entry Area(CEA)** 放伪造表 → 短 ROP →
   翻 `core_pattern` sysctl 权限 → 触发 coredump → **root**。

**与我们的 port 对比**：
| 环节 | 官方 | 我们的 port |
|---|---|---|
| 栈回收载体 | `PR_SET_MM_MAP`+auxv（需 CAP）/ 多选一 | mcast/tcp/pselect 栈踩踏（`mcast_waiter_off=0x60`） |
| 写原语 | fake waiter → rb_erase 受限写 | **W1/W2 盲写**（selinux_enforcing/cred），miss 必 panic |
| KASLR | prefetch 侧信道 | profile 直接给偏移（dace 无物理 KASLR） |
| 稳定性 | **97%** | **~20%** |

⇒ **关键判断**：我们的 ~20% 出在**栈帧回收这一步**，而官方已证明**同一步可做到 97%**。
差距应在**载体选择 / 时序 / CPU 绑定 / 栈深对齐**，不在 bug 或设备。

## 6. dace 上两条硬限制（本轮实测）
- **shell `CapEff=0`**（`/proc/self/status`）⇒ 无 `CAP_SYS_RESOURCE` ⇒ **`PR_SET_MM_MAP` 对 uid 2000 不可用**
  （EPERM 是能力检查）。⇒ 官方那条"PR_SET_MM_MAP 回收"在 dace 的 shell 域走不通；只能走
  **非特权栈踩踏**（我们 port 已有的 mcast/tcp 路线方向正确）。
- `# CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT is not set`，且 bugreport cmdline 无
  `randomize_kstack_offset=on` ⇒ **内核栈偏移大概率未随机化**（对我们有利，排除了"栈随机化导致 20%"这一解释）。

## 7. 建议的下一步（高价值、单一目标）
**专攻"栈帧回收"的确定性**：既然栈未随机化、官方 97%，就应把 port 的栈踩踏载体/时序/CPU 绑定
逐一与官方对齐，找出那 80% 失败里"没踩中"的具体原因（对照官方用的载体与本机实测的栈深）。
这直接对应 Steve 要的"单轮 3/3"。**不要**再动分配器旋钮（已证全部 ~20% 平台）。
