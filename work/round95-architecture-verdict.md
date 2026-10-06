# Round 95 — 回答六个结构性问题（以我们自己的档案 + 上游 origin/main@7114dca 为依据）

## 0. 先说一条方法论错误（我的）

**我今晚在重新推导我们已经推导过的东西。** 仓库里早就有：

* `round76-walk-death-path.md`（10-01 18:0x）——**指令级**定位了 walk 死亡点，并给出生存条件；
* `round77-movable-reclaim.md`、`round78-afu-first-panic-free.md`、
  **`round79-window-cost-and-quiet.md`（10-01 19:0x）——受控 A/B 证明"安静 > 窗口长度"**；
* `round74-afu-solution.md`。

我却在 10-02/03 重新发明了"量系统活跃度"，并把它当成新发现。**以后动设备前先读 round74–79。**
（`round76/79` 里那两条"下一个单变量实验"至今**没跑**，那才是该做的。）

---

## 1. 上游是用户态 app，为什么我们变成 shell + 宿主机？

因为**是形态选错了**，不是能力不足。

* 上游就是 app：`main.cpp` 有 `--ghostlock-app-call` 入口，profile 从 stdin 以 `.glk1` 帧传入
  （`profile_entry::read_glk1_frame_stdin`），并自带 `docs/`、`tools/`、`profile-core/`。
* **我们也有** app，而且已经跑通到 BFU 全链路：`work/GhostLockApp/`、`work/wear/`、
  `app-release.apk`(11.5 MB)、`GhostLockApp/libmagica/`；
  memory 09-30 记录：`am start --es mode full` →「**App 域里 W1/W2/W3 全部走完**」、
  「App 域 + BFU + enforcing 下 `--w1-only` **一次就落地**」。
  app 侧的坑也都修过：`untrusted_app` 不能执行 ⇒ 从 assets 解到 `filesDir` 再 exec；
  arm64-only APK 装不上 ⇒ 壳工程 32 位 + exploit 作为资源（#465）；perf 被拒 ⇒ owner 池（gl105/107/108）。
* 走 shell 的代价是**结构性**的，恰好是我们今晚踩到的三类：
  ① 攻击窗口里夹着宿主机流量（push/chmod/grep/dd）——而 round79 已证明**安静度决定胜负**；
  ② 链路依赖 adb 会话（`setsid nohup` 后台时 payload 不被拉起，只有前台才拉起）；
  ③ 收尾恢复握在宿主机手里（`restore_selinux_through_root`），而不是链路内部。

**结论**：方向应该是"app 是外壳与调度者，二进制仍是引擎"，而不是继续加固 shell 流程。

## 2. 明明能看到内核形态，为什么还在盲打？

**你说得对，而且我们早就有能力。** 手上有 `boot_dace.img`（96 MB，Image 偏移 0x1000）、
`walk_window.asm/bin`、`btf.py/btfdump.py/bootparse.py`；`round76` 已用
「panic `Code:` 字节匹配 → Image 文件偏移 → objdump」把故障点钉在 **Image+0x1737b74**
（`rt_mutex_adjust_prio_chain` 内），并解出：

```asm
1737b6c:  ldr   x0, [x27, #0x10]     ; tree_entry.rb_left（我们 stamp 的 0）
1737b70:  cbz   x0, 0x1737c28        ; == 0 → 安全 BAIL（BFU 活下来的原因）
1737b74:  ldr   x8, [x0, #0x38]      ; ★故障指令：x0 是陈旧指针 → translation fault
```

⇒ **生存条件收窄成"一个 qword"：`[x27+0x10] == 0` 就够了（不需要整页是我们的）。**
`tree_entry` 与 `pi_tree_entry` 是相邻的两个 rb_node（各 0x18），所以我们只 stamp 了第一棵，
第二棵没管 —— 由此得出的**单变量实验也早就写好但没跑**：
`GHOSTLOCK_MCAST_TRIPLE_OFF=0x18`（把 `pi_tree_entry` 一起 stamp，让两棵树都覆盖）。
`round79 §3` 还有第二条可推导路线：**让 mm slab 确定性地落在 UNMOVABLE pageblock**
（点火前 fork 大量子进程抽干 UNMOVABLE order-2 池 → 逼内核 steal+改标签 → 再释放，
于是目标块 free 后进的是我们 frag 能弹的链表）。

**所以该做的不是"等安静"，而是把这些已推导的改动跑成单变量实验；
"量活跃度"只是把不确定性测量出来，不解决它。**

## 3. SELinux 的修复不该靠外部 —— 同意，而且可以更彻底

现在是两层外部依赖：宿主机侧 `restore_selinux_through_root()`，以及设备侧 root 脚本里的
`echo 0 > checkreqprot` + 重载策略（`main.c:1163-1179`）——但**脚本只有 payload 跑起来才执行**，
今晚 payload 没跑起来（前台/后台差异），于是风暴窗口直接敞开。

更好的做法是**不制造这个伤害**。上游把 W1 的值定成 `page_base + 0x100`
（`memory/payload_builder.cpp:68`），于是那 8 字节是：

```
byte0 = 0x00  → enforcing = 0      （我们要的）
byte1 = 0x01  → checkreqprot = 1   ← 审计洪水的开关，被白送出来
byte2 = 页地址 bit16..23 → initialized（守卫按 bit0 判，已在管）
byte3..7 → policycap
```

因为页是 16 KB 对齐（bit0..13 = 0），**如果把值改成 `page_base + 0x000`**，则：

```
byte0 = 0x00 → enforcing = 0
byte1 = 0x00 → checkreqprot 保持 0   ← 洪水根本不发生
byte2        → 仍按奇偶守（奇数=安全）
```

即：**W1 只碰 `initialized` 一个字段，其余为零/原样，`checkreqprot` 不再被写坏** ⇒
"permissive + checkreqprot≠0 + policycap 乱"这个三元组从源头断掉，不再需要任何外部抢救。
（注意：值与"伪造节点所在地址"是两件事——节点在页内另一偏移；上游日志里
`payload waiter@…1180` 与 `value=…0100` 就证明了这点。）
**验证方式**：先反汇编确认那条 relink 的落点公式不依赖 0x100；再做单变量实验
（`page_base+0x000` vs `+0x100`），观察日志的 `store bytes` 是否变成 `00 00 <奇>`。

## 4. system_server 之死，真的是 AVC 风暴吗？——**我没有证明，只能说证据指向它**

* 支持：三元组（permissive + `checkreqprot≠0` + policycap 乱）会让内核审计队列溢出
  （`audit: rate limit exceeded` 是溢出字样），logd/auditd 饱和，system_server 被 watchdog
  反复重启；dropbox 里那一簇（AlarmManager + SystemServiceRegistry + system_app_wtf）
  就是 system_server 重启的指纹，而它的时间窗与我们的 permissive 窗口重合。
* **没证的部分（必须承认）**：
  ① 从没做过对照——"干净 permissive（checkreqprot=0 + 已重载策略）静置 10 分钟"，看是否不再死；
  ② `dumpsys dropbox` 上限 300 条，"最早一条"≠"最早发生"（我因此误判过一次）；
  ③ 另一个竞争解释：exploit 自己留下的内核痕迹（泄漏页、被弄脏的 PI 树）本身就不稳。
* **可做的判定**：按 §3 让 W1 不再写坏 `checkreqprot`，然后对比"风暴是否消失"——
  这是一次干净的单变量判定；若风暴照旧，就该去找别的元凶（而不是继续怪 AVC）。

## 5. 真的只能 BFU？还是没搞清 AFU？

* `round76` 已给出**机制**：AFU panic = `[x27+0x10] ≠ 0` = 那一页没被我们的 frag 接住 =
  **reclaim miss**（指令级实证，不再是推断）。
* 差异的物理来源也有记录：AFU 下进程多、UNMOVABLE order-2 池更大更碎
  （memory 09-30：「AFU 内存压力大，app 域比 shell 域慢得多」；`round79 §3`）。
* ⇒ **不是"BFU 天生才行"，而是"我们没把 reclaim 做到在压力下也稳"。**
  而且 `round79 §4` 早就设计了量化平台：**BFU 先取 root，然后只解锁屏幕不重启**，
  root 会一直活着（payload 是内核态进程），于是第一次能在真 AFU 下带 root 读
  `/proc/pagetypeinfo`、`/proc/kpageblockmigratetype`、`/proc/kpageflags`、`/proc/slabinfo`
  ——「'AFU 到底为什么 miss' 从推断变成测量」。**这个平台没搭。**

## 6. 是不是该做成 app？——**是，而且这是上游的形态、我们自己的 app 也已到 BFU 全链路**

app 形态天然解决我们今晚遇到的每一件事：

| 今晚的问题 | app 形态下 |
|---|---|
| 攻击窗口里混进宿主机流量 | 全部动作在设备内，无 push/grep/dd |
| 依赖 adb 会话（后台不拉起 payload） | 进程由 app 自己持有（前台服务/wake lock），与 adb 无关 |
| 恢复靠外部 | 恢复在链路内部（payload 自己的脚本）；再叠加 §3 的"不制造伤害" |
| 要"等安静窗口" | app 自己就能等：JobScheduler / 屏幕熄灭 / idle 判定（round79 §2 的结论） |
| 64 位引擎 | 已解决：壳 32 位 + exploit 作为资源，解到 `filesDir` 再 exec |
| 观测受限（app 域读不了 vmstat/perf） | 已分别解决：perf → owner 池；vmstat → 本就不该依赖它 |

**建议的下一步（按性价比排序）**：
1. `TRIPLE_OFF=0x18` 单变量实验（round76 已推导，未跑）——直接扩大"保命"覆盖面；
2. W1 值改 `page_base+0x000`（§3）——源头消除风暴，替掉外部恢复；
3. 搭 round79 §4 的 AFU+root 量化平台——把 AFU 从"谜"变成"测量"；
4. 把上述结论搬回 app 形态（引擎不变，外壳换 app + 内部调度等待窗口）。

---

## 附：夜战实测（10-03 01:0x–02:0x，8 次点火）——把卡点钉到"第二发"

**关键更正（我之前说错的）**：`cred=4294967168 (0xffffff80)` **不是**"写错位置"，而是端口
`main.c:2036-2048` 明确写过的**预期结果**：
> The W2 store also lands 8 bytes on the head of the cred it swaps in, so after a successful
> chain the task reads back as real uid/gid = 0xFFFFFF80, effective = 0, and getuid() != 0.

即：第一发（`task->cred = &init_cred`）**成功**了，`.cred` 的 head 被那 8 字节覆盖，所以
`getuid()` 读出 0xffffff80（不是 0）。而 `real=2000` 说明**第二发（`task->real_cred`）没落地**。

⇒ **链路现在只差第二发**；而第二发的日志特征是 `same page, no respray` —— 它复用第一发的页，
所以成败取决于"那一页在两次写入之间没被别人拿走"，即 `round79` 的**安静度**问题。

**逐次实测（env 均为 CE=locked/TASK_LEAK=1/MAX_ATTEMPTS=1/W2_SECOND=realcred/FORCE_W1=1/CHILD_EXIT_SECS=60/HANDOFF=magisk）**：

| 尝试 | zone_free | W1 | W2-cred | W2-realcred | 结局 |
|---|---|---|---|---|---|
| dd 前（fire9–13） | 1.0–2.5 万 | ✗×5 | – | – | W1 不落地（无 panic） |
| dd 后（fire14/16/17/20） | 17–18 万 | ✓ | ✓ | ✗ 0/5 | `pair never closed` → 拒绝提交 |
| +`W2_TARGET=swapcred8` | 16.6 万 | ✓ | ✓ | ✓（route 都 won） | **新 panic**：`selinux_task_to_inode+0x58`，故障地址 `0x80000004` |

**swapcred8 那次的符号级定案**：`route won` 只代表 consumer 成功，**不代表页真是我们的**。
擦除落到了陈旧节点 ⇒ 写进 cred 槽的是**地址**而不是 `init_cred` ⇒ 内核读 `cred->security` 拿到
垃圾 ⇒ `selinux_task_to_inode` 崩。与 `round76` 的模型完全一致（保命靠 `[x27+0x10]==0` 一个 qword）。
**结论：swapcred8 在本机会写坏 init_cred 路径，不要再试。**

**环境测量更正**：静置 30 s 的干净采样 = **110 pages/s**；我先前测到的 400–900 大部分是
**我自己的 adb 操作**（push/chmod/dd/grep）造成的。另外 `dd` 抬内存基线会触发 f2fs 后台 GC，
实测 60 s 后仍 709 pages/s —— **dd 与"安静"互相冲突**，两者不能同时满足，需要权衡（或无 dd 重试）。

**下一晚的三条路（按性价比）**：
1. **无 dd + 真安静**下重试第二发（放弃 zone_free 的高位，换 churn ≲ 30）：单变量，直接验证 round79；
2. **两次独立 W2 stage**：第二发不复用同一页（改成重新 prepare），代价是多一次 route 抽签，
   但去掉"同页复用"这个对安静度的强依赖；
3. **照上游形态改**：上游只写一次 `task->cred`、rooted 子进程 `park` 不 commit，
   由 KernelSU/Magisk 侧交付 shell —— 若我们也把"恢复+交付"搬进 payload 自身（不 exec、不 commit），
   第二发就彻底不必要（与用户"恢复不该靠外部"的要求一致）。

---

## ★ 夜战结果（10-03 03:3x）：**链路重新端到端拿到 root（两次复现）**

```
[*] owner pool: 6 tasks
[*] W2 owners: 6 fresh tasks from the pool
[*] === W2: cred === target=…cf98 mode=2 leaf=0      → mcast route won ✓
[*] W2 second owners: 6 fresh tasks from the pool     ← 新增
[*] === W2: real_cred (fresh page) === target=…cf90  → mcast route won ✓
[+] payload creds normalised to uid=0 gid=0
[GLROOT] payload: doors open
uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0
[+] SELinux restored through root (enforce=1 checkreqprot=0)
```

### 两个"端口自造"的坑，各用一个开关/小改修掉

1. **owner 池默认关闭**（`gl_build_owner_pool()` 是 opt-in）⇒ 我们整晚（含 10-02 成功那两次）
   都在用 `init_task` 当 slot-0 owner，而端口注释里
   `rt_mutex_adjust_prio_chain+0xfa8` 的崩溃点**正是因为用 init_task 当 owner**
   （10-03 02:4x 实测复现：`pc : rt_mutex_adjust_prio_chain+0xfa8`，
   `Unable to handle kernel paging request at 0fde0000a151002c`）。
   **➜ 必须带 `GHOSTLOCK_OWNER_POOL=1`（`GHOSTLOCK_LEAKS=4`）。**
2. **第二发复用同一页**（端口自造的 `GHOSTLOCK_W2_SECOND`，`same page, no respray`）在本机
   **确定性失败**：日志 `route slot=1` 装填正确、形状 A 正确，但
   `mcast route seq=1..8 prev_errno=99 calls=0 success=0` ⇒ **consumer 一次都没跑**，
   6/6 全失败。**➜ 新增 `GHOSTLOCK_W2_SECOND_FRESH=1`**：第二发改走 `retry_write_stage()` →
   自己 prepare 一张新页（并重建 owner 池），拥有独立抽签。**实测两次均命中。**

### 复现命令（已验证）

```sh
cd /data/local/tmp
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 \
GHOSTLOCK_OWNER_POOL=1 GHOSTLOCK_LEAKS=4 GHOSTLOCK_W2_SECOND_FRESH=1 \
GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_HANDOFF=magisk \
setsid nohup ./gl160 >>gl160.log 2>&1 </dev/null &
```
（点火前：`dd` 填盘再删把 DMA32 `zone_free` 抬到 ~17 万页；`cp <bin> gl152`；
之后 **不要碰设备** —— 宿主机自己会把 churn 抬到 400–1300，而 round79 证明安静决定胜负。）

### 收尾通道的死锁（已定位、已修，待一次成功运行验证）

`socket` 是无标签时，宿主机 `su` 报 `connect ... Permission denied`；而**工具侧恢复本身是
通过 `su` → socket 执行的** ⇒ 恢复永远救不了 socket（鸡生蛋）。修法：**由 payload 自己在
监听器 bind 之后 relabel**（gl160 `gl_relabel_own_artifacts()`，`setxattr` 直调、不 exec、
不触发 `commit_creds`），目标类型 = file_contexts 给 `/data/local/tmp` 的 `shell_data_file`。

### 仍未解决

* 整链命中率：今晚 ≈2/10（失败路径是安全失败，不 panic；但每次失败会把设备留在 permissive，
  需要重启恢复）。
* gl160 的 payload 内 relabel 尚未在**成功**运行里验证（4 轮都卡在 W1/W2 抽签）。
* round79 §4 的 AFU 量化平台、上游"单次 credential 写"的形态、以及回到 app 形态，都还没做。
