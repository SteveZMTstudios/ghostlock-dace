# Round 66 — 迁移到 untrusted_app：约束审计 + 已完成的代码改造（2026-09-30）

目标：exploit 最终要在一个**普通 App 进程（untrusted_app 域）**里跑，而不是 adb shell。
本轮只做"把域差异查清 + 把代码改成 app-ready"，不新增内核写入实验。

---

## 1. 已确认的事实（本轮实测）

| 项 | 结果 | 结论 |
|---|---|---|
| `/proc/sys/kernel/perf_event_paranoid` | **-1** | perf_event_open 对任何 uid 都不设限 ⇒ `perf_find_task()` 在 App 里没有内核侧障碍 |
| 设备上有没有可调试应用 | `pm list packages -d` 列出 5 个（magicfaces/watchfacestudio/treadmill）| 但 `run-as` 报 "package not debuggable" ⇒ `run-as` 这条便宜路径**不可用**，App 内测试必须真的装一个 App |
| 上游 App 怎么承载 exploit | `ProcessBuilder(listOf(binary.absolutePath)).directory(filesDir)`（AndroidGhostlockRepository.kt:351），另有 Shizuku 通道（工作目录 `/data/local/tmp/ghostlock-app`）| **不是 JNI**：上游把二进制从 assets 提取到 `filesDir` 再 exec |
| 我方代码的路径机制 | `GHOSTLOCK_HOME`/`TMPDIR` → `g_home_dir`；`run_exploit(argc,argv)` 已是独立入口 | App 壳只需设 env + ProcessBuilder，**无需重构成 JNI** |

---

## 2. ★ 唯一的硬架构约束：exec 权限（W^X）

`system/sepolicy` 的 neverallow：app 可写存储（`app_data_file`）**不可执行**，
`/data/local/tmp`（`shell_data_file`）对 untrusted_app 既不可写也不可执行。
因此：

- **exploit 二进制必须从 APK assets 提取到 `filesDir` 再 exec**，并且
- **域必须是允许 `app_data_file:file execute` 的那一种**：
  `targetSdk ≤ 27` ⇒ `untrusted_app_25/27`（保留 exec 权限）；
  `targetSdk ≥ 28` ⇒ `untrusted_app`（neverallow，除非厂商策略放开）。
  ⇒ **App 的 targetSdk 要钉在 ≤27**（本研究工具不上架，无合规负担）。

其余域差异都不构成阻塞：perf ✓（paranoid=-1）、`/proc/<pid>/mem` 与 memfd（同 uid + 自家子进程 ✓）、
socketpair/大 sndbuf/sendmmsg ✓、`/proc/slabinfo` 等 diag 读取不是必需路径 ✓。

---

## 3. 本轮完成的代码改造（gl_dace104）

**payload 落点全部改为跟随 `GHOSTLOCK_HOME`**（此前硬编码 `/data/local/tmp`）：

- 新增 `g_sock_path / g_su_path / g_info_path / g_pwned_path / g_hook_path`，
  在 `init_runtime_paths()` 里由 `g_home_dir` 生成；`GL_ROOT_SOCK/GL_SU_SHIM/GL_INFO`
  变成这些全局的别名。
- hook 接缝增加第三处：**调用者自己的目录**（App 能写的唯一位置）。
- 验证（`--dry-run`，零风险）：
```
GHOSTLOCK_HOME=/data/local/tmp/glhome ./gl104 --dry-run
  runtime home=/data/local/tmp/glhome sock=/data/local/tmp/glhome/glroot.sock
           su=/data/local/tmp/glhome/su  script=/data/local/tmp/glhome/.ghostlock_root.sh
```
  ⇒ App 侧只要 `GHOSTLOCK_HOME = filesDir`，所有门都落在自家目录。

App 侧还需要的两行（上游同款）：
```kotlin
val bin = File(filesDir, "gl"); assets.open("gl").copyTo(bin.outputStream()); bin.setExecutable(true)
ProcessBuilder(listOf(bin.absolutePath) + args).directory(filesDir)
  .environment()["GHOSTLOCK_HOME"] = filesDir.absolutePath
```

---

## 4. App 形态下遗留的两个设计点

1. **`su` shim 的指向**：shim 现在写 `exec /proc/self/exe --connect`，
   在 App 里 `/proc/self/exe` 是 `base.apk`，exec 必然失败。
   ⇒ App 模式应把 shim 指向 **filesDir 里那份提取出来的二进制**（它才是可执行的那份）。
   需要把"自我路径"改成由调用方传入（`GHOSTLOCK_RUNNER=<path>`）。
2. **进程保活**：一次注入要 fork 500+ 子进程、占 ~45MB、耗时 5–15s；
   App 进程若被冻结/LMK 会中断 ⇒ 必须前台服务 + 提高 oom_score（已给 parked 子进程设了
   `oom_score_adj=-1000`，主进程还没设）。

---

## 5. 稳定性结论（沿用 Round 65，逐条适用于 App 域）

- 单次 prepare 成功率是**分配器问题，不是域问题**：BFU ≈89%、AFU ≈0（9 次 prepare 实测）。
- 一次完整链要 2 次 prepare；失败=panic=重启。
- App 域里"崩溃 ⇒ 重启"的代价更高（App 要重新起前台服务、可能要用户点开），
  所以 **§8 的"单页三槽"（2 次 prepare → 1 次）现在是迁移前最重要的一项工作**；
  其次是把"陈旧页"变成非致命。
- 域无关的已落地增益：奇偶校验放宽（每阶段 6→1）、sendmmsg+FLUSH=1、
  W2 判据假阴性修复、`dpush` 的 sha256 校验。

---

## 6. 迁移落地顺序（建议）

1. `targetSdk ≤ 27` 的壳工程（可基于 Round 24 的 GhostLockApp gradle 骨架）：
   assets 里放 `gl104`，启动时提取到 filesDir，前台服务里 ProcessBuilder 拉起，
   env 传 `GHOSTLOCK_HOME=filesDir`、`GHOSTLOCK_RUNNER=<filesDir>/gl104`。
2. 第一次 App 内运行必须是 `--spray-only`（不碰内核写入），
   用它抓 SELinux/seccomp 的域拒绝（permissive 下也会打 avc 日志，便于核对）。
3. `--w1-only`（单抽签 + 外部可观测）→ 完整链。
4. AFU 稳定性：先做单页三槽，再上 App。

---

## 7. ★★ App 域内实测（14:59）：spray-only 全链路通过

Wear 壳工程 `work/wear`（零第三方依赖）安装并从 **untrusted_app 域**触发
`am start -n com.stevezmt.glwear/.MainActivity --es mode spray`：

```
[+] spray-only: base=ffffff806caf0000 fake_lock=ffffff806caf0e80 fake_w0=ffffff806caf1180
    (prepare_kernel_page ok attempt=1 +3269ms ; queued_frag_pages=416 attempts=16)
```

⇒ ① 二进制从 filesDir 提取并 **exec 成功**（untrusted_app_27 的 app_data_file exec 权成立）；
② App 的 seccomp 过滤器下，exploit 用到的 syscall（clone/memfd/socketpair/sendmsg/sendmmsg/
perf_event_open/futex/sched_setattr/pselect…）**全部放行**；
③ kernelsnitch 泄露 + 1040-block presteal + 416 frag reclaim 在 App 域**第一次 prepare 就成功**
（本轮 AFU 下 shell 流程两次都没落上，App 域一次就成了 —— 域不同，分配器状态就不同，
这个对比值得后续专门验证）。

唯一失败的诊断：`/proc/slabinfo` → errno=13（App 无权读），`[slab]` 证人因此在 App 模式不可用
（其余诊断不受影响）。这是预期内的，且不是必需路径。

### Wear 壳工程（work/wear，零第三方依赖、离线可构建）
- `RoundInsetLayout.kt`：圆屏感知的 wearable 布局（圆屏时给内容一个居中的方形内容框，
  边距随屏幕缩放；方屏退化为 FrameLayout）——不依赖 androidx.wear，离线可构建。
- `activity_main.xml`：普通布局就是按钮 + 默认文本的堆砌（spray / W1 / FULL + 状态行 + 日志）。
- `MainActivity.kt`：assets 提取 `gl` → filesDir → `setExecutable` → ProcessBuilder，
  env 传 `GHOSTLOCK_HOME=filesDir` 与 Round 62 的同款参数；stdout 逐行进 TextView 和 logcat（tag=GLW）。
- adb 可触发：`am start -n com.stevezmt.glwear/.MainActivity --es mode spray|w1|full`。
- 构建：`gradle -p wear assembleDebug`（AGP 8.13 / Kotlin 2.2.0 / JDK 21，targetSdk 27 / minSdk 30）。

### 未能验证/下一步
- 从 App 触发 `w1`/`full`（会走内核写入）：App 崩了不会自动重启，需要壳工程加前台服务 +
  崩溃后自动重拉（等价于 bfu_hunt.sh 的 App 版）。
- Shizuku 备用通道：上游 `ShizukuExploitRunner`（shell uid，能读 /proc/slabinfo、
  不受 app 域 exec 限制），壳工程里做成开关即可。
- su shim 指向、主进程 oom 保护（§4）。
