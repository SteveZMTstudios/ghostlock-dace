# GhostLock / dace — Magisk jailbreak PoC for TicWatch Pro 5

Android 5.15.144 内核提权 PoC，目标设备 **Mobvoi TicWatch Pro 5（代号 `dace`，SW5100，4×Cortex-A53，2 GB）**。
从 app 或 shell 域触发，目标是取得会话级 Magisk root（`su -c id` → `u:r:magisk:s0`）。

> **这是研究用 PoC，不是产品。** 它会 panic 内核、重启设备、把 SELinux 留在 permissive。
> 只在你拥有的设备上运行。

---

## 当前状态（2026-10-25）

| 项 | 状态 |
|---|---|
| **shell 域（经 Shizuku）** | ✅ **已通**，`su -c id` = `u:r:magisk:s0`，`magiskd` 运行。历史 4 发 3 胜；本次 UI 按钮连打三局为 1 胜 1 负 1 panic（见 `docs/APP-DOMAIN-STATUS.md`） |
| **app 域（进程内 rt_mutex 链，CVE-2026-43499）** | ❌ **从未成功过一次**，且已从 UI 撤下（入口注释保留）。卡在 `CMP_REQUEUE_PI` 的 EDEADLK 回滚留下的悬垂 `rt_waiter` 被自己踩到（`+0x1b0` / `+0x1364` / `rb_erase`），且崩点本身抽签 |
| **app 域（DirtyFrag，CVE-2026-43284）** | ✅ **干净重启 4 发 4 中**，`su -c id` = `u:r:magisk:s0`，`magiskd` 运行。无 Shizuku、无 W3；一发一条命，重试需重启。证据见 `work/DF-ROUTE-2026-11-04.md` |
| APK 体积 | 5.78 MB（release，R8 + 单 ABI）；debug 31.3 MB |
| 主界面滚动 | 12.5% janky，95th 38 ms（优化前 28.2% / 77 ms） |

**为什么默认走 Shizuku**：shell 域 `Seccomp=0`，W3 整级不存在；app 域还要额外面对 seccomp、
`/proc/slabinfo` 与 `/sys/fs/selinux/enforce` 不可读、以及 enforcing 期 `perf_event_open` 被 SELinux 拒
（导致 owner 池为空、只能用 `init_task`）。两域跑的是**同一个** payload 二进制。

---

## 目录结构

```
app/            GhostLockApp —— Wear OS 前端（Kotlin + Compose + AIDL + CMake）
poc/            payload 源码与补丁
  src/          src-gl226-reconstructed/src（真实源码树）
  PATCHES/      0001..0028，按序应用
  build_payload.sh
tools/          hot.sh（驱动）、shizuku-start.sh（起 Shizuku server）、bench.sh、recipe/
kernel/         vmlinux.elf（53 MB，LFS）—— 所有反汇编结论的依据
docs/           APP-DOMAIN-STATUS.md / DIAGNOSIS.md / STAMP-LIFETIME.md / memory/
evidence/       final-shots/：本次三局 UI 按钮测试的 logcat 与 pstore
```

---

## 快速开始

**依赖**：NDK **27.0.12077973**（28.x 产物小 82 KB、函数尺寸全不同，判据会失效）、JDK 21、adb。

```bash
# 1) 构建 payload（产出 work/gl<N>）
cd poc && ./build_payload.sh gl268

# 2) 放进 app 并构建 APK
cp gl268 ../app/app/src/main/jniLibs/armeabi-v7a/libghostlock64.so
cp gl268 ../app/app/src/main/cpp/runner/libghostlock64.so
cd ../app && ./gradlew :app:assembleRelease     # 或 assembleDebug

# 3) 装到设备
adb install -r app/build/outputs/apk/release/app-release.apk

# 4) 起 Shizuku server（需要 adb；app 自己起不了，它是 uid 10096）
bash ../tools/shizuku-start.sh

# 5) 在手表上点「一键越狱」
```

**验证**（唯一的成功判据，不看我们自己写的中途状态）：

```bash
adb shell 'su -c id'
# uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
adb shell 'ps -A | grep -c magiskd'      # ≥1
```

按钮行为：点「一键越狱」→ 检查 `Shizuku.status()`。未安装 → 弹窗「去下载」（`ACTION_VIEW`，
Wear 会交到配对手机的浏览器）；未运行/未授权 → 弹窗「打开 Shizuku」+「重试」。
**不会在 Shizuku 不可用时静默启动任何东西。**

---

## 构建链路要点

- `build_payload.sh <tag>` 是**唯一**构建入口；它按序应用 `PATCHES/*.patch` 并断言关键字符串都在。
- **攻击几何**：`run_exploit` 的栈帧必须是 `0x2000 + 0x580 = 0x2580`。任何改动落进这个函数都会移动帧、
  改变利用条件。校验：
  `llvm-objdump -d --disassemble-symbols=run_exploit <bin> | grep -m2 'sub\tsp'`
- 二进制**不入库**（可由上述流程复现）。`app/src/main/jniLibs` 与 `cpp/runner/*.so` 均不提交。
- 内置 Magisk bundle 在 `app/src/main/assets/magisk/30.7-armeabi-v7a/`（3.7 MB）。它是**装配素材**：
  payload 的 `su` shim 优先 `exec /data/adb/magisk/magisk`，只有设备上没有可用 magisk 时才用 bundle 装配到 tmpfs。
- **`stub.apk` 不是 magisk**：它是 Magisk 的 70 KB 占位包（`versionCode=1`），真 manager 是 `30700`。
  `MagiskBundles.installedMagisk()` 会显式拒绝它并打日志。

详细判据、失败签名与实验记录见 `docs/APP-DOMAIN-STATUS.md`。

---

## 已知限制

1. **app 域未打通**，原因有实测记录（指进程内 rt_mutex 链；DirtyFrag 是另一条 app 域路线，已 4/4，见上表）：不是 seccomp（`sched_setattr rc=0`、perf 866–899 votes）、
   不是 oom/cpuset/LMK、不是两阶段、不是 owner 置信度。是 `CMP_REQUEUE_PI` 的 EDEADLK 残骸被
   后续 `sched_setattr → rt_mutex_adjust_pi` 走到，而 `waiter->lock` 已被清 0 或改写。
   崩点有三族（`+0x1b0` / `+0x1364` / `rb_erase+0x24`），同一根因。
2. **成功是抽签的**：同一二进制、同一配方，reclaim 的 witness 判页可能 5/5 MISS。
   一次 FAILED 不代表回归，不要因此改二进制或配方。
3. **W1 有 ~50% 的页被拒**（`fake_right` 的 byte2 必须为奇数），每次拒绝多一次 PI walk。
4. **app 域读不到** `/proc/slabinfo`、`/sys/fs/selinux/enforce`、`/proc/<pid>/memory`（SELinux 拒绝）。
5. **这台是高配 1.75 GB**；出货版 1 GB。`MM_ORDER=2` 与总量无关可以带走，
   但 buddy order-2 表长度、"剩 11–30 MB 可成"这类绝对区间**不能**外推。

---

## 取证

- payload 自己写日志（`open(O_APPEND)→write→close`，**无 fsync**），所以 panic 会吃掉 page cache 里
  最后几十秒。`tools/hot.sh` 用增量累积（`*.acc.log`）对抗这一点。
- pstore：`cat /sys/fs/pstore/dmesg-ramoops-0`（**不要先 `ls`**，目录读被拒不代表文件读不到）。
- 地址换算：运行时 `ffffff80xxxxxxxx` + `0x4008000000` = `vmlinux.elf` 内的 `ffffffc00axxxxxxxx`。
