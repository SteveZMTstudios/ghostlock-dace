# 安全审计工作区 — 长期事实（截至 2026-10-06 21:0x）

> 目标：TicWatch Pro 5（Mobvoi `dace` / SW5100）**锁定 bootloader** 下取 root，并铺会话级 root 通道。
> exploit：CVE-2026-43499（futex PI UAF），上游 `YuKongA/ghostlock-app`；载体 `work/GhostLockApp`。
> **逐日细节见 `2026-10-0X.md`；推导/被移出的段落见 `DETAIL-2026-10-06-full.md`；里程碑见 `work/MILESTONE-*.md`。**

## 硬约束（Steve，反复确认）
- bootloader **保持锁定**；解锁**仅应急**。不写 `persist`。设备必须仍可用。
- 审查/研究：只出意见与判据，先问"该不该做"再问"怎么做"。
- git 只为**本地快照/回滚**。要他动手的事用 AskUserQuestion 选项卡片，别用正文打断。

## ★★★★★ 设备存活纪律（最高优先级）
1. **设备必须时刻可用**；每轮失败/重启后先 `cmd bluetooth_manager enable` + `ls -laZ /data/misc/bluetooth` 确认硬件正常再继续。
2. **BL 锁定时，改动除 `/cache` `/data` 以外任何分区 ⇒ 永久变砖**（确定性、不可恢复）。
3. `blockdev --setro` 只是软闸门（有 root 即可 `--setrw`）。真闸门是**代码里根本不存在写 boot/init_boot/vbmeta/dtbo 的路径**。

## 设备
- 构建 `TMDB.240925.002/379`，内核 `5.15.144-android13-8-gc8ae98590581-ab151`，A13 `user`/release-keys。
- **32 位用户空间 + arm64 内核**：无 `linker64` ⇒ payload 必须 `-static`（APK 只是把它当"库"运进去）。
- `MemTotal = 1816976 kB = 1774 MB`（标称 2048 MB 扣 carveout 后的内核可见量，与 payload `dram=1774 MB` 一致）。
- `mm_struct` SLUB：`/proc/slabinfo` = `obj 1024 B / objs_per_slab 16 / pages_per_slab 4(order=2)`，与 offsets 条目 `.mm_struct_sz=0x400 .mm_slab_order=2` 及 payload 日志三处一致。`MM_STRUCT_SZ 0x500` 是**从未被用到的兜底默认**。
  ⚠️ 走 `source=offsets` 时会**跳过** slabinfo 交叉校验（值对，防护没了）。

## ★★★★★ 根因（已找到并修复）：漏了 `cleanup_page_prepare_state()`
- 上游 `support/util.cpp:477 prepare_kernel_page()` **开头两行**：`close_reclaim_sockets(); cleanup_page_prepare_state();`
  注释原话：*"Keeping the final post-spray memfd pinned leaked one mm_struct per stage and **progressively poisoned later sprays**."*
- 我们只调了第一句；`cleanup_page_prepare_state()`（真正关 ctx memfd 的）**只在失败路径**被调，而 `prepare_ctxs()` 直接 `calloc` 覆盖旧数组、**旧 memfd 从不关闭**
  ⇒ **每个 stage 漏掉上一阶段钉住的 mm_struct（+ `skb_buf`）** ⇒ 完美对应"**W1 落、W2 必 miss**"（W1 = 第 1 次 prepare 无残留；W2 = 第 2 次被 W1 毒化）。
- **修复**：`close_reclaim_sockets()` 之后补 `cleanup_page_prepare_state();`（`free_ctx_storage` 会置 NULL/清零，重复调用安全）。
  **实测 W2 落地 0/18 → 2/4**；**首次**出现 `witness … -> HIT`（此前恒 `MISS(buddy)`）与 `W2b repair routed=1`；首次跑完 `exploit complete`。
- 快照 payload `d602d5c`；**当前 jniLibs/APK 内的 payload = `ae8c9d84…`（2,396,416 B）**；adb 路用的 `gl213` = `0b345df0…`（2,396,992 B，只差 permissive 文案那一版）。

## ★★★★★ 元规则（Steve，2026-10-06）
- **不承认"偶然失败"**：上游 ~95% 成功 ⇒ 任何失败都必须指到"哪里不对"或证明设备不吃这套配置。**把失败记成"概率/彩票"是掩盖问题。**
  ⇒ **不要用"N 发统计出率"代替找根因**（那只是在同一系统性错误上反复撞）。**默认假设是"我方实现错了"。**
  ⇒ 一切"率"都要先证明**仪器可靠**（读错文件会把 3/6 读成 0/6）。**没有可靠仪器就没有率。**
- **先懂机制再实现**：上游已在众多设备上广泛验证。**实现前先搞懂攻击怎么运作**再贴合它去改，不要凭"我们是移植"自创机制或调参；与上游语义不同之处必须**说清为什么**。

## ★★★★★ 运行域：shell vs app
- **W3（摘 seccomp）不是 exploit 要求，是 `untrusted_app` 域要求**。shell 域跑，payload 自走 `skipping W3`。
- 镜像证据：三镜像均无 `adbd/shell/untrusted_app.policy`，`init.usb.rc` 的 `service adbd` 无 `seccomp_policy` ⇒ **adbd/shell 结构性无过滤器**；app 域 `Seccomp=2` 来自 zygote（编译进库）。
- 附着：A13 包的 `vendor.new.dat` **就是裸 ext4**（magic 在 0x438）⇒ 改名 `.img` 给 7-Zip 读。

## ★★★★★ ★★ adb 路 vs Shizuku 路：身份相同、血统不同（2026-10-06 21:0x 定案）
**身份逐项相同**：`uid=2000` / `attr=u:r:shell:s0` / `Seccomp=0` / `NoNewPrivs=0` / 同一份 elf 与同一 `build config` 行。
**差别在"谁 fork 它"与"喷洒前的机器历史"**：

| | adb 路 | Shizuku 路 |
|---|---|---|
| payload 的父 | `adbd`(1323) → `sh -c` → **`setsid`** → payload | **`app_process`（ART/JVM）** = Shizuku UserService（`Shizuku: exec app_process`，进程名 `pkg:ghostlock`）→ payload |
| 会话/终端 | `setsid` 新会话、脱离终端；stdout **追加** `gl.out` | `ProcessBuilder`，同会话同进程组；stdout 重定向到新文件 |
| 环境变量 | adbd 的 shell 环境 + recipe | Java 进程环境 + recipe + `HOME`/`TMPDIR`/`GHOSTLOCK_HOME` |
| 喷洒前清理 | **无** | `am kill-all` **两次**（宿主 `shizuku-hunt.sh:123` + UserService `trimMemory()`） |
| 喷洒前活动 | 无（`sh` 一个进程） | `am force-stop` + `am start`（ART 冷启动）+ 绑 UserService（**再起一个 ART 进程**） |

**实测（可靠判据 `mcast route won seq=1 walk#N`，逐发归档重算）**：
| 路 | W1 落地 | W2 落地 | 说明 |
|---|---|---|---|
| **adb** | **22/33 = 67%** | 4/33 | 172125:9/18、182237:4/5、184633:4/4、202557:5/6、205534(trim):4/6 |
| **Shizuku** | **3/21 = 14%** | 3/21 | 130343:1/3、131318:0/3、140101:1/3、144005:1/3、151115:0/3、152424:0/3 |

⚠️ **上表是跨 payload 版本比较，不成立**：Shizuku 的 21 发**全部**用的是缺 `cleanup_page_prepare_state()` 修复的 payload（13:0x–15:2x），含修复的 payload 从未走过 Shizuku 路。
**⇒ 21:12 重测（当前 payload `ae8c9d84` + `pairs=48` + `W2_SECOND=`，N=6，`work/bench-2026-10-06_211236_hunt/`）完整结果：W1 3/6、W2 1/6、走到 `W2b` 1/6；致命崩点 6/6 全是 `+0x4b8` + 用户 VA。**
**⇒ "Shizuku 只有 14%" 这个结论作废**：路差异是 payload 版本造成的假象，不是 launcher 差异。

**已否证的"路差异"候选**：~~`am kill-all` 毒化喷雾~~（`presteal-sweep.sh TRIM=1`，adb 路 + 发射前 kill-all，N=6 ⇒ W1 **4/6**、W2 2/6、且 a5/a6 是至今最远的两发 `route_won=3/4`、witness `HIT` 1/3 次 ⇒ **与无 trim 基线同量级**）。
⇒ 当前主导崩点已从 `+0x4b8` 变成 **`+0x1b0`（`waiter->lock==0`）**，且发生在 **W2 cred 的 walk**，不是 W1。
剩余候选（未测）：payload 的父是 ART/JVM（`app_process`）本身（task_struct/mm 血统）；`am force-stop`+`am start` 冷启动的分配器扰动。

## ★★★★★ 判据速查 / 仪器纪律
| 想回答 | 看什么 |
|---|---|
| W1 落没落 | `mcast route won seq=1 walk#1` |
| W2 cred 落没落 | `mcast route won … walk#2` |
| W2b repair 落没落 | `W2b repair routed=1` + `witness … -> HIT`（`MISS(buddy)` = 没落） |
| **写是否真的生效** | **独立见证**（`beacon lead_uid` / `/proc/<pid>/comm` 读回）—— `route won` **不等于** store 落到 target |
| 崩在哪个 stage | 最后一个 `=== <stage> ===` + 随后的 `walk#N` |
| 崩因 | pstore `pc :` + 故障地址是否**用户 VA**（是 ⇒ 页不是我们的，读到残留 `mm_struct`） |
| ~~某次写落没落~~ | **不要用 `write LANDED`**：W1 之后 `enforce` 恒 0，之后每次写的 ckpt 都会打印它 |

- 失败签名（**已在指令级核实**，离线反汇编 `fw/vmlinux.elf` + NDK `llvm-nm/objdump`；`rt_mutex_adjust_prio_chain` = `0xffffffc0097376bc`，长 `0x14c0`；`rb_erase` = `0xffffffc008a45748`）：
  | pc | 指令 | 语义 | **是哪一类** |
  |---|---|---|---|
  | `+0x4b8` | `ldr x8,[x0,#0x38]`（`x0=[x27,#0x10]`） | 取"下一个 waiter"的 `->lock`；故障地址是**用户 VA**（`…028`） | **回收 miss**：页不是我们的（陈旧 `mm_struct`） |
  | `+0x1b0` | `ldar w8,[x27]`（`x27=[x28,#0x38]`=`waiter->lock`） | **NULL 解引用**（`addr=0`）。实测 `x28 = ffffffffc01b3dbb18` 落在 **vmalloc / 内核栈** ⇒ 是某个任务**栈上的真 waiter**（`rt_mutex_slowlock` 的 `struct rt_mutex_waiter`），而它的 `lock` 是 0 ⇒ **陈旧/已退役 waiter** | **不是 miss**（a6 同一发里 `witness HIT` 出现 3 次）⇒ 我们的写/伪造节点让 PI 链的**后续遍历**自相矛盾 |
  | `+0xe88` | `brk #0x800`（`BUG_BRK_IMM`） | 内联 `refcount_inc()` 打在 `usage==0` 的对象上：`refcount_t: addition on 0; use-after-free` ⇒ `get_task_struct(owner)` 的 owner 已死/伪造 | 同上（链后续遍历） |
  ⚠️ **两类要分开修，别混**：`+0x4b8` 是回收；`+0x1b0`/`+0xe88` 是"写成功但留下不自洽的 PI 状态"。
  典型嫌疑（可证伪，未测）：W1 的 `value = base+0x100` 落在**我们页内**（port 注释明说 relink store 落回自己页是设计前提），而 **W2 的 `value = data_addr(init_cred_image)` 落在 `.data`、页外** ⇒ 连带写/`rb_leftmost` 全落到页外。
  `waiter` 布局（指令验证）：`task`@0x30 / `lock`@0x38 / `wake_state`@0x40 / `ww_ctx`@0x48。
  ⚠️ **本机 `panic_on_warn=0` 但 WARN 实测仍致死**（`Unexpected kernel BRK exception at EL1`）⇒ **"内核告警≈死"**，伪造对象必须活过 PI 链的**后续遍历**（`get_task_struct`/`put_task_struct`/`wake_up_state`），不只是让 store 落地。
  ⚠️ **pstore 里第一条 `pc :` 不是致命项**：每发都会先出现一条**无关的** `WARNING: CPU: … at mm/page_alloc.c:5255 __alloc_pages_slowpath+0xa68/0xc1c`，而 `+0xa68` 反汇编就是 `brk #0x800`（`WARN_ON_ONCE_GFP`）。**判据 = 最后一条 `pc :`（或 `Internal error:` 之后那条）**。我曾据此把 Shizuku 6 发误判成"5/6 死在分配器"。
  ⚠️ summary 里的 `panicsite` 读的是设备上**活的** pstore ⇒ 本发没 panic 时会拿到**上一条**记录（本轮 attempt 1–5 打出同一条 `T1458/200.570002`）。
  ⚠️ **判定字符串绝不能"多命令设备往返 + 按行号取"**（2026-10-06 23:5x 我因此**伪造了一个 `DOORS OPEN`**）：
  snapshot 输出 5 个裸值、主机 `sed -n Np` 取；adb 在前面插一行错误（`adb.exe: device ... not found`，实测会出现）⇒ 全部错位 ⇒
  `doors` 拿到错误文本 ⇒ `[ "$doors" != "0" ]` 为真 ⇒ **宣布成功并终止整轮**（设备其实什么都没开）。
  修法：设备端**自带标签**输出、主机**按标签**读；计数取**末尾数字**（toybox `grep -c` 输出 `FILE:COUNT`；`$( ... < $F )` 会静默返回空）；
  解析不出数字就**重试，不猜**。**通则：判定必须来自单一可核对的字段。**
  ⚠️ **先问"这一发 panic 了没有"（`boot_id` 是否变化），再看崩点**（未 panic 的发，pstore 仍是上一次的记录）。

## ★★★★★ 两个 cred 指针**必须相等**（内核要求，离线可验）
`main.c:3029-3037` 记录：`commit_creds()` 有 `BUG_ON(task->cred != old)`（`old = real_cred`）
⇒ **只 swap 一个指针的任务，在下一次 cred commit 时会 panic**（实测：`[GLROOT] payload: doors open` 之后 `commit_creds+0x47c` oops）。
⇒ W2 必须**两个都写**（0x798 + 0x790）。payload 的成功标记是 `main.c:3206` 的 `[GLROOT] payload: doors open`。

  ⇒ 现在的形态：最远的两发是 `W1 ✓ → W2 ✓ → witness HIT → W2b`，死在 **W2 之后 walk 的延续段**（`+0x1b0`/`+0xe88`），不是 W1。`gl_build_owner_pool()` **默认禁用**（`GHOSTLOCK_OWNER_POOL` 未设即 return）。
- **写是否生效的实证**：四次 walk 全 won，但 `W2 witness: beacon lead_uid=2000 -- NOT rooted` ⇒ **cred 那次 store 没生效**（shape A 是条件写，要求 `*(target+8)==node`；`cred+8`=0x7A0 是 `cached_requested_key`，不满足）。
- **历史更正（勿再引用旧结论）**：① "W1 只有 15%" 是**读错文件**造成的（实际 ~3/4）；② "adb 路 0/4 证明 launcher 无罪" 那批日志不可信，**依据无效**；③ `SETTLE_MAXMS=6000` 与 `GHOSTLOCK_ROUTE=tcp` **均已否证**；④ "settle 上限决定成败" **否证**。
- **presteal 扫描（adb，每值 6 发）**：40（默认）W1 3/6、W2 1/6；80 → W1 5/6、**W2 0/6**；160 → W1 0/6。⇒ **默认 40 最优，别再往上调**。
- **`GHOSTLOCK_PAIRS` 救不了**：util.c 原话 *"…which is why widening SKB_RECLAIM_PAIRS alone was never going to fix this."*
- **解锁可自动化**：`input keyevent 224`(WAKEUP，**幂等**) → `82`(MENU) → `wm dismiss-keyguard` → `input text <PIN>` → `66`。
  ⚠️ **不要用 `26`(POWER)**：拨动开关，AOD/Doze 下会把表按进睡眠 ⇒ PIN 落不到键盘。**PIN 不入库**，只用 `UNLOCK_PIN` 环境变量传。
- **最佳配置**：`multicast` + 配方默认 settle + **`GHOSTLOCK_W2_SECOND=` 清空**（否则第二枪挡死 repair）+ `GHOSTLOCK_PAIRS=48`。

## ★★★★★ 四个"不许再用"的坏判据
1. `ls /data/app/*/<pkg>*` **毫无信息量**；**只有 `pm path <pkg>` 算数**。
2. 经 root 通道（`u:r:kernel:s0`）跑 `pm path` 是**假阴性**（kernel 域连不上 servicemanager）。
3. "root 调用者的 `magisk su` 成功"证明不了 su 门通（`get_su_info()` 对 uid 0 直接 allow）⇒ 必须用 **uid 2000** 测。
4. "app 私有日志 chmod `o+r` 让 `adb shell` 直读"是死路（挡的是 SELinux）；app 侧取证只走**宿主侧 tag 过滤的 `adb logcat`**。
5. **"native log 里有内容" ≠ "这一发跑过"**：只有真正 spawn 才 `writeText("")` 截断；读它之前先对 **mtime / payload pid / status 文件**。
   **通则：任何"读设备文件得结论"的地方，先判该文件是否属于本次运行（mtime/banner/boot_id）。**

## ★★★★★ 静默回退地雷（均实测）
1. `work/build_runner.sh` 默认 `PROVEN` 模式（发 `gl_dace44`）⇒ 改了源码**必须 `--rebuild`**。
2. `GHOSTLOCK_PAIRS` 由 `core/util.c:96 reclaim_pair_count()` 读（**不在 main.c**）；规范源 `work/recipe/dace-5.15.144.env`，asset 只运输不许手改。定量：`8 ⇒ 208` / `48 ⇒ 1248` frag pages，burst 释放 **~1040** 个 order-2 块 ⇒ **8 对只撞运气、48 对才穷尽**。
3. 配方推送曾静默失败（`MSYS_NO_PATHCONV=1` + 暂存写宿主 `/tmp` + `>/dev/null` 吃掉错误）⇒ 现暂存 `$ROOT/...` + push 后强校验（**比较两侧有效键数**，不要拿 `grep -cE '.'` 比 `wc -l`）。
   **通则：宿主→设备→设备读的东西必须有端到端判据，不能只信 push 退出码。**
4. `hunt.sh` 写死 `GHOSTLOCK_PAIRS=8`；`hunt.sh` 曾把 adb 抖动当 panic 立刻 break（已修）。
5. **AGP 会静默 strip payload**：`stripDebugSymbols` 把 `libghostlock64.so` 从 ~2.4 MB 剥到 598,768 B。
   判据 `7z l app-debug.apk | grep libghostlock`，APK 内大小必须 = jniLibs 源大小；修法 `packaging { jniLibs { useLegacyPackaging = true; keepDebugSymbols += "**/libghostlock64.so" } }`。**构建后一律比 sha256。**

## ★★★★★ 会话级 Magisk root：**已达成**（2026-10-05 21:47，Enforcing 下存活）
实现 `work/glstage.sh` + `work/tools/magisk_from_app.sh` + `work/magisk-up.sh`；里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`（结论出处 Magisk v30.7 源码）。
- **唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）。enforce 一恢复，payload 的 root 子进程（`u:r:kernel:s0`）连 `tr` 都 exec 不了 ⇒ 判 `NO root channel reachable` 并收回 `su`。钩子 `timeout 75 /system/bin/sh /data/local/tmp/glstage.sh`。
- **四条判据（缺一必失败）**：① `stub.apk` 放 `$MAGISKTMP/stub.apk`；② daemon 必须 `--post-fs-data` 起（**判据：起完后 `stub.apk` 消失**），之后**必须**跟 `--boot-complete`；③ su 策略 `policy=2`、`until=0`；④ manager APK 在位且签名被 stub.apk 的 `trusted_cert` 背书。
- **验收**：`Enforcing` / `su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0 rc=0` / `magiskd u:r:magisk:s0` / 蓝牙 `crashed 0`。
- **副作用**：① magic mount 退化成复制 ⇒ `is_client()` 回 `ACCESS_DENIED`；② 反复起停 daemon 顶 `boot_cnt ≥2` ⇒ 安全模式（启动前 `bootloop=0 zygisk=1`）；③ app 报「需要重新部署环境」= 缺 `$MAGISKTMP/.magisk/device/preinit`，`mknod … b 259:2`（major:minor 取 `/proc/self/mountinfo` 第 3 字段）；④ **app「消失」= magiskd 主动 `pm uninstall`** ⇒ 正解是让验签通过。
- **mount 传播已证**：zygote 根挂载 `master:1`（init `shared:1`）⇒ init ns 挂载会进 zygote ns ⇒ "杀 zygote 让模块全局化"成立。
- **没有 `magiskpolicy --live` 就没有 `magisk` 域**。

## ★★★★★ BFU / AFU
- panic 重启后停在锁屏 = **BFU**。判据：`getprop sys.user.0.ce_available`=`true` 或 `dumpsys user` 里 `State: RUNNING_UNLOCKED`。脚本 `work/unlock-state.sh`（0=AFU，3=BFU）。
- **Shizuku 路必须 AFU**：BFU 下 `ShizukuProvider` 不实例化 ⇒ 服务端无从推 binder ⇒ app 永久 `NOT_RUNNING`、payload 根本不起。
- **AFU 本身不吃内存；`am kill-all` 能把 MemFree 抬到 200+ MB** —— 但它**不是** adb/Shizuku 差距的原因（已否证，见上"adb vs Shizuku"）。
- **适配层**：`buildFeatures { aidl = true }`；manifest 含 `API_V23`/`ShizukuProvider`/`ShizukuUserService`；`ShizukuRunner.kt`/`ShizukuJailbreak.kt`。
  **两条硬规则（上游）**：① 子进程输出绝不接管道（PI race 窗口读管道 ⇒ 背压 ⇒ panic），写文件 + 单独线程 tail；② assets 由 UserService 自己解（uid 2000 才能写 `/data/local/tmp`）。**`DEFAULT_WORKDIR` 必须 `/data/local/tmp`**。
  **可全程 adb 起 + 授权**：`adb shell <apk>/lib/arm/libshizuku.so`；`pm grant <包> moe.shizuku.manager.permission.API_V23`；**先授权再启动服务端**；顺序 `pm grant → 重启服务端 → am force-stop app → am start`。
- **UI 入口已接线（2026-10-06）**：主按钮 = shell 分支，干跑入口也走 shell，`MainActivity`/`RunActivity` autorun 默认 `route=shizuku`（`--es route app` 仍可达）。

## ★★★★★ 写入原语 / 偏移（`rb_erase` @ `0xffffffc008a45748`，逐指令核实）
★ **`GHOSTLOCK_MCAST_SHAPE` 决定"能不能写 cred"**（`fops.c:491-549`，`0x7c4`/`0x798` 臂见 `util.c:1426-1429`）：
| shape | node | 主 store | 后果 |
|---|---|---|---|
| **A（当前默认）** | `{pc=(target-8)&~3, rb_right=value, rb_left=0}` | **条件写**（`if (*(target+8)==node) *(target+8)=value; else *(target)=value`） | **comm(0x7A8) 能写**（`comm[8..15]` 是 ASCII），**cred(0x798) 写不进**（`*(0x7A0)`=`cached_requested_key` 不像我们的 node）← 这正是 `beacon lead_uid=2000` 的原因 |
| **B** | `{pc=value, rb_right=0, rb_left=target}` | **无条件** `*(target)=value`，对任何 target | round78 用它拿到 **AFU 首次 0 panic、3/3 walk 存活**；⚠️ 但 `main.c:925-940` 说它 "WRONG and harmful"（理由是 `*(init_cred&~3+8)=target`，那是 `0x798` 臂行为，按分派注释 shape B 不应走该臂 ⇒ **两处描述互相矛盾，需受控实验裁决**） |
★ **`GHOSTLOCK_MOVRECLAIM=<n>`**（memfd 后端，推荐 **512**）= MOVABLE reclaim 流，`util.c:1831-1887` 自述它针对的正是我们的病：
"freed slab block whose pageblock still carries MIGRATE_MOVABLE … **no amount of UNMOVABLE frag allocation can ever pop it** …
geometry perfect, 'target slab discarded', and the first walk still reading a stale mm_struct"。
曾上机执行过（`afu_mov_7487.log`: `[mov] stream armed: 512 pages`）。

★★ **2026-10-06 22:34 B1 实测（`shape=B` + `MOVRECLAIM=512`，Shizuku 路，N=4）**：
- **a1 是 Shizuku 路上第一次跑完整条链**：`route won walk#1/#2/#3`（三次 walk 全存活）→ `W2b repair routed=0`
  → `beacon lead_uid=2000 -- NOT rooted` → `NO root channel reachable` → `[T+146534ms] exploit complete`，
  **设备自己没 panic**（下一发 `[unlock] already AFU` 为证）。a2/a3/a4 仍崩（1×`+0x1b0`，2×`+0x4b8` 用户 VA）。
- **❌ 推翻**"shape B 让 miss 不崩"：shape B 下**照样** `+0x4b8` + 用户 VA。`+0x4b8` 的 `x0=[x27,#0x10]`，
  若 `x27` 是陈旧页里的 waiter，读出来就是用户 VA，与我们页里 `left` 无关。
  ⇒ **shape B 只保证"命中时链能走完"，不制造命中。**
- **✅ 待分离**：MOVRECLAIM 才是"提高命中"的候选（B2 只开 MOVRECLAIM、shape 回 A，正在跑）。
- ⚠️ **pstore 会造假**：未 panic 的发，`/sys/fs/pstore` 仍是**上一次**的记录。a1 因此被显示成崩在 `+0x4b8`。
  **判据：先问"这一发 panic 了没有"（`boot_id` 是否变化），再看崩点。**

| 形状 | 字段 | 结果 |
|---|---|---|
| **A** | `{pc=V, right=0, left=T}` | `*(T)=V` 且 `*(V+8 或 +0x10)=T` ⇒ **V 必须是可写内核地址** |
| **A'** | `V=0x100000000` | 连带写在 `0x100000010` **fault** |
| **B** | `{pc=T-8, right=0, left=0}` | `*(T)=0`，**无连带写**；分支 `*(T+8)==node` 不命中 ⇒ 确定性 |
- ⚠️ 配方 §2d「写 0 与存活互斥」**只对形状 A 成立**；形状 B 可干净写 0。
- **`rb_leftmost` 硬伤**：`rt_mutex_dequeue(_pi)` 内联 `if (rb_leftmost==node) rb_leftmost = rb_next(node)`，我们的形状下 `rb_next(node)` = **`pc & ~3`**。
- 偏址：`pi_waiters` 0x898 / `rb_leftmost` 0x8a0 / `pi_lock` 0x884 / `pi_top_task` 0x8a8 / `pi_blocked_on` 0x8b0 / `cred` 0x798 / `real_cred` 0x790 / `comm` 0x7a8 / `seccomp` 0x860 / `mcast_waiter_off` 0x60 / `mcast_buffer_size` 264。

## ★★★★★ 两个 cred 指针：**先看内核怎么读，再决定写哪里**（2026-10-06 23:3x 离线定案）
同一台内核上，**两个指针各被一半的读端使用**：
| 字段 | 偏移 | 谁读它 | 离线证据 |
|---|---|---|---|
| `task->real_cred` | **0x790** | **`/proc/<pid>/status` 的 `Uid:`** | `proc_pid_status` @ `0xffffffc00864c8f4`：两处 `add x9, x20, #0x790`，整段无 `#0x798` |
| `task->cred` | **0x798** | **`getuid()` / `current_cred()`** | `__do_sys_getuid` @ `0xffffffc0081663c4`：`ldr x8,[x8,#0x798]` → `ldr w8,[x8,#0x4]` |
⇒ **W2 写的是 0x798（cred）**（dace 条目 `.task_cred=0x798` ✓，`runtime_struct_offsets.h` 的 0x900/0x8F8 只是别的设备的兜底 ⇒ "偏移写错"已排除）。
⇒ 而 payload 的**强见证** `lead_uid_is_root()` ← beacon `lead_uid=` ← `/proc/<pid>/status` 的 `Uid:` = **0x790**
⇒ **`lead_uid=2000 -- NOT rooted` 不能证明 cred 写失败：见证在读我们没写的那个指针。** 想确认 cred swap，必须查子进程自己的 `getuid()`（`gl_is_privileged()`，`main.c:2365`）。
⇒ 要真正 root 且可观测：**两个指针都写**（0x798 + 0x790），之后两个见证才都该是 0。
⚠️ `main.c:915` 记录过 `W2_SECOND=realcred` 那次把 `real_cred` **写成 0** ⇒ 必须配 shape B（无条件 store）用。

## 与上游结构差异（详表见 DETAIL）
上游是 C++ 分层（`core/{attack,kernel,memory,profile,race,route,session,support}` + 64 个 `kernel_profiles/*.conf`，dace 不在）；
我们是 C 单体 `main.c` ~5910 行 + `kernel/{target.h,kernels/offsets.h}`。**我们唯一实质缺失 = 路由的 `allows_fallback` 编排层**（三条 route 都已实现）。
上游 `WriteMode::Credential` 时有 **W2b**：cred 写**之前** `prepare_good_kernel_page(WriteRequest(init_cred_image_addr()+8, Zero, 1))` 并 stash，cred 写**之后** activate 并立刻发 —— 即**用一页新内存把被写脏的全局 `init_cred+8` 抹回 0**。
我们**没法照搬 stash/activate**（只有一套 heap context，`prepare_good_kernel_page` 会重算全部 `fake_*` 绑定），改为 repair 走 `retry_write_stage(…,15,…)`；上游的 `MM_ORDER=3` 是他们的内核，我们 `order=2` 来自本机 offsets，**合理差异**。

## 版本控制 / 工具链
- `work/tools/ghostlock-app` = 真上游克隆（`origin=YuKongA/ghostlock-app`，branch `main`，HEAD `10001ae`）；`work/upstream/repo/ghostlock-app-main` **不是 git 仓库**；`work/GhostLockApp`（app 侧）。
- NDK `28.2.13676358`（脚本内路径）/ `30.0.16138531`；构建必须 `LDFLAGS="-static -pthread -fPIE -pie"`。
- 7-Zip Zstandard `/c/Program Files/7-Zip-Zstandard/7z`；Python `C:\Users\stevezmt\.workbuddy\binaries\python\versions\3.13.12\python.exe`。
- 运行/取证：`work/presteal-sweep.sh`（adb 路，每发归档 log+native+ramoops；`TRIM=1` 加 kill-all；`PERMISSIVE_REBOOT=0` 默认不因 permissive 重启）、`work/hunt.sh`、`work/shizuku-hunt.sh`、`work/sweep-analyze.sh`、`work/fwota/*.py`。

## 已更正/已废弃（勿再引用）
- ~~"permissive 窗口按分钟计、长时间 enforce=0 ⇒ audit 洪水 ⇒ watchdog 重启"~~ —— **错**。**permissive 是 Android 受支持的正常状态**（除非固件刻意限制）。真正危险的是 `selinux_state.initialized` **bit0=0**（⇒ 新建 inode 永久 `unlabeled`），由 write 原语的 parity 闸门挡住，**与 permissive 无关**；App 侧那句 `left permissive -- WILL degrade / ACTION REQUIRED: reboot NOW` 已删。
- ~~"W1 失败主要是机器状态、不可救"~~ ⇒ 机制是漏调 `cleanup_page_prepare_state()`，已修。
- ~~`SETTLE_MAXMS=6000` / `GHOSTLOCK_ROUTE=tcp` / 提高 `PRESTEAL`~~ —— 全部否证。
