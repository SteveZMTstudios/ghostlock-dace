# Round 92 — 我的 PoC 和上游 ghostlock 差到哪里（逐条对照 + 蓝牙坏掉的归属）

时间：2026-10-02 23:4x
上游参照物：`work/upstream/repo/ghostlock-app-main/`（C++ 模块化实现，含 `src/core/support/util.cpp`、
`src/core/memory/payload_builder.{h,cpp}`、`src/core/attack/ops.cpp`）

## 0. 结论先说

**蓝牙坏掉的原因就是我们这份 PoC 改坏了上游的一行判据。**

上游（`memory/payload_builder.cpp:96-105`）：

```cpp
int32_t payload_write_layout_accepts_page(const WriteRequest *request, const PayloadWriteLayout *layout) {
    if (!payload_write_layout_matches_request(request, layout)) return 0;
    /* W1 stores its page-derived value across selinux_state fields. An even
     * byte 2 clears `initialized` and breaks every subsequent SID lookup. */
    if (request->mode == WriteMode::Zero && request->preserve_child &&
        ((layout->right >> 16) & 1) == 0)          // ← 看 bit0，不是看"是不是 0"
        return 0;
    return 1;
}
```

我们这份（改之前，util.c:2576-2587）：

```c
int strict_parity = 0;
...
int reject = strict_parity ? ((byte2 & 1) == 0) : (byte2 == 0);   // ← 默认走的是 byte2 == 0
```

也就是把 `((right >> 16) & 1) == 0` **改成了 `byte2 == 0`**，而且默认就关掉了奇数检查。
后果：`0x02 / 0x76 / 0xbc / 0x4e / 0x10` 这些**非零偶数**全部放行 → 内核读
`selinux_state.initialized` 的 bit0 = 0 → 判定"策略未初始化" → 该窗口内每个新 inode 无 security xattr
（on-disk 永久 `unlabeled`）→ 蓝牙 `bt_config.conf` 中招；同时 `getfilecon()` 全失败，
restorecon 静默空转，所以"修了也没修好"。

上游的处置是**只防不补**：它的整个 root 脚本里 **没有 `restorecon`**（全仓 grep 零命中），
因为只要不写偶数字节，就永远不需要补。我们改坏了不变量，于是又发明了 `restorecon` 去补
—— 这一步本身就证明了第一道防线已经破了。

## 1. 逐条偏离清单

| # | 位置 | 上游 | 我们这份 | 判定 |
|---|---|---|---|---|
| A | selinux_state 守卫判据 | `((right>>16)&1)==0 → 拒` | `byte2==0 → 拒`（默认不查奇偶） | **致命，就是它**：放行非零偶数 → 毁标签 |
| B | 守卫开关 | 按 **write request**（`mode==Zero && preserve_child`） | 按 `pselect_child_node && target==SELINUX_ENFORCING` | 形式偏离；`pselect_child_node` 会在 leaf 臂整体消失（我已在 gl154 改成只按 target，属有意的、更保守的偏离） |
| C | 修复 SELinux | `checkreqprot=0` → dump policy → **补 byte 23 的 Android netlink 位(30/31)** → `load_policy`（10 次重试 + 用 `/sys/fs/selinux/status` 的 policyload 计数验证） → late-load KernelSU（模块 init 自己 re-enforce） | 我 gl153/这次的恢复里写的是 `cat policy > /sys/fs/selinux/load` ——**没有 byte-23 修补、没有 load_policy、没有验证** | **偏离且方向不安全**：重载出来的策略静默缺 netlink 位；待改成复用脚本里那段 |
| D | 恢复的触发 | handoff/handoff_probe 轮询（module poll → ksu log → enforce poll 200×100ms） | 另加 `restore_agent()`（fork 独立进程 + su/sock 新鲜度 + 60s 兜底） | 上游没有；我们有理由（父进程会挂），保留但要知道这是我们的发明 |
| E | 提权后的收尾 | 由 KernelSU 模块的 `kernelsu_init` 负责 re-enforce | dace 没有 KernelSU 模块（32 位用户空间无 linker64），走 MagiskSU handoff，因此把 restore 放在脚本尾部 | 属于**端口必需**的偏离，不是漂移 |

## 2. 我今天的运行状态（供对照）

- 守卫按预期工作：第一次点火拒了 `f4`、`ca` 两个偶数页；第二次拒了 `66`；
  **第三次一次都没拒（`c1` 是奇数）却照样 miss** ⇒ 连续三次 miss **不是守卫造成的**，
  而是这台机上原本就很高的 reclaim 失败率（今天 fire3/fire6/fire7 也都是 panic）。
- 三次 miss 的启动自检 `memfree` 分别是 41532 / 54888 / 47248 kB，
  而今天唯一成功那次（fire8）是 **732348 kB**，`zone_free` 183087 vs 10383~13722 页。
  这是目前最像"miss 率暴增"解释的一条差异，还没坐实（n=1），列为待查。
- 三次 miss 全部 `bootreason=kernel_panic,oops:_fatal_exception`，设备自行重启；
  **panic 会丢 f2fs 未 checkpoint 的写入** —— 连刚 push 上去的 `gl154` 都会消失，每次点火前必须重推。
- 每次点火后 `ls -laZ /data/local/tmp` 的无标签项**始终是那 4 个历史残留**
  （`su`/`glroot.sock`/`glroot.info`/`pt_root.txt`），没有新增 ⇒ 守卫修复后不再产生新受害者。

## 3. 待办（按优先级）

1. **C：把工具侧恢复换成上游配方**（dump → patch byte23 → `load_policy` + 计数验证），
   再 `restorecon`，最后 `enable=1`。现在的 `cat policy > load` 是弱化版。
2. 用一次**成功**的点火（守卫已修好的 gl154）拿 root，把今天坏掉的
   `/data/misc/bluedroid` 标签修回来并验收蓝牙（脚本 `work/btfix.sh` 已备好）。
3. 查 miss 率：`memfree/zone_free` 基线差异是不是主因（成功一次 732 MB vs 现在 ~45 MB）。
