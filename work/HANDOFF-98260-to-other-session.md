# 交接：CVE-2026-98260 移植到 dace（另一个会话从这里开始）

写于 2026-10-27 16:35。交接人只做到"转移未成立"，**没有**任何越界动作（未写 cred、未改内核、未动 `/data` 以外的持久状态）。
设备当前 `boot_id` 稳定、SELinux 状态健康、`/data/local/tmp` 只有三个测试程序。

---

## 1. 这条线要解决什么

CVE-2026-98260：非 leader 线程 `exec()` 失败（在 `de_thread()` 之后、`posix_cpu_timers_exit()` 之前），
导致已释放 `k_itimer` 的 timerqueue 节点留在幸存 task 的树里，父进程 reap 僵尸时二次摘除 →
**一条干净的任意 8 字节写**，不依赖抢页、不依赖竞态胜负。

对我们的意义：现有 43499（GhostLock / futex PI）引擎的成功率受"页归属抽签"限制（~25–30%），
98260 的写原语是确定的。两者可以打包成双核。

上游：`work/refs/cve-2026-98260/`
- `CVE-2026-98260-ubuntu.c`（39171 B，**Ubuntu 全源码**，唯一有价值的参考）
- `README.md`（20202 B，写得很清楚，先读它）
- `CVE-2026-98260-android.c` 只有一句占位 + 一个 hash，**没有内容**

取法提醒：`github.com:443` 被代理挡、`raw.githubusercontent.com` 被墙；用 `gh api` 或
`api.github.com/repos/.../contents/...`（base64）能取。

## 2. 已经证实的（可以直接当已知条件用）

### 2.1 漏洞在本机成立（指令级）

`begin_new_exec` 调用顺序（`work/fw/vmlinux.elf`，`ffffffc008554a58`）：
`exchange_tids(18) → release_task(21) → unshare_files(23) → set_mm_exe_file(24) → exec_mmap(28) → posix_cpu_timers_exit(30) → exit_itimers(32)`
⇒ 清理在三个失败点之后，**5.15.144 是漏洞版**。

可打断点：`exec_mmap`（`ffffffc0085556b0`）用 `rwsem_down_write_slowpath(sem, w1=0x102)`，
`0x102` = `TASK_KILLABLE`，失败返回 `-4`(EINTR)。SIGKILL 正好能在这里打断。

### 2.2 本机偏移（**Ubuntu 那套一个都不能抄**）

| 项 | dace 5.15.144 | Ubuntu 7.0 |
|---|---|---|
| `sizeof(k_itimer)` | **0x108**（264） | 0x180 |
| slab | **31 obj / 8 KB（order-1）** | — |
| `it.cpu` | **0x50** | 0xe0 |
| `it_lock` | **0x20**（qspinlock，锁住写 1） | 0x30 |
| `it_clock` | **0x30** | — |
| `cpu.node` / `.expires` | +0x00 / +0x18 | 同 |
| `cpu.head` | +0x20 | 同 |
| `cpu.elist` | +0x30 | 同 |
| `cpu.firing` | +0x40 | 同 |
| `cpu.handling` | +0x48 | 同 |
| `task->posix_cputimers` | 0x738 | — |
| `CPUCLOCK_SCHED` tqhead | **task+0x770** | task+0xca0 |
| `task->cred` / `real_cred` | 0x798 / 0x790 | task+0xd00 |

来源：`llvm-objdump` 反汇编 `collect_posix_cputimers` / `posix_cpu_timers_exit` /
`posix_cpu_timer_del` / `posix_cpu_timer_create` / `do_timer_create`，加设备 `/proc/slabinfo`。
`handling` 字段 5.15 就有（`stlr x28(=SP_EL0),[x22,#0x48]`），**泄漏原语原样可用**。

### 2.3 不需要 KASLR 泄漏

payload 现成的 `data_addr()`（`work/GL226-PROVENANCE/.../core/util.c:1292`）走**物理线性别名**：

```
data_addr(x) = 0xffffff8000000000 + (x - 0xffffffc008000000)      // 本机 delta = 0
```

校验：`selinux_state` → `ffffff8002d240f8`，与 MEMORY 里记录的 W1 落地目标**逐字一致**。
于是运行期常量：`init_cred = ffffff8002b7cab8`、`init_user_ns = ffffff8002c499e0`、
`init_task = ffffff8002bc26c0`。

⇒ fake cred 的 `user_ns` 不用伪造。**更省事的目标**：`*(u64*)(task+0x798) = init_cred`，
一次写就拿到真 root（uid 0 + 全 caps + `user_ns=init_user_ns` + 真实 kernel SID）。
副作用会把 `init_cred+0x8`（gid/suid）写成指针值，可用第二次删除（`C=0, S=init_cred+0x8`）修回 0。

### 2.4 触发链已实测打通

`work/engine/timer_uaf/probe.c`（先读它，是最小可跑版本）：

```
[s1] attempt 1: zombie=1 esrch=1 passes=19
[s1] reaped (signal)
EXIT=0  无 panic
```

`esrch=1` = killer 亲眼看到旧 TID 消失 ⇒ **`de_thread()` 真的执行了**；子进程死于 SIGKILL
（不是 exit）⇒ exec 没完成。50000 VMA + 3 locker 的 mprotect 争用是真的（`passes` 18–44）。

## 3. 卡在哪：转移（transfer）没成立

`work/engine/timer_uaf/stage1.c`（~830 行）已经跑通全流程：

```
[s1] template slots=30 (of 31 possible)
[s1] candidates=392
[s1] reaped (signal)
[s1] padding=2000 release=400 drain=2200
[s1] aio prewarm small=128 large=48
[s1] spray pages=80384 (anon=64000 aio=16384)
[s1] no handling write found (pages=80384)
EXIT=5
```

新增 `--xfer-test` 把两个未知量切开（**不喷页**，reap 后直接删候选再驱动 worker）：

```
[s1] xfer-test SURVIVED: stuck=0
VERDICT: no transfer observed
```

**`stuck=0` ⇒ stale 节点不在任何 worker 的 timerqueue 里**，即**候选计时器没有复用受害者那个
`k_itimer` 对象**。这排除了"喷页没接住"，所以问题在转移，不在回收。

已量掉的错误解释（**别再重复**）：
- 不是配额导致 slab 回不去：`tmeasure.c` 实测 5908 个对象全释放后
  `posix_timers_cache` 的 `slabdata` 从 208 掉到 33 ⇒ SLUB **确实**把 ~175 个空 slab 还给了 buddy。
- 不是喷页不够：80384 页够大。
- 不是 worker 没跑：`stuck=0` 说明 392 个 worker 全部正常完成。

## 4. 下一步（唯一该做的，判据已写死）

**提高复用率**：让每个 worker 在被唤醒后**自己创建 ~15 个计时器**（392×15 ≈ 5880 ≈ 配额上限），
而不是主线程建 392 个。理由：SLUB freelist 是 per-CPU 的，受害者死在 CPU x，主线程在 CPU y 分配，
大概率一直从 y 的 current slab 出，碰不到受害 slab 所在的 partial list。

判据：`--xfer-test` 出现 `stuck ≥ 1`（或直接 panic）。
若用满配额仍然 `stuck=0` ⇒ 改查 kfree_rcu 释放延迟（用 `slabdata` 观察 5908→33 的时间曲线），
那才是"5.15 的 RCU sheaf 时序与 7.0 差一个量级"的可能证据。**到那时才允许讨论"不可用"。**

## 5. 硬约束与坑（都是花了真实时间换的）

### 环境
| 项 | 值 | 影响 |
|---|---|---|
| `RLIMIT_SIGPENDING` | **5908**（soft=hard） | `SIGEV_NONE` 也吃 `sigqueue` 配额，`timer_create` 在 5908 时 EAGAIN。**同时活着的计时器上限** |
| `RLIMIT_NPROC` | 5908 | 同上数字，别混 |
| `MemAvailable` / zram | 872 MB / 1.4 GB 空闲 | 512 MB 喷页装得下；`free` 是噪声，看 `MemAvailable` |
| `max_map_count` | 65530 | 50000 VMA 可以 |

### 编译
- 必须 **`aarch64-linux-android35-clang`**（不是 21）。API 21 的 `PT_TLS.p_align=8` 会被 Bionic 拒：
  `executable's TLS segment is underaligned ... needs 64`。
- 静态链接：`-O2 -fPIE -pthread -static`。

### 五个坑（每个都让我误判过一轮）
1. **`de_thread()` 会 zap 同线程组的其它线程** ⇒ killer 必须是 `CLONE_VM` 的**兄弟进程**，
   放 pthread 会永远 `saw_esrch=0`（我为此连错两轮）。
2. `struct itimerspec` **必须 memset**，否则 `timer_settime` 返回 EINVAL（`it_value.tv_nsec` 是栈垃圾）。
3. `argv[0]` 是程序名。把 flag 写在 `argv[0]` 会让 exec 后的镜像 `argc==1`、判断失效，
   于是**递归重跑**整个探针（日志里会出现一串新 pid）。
4. **locker 是 child 的 `CLONE_VM` 子进程**，child 变僵尸后不会被 reparent 到 pid 1，
   会一直狂刷 mprotect 把 CPU 吃干。stop 标志必须放在 `MAP_SHARED` 页（fork 前 mmap），
   父进程才写得动。等待 worker 要用**时间**算：392×80 ms ÷ 4 核 ≈ 8 s，等 4 s 会得到假的 `stuck=391`。
5. 扫描只扫 31 个合法槽位 `(i*0x108) & 0xfff`。全页按 8 字节扫 = 4000×80k×512 ≈ 1.6e14 次比较，
   表现和死机一样（我第一次跑 400 s 没输出）。

### 设备上的残留（下个会话可复用，也可删）
`/data/local/tmp/tprobe`（probe）、`/data/local/tmp/s1`（stage1）、`/data/local/tmp/tm`（tmeasure）。
无 root 属主文件，`rm` 即可。跑完记得 `pkill -9 s1`（locker 可能在僵尸 child 下活着）。

## 6. 一句话状态

触发 ✅ / 偏移 ✅ / 地址 ✅ / 喷页 ✅ / slab 回收 ✅ / **转移 ❌** / 泄漏 ❌ / 写 ❌。
下一步只有一个动作，且判据明确：worker 自建计时器把配额用满，看 `stuck ≥ 1`。
