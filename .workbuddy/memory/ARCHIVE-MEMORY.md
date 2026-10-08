# ARCHIVE-MEMORY —— 历史记录（从 MEMORY.md 搬出，内容未删）

## ★★★ 里程碑：锁定 BL 下已取到 root（2026-10-07 03:53）—— **⚠️ 该发是 BFU 工况**
> 事后用 `state` 行核实：`memfree=223952 kB` = BFU。**交付工况（AFU）从未成功过**，
> 见下面「AFU 实测」。这条里程碑**不能当成交付证据**。
- 配置 = `GHOSTLOCK_PRESTEAL=2` + `GHOSTLOCK_W2_SECOND_FRESH=1` + `PAIRS=48` + `PRESTEAL_PAIRS=40`
  + `W2_SECOND=`空 + `KEEP_PERMISSIVE=1` + `MAX_ATTEMPTS=5`；payload **sha `d42fa491`（2,397,880 B）= `/data/local/tmp/gl218`**。
- 四重独立见证：①`gl.out` 首行 boot_id 与本发一致 ②`real_cred store verified: child real_cred uid 2000 -> 0`
  ③`W2 witness: beacon lead_uid=0` ④`[GLROOT] shell up`+`uid=0(root)`，且 **`/data/local/tmp/su -c id`
  以 uid 2000 发起得 `uid=0 context=u:r:magisk:s0`**。`waited 10900ms` ⇒ 11 s 闭合。
- 文档 `work/MILESTONE-2026-10-07-root.md`；证据 `work/MILESTONE-2026-10-07-root/` + `work/sweep-2026-10-07_034245/`。
- 残余崩点 `+0x1b0`/`+0x4b8` 未除 ⇒ **单发复现率约 1/5–1/3**（靠 `MAX_ATTEMPTS=5` 重试；sweep 命中自动停）。

## 会话级 Magisk root（2026-10-05 21:47，Enforcing 下存活）
`work/glstage.sh` + `work/tools/magisk_from_app.sh` + `work/magisk-up.sh`；里程碑 `work/MILESTONE-2026-10-05-session-magisk-enforcing.md`。
**唯一可用窗口 = `restore_selinux_through_root()` 里的 `su -c "…"`**（enforce 仍 0）。验收：`su -c id` 从 uid 2000 → `uid=0 context=u:r:magisk:s0`；蓝牙 `crashed 0`。

## ★★★★★ 最后一公里 = `real_cred` 从未被写
- 修好前：`cred pair never closed (cred=4294967168 real=2000)`（`0xFFFFFF80` 是 `main.c:4054-4066` 的"cred 换成功"签名 ⇒ cred 落地、`real_cred`(+0x790) 未写）；子进程硬失败（`main.c:2969-2971` `_exit(3)`）。
- **正解 = `GHOSTLOCK_W2_SECOND_FRESH=1`**（独立新页 + 重试）。⚠️ **不要**用 `W2_SECOND=realcred`（同页第二枪，`main.c:5375-5389` 记为本机确定性失效 6/6）。`W2_SECOND` 保持**空**。`PAIR_WAIT`(4570，默认 450=45 s)。
- **Plan B（若 cred 门再关）**：HackTricks 终点 = 伪造 `work_struct`/`subprocess_info` 让已有 worker 执行 `call_usermodehelper_exec_work`，helper 继承内核/init 凭据、**不改 cred 对象**。
- 对照 `JoinChang/ghostlock-oneplus`：只写 2 次（`enforcing=0`+`task->cred`），**不写 real_cred**（它走 `ksud late-load`）。**我们走 self-commit，必须两个都写。**
- `proc_status_of()` **成功返回 1（不是 0）** —— 调用方别写反。
