# Round 101 — 越狱式 Magisk：功能损失清单 + app 实现设计

用户确认（2026-10-03 03:58）：
- **本来就是会话级**：需要 Magisk 时跑一次 PoC，像 iPhone 越狱；
- 问：**除了不能在开机时自启，有什么功能损失吗？**
- 交互：配置 Magisk 版本 + SELinux 开关 → 底部大按钮「重启以越狱」→ 下次**重启而未解锁时**
  自行启动开始 exploit（全屏日志、允许退出）→ 成功后绿勾、可关界面继续用手表，此时 Magisk 已就绪 →
  再打开 app 时大按钮变成「打开 Magisk」→ 并**阻止 Magisk 的安装/卸载功能**（那真会变砖）。

---

## 一、功能损失：逐项对照（这是用户的问题）

Magisk 装进 boot 时能做的、我们在**运行时**做不了的，只有下面这些：

| 能力 | 会话级能否 | 原因 |
|---|---|---|
| **`su`（MagiskSU）** | ✅ | 核心目标：magiskd + 策略补丁 + su 通道 |
| **挂载型模块**（magic mount） | ✅ 但**需重启 zygote** | 挂载只对**之后创建**的进程生效；已跑的 app 要重启才看见 |
| **Zygisk / DenyList** | ✅ 但同样需在挂载之后重启 zygote | Zygisk 的实现就是"替换 `app_process`"，重启 zygote 才加载 |
| **`resetprop`** | ⚠️ **部分** | `ro.*` 在 framework 起来之后再改，对**已启动**的组件无效；`sys.*`/`persist.*` 正常 |
| **post-fs-data 阶段脚本** | ⚠️ **错过时机** | 我们会补跑，但那些"必须早于 framework 启动"的模块，**本次开机不再生效** |
| 模块安装/卸载/禁用 | ✅ | 再跑一次部署即生效 |
| **开机自启** | ❌ | 需要 boot 集成（= 刷镜像） |
| **OTA 后自动重打补丁** | ❌ | 同上 |
| 管理器 UI 显示"已安装" | ⚠️ 会显示**未安装** | 官方判据 `env_check()` 要 `.magisk/device/preinit` **块设备**，只有 magiskinit 会建 |
| 无 A/B 设备的 boot 备份/还原 | ✅ 无此需求 | 我们从没打过补丁，也就没有"卸错镜像"的风险 |

**一句话**：除了不自启，实际损失只有三类 —— ① 需要**重启一次 zygote**（会闪一下、当前 app 全重启）；
② 依赖**早期时机**的模块与 `ro.*` 改动，本次开机不生效；③ OTA/管理器 UI 这类"安装态"功能。
`su` 本身、模块挂载、Zygisk、模块增删都可用。

---

## 二、要"阻止 Magisk 的安装/卸载"——先说实话：三种挡法，只有两种是真的

我逐一验过（读 `assets/app_functions.sh` + `boot_patch.sh` 的行为）：

| 挡法 | 是否有效 | 原因 |
|---|---|---|
| 从我们的 bundle 里**删掉 `uninstaller.sh` / `boot_patch.sh`** | ❌ **无效** | 官方 app 的安装/卸载是**从它自己的 APK assets 里解出工具**到临时目录再执行，不看 `/data/adb/magisk` 里有什么 |
| 让 `env_check()` 失败（少 `magiskboot` 等） | ❌ 弱 | 只影响 app 的**显示**，它的安装流程仍会自带工具执行 |
| **① 不安装官方管理器**（我们的 app 就是管理器） | ✅ **最稳、零风险** | 没有那个按钮，就没有误触 |
| **② 若官方管理器已存在：在 su 策略库里把它的包名设为 deny** | ✅ | 它的安装/卸载都要先通过 `su` 拿 root；deny 之后这两个流程必然失败 |

**⇒ 采用的方案：① 为主，② 补刀。** 也就是：**「打开 Magisk」在没装官方管理器时打开我们自己的面板**；
若检测到官方包名存在，部署阶段往 magiskd 的策略库写入一条 deny，让它的安装/卸载拿不到 root。
（②尚未实现，需要 `magisk --sqlite` 写 `policies` 表；已列为待办。）

---

## 三、已实现的代码（本轮）

`work/GhostLockApp/` —— 在既有 app 上增量实现，没有重写：

| 文件 | 作用 |
|---|---|
| `Jailbreak.kt`（新） | **设备保护存储**里的会话状态机：`armed / selinux_restore / bundle_id / done_this_boot / result / stage`，以及 exploit 的环境变量（含可覆盖的 `runner_env`） |
| `MagiskBundles.kt`（新） | 解析 Magisk bundle：优先用设备上已解包的（**这就是"动态选版本"**），否则从 `assets/magisk/<id>/` 解出来；一律放进**设备保护 filesDir**（BFU 可读） |
| `BootReceiver.kt`（新） | 监听 `BOOT_COMPLETED` + `LOCKED_BOOT_COMPLETED`（`directBootAware`）。每次开机**清掉"已越狱"状态**（会话级语义），已武装则起 `ExploitService`（**无头执行**）并尽力把日志呈上（先 `startActivity`，失败退回全屏通知） |
| `ExploitService.kt`（改） | 新增 `jailbreak` 模式：设置 `GHOSTLOCK_MAGISK_BUNDLE / GHOSTLOCK_MAGISK_DEPLOY / GHOSTLOCK_SELINUX_RESTORE / GHOSTLOCK_STATUS_FILE` + 机制级 flag；跑完后轮询**状态文件**判定成败（app 读不了 `/data/adb`，所以由 root payload 把结果写进 app 的设备保护目录） |
| `MainActivity.kt`（改） | 一屏状态机：`未武装 → [重启以越狱]`、`已武装 → [等待重启][取消]`、`运行中 → 全屏日志 + [退出（后台继续）]`、`成功 → ✓ 绿勾 + [打开 Magisk]`；顶部 SELinux/uid/context；第二行 Magisk 版本 + SELinux 开关 |
| `AndroidManifest.xml`（改） | 加 `RECEIVE_BOOT_COMPLETED` / `USE_FULL_SCREEN_INTENT` / `FOREGROUND_SERVICE_SPECIAL_USE`；`application directBootAware=true`；receiver / service / activity 全部 `directBootAware`；activity `showWhenLocked + turnScreenOn` |
| `jni_bridge.c`（改） | 新增 `jailbreak`/`full` 模式 = **不带 flag 的完整链路**（此前只能传一个 flag） |
| `assets/magisk/30.7-armeabi-v7a/` | 内置 bundle（3.7 MB，由 `magisk_prepare.py` 生成，`env_check` 自查通过） |

**关键设计决定（与踩过的坑有关）**：
1. **工作是 service 干的，UI 只是尽力展示** —— BFU 下 activity 很可能起不来（Android 10+ 限制后台启动活动、
   BFU 没有解锁会话），所以绝不能让"能不能显示界面"决定越狱成功与否。
2. **状态放在设备保护存储** —— BFU 读不到凭据加密存储；`Jailbreak` 与 bundle 都在 device-protected。
3. **app 读不到 `/data/adb`**（untrusted_app 无规则）⇒ 成败由 payload 写 `status`（`key=value` 行）到
   app 设备保护目录，app 轮询该文件。
4. **一次成功即解除武装**，避免每次开机都自动跑。

## 四、还没做的（诚实清单）

1. **payload 侧的部署阶段**：`main.c` 的 root script 还没接 `GHOSTLOCK_MAGISK_BUNDLE`
   （即"拿到 root 后跑 `install.sh` 并写 status"这一段）。这是**下一个要写的东西**。
2. **②的 deny 写入**（官方管理器存在时）。
3. **app 域下 exploit 的 flag 组合未复验**（`runner_env` 目前用的是 shell 流程验证过的那套；
   09-30 记录显示 app 域当时用的是另一套，必须重跑确认）。
4. **构建/装机验证**：`assembleDebug` 正在跑；装机与 BFU 自启链路需要一次真机验证。
