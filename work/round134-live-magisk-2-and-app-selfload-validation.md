# round134 — **LIVE 会话级 Magisk 第二次**，以及"app 自载"那一环的端到端验证

日期：2026-10-09 23:0x–24:0x ｜ 设备 `C101X36101815`（dace）｜ **BL 全程 `locked=1`** ｜ 只写 `/data`、`/cache`

---

## 0. 一句话

**6 发里第 6 发一次打通到"会话级 Magisk"并稳定存活 30+ 分钟**（`su` = `u:r:magisk:s0`、`magisk -v=30.7:MAGISK:R`、`magiskd ×2`）；
并且**在原地（非破坏性）**验证了三件事：payload 的 root 文件通道以 root 应答、**app 的"自载 Magisk"命令经该通道可用**、
**app 自己已经把这个 live root 判成 `ROOTED (live)`**。⇒ **"app 纯自身载入会话级 Magisk"的机器已经闭环，只剩"率"这一面墙。**

---

## 1. 战果（现场固化）

```
boot_id=bb4605fb…  BL locked=1  enforce=Permissive  uptime 32 min（仍活）
$ su -c id
  uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
$ MAGISKTMP=/debug_ramdisk /debug_ramdisk/magisk -v
  30.7:MAGISK:R
$ ps -A -o PID,USER,NAME,LABEL | grep magisk
  10692 root magiskd u:r:magisk:s0
  10264 root com.topjohnwu.magisk:root:0 u:r:magisk:s0
```
shim 自己的判词（`magisk-shim.log`，14845 B）：
```
[su] policies: … uid=2000|policy=2(Allow)
== magic mount inodes (must MATCH) ==
   /debug_ramdisk/magisk ino=393   /product/bin/magisk ino=393        ← MATCH
[su root-caller] rc=0 out=[uid=0(root) … context=u:r:magisk:s0]
[*] magisk-shim: /data/local/tmp/magisk-enable.sh rc=0
```
归档：`work/afu-1009_232326-slot1/`（`verdict-LIVE-MAGISK.txt` / `magisk-shim.log` / `root-forensics.txt` / `gl.log` / `ramoops.txt`）。

> **与 10-09 那次里程碑的差别**：那次要靠**手工**经 root 通道跑 shim；**这一发 payload 自己的 handoff 就跑成了**
> （`magisk-enable.sh rc=0`、inode 匹配、bare `su` rc=0）。⇒ 旧结论"**doors open 后 handoff 一定不跑**"**不再绝对**。

---

## 2. 这一批的 6 发（判据都在各自归档里）

| # | 目录 | 开火 kwork | walk_won | landed | doors | 第一次写的 oops |
|---|---|---|---|---|---|---|
| 1 | `afu-1009_230537-slot1` | 31 | 0 | 0 | 0 | `+0x4b8` |
| 2 | `afu-1009_230812-slot1` | 45 | 0 | 0 | 0 | `+0x4b8` |
| 3 | `afu-1009_231242-slot1` | 45 | 0 | 0 | 0 | `+0x4b8` |
| 4 | `afu-1009_231602-slot1` | 38 | 0 | 0 | 0 | `+0x4b8` |
| 5 | `afu-1009_231936-slot1` | 40 | 2 | 0 | 0 | `+0x4b8` |
| **6** | **`afu-1009_232326-slot1`** | **41** | **3** | **3** | **1** | （跑完，随后才崩） |

⇒ **`won` 0,0,0,0,2,3**；**5/6 死在 W1 的回收 miss（`+0x4b8`）**。开火值全在 31–45，**没有任何可分辨的差异** ——
这就是"回收命中率"这枚硬币，`1/6`。

---

## 3. 原地（非破坏性）三项验证 —— "app 自载"闭环

1. **root 文件通道活着、以 root 应答**（app 的 `RootChannel.exec` 用的就是它）：
   ```
   $ sh /data/local/tmp/.glprobe.sh id
   __RC=0
   uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0
   ```
2. **app 新 handoff 的"命令"经该通道可用**：把 `sh /data/local/tmp/.wingrab.sh`（= `ExploitService.runHandoffViaChannel()`
   生成的同形命令：`magisk --daemon` + 轮询 `-V`）经通道跑了一次 ⇒ `magisk-shim.log` mtime 更新、`magiskd` 在、`su` 通。
   ⚠️ 我自己的 win-grab 探针只等 2 s（对 `id` 够、对 shim 不够）；**app 侧 `RootChannel.exec(...,20_000)` 是 20 s，够**。
3. **app 自己看见了这个 live root**：
   ```
   root-probe: ROOTED (rooted=true) -- live: uid=0(root) … context=u:r:kernel:s0
   ```
   ⇒ `RootChannel` / `RootProbe` 端到端可用；**新 handoff 走的就是同一条路**。

---

## 4. 顺带测到的一条：设备真实地面 vs 一发的自身负载

无 exploit、我只轻采样时，`cpu-kwork-ji/s` = **11–28**（均值 ~16，偶发 26/28）；
而第 6 发在 settle 里报的是 `best=29` + `[CAP -- never found a quiet moment]`。
⇒ **"CAP / best=29" 是那一发自己的负载（喷洒 + settle + adb）抬起来的，不是设备变忙。**
⇒ **加大 `MAXMS` 找不到更安静的窗**（地面就在 ~11–15）；"≥116 全灭 / ≤49 有胜"那条经验律仍成立，31–45 属安静侧。
（这条**否掉**了 round133 §7.5/§29 里"设备地面变高所以要加大 MAXMS"的下一步。）

---

## 5. 当前卡点与下一步

- **"app 纯自身载入会话级 Magisk"的机械部分已闭环**（通道 + 命令 + app 探测都验过），**唯一剩下的墙是"率"**（本轮 `1/6`）。
- **live root 已按"残留=接口"保留**（未 reboot、未清场）；Shizuku 服务端已重启（pid 11133），手动路由可用。
- **下一步只有一个方向**：提高单发命中率。它**必须开火**，而开火会毁掉当前这条 live root ⇒
  由 Steve 定：是"现在就把它换掉去打率"，还是"先留着这条 root 当交付物"。
- 若打率，最该测的是：**把 W1 的 miss 从"致命"变成"可重试"**（现在是 5/6 死在这一格）；
  已知唯一无 root 见证手段不存在 ⇒ 要么减少 W1 本身的 miss（回收机制，已穷尽旋钮），要么**让 W1 也走"同页复用/door 前不点火"**（需改 payload，得点头）。
