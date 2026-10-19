# round128 —— BFU + app 域自举：从"第一次 walk 都过不去"推进到 **W3**；以及提示开关

日期：2026-10-09 01:14–02:50（Steve：自主模式，善用 git，可两路来回）

---

## 0. 一句话

**交付链（`LOCKED_BOOT_COMPLETED` → `ExploitService` → JNI 载荷 → W1 → W2 → W2b → W3）在 app 域 / BFU 上
第一次走到了 W3**，且 `W1` 的落地有了**独立证据**（owner 池里 6 个高票数真 `task` ⇒ `perf_event_open`
不再被拒 ⇒ SELinux 已 permissive）。推它过去的那一步是一次**有事先判据的判别实验**，
而不是碰运气；剩下的两个堵点也已各自定位。

---

## 1. 两项交付物

### 1.1 提示开关（Steve 直接要求；已实现、已验证、今晚已关）

**他点出我漏了一半，核对后确认**：震动有**第二个源**（`Notif.kt:69` 的 `enableVibration(true)`，
通知渠道自带震动），而**通知完全没被 gate**。

实现（`Jailbreak.KEY_CUES` 为单一权威，默认 true）：
- `Cues.kt`：`start/success/fail` + `warmup` 全部先查 `cuesEnabled`，抑制时打 `cue: X (suppressed -- cues off)`；
- `Notif.kt`：cues 关 ⇒ **新建独立渠道 `ghostlock-quiet`**（LOW + 无震动 + `setSound(null,null)`）
  —— **必须是新渠道 id**，因为 Android 不允许改已建渠道的 importance（这个坑本文件自己记过，反向用一次）；
  `post()`（会打扰人的那张）**整条不发**；**前台服务那张 Android 强制、不可删** ⇒ 保留但走 LOW 静默渠道、
  不带全屏意图（屏幕点亮不受影响，那是 `ScreenWake` 的 wakelock）；
- `MainActivity.kt`：开关行 `声音 / 振动 / 通知` + **`--ez cues true|false`** 远程通道。
  ⚠️ 平台 `Notification.Builder` **没有 `setSilent`**（那是 `NotificationCompat` 的）——静音由渠道保证。

**实测（设备日志，三层各一条）**：
```
I/GhostLock: cues -> false (by intent)
I/GhostLock: notify(wake) suppressed (cues off): GhostLock 越狱中 —— 正在跑完整链路
I/GhostLock: created LOW channel ghostlock-quiet
I/GhostLock: cue: START (suppressed -- cues off)
```

### 1.2 日志仪器：**两个写者**（我补的那一半）
payload 的 `gl_log_mirror`（`util.c:265`，`O_APPEND`）**和** 桥把子进程 stdout/stderr dup2 到**同一路径**
（`O_TRUNC`、非 append、偏移 0）⇒ 两个偏移语义不同的 fd 互相覆盖 = 行首截断 + 重复。
**修法**：`GHOSTLOCK_PAYLOAD_LOG_SELF=1` 时 stdout/stderr → `/dev/null`，**只留一个写者**；tailer 保留。
**证据**：`libghostlock.so` `25f1da91`(8128) → **`f7a80f5e`(8288)**；重跑后首次出现**完整成行**的
`mcast shape=A tri=24 pc=… right=… left=… lock=… task=…`。**app 域判据从这一发起可信。**

---

## 2. ★★★★★ 主结果：把 app 域 BFU 路推到 W3

### 2.1 九发全表（同一 payload `d252add5`；`walk_won` 按**归档全量**数）
| 目录 | 配置 | walk_won | 最深处 |
|---|---|---|---|
| `005702` | 默认 | 1 | W1 |
| `012225` | 默认 | 0 | W1 |
| `020711` | `MCAST_TRIPLE_OFF=0x18` | 1 | W1 → BUG |
| `022507` | `0x18` | **9** | W2 attempt 3 → **池重建 BUG** |
| `023008` | `0x18` + `MCAST_STAMP=upstream` | 0 | 未到 route（**变差**） |
| `023336` | `0x18` + `W2_SECOND_FRESH=1` | 3 | W2 attempt 3 → **池重建 BUG** |
| `023707` | `0x18` + `OWNER_POOL=0` | 0 | W1（stamp 失送，`+0x1b0`） |
| **`023945`** | **`0x18` + `MAX_ATTEMPTS=1`** | **4** | **W3** |
| `024503` | 同上（复现） | 3 | W2b |

### 2.2 E7（`023945`）的阶段序列 —— 全程有 `witness … HIT`
```
W1: SELinux attempt 1/1 → walk#1 won (restamps=30)
owner pool: 6 tasks                       ← ★ W1 真落地：perf_event_open 通了 ⇒ SELinux 已 permissive
W2 owners: 6 fresh tasks from the pool
W2: cred attempt 1/1 → walk#2 won → walk#3 won（第二笔）
W2b: repair init_cred+8 → walk#4 won
W2 witness: beacon lead_uid=10089 lead_seccomp=2 -- NOT rooted
NO root channel reachable (file channel rc=5) → 撤回 …/su 与 …/glroot.info
W3: TIF_SECCOMP+mode attempt 1/6 → MISS(buddy) → REFUSING
                    attempt 2/6 → MISS(buddy) → REFUSING
                    attempt 3/6 → HIT → 崩（`ldar w8,[x27]`，`+0x1b0`）
```

### 2.3 归因（本轮最重要的一条）
`MAX_ATTEMPTS=1` 把 walk 数压到 **4**（W1×1 + W2×2 + W2b×1）< **池 6** ⇒ **不触发池重建**
⇒ **直接跨过 `022507`/`023336` 两次复现的 `BUG_ON(w->lock != lock)` 边界，一口气走到 W3**。
⇒ **"堵点在 owner 池重建那一界"被证实**（事先判据：若堵点在重建，减少 walk 数就该走得更远 —— 成立）。
⚠️ `MAX_ATTEMPTS=1` 是**诊断**不是修法：真正的修法在**池重建本身**（它同时砍掉了重试健壮性）。

### 2.4 两条反向确认（避免误路）
- **owner 池是必需的**：`OWNER_POOL=0`（代码称"上游/gl_dace97 语义：逐阶段显式 owner"）⇒ **W1 都过不去**，
  崩点回到 `+0x1b0`。⇒ 池虽是本移植的加法，在这个域里**不能去掉**。
- **`MCAST_STAMP=upstream` 变差**（未到 route）⇒ 与配方里"该键默认 `port` 有理由"一致。

---

## 3. ★ 更正一处既有误判（有原文为据）
配方与 `pastmemory-dirty/MEMORY.md:83` 都把 **`MCAST_TRIPLE_OFF=0x18` 标为"已否定"**。
但原记录（`pastmemory-dirty/2026-10-03.md:806`）自己写着：
> "…`TRIPLE_OFF=0x18`（run9）→ **同一崩点、仍读用户地址**… **run9 顺带走到 `[GLROOT] payload: doors open`**。"

⇒ 当时的判词针对的是**"它是不是 `+0x4b8` 用户地址崩的原因"**，不是"它对结果无用"；而同一段记录它**到了 doors open**。
**"崩点签名不变" ≠ "该旋钮对结果无用"** —— 判据必须选在**结果**上（`walk_won` / `doors open` / `uid`）。
**配方注释已更正**（保留原记录作依据），但**没有**把 `0x18` 写成交付默认（n=2 只算提示性）。

## 4. ★ 另一处更正：我自己的过报
我先前的"`tri=0` ⇒ `walk_won=0`"来自**驱动读取过早的 native log**；按归档全量核实后，
`005702`（默认）的 walk#1 **其实赢了**。⇒ **读设备 log 的时机本身是仪器**；任何"0/1"结论前先全量核归档。
（本轮全部 `walk_won` 均已改按归档重数。）

---

## 5. 剩余两个真堵点（都已定位）
1. **W2 的 cred store 到了但没 root**：`beacon lead_uid=10089 lead_seccomp=2 -- NOT rooted`
   （payload 自述 "the cred store DID land (routed=1)"）。⇒ 这是"拿到 root"的直接障碍；
   两发 `MAX_ATTEMPTS=1` 都出现。
2. **W3 仍 miss**：`witness … flags=0x400 (KPF_BUDDY) → MISS(buddy) → REFUSING to ignite`；
   第 3 次 HIT 后崩。与既有笔记一致（W3 从未落地）。

## 6. 方案 B 首次具备前提
`W1` 已落地（permissive **有独立证据**）⇒ 代码里那条"permissive 下重启 zygote ⇒ 新进程无过滤器 ⇒ 不需要 W3"
**首次可跑**。但 app 路软重启的触发闸门是 `ok || rootedNow`，而 **W2 没出 root** ⇒
**要么先打通 W2 的 root，要么把闸门改成"W1 已落地"**（后者是一行改动，但语义要 Steve 点头）。

## 7. 资产
- 工具：`work/bfu-try.sh`（显式定臂；任何 payload 旋钮免重编 A/B）、`work/bfu-boot-shot.sh`。
- 归档：`work/bfu-shot-1009_02*`（每发带 `runner_env.txt` + `console-ramoops.txt` + `logcat.txt`）。
- git：`GhostLockApp` 检查点 **`dd45b5e`**（**未签名**：gpg-agent 在非交互环境等口令超时，
  用 `-c commit.gpgsign=false` 建；这是本地检查点，特此说明）。
- 设备：`boot=66e106b4`、**BL 仍 `locked=1`**、`enforce=1`、无残留载荷进程、`cues=false`。
