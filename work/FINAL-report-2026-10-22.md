# 2026-10-22 收尾报告（无人值守，app 域未达成）

## 结论

**app 域未抽出成功一发。** 共 10 发（rn7 / rn8 / a2 / a3 / a4 / a6 / a7 / a8 / a9 / a10）。

最深的一发是 **a7：走到 `W3: TIF_SECCOMP` 并拿到 HIT**（页确认是我们的），仍在 walk 上崩掉。
其余分布：a9 → W2 real_cred（attempt 1 即 HIT）、a3 → W2 cred attempt 4、
a4/a6/a8/a10 → 死在 `[settle]` 之后、W1 之前。

按 2026-10-22 的规矩（改逻辑先在 shizuku 验一发）已遵守：所有 app 侧改动都先在
shizuku 抽过一发（v1），再进 app 域。

## 本期实际完成（都已提交）

| commit | 内容 |
|---|---|
| `7d10e8d` | 删掉第二个二进制（`libglup64.so` 两个 ABI + `dace.bin` + `use_upstream` 全链），APK 只剩 `libghostlock64.so` |
| `b8e7c5e` | 补丁 `0004-force-main-core-3`（无条件 main=3），重编 payload —— app 域第一次过 W1 |
| `4ec1382` | shizuku 域两发实测：W1 落地、死在 W2（域不是区分变量） |
| `14879f9` | 复原 s1 配方（`gl234` + `GHOSTLOCK_CORE=3` + 静置 180s + AFU 闸门）→ **p1 胜：`u:r:magisk:s0`**；三局 1/3 |
| `40dbf67` | ① 提示音关掉；② 6 个设置开关不重组的修复（`PrefToggleChip`）；③ **`runner_env` 每次发射被清空的 bug** |
| `09f792d` | app 域崩点定案：`rt_mutex_adjust_prio_chain+0x1b0`，`waiter->lock == NULL` |
| `1999d5e` | （已被上一条更正） |

## 关键认知（都已进 MEMORY / 当日日志）

1. **shell 域没死**：p1 拿到 `su -c id -> u:r:magisk:s0`。今天是 1/3，历史基线 2/3；
   p=2/3 下三发只中一发的概率约 22%，属噪声，但两个失败签名记为未定案。
2. **回退根因不是二进制、不是补丁**，是**发射条件**：开机后静置 180s + AFU 闸门；
   以及一个隐藏 bug —— `runner_env` 在不带该 extra 的每次发射时被 `set(null)` 清空，
   使"干净重启"的每一发实际都跑 `main=0`。
3. **`main=3 consumer=0` 是正确的 CPU 配置**（s1 成功配置；机制是 PCP 局部性，不是大小核）。
4. **app 域与 shell 域是两个不同的问题**：
   - shell：能过 W1，死在 W2 回收竞争（`MISS(buddy)` / `MISS(slab)`）。
   - app：死在 walk 上 —— `rt_mutex_adjust_prio_chain+0x1b0`，`waiter->lock == NULL`
     （由 `Code:` 五字小端字节串在 vmlinux 中唯一命中 + objdump 复核确认）。
5. 该 `waiter->lock == NULL` 窗口在 10-21 已定性：`+0x0fc` 读到 fake_lock → `+0x1a0`
   重读为 0，其间 IRQs 关且持 `task->pi_lock` ⇒ 盖章线程本人被抢占/深调用改写
   ⇒ **`MCAST_RESTAMP` 修不了**。

## 为什么在此停下

剩下的唯一阻塞是上述抢占窗口。要绕开它必须改 payload 的机制设计
（例如换一个不受该窗口影响的 stamp 载体，或让 walk 不依赖 `waiter->lock` 的稳定性），
这是设计决策，不应由我在无人值守下猜着改再连发。按纪律："不要用 N 发统计出率代替找根因"。

## 已知最好配置（可复现）

- 二进制：`work/gl234`（= 2026-10-20 11:01，2486632 字节，s1 的 build）
- 环境：`runner_env='GHOSTLOCK_CORE=3;GHOSTLOCK_TASK_LEAK=1'`（**现在能跨重启保持**）
- 提示音：`cues=false`
- 发射：干净重启 → 静置 ≥180s（实测越久越好，17 分钟时最深）→ AFU 闸门
  （`dumpsys user | grep 'Unlock time'`）→ `am start .RunActivity --ez autorun true --es route app --ez dryrun false`
- 观测：分段前台 `adb logcat -d` 增量落盘（长前台脚本会被 SIGTERM 打断并污染日志）

## 设备与电脑

- 设备已关机（`adb shell reboot -p`）。
- 计算机已计划关机（2 分钟后），以便本报告落盘与投递。
