# round130 — 脱机复盘：app 域 BFU 自举的卡点全图与最佳路径

> 设备已断开。本文只看**本地源码 + 归档 + 上游 `YuKongA/ghostlock-app`（已克隆到 `work/upstream/repo`）**，
> 不引用任何设备读数。所有结论都给出可核对的出处。

---

## 0. 三句话结论

1. **app 域这条路只剩一道墙**：孩子的凭据不干净（`gid` + `saved-uid` 被同一处连带写污染），
   而修它需要的 `setresgid`/`setgroups` **被 app 域 seccomp 拦死** ⇒ `/system/bin/sh` 起不来 ⇒
   `gl_run()` 变空操作 ⇒ **hook / restore agent / `su` shim 全部失效**（一个根因，五种症状）。
2. **这道墙是"移植时新增的偏离"**：上游**从不写 `real_cred`、从不做用户态凭据 normalise，
   只检查 `getuid()==0`**；我们额外加了"闭合 cred 配对 + 把凭据 normalise 到 uid=gid=0"，
   于是把自己逼进了被 seccomp 拦死的那两条 syscall。
3. **最佳路径有两条，都有上游背书**：
   **P1（配置级、免重编）** 用**上游的次序**（`W2_SECOND=realcred` + `FRESH=0`）让 `W2b` 的修复落在**最后一次**连带写之后；
   **P2（payload 级、最小改动）** 把 `W2b` 挪到 FRESH 第二发之后 —— 一行级别的顺序调整，且能一次解掉 gid+saved-uid 两个污染。

---

## 1. 目标与交付口径（recap，未变）

- 在 **锁定 BL** 的 TicWatch Pro 5（`dace`，5.15.144 / A13）上让 CVE-2026-43499 端到端拿到**会话级 root**。
- **交付路径 = AFU + shell(uid 2000)**；`Shizuku AND AFU`；BFU 只能由外部 adb 造出 ⇒ 自举的 app 永远面对 AFU。
- 硬约束：BL 保持锁定、不写 `persist`、设备必须可用。
- 另有一条**用户明确要求探索的分支**：**BFU + app 域完全自举**（不依赖 PC）。本轮全部工作在这条分支上。

---

## 2. 已确证的事实（带出处）

| # | 事实 | 出处 |
|---|---|---|
| 1 | 上游设计就是 `W1: SELinux permissive → W2: cred = init_cred → W3: seccomp bypass` | `upstream/repo/src/core/main.cpp:4` |
| 2 | **上游 W3 的用途 = 给 app 流清掉孩子的 seccomp 过滤**；shell 流无过滤 ⇒ 跳过 | `upstream .../attack/ops.hpp:47-51`、`.../backend/cve_2026_43499_backend.cpp:242-260` |
| 3 | 上游 W3 = 两笔：`thread_info.flags`(task+0) + `seccomp.mode`；**`fork()` 在 mode!=0 时会重新装上 TIF_SECCOMP ⇒ mode 必须清零** | 同上 |
| 4 | **上游 backend 从不写 `real_cred`**（全树仅出现在 offsets/profile/tests） | `grep -n real_cred upstream/.../backend/*.cpp` 无命中 |
| 5 | **上游全树没有 `setresgid/setresuid/setgid/setgroups` 的任何调用** | `grep -rniE` 全树无命中 |
| 6 | 上游孩子只查 `getuid() != 0`，然后直接 `execl("/system/bin/sh", "sh", <root script>)` | `upstream/.../session/victim_process.cpp:115,152` |
| 7 | 上游注释确认：`w2 stores [init_cred] with no get_cred` ⇒ **rooted 子进程绝不能退出**（否则 `kfree` 掉静态 init_cred） | `upstream/.../victim_process.cpp:15-16` |
| 8 | 我们这份的写原语是**条件写**：shape A 下 `if (*(target+8)==node) *(...)=value; else *(target)=value;` | `work/tools/ghostlock-app/src/core/fops.c:583-602` |
| 9 | **W2 的连带写**：relink 经 `parent=init_cred`，把 `target` 落到 `init_cred+8` ⇒ 一次污染 `{gid, suid}` 8 字节 | `main.c:5556-5571`（自证） |
| 10 | `init_cred` 逐字节 dump：`+0x08`=uid\|gid（**=0**）、`+0x78`=`cred->security`、`+0x30..40`=全套 caps | `core/init_cred.h` 全文 |
| 11 | `W2b: repair init_cred+8` 是**8 字节零写** ⇒ 正好同时修 gid 与 suid | `main.c:5572-5603` |
| 12 | **`W2b` 在代码里跑在 FRESH 第二发之前** ⇒ FRESH 第二发的连带写**再污染一次且无人修** | `main.c:5572`(W2b) vs `main.c:5626+`(fresh) |
| 13 | `gl_run()` = `fork` + `execl("/system/bin/sh","sh","-c",cmd)` + `waitpid` ⇒ 是**同步**的 | `main.c:2235-2245` |
| 14 | 载荷的 **TAKEOVER SEAM**：以 root `gl_run()` 第一个可读的 `/data/local/tmp/glroot.hook.sh` → `/data/adb/…` → `$HOME/glroot.hook.sh` | `main.c:3166-3188` |
| 15 | `hooks[]` 是**顺序**查找 ⇒ `hooks[0]` 可读时**永不试** `hooks[2]` | `main.c:3178-3188` |
| 16 | `gl_purge_artifacts()` 只删**固定白名单**（`/su`、`/glroot.info`、`/glroot.sock`、`/gl`、`/.glreq|.glout|.glstate|.gllive|.glpid`） | `main.c:2582-2586` |
| 17 | 孩子的 creds 病灶是**一处**：`init_cred+0x08..0x0F` 被连带写覆盖 ⇒ `gid`=target 低半、`suid`=`0xFFFFFF80`（与残留进程 `Uid: 0 0 4294967168 0` 逐位吻合） | 事实 9 + 10 + `bfu-shot-1009_…` 残留读数 |
| 18 | `checkreqprot=1` 是 **W1 store 的固有副作用**（value=`base+0x100` 的第 2 字节），**不是 W1 没落地**；上游靠 root 侧 `echo 0 > checkreqprot` 清掉 | `util.c:1555-1575`、`main.c:1559`、`main.c:3946` |
| 19 | shell 域名 `Seccomp: 0` ⇒ `setresgid` 可用 ⇒ 凭据 normalise 成功 ⇒ `sh` 正常 ⇒ 通道起；**同一份二进制** | 认证成功样本 `afu-1008_144817-slot1` |

---

## 3. 一个根因、五种症状

```
孩子的 cred 被替换为 init_cred
      │  连带写把 target 落到 init_cred+0x08  ⇒  gid=垃圾, suid=0xFFFFFF80
      ▼
载荷要求 uid==0 && gid==0，于是调 setresgid/setgroups
      │  ✗ app 域 seccomp 过滤器拦截（setresuid 允许，setresgid/setgroups 被拦）
      ▼
凭据始终不干净
      ├─→ "payload could not normalise creds: uid=0 gid=0x…"
      ├─→ /system/bin/sh 起不来（"mapped and then died"）
      │        ├─→ gl_run() 空操作 ⇒ **TAKEOVER SEAM 的 hook 不执行**
      │        ├─→ .ghostlock_root.sh 不执行 ⇒ **restore agent 超时**（checkreqprot 留着）
      │        └─→ 通道的 `su` shim 背后没有可用 shell ⇒ **"NO root channel reachable"**
      └─→ beacon 报 "NOT rooted"（beacon 是线程，另有假阴性成分）
```

**⇒ 这也解释了为什么 AFU/shell 路能通、app 域不能**：同一份二进制、同一份配方，
唯一差别是**域的 seccomp 状态**（上游 `ops.hpp` 的注释把这件事说得很清楚）。

---

## 4. 与上游的逐项对照（我们的偏离）

| 项 | 上游 | 我们这份 | 后果 |
|---|---|---|---|
| W2 写几个字段 | **只 `cred`** | `cred` **+ `real_cred`**（"闭合配对"） | 多一路写；但配对不闭合时孩子会 `_exit(3)` |
| 凭据 normalise | **没有**（只查 `getuid()`） | `uid==0 && gid==0` + `setresgroups/setresgid/setresuid` + 三个 fallback | **把自己逼进被 seccomp 拦死的 syscall** |
| 第二发 | `stash_prebuilt_page()/activate_prebuilt_page()`（**同页复用**） | 同页复用（`FRESH=0`，交付配置）**或**独立 stage 新页（`FRESH=1`） | **`FRESH=1` 是移植新增**，它把修复顺序搞反了 |
| 修 init_cred 的连带写 | 预建修复页，凭据落地即激活 | `W2b` 零写 `init_cred+8`（**跑在 FRESH 之前**） | FRESH 路径下修复失效 |
| W3 | 两笔：flags + `seccomp.mode`；**明确为 app 流准备** | 同两笔 | 一致 ✓（但我们的 par 未能落地） |
| 孩子的 seccomp | 由 W3 清掉 | 由 W3 清掉 | 一致 ✓ |
| pselect 的 `[target] vs [target+8]` | **用 comm 探针判别** | 我们也有 comm 探针（`leaf_to_target8`） | 上游提示这正是关键 |

---

## 5. 卡点排序 + 最佳路径

### 卡点 A（最高优先）：`W2b` 的修复被 FRESH 第二发重新污染
- **判据**：只要让 `W2b` 成为**最后一次**触碰 `init_cred+8` 的写，孩子的 `uid/gid/suid` 就都干净 ⇒
  normalise 段**自己跳过**（源码是 `if (getuid()!=0 || getgid()!=0)`）⇒ 不需要任何被拦的 syscall。
- **P1（免重编，先做）**：回到**上游次序** —— `W2_SECOND=realcred; W2_SECOND_FRESH=0`。
  同页第二发在 `do_one_write` 内部触发（**在 `W2b` 之前**）⇒ `W2b` 成为最后一次修复。
  代价：同页复用路径的可靠性是已知弱点（`main.c:5610-5625` 记录了 E99/`calls=0`），这可能就是"率"的来源。
- **P2（payload 级，一行级）**：把 `W2b` 的 `retry_write_stage` 挪到 FRESH 块**之后**（或 FRESH 之后再补一次 repair）。
  这会**改 payload 哈希**（`d252add5`），须你点头。
- **P3（payload 级，另一条）**：干脆**删掉凭据 normalise 的要求**，对齐上游（只要求 `getuid()==0`）。
  上游 1691 star 的实机验证说明：**垃圾 gid 对 `execl("/system/bin/sh")` 是良性的**。
  ⚠️ 这条与我们自己 2026-09-30 的一条注记冲突（那条把 sh 之死归因于凭据，修法是 setresuid/setresgid）
  —— 需要一次**判别实验**才能定谁对：见下。

### 卡点 B：W3 不落地（`leader uid=0 seccomp=2: W3 is NOT in effect`）
- 上游确认 W3 **是 app 流的必需项**；关键点是**必须把 `seccomp.mode` 清零**（`fork()` 会凭它重挂 TIF_SECCOMP）。
- **可执行的线索**：上游注释明说 —— pselect 回退路径有 `[target]` 与 `[target+8]` 的歧义，
  **要靠 comm 探针判别**。我们已经有这个探针（`leaf_to_target8` / `comm[0..7]`）⇒ **应当用它决定瞄准点**。
- 仪器已具备：`GHOSTLOCK_W3_MODE_ONLY` / `GHOSTLOCK_W3_AIM_DELTA` / `GHOSTLOCK_FAKE_SECCOMP=1`（失败不 panic，可廉价迭代）。

### 卡点 C：率（deep run 约 1/3，pair 闭合约 1/9）
- 与 A/B 耦合：**一旦孩子的凭据干净**，W1/W2 的成功率就是纯回收问题（旧账：`trim` 不是杠杆、`FLUSH/PRESTEAL` 已定）。

---

## 6. 下一步（脱机即可做的 + 回线后第一步）

**脱机可做（不碰设备）**
1. 在 payload 里加一个**判别开关**（或直接用现有旋钮）让 normalise 段**可选**，
   以便一次实验回答"垃圾 gid 到底杀不杀 `sh`"（上游说不杀，我们的旧注记说杀）。
   —— 这需要重编，属于跨范围，先请你点头。
2. 读 `work/upstream/repo/docs/` 里与 `pselect`/`leaf_to_target8`/`seccomp` 相关的设计文档，把上游的瞄准点判别逻辑抄准。

**回线后第一步（零重编、结论可证伪）**
- 打一发 **P1**（`W2_SECOND=realcred; W2_SECOND_FRESH=0; MCAST_TRIPLE_OFF=0x18`），
  跑前把 **v3 探针 hook 放回 `hooks[0]` 与 `hooks[2]` 两处**（`sleep 20` 判据仍在）。
- **判据（三选一即可判）**：① `waiting→fds ready` 间隔 ≈26s（hook 真执行）；② 出现 marker；
  ③ `payload creds normalised to uid=0 gid=0`（凭据本来就干净）。
  若三条全否 ⇒ P1 不成立，转 P2。

---

## 7. 复盘：我这一轮犯过的判据错误（保留，别再犯）

1. **把「载荷自己从 route flag 推的结论」当证据转述**（"the cred store DID land (routed=1)"）。
   ⇒ 纪律：`route won` ≠ store 落到 target；只认独立见证。
2. **拿 `owner pool: 6 tasks` 当"W1 落地"**，随后又据 `write LANDED=0` 宣布"W1 没落地"。
   ⇒ **两次都错**：`checkreqprot=1` 是 W1 store 的**固有副作用**（事实 18），
   `write LANDED` 之所以没出现只是因为 `[ckpt]` 在 enforcing 下读不到那个文件。
   **权威判据是**（a）`enforce` 字节由 root 侧读回为 0 +（b）孩子的 `getuid()==0`。
3. **把观测落点选在 `/data/local/tmp`**（app 域写不进去）⇒ 4 发深链被读成"hook 没跑"。
   ⇒ 纪律：**app 域产出的证据必须落在 app 自己能写的目录。**
4. **忘了 `hooks[]` 是顺序查找**，"两处都放"那次实验其实只测了 `hooks[0]`。
   ⇒ 纪律：**实验前先把被测机制的查找顺序读一遍**。
5. **错误地断言 seam「未验证」又反转成「成立」**。
   ⇒ 最终严格表述：`.gl_pwned`（`root:root`，内容=我那条路径，两次）证明**被调用**；
   **`sleep 20` 无停顿 + marker 缺失证明 `gl_run` 没真正跑起来**。两者必须分开说。
