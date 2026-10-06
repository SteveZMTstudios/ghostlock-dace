# 2026-10-02 事故说明 + 突破 + 现状（供 Steve 评估）

## 一、我造成的两次事故（不辩解）

### 事故 1：无人看管的后台批量点火（20:1x）
* **做法错在哪**：我把 `sweep_bfu.sh`（3 配置 × 1 样本）放到后台就结束回合。
  每个"样本"都是**真点火**，而今天每次点火都 panic ⇒ 设备自动重启 ⇒
  从外部看就是"设备一直在重启"。
* **当时的错误认知**：我把"后台跑"当成"提高效率"，忘了它等于**无人看管的破坏性操作**。
* **已修**：脚本默认拒绝运行（`sweep_bfu.sh` 需 `GL_I_AM_WATCHING=1`；
  `sample_bfu.sh` 默认只允许 1 个样本），并写入最高优先级铁律：
  会点火的运行**绝不允许 unattended**；一次一个、用户在场、逐次确认。

### 事故 2：拿到 root 后没先恢复 SELinux（21:5x）
* **做法错在哪**：链路**首次完整跑通**（`su -c id` 返回 `uid=0(root)`），
  此时 `enforce=0`。我却**先去抓 pagetypeinfo 做诊断**，没有立刻恢复 SELinux。
  几十秒后审计洪水把 system_server 打死、随后 **zygote 也死**（`pidof zygote` 空）
  ⇒ UI 消失、`dumpsys` 无输出、`adb reboot` 假成功、
  `setprop ctl.start zygote` 被 init 拒绝（"See dmesg for error reason."）
  ⇒ **只能长按电源键硬重启**。
* **你的批评（成立）**："你居然没有把 SELinux 拉起规则写进二进制。"
  恢复逻辑只存在于 **root script** 里；那一轮 root script 没走完（`magiskd=0`），
  恢复被整段跳过。**规则写在文档里、没落在代码里 = 不成立。**
* **已修（gl149，已构建、dry-run 通过）**：新增 `restore_selinux_through_root()`，
  在 **W2 成功（`got_root`）后立即调用**，由工具自己通过 root 壳执行：
  `checkreqprot=0` + `enforce=1` + `policy → load`（修 policycap），
  然后**自己轮询核验**（10s），并打印
  `SELinux restored through root (…)` 或 `… FAILED -- REBOOT NOW`。
  ⇒ 恢复不再依赖 root script；诊断与 magisk handoff 一律排在恢复之后。

## 二、本次会话的正面结果（这也是事实）

**链路首次完整跑通**（BFU，"surplus 1024 + gl148" 配方）：
```
[*] W1 … mcast route won seq=1                     ← W1 walk 存活
[*] W2: cred === target=…8798 mode=2
[-] second write target=…8790 mode=2               ← real_cred 第二发
[*] mcast route won seq=1 / second write routed=1   ← 第二发存活并落地
[+] child is root!
[GLROOT] payload: doors open / shell up             ← payload 与 root 壳起来
$ ./su -c id → uid=0(root) gid=0(root) context=kernel
```

**两个关键修复**（今天之前一直是 0% 存活）：
1. **fire 前给 `mm_struct` 缓存造余量**（fork 1024 → 集中 kill → 确认 `slack>0`）：
   目标 16 KB 块 = `mm_struct` slab（16×1KB）。缓存满时该页永不归还，任何 reclaim 流
   都拿不到 ⇒ 必 miss 必 panic。造出余量后 W1/W2 的 walk 全部存活。
2. **gl148：payload 先等 `cred`/`real_cred` 两半都写好再动凭据**
   （`getuid()` vs `getresuid()` 的 ruid 一致才算闭合），避免 `commit_creds` 的
   `BUG_ON`（`kernel/cred.c:459`）。

## 三、设备现状（已核验）

```
bootid=8ba13a24  uptime=219s  enforce=1  checkreqprot=0
system_server=1480  zygote=844  运行中的 exploit 进程=0  State=RUNNING_LOCKED(BFU)
```
设备健康、干净、无遗留任务；`gl146/147/148/149` 在 `/data/local/tmp`。

## 四、待你决定（我不再自行点火）

* **验证 gl149 的恢复**：跑一次单发（可能崩一次），确认日志出现
  `SELinux restored through root (enforce=1 checkreqprot=0)`，且**不再需要硬重启**。
* **之后再谈**：把"造余量"做成工具内建步骤（现在还是外部脚本），
  以便 app 自举时能自动完成同样的前置条件。
