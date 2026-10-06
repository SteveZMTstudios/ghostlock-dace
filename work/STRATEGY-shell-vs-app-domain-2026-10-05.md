# 战略备忘：运行域（shell vs app）才是那个门 —— 离线证据与三个形态

> 2026-10-05，设备未到。全部结论来自**本地工作区 + 卡刷包镜像**，可机械复核。

---

## 0. 一句话

**卡住整条链的 W3（摘 seccomp）不是 exploit 的要求，是"payload 跑在 `untrusted_app` 域"的要求。**
在 `shell` 域跑，payload 自己就会走 `skipping W3` 分支。而"不进 app 域"与"完全不用 PC"是**互斥**的
—— 7 天的代价主要来自选了后者。

---

## 1. 这条结论在脏记忆里**早就被测出来了**（原文）

| 出处 | 原文 |
|---|---|
| `pastmemory-dirty/2026-09-30.md:583` | 「顺带确认：shell 域跑链会打印 `no app seccomp filter (adb/shell flow); skipping W3` —— **app 域才有 seccomp 过滤器，这就是 W3 存在的原因**。」 |
| `…/2026-10-03.md:573` | 「对照组：同一二进制在 **shell 域**跑 → 8 个 setter **全部 ALLOWED**（只是 EPERM）⇒ 差异纯粹来自 app filter。」 |
| `…/2026-10-03.md:860` | 「shell 域全绿（`SH-SURVIVED-VIA-EXEC`）；**app 域 `runner exited rc=-2031 (raw status 31)`** ⇒ 被 SIGSYS 杀死。」 |
| `…/2026-09-30.md:588-590` | 「`/proc/slabinfo` 在 **shell 域 + enforcing** 下可读（app 域不可读）…AFU + enforcing（shell 域）实测：churn **32 pages/s**（不忙）…**App 路径应在 BFU 跑，AFU 仍推荐 shell 域**。」 |

⇒ 也就是说：**"shell 域更省事"是已知的**，项目仍然把 5 天投在了 app 域的适配与 W3 上。

---

## 2. 本次把它从"设备观察"钉成"镜像里的结构事实"（离线）

从 A13b（= 设备构建 `TMDB.240925.002`）的 `system.new.dat` 展开成 ext4，逐一核对：

**（a）`/system/etc/seccomp_policy/` 只有 6 个文件**

```
code_coverage.arm.policy   code_coverage.arm64.policy     (内容：空)
crash_dump.arm.policy      crash_dump.arm64.policy
mediacodec.policy          mediaextractor.policy           (minijail 文本格式，含 @include)
```

**（b）`init.usb.rc` 里的 `adbd` 服务定义没有 `seccomp_policy` 行**

```
system/etc/init/hw/init.usb.rc:15: service adbd /system/bin/adbd --root_seclabel=u:r:su:s0
                                        class core / socket adbd ... / seclabel u:r:adbd:s0
```
`grep -rn seccomp_policy /system/etc/init/` ⇒ **零命中**。

**（c）三个镜像里都不存在 `adbd.policy` / `shell.policy` / `untrusted_app.policy`**

- `system`：仅上述 6 个
- `system_ext`：无 seccomp 策略文件
- `vendor`：有 seccomp_policy 目录，但内容是 dsp / imsrtp / location 等厂商服务

**⇒ 结论**：`adbd`（以及它 fork 出的 `sh` → 我们的 payload）**结构性无 seccomp 过滤器**。
app 域的 `Seccomp=2` 来自 **zygote**（策略编译进库、不以文本落盘），与实测完全一致 —— 两者不矛盾。

**（d）附带收获**：这两个 A13 包的 `system/system_ext/vendor.new.dat` **就是裸 ext4 镜像**
（magic `53ef` 精确落在 0x438，零偏移）⇒ 可以直接改名 `.img` 用 7-Zip 当 ext4 打开，
不需要 sdat 展开器。示例：

```bash
"/c/Program Files/7-Zip-Zstandard/7z" l system.img -r | grep -i seccomp
"/c/Program Files/7-Zip-Zstandard/7z" x -y -osecpol system.img "system/etc/seccomp_policy/*"
```

---

## 3. 换成 shell 域会连带消掉什么

| 问题 | app 域（现状） | shell 域 |
|---|---|---|
| **W3（摘 seccomp）** | **必须**，且 **0/59 = 唯一阻塞** | **不需要**（payload 走 `skipping W3`） |
| 幽灵进程限制器（>32 无 binder 子进程 ⇒ SIGKILL） | 需要 `WRITE_SECURE_SETTINGS`，**只能 adb 授** | 不受 AMS 约束，问题不存在 |
| `setsockopt` 走 mcast 路由 | 需 `INTERNET` 权限，否则 `EPERM(1)` | shell 无此限 |
| `/proc/slabinfo`（诊断/证人） | enforcing 下不可读 | **可读**（enforcing 也可读） |
| BFU 后台 Activity / FSI | 起不来 ⇒ 才有 `RunActivity`/`ScreenWake` | AFU 正常，全部不需要 |
| SELinux 恢复 enforcing 之后 | root child 停在 `untrusted_app` 域，受限 | root child 在 `shell` 域，权限面大得多 |

---

## 4. 三个形态（必须选一个，代价各不同）

| 形态 | 运行域 | W3 | 每次开机是否要 PC | 备注 |
|---|---|---|---|---|
| **(a) adb 直跑 payload** | shell | **跳过** | 要（一次） | 最简、最可靠；也是**拿"率"的正确起点** |
| **(b) app + Shizuku** | shell | **跳过** | 要（一次，启 Shizuku） | 手表上点一下即可；reboot 后需再 adb 一次 |
| **(c) 现设计：app 直跑** | untrusted_app | **必须过** | 不用 | 唯一"完全无 PC"的形态，也是 7 天卡死的那条 |

**建议顺序**：先做 **(a)** —— 它**绕开了唯一卡死的门**，能立刻回答"这条 exploit 在本机到底能不能无损拿到会话级 root"；
拿到率之后再决定是否为"无 PC"去啃 (c)。

**一个候选（未验证，设备到手先测）**：用设备自身的**无线调试**（`adb pair` 一次性配对后 adbd 在
本机监听随机端口），从 app 内连 `localhost` 拿 shell 域 —— 即 **LADB** 那套思路。
若在 WearOS 上可行，就能**同时**保住"无 PC"和"shell 域"。
（与写分区无关；配对只写 `/data/misc/adb/adb_keys`，属 `/data`。）

---

## 5. 离线到这里的边界（"我们只能做这么多吗"的答案）

**离线能定**：包身份与出处、内核语义（ab150≡ab151）、写入原语的形状语义、崩点的指令级机制、
**seccomp/SELinux 的结构事实**、以及"哪条路绕开了哪个门"。

**离线定不了**：**率**。W1/W2/W3 各自的成功率、shell 域下整链走通的比例、
风暴（reclaim miss）与冷机/CPU 拓扑的关系 —— 这些都必须在设备上按上游门禁
（冷机 + 固定 CPU 对 + 同构建 N 次 + 记率）测。**这组测量，7 天里一次都没做过。**

⇒ **设备到手第一件事不是调参，是用 (a) 跑一组冷机复跑，拿到"X/N 走到 exploit complete"。**
