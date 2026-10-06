# round116 — consumer 窗口修复、双节点定案、W2 root 独立证实（2026-10-04）

一句话：**W2 的最大杀手不是内核，是我们自己的线程调度**——consumer 线程每路由新建，而路由只给
它 ~4-5 ms 窗口；照上游改成 100M（≈200 ms）后 `calls=0` 失败族（18/18）消失，`doors_open` 回归，
W2 的 root 首次被独立读数证实。同时 round115 的两个悬案（双节点、+0x1b0）定案。

## 1. consumer 窗口（gl188，`20d7c9c6a951d0fa`）
- 上游 `route/multicast_waiter_route.cpp:77` 等 **100M spins**；我们 2M。已改为 100M（fops.c
  `tcp_wait_for_consumer_idle` 第一段）。
- **证据链**：18/18 失败同为 `done=0 calls=0 step=55`（consumer 从未执行 `sched_setattr`）；
  成功率梯度 W1 10/10 → cred 79% → real_cred 36%；胜/负与"consumer 启动行是否先于路由 ENTER"完全相关。
- gl188 结果：walk#2/**walk#3（第二发）双绿**、`doors open`、125 s——四项第一次。

## 2. 双节点定案（round115 悬案）
`rt_mutex_waiter`（BTF 实测 size=0x58）：tree_entry@0x00、pi_tree_entry@0x18、task@0x30、lock@0x38。
**两个节点都携带写、由链上不同 site erase**：
- `tree_entry`（fops.c stamp 三重，默认 shape A = `{pc=target-8, right=value, left=0}`）
  → site1（`lock->waiters`，需 `waiter==top_waiter`）→ ARM-LEFT：主写 `*(target)=value`，
  **附带 +0x140 `*(value)=pc`**（value=init_cred ⇒ 污染 init_cred+0..7）；
- `pi_tree_entry`（util.c，`[upstream shape]` = `{pc=value, right=0, left=target}`）
  → site2/3（`task->pi_waiters`）→ ARM-RIGHT：主写 `*(target)=value`，
  **附带把 `target` 写进 `init_cred+8/+0x10`**。
- 实测归因：W2 生效的是 **pi_tree 臂**（附带落 init_cred+8 ⇒ 老观测"uid=0 gid=垃圾"）；
  tree_entry 臂未 fire（lead_uid=0 干净）。
- **上游有 `w2_fast_repair`**（对 `data_alias(init_cred)+8` 补 `WriteMode::Zero`）——我们没有。
  gl189 起实现 `W2b repair`（`do_one_write(init_cred_alias+8, leaf=1)`：leaf 臂 right=0 ⇒
  ARM-LEFT 且跳过 +0x140 ⇒ 自身无附带写；W2 未落地时无害）。

## 3. +0x1b0 定案与 init_task 单走守卫（gl190，`7466d55c45f6d7a3`）
- 崩点：`ldar w8,[x27]`，`x27 = *(x28+0x38) = waiter->lock = NULL`——链上追到 lock=NULL 的 waiter，
  即同一 owner 第二次走查留下的陈旧 PI 链接（指向已释放/复用的栈）。
- 触发场景：**W1 阶段第二次 attempt 又 fallback 到 init_task**（pre-W1 无 perf，重建仍是 init_task）。
- 守卫：util.c `g_init_task_walked`——build 时 owner=init_task 且已走查 ⇒ 拒绝、返回 0。
  15:11 实测 11 次重走全拦、**干净退出无 panic**。代价：W1 的重试被拒绝 ⇒ 该 run 失败（无 panic）。

## 4. 证人闸门首次实战
15:41 之前的 14:26 run：两张 `MISS(buddy)` 页被拒绝点火 → 安全重喷（以前必 panic）。
`witness[W2]` 窗口数据（-4..+6 pfn 的 flags）首次可用于 reclaim 诊断。

## 5. 新火线（按优先级）
1. **child 的 perf 自泄漏随 boot 系统性偏掉**：15:22 三轮 child 自采样一致返回内核镜像别名
   （`0xffffff80032b9200` = init_task+0x6f6540，一致票 201-218/256，两次一致性校验都过），
   sanity check（离 init_task <512 MB 拒绝）正确拒指 ⇒ W2 没跑。历史上给过真地址（+733/+916 MB）。
   候选：采样多样化、换 mm_struct↔task 关系（BTF 布局在手）。
2. **reclaim 随 boot 有 12/12 全 miss**（15:11 那发 `prepare_kernel_page retry 12/12`）——
   D1(prestele) 设计要治的场景，现在证人可量化。台账 D1 必要性实验可做了。
3. `+0x1b0` 仍有非 init_task 变体（15:41：W1 spray 阶段、route 之前，50 行即崩）——
   怀疑 stamp 机制本身在死帧里留的"假 waiter"被后续链走查命中；待 kernelsnitch/碰撞筛查代码走读。

## 6. 治理
- alerts.sh：DIRECT 模式 bootid 变化 ⇒ 立即判负（不再白等 330 s，实测 60 s 收工）。
- 崩溃采集：`payload-log:` 摘要行进 dump-diag.txt；"no file" 时列目录。
- 音效：wav 进 APK（SoundPool + USAGE_ALARM），手动跑也有 start 音（ExploitService runner 线程第一行）。
- ★ 教训：**点火运行中不要编辑 bench.sh/alerts.sh**（bash 增量读脚本）。

## 7. 二进制
gl187（c32b2eb7 证人+gate 前体）→ gl188（100M 窗）→ gl189（W2b repair）→ gl190（+init_task 守卫）。
配方：`recipe/exp-attempts4.env`（canonical + `GHOSTLOCK_MCAST_ATTEMPTS=4`）；canonical 未动。

---

## ★★★ 更正（19:1x，重要）：sync.sh 硬编码 ⇒ 本报告所有"派生配方"实验实际跑的是 canonical

`recipe/sync.sh` 的 `RECIPE=` 原来硬编码 canonical，`bench.sh` 调它时**不传参**。
因此 **CSV 里所有 `exp-*` 配方行（attempts4 / presteal0 / fresh2）的 payload 环境实际都是 canonical**
——配方的 sha 记录了"想要什么"，asset 里装的是"canonical"。已修：sync.sh 接受 `$1`，bench 传 `$recipe`，
并以 asset 内容核对（exp-fresh2 的 17 键、W2_SECOND_FRESH=1 在位）。

影响面更正：
1. **gl188 的 consumer 修复结论不受影响**（100M 窗是二进制改动，与配方无关）——`calls=0` 消灭、
   doors_open 回归依然成立。
2. **18:28 的 178 s doors_open run 跑的是 canonical**（realcred 同页 slot1）——不是 FRESH。
   slot1 这次走通了（walk#3 calls=1）——是方差，不是修复。§"FRESH=1 把链残留绕开"的结论**撤回**。
3. **PRESTEAL=0 与 FRESH 的实验从未真正跑过**（19:07 那发才是第一次真 FRESH：11 s 死于 +0x4b8
   spray 期，单发，无法下结论）。
4. CSV 的 recipe 列在 19:0x 之前的行一律按 canonical 读。

## 8. seccomp 取证定案（seccomp-flags2，vmlinux 反汇编 + android13-5.15 源码逐字核对）

一句话：**TIF_SECCOMP = bit 11（不是 8）；"零写 seccomp.mode"单笔必死；正确序 = 先零写
task+0（flags）再零写 +0x860（mode）——这正是 W3 现有两笔写的设计，方向被内核语义证实。**

- 布局：mode@task+0x860、filter_count@0x864、filter@0x868（三处反汇编互证：`__secure_computing`
  的 `ldr w9,[x8,#0x860]`、`__seccomp_filter` 的 +0x868 ldar、`copy_seccomp` 的两笔拷贝）。
- 快路径：`el0_svc_common` `tst x8,#0x1f0`（bits 8-12）为 0 ⇒ **直接 invoke_syscall，seccomp 永不被触碰**；
  非零才 `syscall_trace_enter` 的 `tbnz w8,#0xb`（bit 11）→ `__secure_computing`。
- **mode=0 单笔必死**：5.15 arch 版 `__secure_computing()` 无 DISABLED 早退，switch default →
  `brk #0x800` + do_exit；filter=NULL 同样 brk（设计姿态：异常状态即杀）。
- fork：`copy_seccomp` 拷 0x860/0x868 后 `if (mode != DISABLED) 置位子任务 bit11` ⇒ mode≠0 时
  **每代 fork 重新武装**；execve 完全不动 seccomp。
- **结论**：W3 的现有两笔写（flags leaf 零写 → mode leaf 零写）就是正确序；leaf 臂（right=0）零写
  自身无附带、也无 relink 地址约束，是本原语下最优单笔。
- 备选否决：向 flags 写页对齐地址须满足 `A & 0x07FF0000 == 0x00400000`（保 TIF_32BIT=bit22，
  TIF_SYSCALL_EMU=12 置位会全瘫）——约 1/2048 概率，不值得。

## 9. 新仪器与当前主导失败（20:4x-20:5x）

### 9.1 证人加 `/proc/pagetypeinfo`（gl192，`b9a13c23da5bb64b`）——reclaim 的决定变量终于可测
kpageflags 的 BUDDY 位**不区分迁移类型**；而"目标页在 MOVABLE 还是 UNMOVABLE 空闲表上"正是
reclaim 的决定变量（台账 D1 自述，且标注"BFU 上不可证伪"）。证人 worker 是 root —— 唯一能读
pagetypeinfo 的地方。已实现（阶段一只记录）：worker 解析，父进程每条判决打一行
`pagetype pbo=%d ord2 Unm/Mov/Rec/CMA | ord0/1 Unm,Mov`。
附带观察：MISS 时目标页**邻居也常是 BUDDY**（不是"孤块被活动页包围"）⇒ 旧说法没有 kpageflags 依据。

### 9.2 当前主导失败：W2 首发 11 s 死 `+0x1b0`
连发 3 次（canonical+gl192）都是 11 s、`+0x1b0`（NULL lock）、worker 还没起来 ⇒ 死在 W2 第一次 walk。
**新假说**：W1 的走查在 **init_task 的 PI 树**留下陈旧链接（site2/3 的 erase 未必完成），W2 的走查
（owner 是新池真 task）在链上**穿过**这棵脏树 ⇒ `w->lock == NULL`。gl190/191 的守卫只拦"再次构建
init_task walk"，拦不住"链穿过它的脏树"。
**可证伪判据**：若 W1 的 owner 不是 init_task（预泄漏任务 / child_task），W2 首发应不再 +0x1b0。
当前 `GHOSTLOCK_TASK_LEAK=1` 已开但在 enforcing 下 perf 被拒（EACCES）⇒ 仍是 init_task（鸡生蛋）。

### 9.3 形态漂移记录
`+0x1b0` 从 15:41 的 W1 期迁到现在的 W2 首发期；`+0x4b8` 家族仍在（19:07-19:54）。**两侧配方都高发**
⇒ 现在第一瓶颈是"W2 首发 spray/prepare"，不是配方差异。

