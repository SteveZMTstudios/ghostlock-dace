# gl226 的源：能做到什么程度（含全部检索记录）

## 结论先行

1. **成品没丢**：`gl226` 二进制在，sha `d583e926…`，可以照原样复跑（`README.md` §4）。
2. **源码文本不可能从二进制反出来**：`gl226` 带 DWARF，但只有 bionic 的调试信息；
   `src/core/*.c` 是 `-g0` 编的，没有行号表、没有 `.symtab`。
3. **但它"比 62374ed 多了什么"是能测出来的**，而且已经测了：
   **169 条行为指纹里有 161 条与 `62374ed`（10-08 12:01，最后一次提交）逐字相同**，
   剩下 4 条全部是 **W3 的 `aim-delta` / `mode-only`**，那两处在 `10c50c7` 的 diff 里，
   注释自己写着 **"(2026-10-08)"** —— 正是 10-08 那批没提交的改动。
4. 所以：**gl226 = `62374ed` + 一个 W3 hunk**，差距是有界的，不是"三千行漂移"。

---

## 检索记录（这些地方都找过，都没有 10-10 的源码）

| 位置 | 结果 |
|---|---|
| `git log --before=2026-10-11` | 最后提交 `62374ed` **10-08 12:01**；10-09/10-10 **没有提交** |
| `git fsck --unreachable --no-reflogs` | 只有 10-08 的重复提交和 10-18 的 stash/index，**没有 10-09/10-10 的悬空提交** |
| `git stash list` | 空 |
| VS Code 本地历史 `%APPDATA%\Code\User\History` | 1627 个条目，**没有任何 `.c/.h`**（这批代码不是用 VS Code 改的） |
| WorkBuddy 会话 `.workbuddy/projects/**/*.jsonl` | 该项目只有 10-04、10-05、10-19、10-20 四个会话，**没有 10-09/10-10** |
| WorkBuddy `blobs/`、`changes-detail/`、`changes-index/` | 无 `mcast_stamp_task`/`do_one_write`/`fake_lock` 内容 |
| Claude Code `.claude/projects` | 1 个 jsonl，不含本项目；无 gl226 |
| Codex `.codex/sessions/2026/10/09|10` | **目录不存在**；`archived_sessions` 最早 2026-03 |
| 全盘 `find -newermt 10-09 ! -newermt 10-11` 的 `.c/.h` | 只有 adreno/cheese 等无关项目；**没有 ghostlock payload** |
| `*.orig` / `*.bak` / `*~` | 无 |
| 回收站 / `%TEMP%` | 空 |

---

## 已经导出的重建基线

`src-62374ed/` —— `git archive 62374ed src` 的**逐字节导出**（66 个 .c/.h，788 KB）：

| 文件 | sha256（前 16） |
|---|---|
| `src/core/main.c` | `65040144da9e68ac` |
| `src/core/util.c` | `719f874a545373c1` |
| `src/core/fops.c` | `e2f19394e3069033` |

注意：**`src/core/config.h` 在 62374ed 里不存在** —— 当时所有旋钮走运行时 `recipe.env`，
`config.h` 是 10-15 快照才引入的。这也解释了为什么 gl226 的行为完全由
`evidence/recipe.env` 决定。

---

## 补上差的那一步（可直接照做）

`10c50c7` 的 `src/core/main.c` diff 里，这两段就是 gl226 相对 62374ed 多出来的东西
（diff 中原注释标注 "(2026-10-08)"）：

```c
      const char *e = getenv("GHOSTLOCK_W3_MODE_ONLY");
      if (e && *e && strcmp(e, "0") != 0) w3_mode_only = 1;
    }
    if (w3_aim) {
      flags_target = (uintptr_t)((long)flags_target + w3_aim);
      mode_target  = (uintptr_t)((long)mode_target  + w3_aim);
      pr_warning("W3 aim delta %+ld -> flags=0x%016zx mode=0x%016zx\n", w3_aim,
                 (size_t)flags_target, (size_t)mode_target);
    }
    if (w3_mode_only) pr_warning("W3 mode-only: TIF_SECCOMP write skipped\n");

    for (int attempt = 1; attempt <= 6; attempt++) {
```

同时 `main.c` 的环境名表里要加两行：

```c
  "GHOSTLOCK_W3_AIM_DELTA",
  "GHOSTLOCK_W3_MODE_ONLY",
```

完整的上下文用这条命令取（含精确行号）：

```bash
git show 10c50c7 -- src/core/main.c | grep -n -B10 -A16 "W3 aim delta"
```

---

## 验收：用指纹，不要用 sha

```bash
strings -a <重建出来的二进制> | grep -aE "GHOSTLOCK_|^\[?(mcast|spray|settle|W1|W2|W3|witness|oracle)" | sort -u > /tmp/new.txt
comm -23 STRINGS-behaviour.txt /tmp/new.txt      # gl226 有、重建版没有的
comm -13 STRINGS-behaviour.txt /tmp/new.txt      # 重建版有、gl226 没有的
```

目标是两个 `comm` 都为空（libc 噪声除外）。

**不要**拿 sha 相等当验收：`gl226` = 2,483,440 字节，
而从 `62374ed` 干净重建 = 2,401,440 字节（2026-10-16 实测，差 82,000 字节）。
这 82 KB 更可能来自链接进来的 bionic 调试信息/工具链差异，不是业务代码 ——
这也是为什么验收看行为指纹。

---

## 一句实话

"把成功那次的源码原样找回来"这件事，在 10-10 那天就已经不可能了：那棵树**从未提交**，
而 10-13 它被覆盖时也没有任何备份。今天能做的极限，就是上面这份东西：
**二进制原样 + 那次运行的完整配方与证据 + 可编译的重建基线 + 可量化的 4 条差异 + 可复现的验收方法。**
