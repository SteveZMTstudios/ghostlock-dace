# Shizuku 重写：把 payload 从 app 域搬到 shell 域

日期：2026-10-05 22:20 · 承接 `MILESTONE-2026-10-05-session-magisk-enforcing.md`
决定：**走 shell 域 ⇒ 用 Shizuku**（Steve，2026-10-05）；项目整体归我们，不再当第三方代码审读。

---

## 一、为什么这次重写的价值最大

app 域那条路的一切特殊适配，都是**运行域**带来的副作用；shell 域把它们一次清零：

| app 域（旧） | shell 域（新） |
|---|---|
| `Seccomp=2` ⇒ **W3（摘 seccomp）必须成功** —— 历史 0/59，唯一阻塞 | `Seccomp=0 / Seccomp_filters=0`（本机实测）⇒ **W3 不需要** |
| Android 12 幽灵进程限制器杀后台进程（实测被杀 212 次） | shell 域不受该限制器约束 |
| mcast route 需要 app 自己持 `INTERNET` | shell 进程的网络访问与 app 权限无关 |
| BFU 下后台 Activity / FSI 起不来 ⇒ 一整套适配 | 无此约束 |
| `WRITE_SECURE_SETTINGS` 只能 adb 授（挡死"只装 APK"） | 不需要 |
| 需要 AppZygote + isolated RootService + Magica `capset` 钩子才拿到 uid0 | Shizuku 直接以 uid 2000 跑 payload |

而且 enforcing 恢复后，root 子进程留在 `u:r:shell:s0` 比留在 `u:r:kernel:s0` 有用得多 ——
`kernel` 域连 `tr` 都 exec 不了（今晚已实测）。会话级 Magisk 的起飞脚本因此更稳。

## 二、不改什么（重要）

**payload 本体、recipe、session-Magisk 配方一行都不改。** 今晚已经验证过：
`gl208/gl209/gl210/gl211` + `GHOSTLOCK_PAIRS=8` 在 shell 域**完整走通**（W1 落地 / W2 `lead_uid=0` /
`doors open` / enforce 恢复），并且 `dev-magisk-enable.sh` 那条配方拿到了
**enforcing 下可用的会话级 root**（裸 `su` 可用、`env_check_rc=0`）。

所以这次只换**执行者**：`ProcessBuilder` 由 Shizuku UserService 发起，而不是 app 自己 fork。

## 三、新增/改动的文件清单

| 文件 | 状态 | 说明 |
|---|---|---|
| `gradle/libs.versions.toml` | 改 | 加 `shizuku = "13.1.5"` + `shizuku-api` / `shizuku-provider` |
| `app/build.gradle.kts` | 改 | `implementation(libs.shizuku.api)` / `.provider` |
| `app/src/main/AndroidManifest.xml` | 改 | `moe.shizuku.privileged.api.permission.API_V23`；`<queries>` 加 shizuku 包；`rikka.shizuku.ShizukuProvider`（`${applicationId}.shizuku`）；`.shizuku.ShizukuUserService`（`exported=false`, `directBootAware=true`） |
| `app/src/main/aidl/io/github/ghostlock/dace/shizuku/*.aidl` | 新 | `IShizukuUserService`（`runJailbreak`）、`IShizukuCallback`、`IShizukuStatusCallback` |
| `app/src/main/java/.../shizuku/ShizukuUserService.kt` | 新 | 跑在 Shizuku 进程里（uid 2000）：校验 uid/Seccomp → 解 assets → `ProcessBuilder` → **日志写文件 + tail 转发** → 回退出码 |
| `app/src/main/java/.../shizuku/ShizukuRunner.kt` | 新 | app 侧：状态/申请权限/`bindUserService`/回调 |
| `app/src/main/assets/ghostlock/glstage.sh` | 新 | 今晚验证过的 session-Magisk 起飞脚本，供 shell 侧调用 |

### 两条硬规则（都来自上游踩过的坑，已写进代码注释）

1. **子进程输出绝不接管道。** 上游原注释：在 PI race 窗口里读管道产生背压（每行还要一次 binder 往返），
   会把 route 拖停并最终**内核 panic**。我们让子进程写文件，单独线程 tail 转发。
2. **需要的 assets 由 UserService 自己解**（它是 uid 2000，能写 `/data/local/tmp`；app 是
   untrusted_app，写不了）。这也正是 Shizuku 把 Context 交给 UserService 的用途。

## 四、还需要做的（按顺序）

1. **UI 接线**：`MainActivity` 增加 Shizuku 状态/申请权限/Run；把 `RunActivity` 的日志源从
   旧的 app 域通道换成 `ShizukuRunner.run(onLog=…)`。
2. **payload 参数与环境**：argv = `[<nativeLibraryDir>/libghostlock64.so]`；env 至少
   `GHOSTLOCK_RECIPE=<wd>/recipe.env`、`GHOSTLOCK_HOME=<wd>`。
   兼容性：payload 内嵌脚本硬编码 `/data/local/tmp/glstage.sh`、`/data/local/tmp/magisk_from_app.sh`
   ⇒ UserService 解 assets 后**同时**把它们放到 `/data/local/tmp/` 同名位置（或改 payload 用 `$GHOSTLOCK_HOME`）。
3. **会话 Magisk 起飞**：payload 拿到 root（`doors open`）后调用
   `/data/local/tmp/glstage.sh`（= `assets/ghostlock/glstage.sh`），它做
   写保护 + Magisk 运行时 + tmpfs/worker/pts/preinit + `--post-fs-data` + `Allow=2`。
4. **旧的 app 域路径**：`AppZygote` / `RootService` / `Magica` / `PhantomProcs` 相关的接线
   逐步下线（**先留着不删**，等 Shizuku 路径端到端验证通过再摘，避免"一边拆一边没得用"）。
5. **验证判据**（每条都可机械复核）：
   - UserService 里 `Process.myUid()==2000` 且 `/proc/self/status` 的 `Seccomp: 0`（代码里已 `check()`）
   - payload 日志出现 **`no app seccomp filter (adb/shell flow); skipping W3`**
   - `write LANDED before the join`（W1）、`W2 witness: beacon lead_uid=0`、`doors open`
   - 之后 `su -c id` → `uid=0 context=u:r:magisk:s0`；`env_check 30.7 30700` → 0
   - 设备健康：`Enforcing` / BL 仍锁 / 蓝牙 `crashed 0`

## 五、风险与对策

- **Shizuku 必须由用户启动**（一次）。WearOS 3 支持无线调试，可纯无线（`adb pair` 一次后
  adbd 在 localhost 监听）。落地形态：app 内提示 + 引导。
- **`nativeLibraryDir` 里的 payload 能否被 shell exec**：上游同款做法（同样读
  `nativeLibraryDir`）证明可行；但本机 `primaryCpuAbi=armeabi-v7a` ⇒ 路径是 `lib/arm/`。
  首次实机运行时若 `exec` 被拒（SELinux `apk_data_file`），退路是 UserService 先
  `cp` 到 `/data/local/tmp/ghostlock-app/ghostlock` 再 exec（它是 shell，能写能 exec）。
- **构建不能碰已验证的 runner**：`app/src/main/jniLibs/*/libghostlock64.so`
  （sha256 `0a7f8245708e2283…`，2,396,992 B）已备份到
  `work/ARCHIVE/runner-before-shizuku-20261005/`；构建后逐字节比对。

## 六、时间线提示

`work/build_runner.sh` 默认 `PROVEN` 模式会发 2026-09-28 的旧二进制（静默回退）。
**重写期间一律用 `--rebuild`，且构建后比对 sha256。**
