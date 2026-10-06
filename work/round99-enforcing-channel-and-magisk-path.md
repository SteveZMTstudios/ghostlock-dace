# Round 99 — enforcing 下的 `su` 通道：我们找到了什么，以及怎么接 MagiskSU

用户提问（2026-10-03 03:2x）：**enforcing 的 su 连接方式我们找到了吗？这关系到后续怎么接上 magisksu。**

## 一、三条路，状态分清楚

| 路线 | 状态 | 依据 |
|---|---|---|
| **A. socket（我们原来的 `glroot.sock`）** | **结构性不通**（在当前标签下） | AVC 是 `{ write } ... tclass=sock_file tcontext=u:object_r:shell_data_file:s0`。检查的是 **socket 文件本体的类型**与客户端域的关系，**监听者是谁不进入判定** ⇒ 换监听者域无效。 |
| **A′. socket + 换标签** | **从未枚举** | 需要 root 一次 + 在 permissive 窗口里对 socket 逐个 `setxattr` 候选类型，再回 enforcing 试 `connect`。**这是我们唯一没做过的 socket 变体。** |
| **B. 文件类通道** | ✅ **已找到、已实现（gl166）** | shell 对 `shell_data_file` 的 **file 类**有 rw（实测可建/写/读/删）；payload 在 **permissive 窗口 `open()` 一次并终身持有 fd**，之后只用 `pread`/`write`（SELinux 只在 open 判权）。约束：**通道诞生于 permissive 窗口**——enforcing 下 payload 连目录 `search` 都被拒。 |
| **C. 改策略（live policy patch）** | **没做，但是 Magisk 的本质** | 一次 root 后往 live policy 注入 `allow shell <type>:sock_file { read write getattr }` + 需要的 type_transition，之后 enforcing 下通道合法可用，重启失效。工具形态：Magisk 的 `magiskpolicy --live`，或自建 sepolicy-inject 式工具。 |

## 二、这正是"接 MagiskSU"的答案

**MagiskSU 能在 enforcing 下工作，不是因为它找到了一个"恰好允许"的标签，而是因为它把规则改了**：
`magiskinit` 在启动时替换 init、对内核 policy 打补丁，并为 `shell → magiskd` 显式加上
`allow` 规则与自己的类型。所以：

- 我们**不该**把自己的通道硬做成"策略合法"的长期方案 —— 那是在跟一套已经被 Magisk 改过的规则搏斗；
- 我们的文件通道（B）的正确角色是 **bootstrap**：零策略改动就能用，足够从"内核里的 root"
  走到"Magisk 装上并跑起来"；
- shim 里的顺位（先 `exec /data/adb/magisk/su` / `/data/adb/ksu/bin/su` / `magisk su`，
  失败才回落到我们的通道）**就是这个 takeover seam**，形状是对的。

## 三、设备现状（本轮实测，直接影响 handoff 方案）

| 项 | 值 | 含义 |
|---|---|---|
| `ro.product.cpu.abilist` | `armeabi-v7a,armeabi` | 用户空间**只有 32 位**（KernelSU 的 `ksud` 动态 arm64 跑不起来的同一个原因） |
| `/data/adb` | 存在 | **stock 目录**（AOSP 的 `init.rc` 就会创建，Magisk 只是复用它）⇒ **不能**当作"装过管理器"的证据。用户 03:24 指出，我的"残留目录"判断是错的 |
| 管理器 app | **未安装**（`pm list packages` 无 magisk/kernelsu/weishu/topjohnwu 匹配） | 没有可用的 root 管理器 |
| 进程 | 无 magiskd / ksud | 没有正在运行的 daemon |
| `ro.boot.verifiedbootstate` | **green** | 验证启动是绿的（stock 镜像未被改） |
| `ro.boot.slot_suffix` | 空 | **非 A/B** |

**由此推出 handoff 的三条实际选项**：

1. **一次性会话内 root（不装任何管理器）**：用通道 B 就够，`su` 在 enforcing 下可用；
   重启后需要重新 exploit。**零破坏性。**
2. **重启后仍 root（真正的 MagiskSU 接管）**：必须让管理器拿到 boot 集成点
   （Magisk 打 `boot.img` / KernelSU 的 init 集成）。但 `verifiedbootstate=green` + 非 A/B
   ⇒ **打补丁的 boot 镜像会破坏验证启动**，能否刷取决于 bootloader 是否可解锁。
   **这是破坏性操作，需要用户决定，我不会自己动。**
3. **中间路线（推荐）**：一次性用通道 B + **live policy 补丁**（路线 C），把需要的那几条规则
   注入；重启即失效，但满足了"enforcing 下有一条合法通道"，不刷机、不与策略搏斗。

## 四、下一步（都还没做）

- **C 路线的可行性**：需要一个能在 32 位用户空间跑的 `magiskpolicy --live`/等价物。
  Magisk 自带 `magisk32`，其 `su` 是脚本 —— **32 位用户空间未必是 Magisk 的障碍**（与 KernelSU 不同），
  但**必须用真实的 Magisk 包验证它的 `lib/` ABI**。目前设备上没有任何 Magisk APK 可取。
- **A′ 的枚举**：一次 root + permissive 窗口即可做完；只有在我们决定"不引入 Magisk"时才值得做。
- **通道 B 的端到端**：payload 真持锁 + `su -c id` = uid 0，需一次真实运行。
