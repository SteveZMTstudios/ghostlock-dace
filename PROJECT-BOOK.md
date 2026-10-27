# 项目书 — TicWatch Pro 5（dace）会话级 Root 研究

> 版本：2026-10-27 终稿
> 仓库性质：**私有**。内容为漏洞研究与自研工具，含未修复的内核崩溃路径，**不得公开分发**。

---

## 1. 背景

目标设备是 **TicWatch Pro 5（代号 dace，SW5100）**，Android 13，bootloader 锁定，官方不允许解锁。

- 内核：`5.15.144-android13-8-gc8ae98590581-ab151`（arm64）
- 用户空间：**纯 32 位**（`abilist=armeabi-v7a,armeabi`），payload 是 64 位静态 ELF
- 安全配置：`panic_on_oops=1`、`kptr_restrict=2`、`/proc/config.gz` 可读

目标不是"永久 root"，而是**会话级 root**：在一次开机内拿到 `u:r:magisk:s0` 的 uid 0，并可运行 Magisk 及其模块（`post-fs-data` 阶段）。

## 2. 目标与验收

| 项 | 定义 |
|---|---|
| 主目标 | `su -c id` 返回 `uid=0 … context=u:r:magisk:s0` |
| 交付形态 | **release APK 唯一**；debug 仅用于 A/B |
| 验收动作 | 干净重启后连发数局，跑完**立刻** `adb shell su -c id`；**不等重启** |
| 已知干扰 | app 设置里的"成功后软重启"会换掉框架；验收时应关闭或先测后重启 |

**未达成的部分**（必须如实交接）：

- 成功率约 **40%**（2026-10-27 全天 29 发：12 胜 / 14 点火 / 29 总数）；
- **GUI 日志为空**、**root 通道在恢复 SELinux 后死亡**（见交接文档"已知问题"）；
- Magisk 模块的实际加载（`post-fs-data`）**尚未逐项验证**。

## 3. 功能范围

### 3.1 在范围内

1. **漏洞利用（CVE-2026-43499）**：`rtmutex: remove_waiter()` 使用 `current` 而非 `waiter::task`，导致 PI（priority inheritance）链上的栈对象 UAF。通过 futex PI 的 `CMP_REQUEUE_PI` 路径把伪造的 `rt_mutex_waiter` 写进 waiter 线程的内核栈帧，再由 `setsockopt(MCAST_BLOCK_SOURCE)` 的 264 字节栈缓冲覆盖，实现三次写：
   - **W1**：`selinux_state.enforcing = 0`（判据：`/sys/fs/selinux/enforce` 翻 0）
   - **W2**：`task->cred` / `task->real_cred` → `init_cred`（判据：cred pair 闭合）
   - **W3**：seccomp（shell 域 `Seccomp=0`，跳过）
2. **App 外壳**：WearOS Compose 应用，负责启动 payload、展示日志、把 root 窗口交接给 Magisk。
3. **交付管线**：payload 构建、APK 构建、单发实验 harness、逐发归因与失败族维护。

### 3.2 不在范围内

- 解锁 bootloader、刷内核、修改 `/system`；
- 永久 root / 持久化（重启即失效）；
- 其他机型适配（所有偏移都来自本机 `vmlinux.elf`）。

## 4. 技术架构

```
┌──────────────────────────── WearOS App (Kotlin/Compose) ────────────────────────────┐
│ MainActivity  ──按钮──▶ ShizukuJailbreak.launch()                                    │
│ RunActivity   ──日志屏──▶ UiLog（内存） + logcat(tag=GhostLock)                       │
│ MagiskHandoff ──经通道执行──▶ magisk.sh / magisk-enable.sh / magisk_from_app.sh       │
└───────────────┬──────────────────────────────────────────────────────────────────────┘
                │ Shizuku UserService（运行在 shell 域：uid 2000，Seccomp=0）
                ▼
┌──────────────────────────── payload（64 位静态 ELF，gl268 / gl36）──────────────────┐
│ 阶段 0  settle（已弃用）→ 阶段 1 取页/回收 → 阶段 2 W1 → 阶段 3 W2/W2b → doors open  │
│ 关键机制：                                                                            │
│  · 内核栈帧对齐：mcast 264 B 缓冲落在 futex_wait_requeue_pi 死亡帧 [Ein+0x250,+0x358] │
│  · waiter_off=0x60、greqs=S-0x358、rt_waiter=S-0x2f8、optlen 必须 264                  │
│  · 每次 PI walk 是破坏性的 ⇒ 一把锁只能 walk 一次；owner 池一格一 walk                 │
│  · 写落点 = target-8（节点 __rb_parent_color），闸门只对 pselect 臂有效                │
└───────────────┬──────────────────────────────────────────────────────────────────────┘
                │ 成功后：file channel（/data/local/tmp/glroot.sock）
                ▼
        Magisk（magiskd）→ su → 模块 post-fs-data
```

### 4.1 为什么只能走 multicast

`pselect` 的 `fd_set` 窗口比目标帧**高 0xE8**，在 dace 上无法对齐；`setsockopt(MCAST_BLOCK_SOURCE)` 的 264 字节栈缓冲正好覆盖该帧。multicast route **完全不使用** `request->target`（源码 `(void)request;`），stamp 只写 `fake_task` / `fake_lock`。

### 4.2 owner 池（本项目对上游的最大偏离）

上游 PoC 用**页内假 task**（`fake_task = payload_base + FAKE_TASK_OFF`），整棵 PI 树活在自己的页里。本项目改成 **真实任务**（owner 池）：每个 leaker 线程用 `perf_event_open` 泄漏自己的 `task_struct` 并 park 住。

- 理由：`mm` 锁被 override 后，walk 的 `try_to_wake_up()` 会解引用 `<page>+FAKE_TASK_OFF+0x884`（= `<page>+0x1b04`，已在页外），曾记录崩点 `queued_spin_lock_slowpath+0x308 / x0=<page>+0x1b04`。
- 代价：waiter 挂在真实任务上，真实任务退出时内核会走到伪造节点（`do_exit+0xce8` 那条 BUG）。
- **铁律**：一个 owner 只能被 walk 一次，复用即 `rt_mutex_adjust_prio_chain+0xfa8`。

### 4.3 三层身份（每次实验必须核对）

| 层 | 判据 |
|---|---|
| app 层 | `dex=<sha16>`（`hot.sh` 打印并可用 `EXPECT_DEX` 强制） |
| payload | `payload=<sha16>`（`cc06729b` = 基线 gl268；`7f21e9a7` = 含补丁 0033） |
| 配方 | `assets/ghostlock/recipe.env`（**生成物**，源文件 `work/recipe/dace-5.15.144.env`） |

## 5. 目录结构

```
security-audit/
├── PROJECT-BOOK.md                 # 本文件
├── HANDOFF-FINAL.md                # 交接文档（先读它）
├── .gitignore                      # 白名单式：只有下面这些目录/文件进版本管理
└── work/
    ├── build_payload.sh            # 唯一 payload 构建入口（NDK 27）
    ├── hot.sh                      # 单发实验 harness（安装/冷启/点火/抓现场）
    ├── classify_shot.py            # 逐发归因（结果/崩点/失败族）
    ├── FAILURE-FAMILIES.md         # 失败族活文档（A 崩溃族 / B 非崩溃族 / D 每发记录）
    ├── recipe/
    │   ├── dace-5.15.144.env       # ★ 配方源文件（唯一真源）
    │   └── sync.sh                 # 生成 assets/ghostlock/recipe.env
    ├── PATCHES/                    # 0001-0014 启用；0033 启用；DISABLED-* 停用
    ├── GL226-PROVENANCE/           # 上游重建源码（只读，SHA256SUMS 校验）
    ├── GhostLockApp/               # WearOS app（Kotlin/Compose）
    ├── ARCHIVE/                    # 历史产物（含大 APK/bundle，体积大）
    ├── HANDOFF-2026-10-26-recovery.md   # 逐日技术档案（§1-§17）
    ├── EVIDENCE-2026-10-27-manual-crash.log  # 23:15 手动那发的 pstore
    ├── rn-manual-ok.log            # 23:32 成功那发的 payload 原始日志（597 行）
    ├── engine/                     # 独立探针（taskleak / timer_uaf）
    └── refs/                       # 上游参考（CVE-2026-98260 源码）
```

## 6. 依赖与运行

### 6.1 构建依赖

| 项 | 版本/路径 | 备注 |
|---|---|---|
| NDK | **27.0.12077973** | 28.x 产物小 82 KB、函数尺寸全不同；**必须 27** |
| 编译器 | `aarch64-linux-android35-clang` | 用 `-android21` 会因 `PT_TLS align=8` 被 Bionic 拒绝（需 64） |
| Gradle/JDK | 随 GhostLockApp 自带 wrapper | `--offline` 可构建 |
| Python | 3.x | `classify_shot.py`、构建前后校验 |
| adb | platform-tools | 设备需开启 USB 调试 |

### 6.2 构建 payload

```bash
cd work
bash build_payload.sh gl268        # 12 个补丁 → 2487392 B
sha256sum gl268                    # 期望 cc06729bc47f195a…83c158
```

判据：产物必须与 `work/gl268` **逐字节相同**（`cmp`）。改 `PATCHES` 前先跑一次确认基线可复现。

### 6.3 构建 APK

```bash
cp -f work/gl268 work/GhostLockApp/app/src/main/jniLibs/armeabi-v7a/libghostlock64.so
cp -f work/gl268 work/GhostLockApp/app/src/main/jniLibs/arm64-v8a/libghostlock64.so
cd work/GhostLockApp && ./gradlew :app:assembleRelease --offline
```

核对：`dex=4c8c47b1`、`payload=cc06729b`。

### 6.4 单发实验

```bash
cd work
EXPECT_DEX=4c8c47b18f263100 bash hot.sh <tag>
```

`hot.sh` 会：安装本地 APK → 校验 dex 与 payload → 冷启动 → 等框架（`system_server` + `package`）→ 开 Shizuku 通道 → 点火 → 抓 `rn-<tag>.log` / `-pstore.log` / `-app.log` / `-handoff.log` / `-protect.log`。

**成本红线**：单次会话 ≤3 发；禁止 `for` 连发；每发前读电池（`capacity` / `cycle_count`），<40% 不跑。

## 7. 已完成事项

### 7.1 已打通

- [x] 内核为漏洞版本：`begin_new_exec` 的清理顺序证明 5.15.144 未回补 CVE-2026-98260；`rtmutex` 逻辑证明 CVE-2026-43499 全链可用
- [x] W1（SELinux permissive）可落地，且 `initialized` 奇偶闸门有效（今日多发病例为 `store bytes` 第 3 字节为**奇数**）
- [x] W2（cred swap）可落地：`child uid = 0xffffff80` → `child is root!`
- [x] W2b（修 `init_cred+4` 的 uid/gid 连带损伤）可落地
- [x] `doors open` → Magisk 交接：单发实测 `magiskd` ×2、`su -c id` = `u:r:magisk:s0`
- [x] SELinux 恢复：`restore_selinux_through_root()` 的 `load_policy` 有效（`enforce=1 checkreqprot=0`）
- [x] 会话级 root 可交付（2026-10-27 23:32 那一发，用户手动点火成功）

### 7.2 工程化（今天新增）

- [x] `hot.sh` 增加 **dex 身份闸门**：装错 app 层会在安装前退出（此前"测 s33 实际测 HEAD"的坑）
- [x] `hot.sh` 增加 **framework 门控**：避免连发撞进 `ctl.restart zygote` 窗口导致误判"设备重启"
- [x] `hot.sh` 增加 **pstore 新鲜度判定**（`STALE` 标记），防止把上一次开机的现场记到这一发
- [x] 配方从"手改生成物"改为**改源文件 + `sync.sh`**（此前两次改动只落在 gitignore 的生成物里）
- [x] `FAILURE-FAMILIES.md`：8 条崩溃族 + 5 条非崩溃族 + 每发记录 + 维护规则
- [x] 补丁 0033 恢复、0034 停用（见下）

### 7.3 已否决 / 已停用（不要再试）

| 项 | 原因 |
|---|---|
| 补丁 **0034**（owner 池 8→24、上限 6→18） | 破坏"一 owner 一 walk"不变量；13 个 owner 时第 14 次 walk 回卷复用，必踩 `+0xfa8` |
| 配方 `LEAKS=12` | 扩池未消除 `owner pool exhausted`，只多 6 个常驻线程 |
| `settle`（`POSTBOOT_WAIT`） | 2026-10-26 已证伪；只浪费时间与屏幕寿命。默认已改 0 |
| 页内假 task（回上游） | 2026-10-24 源码自证否掉：PI walk 每一步都读 `task->pi_blocked_on/pi_waiters`，页内假 task 全为 0 ⇒ NULL deref |
| `LOCK_SRC=initmm` | 只适合单次 walk；第二次 walk 崩 `+0x4b8`（`lock_mm_addr()` 永远同址） |
| 成功后自动软重启 | **不是缺陷**：用于交付后重新激活 Magisk 挂载流程，让模块抢 `post-fs-data`（round117 实测 `boot_id` 不变） |

## 8. 后续计划

### P0（不解决则无法交付）

1. **GUI 日志为空**：`ShizukuJailbreak.kt:366` 的 `onLog → UiLog.add()` 一次都没被喂到；payload 自己的镜像 `/data/local/tmp/.ghostlock_native.log` 正常增长（597 行）。判据：下一次运行时 `logcat -G 4M`、只留 `GhostLock` 标签，边跑边抓；tailer 活着就必有行。
2. **root 通道在恢复 SELinux 后死亡**：`no answer for nonce` → `NO root channel reachable (rc=5)`。表现是 app 的 handoff 拿不到通道、状态停在 `root manager handoff pending`，但 adb `su` 可用。判据：在 `restore` 前后各执行一次 `RootChannel.exec("id")`，定位是 socket 还是 `glroot.sock` 的 ACL。
3. **成功率**：当前约 40%（29 发 12 胜）。点火率只有 48%，主要被页闸门拒绝（`MISS(buddy)/MISS(slab)/MISS(no-chead)`）与 A 族崩溃吃掉。**先修点火率，不要抬重试次数**（`MAX_ATTEMPTS=15` 已证明救不了连续拒页：s1 那一发 15 次里 11 次被拒）。

### P1（提升可维护性）

4. 把 `classify_shot.py` 接进 `hot.sh`，每发自动写 `FAILURE-FAMILIES.md` 的 D 表。
5. 给 `pstore` 的读取加自动化：Enforcing 下 `pull` 会被拒，改走 `dumpsys dropbox --print SYSTEM_LAST_KMSG`。
6. 收敛 `work/ARCHIVE` 的大文件（3 个 72 MB APK + 1 个 72 MB bundle），避免仓库过大。

### P2（第二引擎）

7. `CVE-2026-98260`（POSIX CPU timer UAF）已交给另一个会话，交接文件 `work/HANDOFF-98260-to-other-session.md`。触发已打通（`esrch=1`），卡在"候选计时器复用受害者对象"（`--xfer-test stuck=0`）。本会话不再推进。

## 9. 风险与合规

- 本仓库含**可导致内核 panic 的利用代码**；`panic_on_oops=1`，每次崩溃都是一次非正常断电。
- 设备为**不可替换耗材**：2026-10 高频上机已造成电池损耗（`charge_full/design = 99.8%`，但 `cycle_count=0` 说明该节点不计数，不能作为健康判据）。
- 仅限自有设备研究；不得用于他人设备或商业分发。

---

**最后更新**：2026-10-27 23:40
**当前 HEAD**：`a65951c`（docs 提交后见 git log）
**设备上装的**：payload `7f21e9a7`（0033）、dex `4c8c47b1`、attempts 15、leaks 6
