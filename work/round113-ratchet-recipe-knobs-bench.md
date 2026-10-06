# round113 — ratchet 落地：配方外置 + knob 可发现 + 基准 harness（并回答了 round112 的可证伪判据）

**时间**：2026-10-03 18:19–18:45
**性质**：施工。目标是让"进度只能前进"，而不是每隔几小时把同一块地再买一次。
**产物**：`work/recipe/`、`work/bench.sh`、`work/bench-results.csv`、gl177、重编并已装的 APK。

---

## 1. 做了什么（四条 ratchet，其中三条已落地并在真机验证）

### 1.1 配方外置 —— 单一真相源（已验证）
- 新增 **`work/recipe/dace-5.15.144.env`**：唯一存放处。每行 `KEY=VALUE  # [来源] 说明`，
  来源标记 `[wear]`（09-30 验证过）/ `[dev]`（有意偏离，必须写理由）/ `[today]` / `[payload]`（依赖默认，
  不重复设置）。**明确列出"依赖 payload 默认、不要补"的那一组**，防止有人再"补"上错误的值。
- **`work/recipe/sync.sh`** 把它生成到 `app/src/main/assets/ghostlock/recipe.env`（带 GENERATED 横幅）。
- app 侧 **`Jailbreak.recipe(ctx)`** 解析该资产；**`runnerEnv() = recipe + runnerEnvOverrides`**。
  原来那个硬编码 map 降级为 `RECIPE_FALLBACK`（仅在资产读不到时用）。
  ⇒ **app 从此只"搬运"配方，不具备"发明"值的能力** —— 重写 app 再也不会静默丢掉配方。
- **真机验证**：`recipe: 14 keys from ghostlock/recipe.env`（自检里直接可见）。

### 1.2 knob 可发现 —— 60/60（已验证）
- **`work/recipe/gen_knobs.py`** 从**源码**生成注册表 `work/recipe/knobs.tsv`
  （knob / 文件 / 行号 / 猜出的默认值 / 上下文）⇒ 注册表**不会随人手漂移**。
- payload 新增：
  - **`--env-dump`**：打印全部 60 个 knob 的**生效值**，并标出哪些仍是"payload 默认"；
    同时显示 `GHOSTLOCK_RECIPE` 是否生效。
  - **`GHOSTLOCK_RECIPE=<file>`**：启动时合并 `key=value` 默认值，**已设置的环境变量优先**
    （"文件给默认，调用方做决定"）。`main()` 在分派前调用，所以 `--env-dump` 与 exploit 看到同一份。
  - `--help` 补上 `--env-dump` 与 `GHOSTLOCK_RECIPE`。
- **真机四连测**：① `--help` 两者都在；② 无配方时 `0/60 knobs set`（整个调参面**可见**了）；
  ③ 带配方 `merged 14 default(s)`，`W2_SECOND=realcred / LEAKS=6 / MAX_ATTEMPTS=3 / CHILD_EXIT_SECS=45`；
  ④ 显式 `GHOSTLOCK_LEAKS=4` 压过配方的 6（merged 13）⇒ **caller-wins 语义正确**。
- 量化：**可发现的 knob 从 2/60 变成 60/60**（此前 96.7% 是部落知识）。

### 1.3 基准 harness（`work/bench.sh`）
```
work/bench.sh run [recipe] [binary]   # 一次完整点火 + 评分 + 追加一行 CSV（需 CONFIRM=yes）
work/bench.sh score <logdir>          # 给已有运行打分
work/bench.sh score-all               # 回填所有历史运行目录
work/bench.sh verify                  # 收尾安全检查（铁律）
work/bench.sh csv                     # 结果表
```
- **把两条铁律写成代码**：`run` 必须 `CONFIRM=yes` 才点火；每次结束**强制** `verify`
  （`enforce=1` + `checkreqprot=0` + `system_server` 存活 + 标签探测），不安全则返回 3。
- **自带三个"这次实验是否有效"的守卫**（都是本轮踩出来的真坑）：
  ① 不许全局 export `MSYS_NO_PATHCONV`（它会让 gradlew 报 `ClassNotFoundException: GradleWrapperMain`）；
  ② `adb install` 必须用**相对路径**（禁用路径转换后绝对 `/e/...` 到不了 Windows adb）；
  ③ **点火前必须证明"配方真的到了设备上"**（要求日志里出现 `keys from ghostlock/recipe.env`）——
  这条守卫的由来见 §2.2，它已经救回一次"整轮点火其实在测旧 APK"。
- 评分维度（每轮一行，机器可读）：`w1_landed / doors_open / w3_bypassed / panic / last_stage_ms /
  crash_site / safe / logdir`。

---

## 2. round112 的可证伪判据 —— 有答案了，而且比预期更精确

> 判据：若根因是"配方丢失"，把 09-30 配方逐条搬回来应**立刻复现 09-30 的深度**。

### 2.1 结果：**部分成立**，主导阻塞是另一条
配方对齐后点火（`bench-2026-10-03_183959`，配方 sha `0101d67808ba`，runner gl177 `4d46a06abbf7`）：

```
[+] [settle] firing: memfree-kB/s=0 after 30000ms
[*] W1: SELinux attempt 1/3  -> mcast route won                  ← W1 落地
[*] owner pool: 6 tasks      -> W2: cred attempt 1/3
[*] === W2: cred === target=0xffffff8042770798 mode=2 leaf=0
[*] [T+12923ms] heap spray start ... [spray] futex collisions found +2734ms
   -> panic: pc : rt_mutex_adjust_prio_chain+0x4b8, 地址 0000007ff9c02fbf（用户态）
```

- **`W2_SECOND=realcred` 确实被恢复**（自检可见），**W1 照常 100% 落地**；
- 但这次崩在 **W2-cred 的 spray 内**（而不是像 run13 那样死在 "cred pair never closed"）。
- ⇒ **"配方丢失"解释了 run13 的 `_exit(3)` 与深度丢失（半个根因），但主导阻塞仍是 round111 §F：
  spray 页池里有一页不是我们的 ⇒ 偶发的 walk 读垃圾。而它是概率性的**（same recipe:
  run12/bench-182915 拿到 `doors_open`，bench-183959 没拿到）。

### 2.2 顺带抓到一次"实验无效"——所以加了 §1.3 的守卫③
18:29 那次点火的 install 因路径问题**静默失败**，于是整轮点火其实是在测**上一版 APK（没有配方资产）**。
如果没有守卫③，这行数据会被当成"配方对齐后的结果"，并据此做出错误结论。
**这正是 round112 说的那个模式在更小尺度上的重演 —— 所以把它变成了断言，而不是纪律。**

---

## 3. 现在能回答"我们在不在前进"了

`work/bench.sh csv`（10 次真实点火，含 harness 之前的）：

| 维度 | 结果 | 说明 |
|---|---|---|
| **W1 落地（permissive）** | **10/10 = 100%** | 稳定 |
| **子进程拿到 root（`doors open`）** | **4/10 = 40%** | run6 / run9 / run12 / bench-182915 |
| **W3 走完（seccomp 清掉）** | **0/10** | 从未成功 |
| **内核 panic** | ≥6/10 | run6/8/9 的 pstore 未采集，`panic` 列对它们是未知而非 0 |
| 崩点 | 12–131 s | 全部落在 `rt_mutex_adjust_prio_chain`，两种偏移 |

**读法**：`doors_open` 的 40% 与"它是否 panic"**不相关**（run6/9/12 拿到了 doors_open 但结局不同）⇒
印证了"概率性"；而 W3 = 0/10 ⇒ **W3 是真正未被攻克的那一跳**（round107 已论证它不可绕开）。

---

## 4. 还没做 / 下一步

1. **§F 的修法（当前第一优先）**：让 spray 页池里**每一页**的 `LOCK_OFF+0x08/0x10`、
   `LOCK2_OFF+0x08/0x10` 都是 0（`rb_leftmost==0` ⇒ 意外 walk 走 `cbz` 安全跳走），
   只有目标页写完整布局。**可行性线索**：spray 用 `sendmsg` 把用户缓冲区拷进 skb frag 页
   ⇒ **页内容是我们能控制的**，所以只要改那个缓冲区即可（待确认 `SKB_SEND_SIZE` 的填充逻辑）。
2. 把配方里的 `MAX_ATTEMPTS=3` 与 `CHILD_EXIT_SECS=45` 这两个"09-30 的值 vs 今天的值"的差异，
   各跑一次单变量确认（现在有 harness，成本可量化）。
3. `TASK_SECCOMP_OFF = 0x860` 的独立验证（round111 §7.6）。
4. 只有在 (1)(2)(3) 之后，才谈"n 轮采样拿 95%"与"无 adb 的幽灵进程闸门"。

**注**：`--dry-run` / `--gidprobe` / `--sigsysexec` / `--env-dump` 四项都在 gl177 上回归通过；
`memory/MEMORY.md` 已按"只追加、不重写"更新（本条规则写在文件开头）。
