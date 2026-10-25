# s30 — 换回 gl268 之后的第一发，一发命中

存档时间 2026-10-25 16:16。设备 TicWatch Pro 5（`dace`，C101X36101815，内核 5.15.144）。

## 1. 结论

- 16:11:11 点火 → 16:12:49 `[T+61899ms] exploit complete` → `su -c id` 返回
  `uid=0(root) … context=u:r:magisk:s0`，`magiskd=1`，`boot_id` 全程未变（**没有 panic、没有重启**）。
- 这是 15:57 把 `libghostlock64.so` 换回 **gl268**（`cc06729b`）并重装 release 之后的**第一发**。
- 对照：同一台设备、同一配方、同一条启动命令，15:43 那发跑的是 **gl269**（`99bfdbea`，含补丁 0029）
  → 崩在 `rt_mutex_adjust_prio_chain+0x1b0` 并重启。
- **n = 1 vs 1**。这条只证明"换回 gl268 后整条链仍然走得通"，不证明稳定；不要拿它外推成功率。

## 2. 时间线（2026-10-25）

| 时刻 | 事件 |
|---|---|
| 15:43 | 手动 0-3（**gl269**）→ `+0x1b0` panic，设备重启（pstore 新增记录，uptime 279.9 s） |
| 15:56:32 | 用 gl268 重建 release APK（3,404,731 B，内嵌 `.so` = `cc06729b`） |
| 15:57 | `adb install -r -d` → Success |
| 16:05 | `work/shizuku-start.sh` → `shizuku_server` pid 5890 |
| 16:07 | 一次 **userspace 重启**（pstore 未新增 ⇒ 非内核 panic；15:43 的 `initialized=0` 污染迟到发作） |
| 16:10 | 重启后重起 `shizuku_server`（pid 5269） |
| 16:11:11 | `am force-stop` → `am start … --es route shizuku --es runner_env 'GHOSTLOCK_CORE=3'` |
| 16:12:49 | `exploit complete` |
| 16:13 | `su -c id` = `u:r:magisk:s0`；`magiskd=1` |

## 3. 产物与哈希

| 文件 | 字节 | sha256 |
|---|---|---|
| `app-release.apk`（本目录，实测装的就是它） | 3,404,731 | `ddbae1062789e715acfdcc991231531904df58020688f9a1a32630d9ad951cc5` |
| `recipe.env`（本目录，29 个生效键） | 25,707 | `02143349455f916d112c58ec5bc36408edf05d68a0c231bbec94e122644f28d3` |
| `native.log`（本目录，payload survivable log，442 行） | 29,252 | `e3781f643e11ceacde4d3c472aba0b2219d9f7e5488b8ccc3330f8a1722779ef` |
| payload `.so`（在 `work/gl268`，已入库跟踪） | 2,487,392 | `cc06729bc47f195a5dc85c1cf4e6aa4c60fcf1f1d8cb67630dfaac84d083c158` |

`.so` 与 shizuku 域 3-0（s6/s7、res287）验证过的是**同一份字节**，单一二进制铁律未被破坏。

## 4. 复现步骤

前提：设备干净启动、`shizuku_server` 在跑（`bash work/shizuku-start.sh`）。

```
adb install -r -d app-release.apk
adb shell "am force-stop io.github.ghostlock.dace"
adb shell "am start -n io.github.ghostlock.dace/.RunActivity \
            --ez autorun true --es route shizuku --es runner_env 'GHOSTLOCK_CORE=3'"
# 等 ~157 s
adb shell "su -c id"     # 期望 uid=0(root) … context=u:r:magisk:s0
```

## 5. 这一发的形状（关键数字）

- settle：`[settle] firing: cpu-kwork-ji/s=15 (best=12) after 95000ms, 19 samples` —— 这次真找到 quiet，不是 CAP。
- W2 real_cred：`MISS(buddy) ×3`（`flags=0x0400`）→ 第 4 次 `flags=0x8000` HIT → `mcast route won seq=1 walk#4`。
- 链耗时 `T+61899ms`；点击到 root 的墙钟 ≈ **157 s**（settle 95 s + 链 62 s）。
- `boot_id` 全程 `74d8b9c6-bd2b-4e07-a42f-a7e3099d7cf1`。

## 6. 已知偏差（照实记，不粉饰）

- 结束后 `enforce=0`（permissive）；payload 自己报
  `SELinux restore through root FAILED (enforce=0 checkreqprot=1) -- REBOOT NOW`。
  实测健康判据通过：`/proc/self/attr/current` = `u:r:shell:s0`、`setprop debug.glh 1` rc=0
  ⇒ `selinux_state.initialized` 未坏（与 15:43 那次不同）。
- `checkreqprot=1`（W1 落地值 byte1 = 0x01 的见证字节），非出厂默认值。
- payload 进程仍在 `nanosleep` 持锁（文件通道 `/data/local/tmp/.glreq -> .glout`）。
- 若要做"干净"演示，验证后应重启一次；重启会清掉 session root。

## 7. 证据文件

- `native.log`（本目录）—— payload 侧逐步记录（含 3 次 MISS 与 HIT 页地址）。
- `work/rn-native-s30.log` —— 同一份，已入库（提交 `5cc19e0`）。
- `work/gl268` —— 生效的 payload 二进制（提交 `1d629d5`）。
- 反面对照：`work/rn-native-1543.log`（gl269、15:43、`+0x1b0` 崩溃现场）。
