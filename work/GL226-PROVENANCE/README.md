# gl226 — 唯一一次拿到 live root 的 payload（单独存放）

本目录只放一件事：**2026-10-10 那次成功用的二进制，以及它成功的全部可核对证据与配置。**
目的是让任何人不必再"考古"，直接拿着它复跑。

---

## 1. 这个二进制是什么

| 项 | 值 |
|---|---|
| 文件 | `gl226`（本目录） |
| sha256 | `d583e92647962c60776abc7b0915685bdd95e8f01c5f2a3b4968a2a486ea7cb3` |
| 大小 | 2,483,440 字节 |
| 构建时间 | 2026-10-10 00:46（文件 mtime） |
| 工具链 | clang 18.0.1 / LLD 18.0.1（Android NDK r27 系，`.comment` 实测） |
| 架构 | ELF64 aarch64，静态链接（含 bionic） |

**它做到的事**（`evidence/verdict-LIVE-MAGISK-3.txt`，2026-10-10 01:42:07 抓取）：

```
=== LIVE SESSION MAGISK #3 ===
payload gl226 (owner-pool dedup)  harness afumagisk-1010_010628 attempt 8/12
BL locked=1   enforce=Permissive
su -c id -> uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
magisk -v -> 30.7:MAGISK:R
magiskd x1 (pid 27167, root, u:r:magisk:s0)
shim: stages post-fs-data/service/boot-complete rc=0; stub.apk CONSUMED_ok
shim: magic-mount inodes MATCH (/debug_ramdisk/magisk ino=12 == /product/bin/magisk ino=12)
shim: su policies uid=2000 Allow; root-caller su rc=0
```

`evidence/root-channel.txt`：`pid=10647 uid=0 euid=0 gid=0`，`uid=0(root) … context=u:r:magisk:s0`。

---

## 2. 那次运行的配置（权威来源：`evidence/recipe.env` + `evidence/gl.log`）

payload 自己打印的构建配置：

```
[+] build config pid=4087 label=ghostlock_dace slide=pselect main=pselect route=multicast mcast_off=96
```

`recipe.env` 里**实际生效**的关键值（这是运行时配方，不是我的推测）：

| 键 | 值 | 备注 |
|---|---|---|
| `GHOSTLOCK_FLUSH` | `0` | BFU 那份是 1，AFU 必须是 0 |
| `GHOSTLOCK_TASK_LEAK` | `1` | 允许泄漏"当前 task"作为 owner |
| `GHOSTLOCK_PRESTEAL` | `0` | |
| `GHOSTLOCK_PAIRS` | `48` | |
| `GHOSTLOCK_SETTLE` | `1` | |
| `GHOSTLOCK_MAX_ATTEMPTS` | `5` | |
| `GHOSTLOCK_HANDOFF` | `magisk` | |
| `GHOSTLOCK_CORE` | `3` | **main 必须绑核 3**（见 §5） |

其余默认值见 `evidence/recipe.env` 全文（98 个 `KEY=VALUE`），以及
`../afu-magisk-hunt.sh` 里的 `RK="…"`（那次就是这条命令打出来的）。

---

## 3. 关于"源"：能做到什么，做不到什么（直说）

**做不到**：从二进制里"反出 C 源码"。`gl226` 带 DWARF，但经核查**只有 bionic 的调试信息**
（`.debug_line` 里全是 `libc/…`、`scudo/…`），payload 自己的 `src/core/*.c` 是 `-g0` 编的，
没有行号表，也没有 `.symtab`。所以拿不到源码文本。

**也做不到**：直接 `git checkout` 出当年的树。git 里 2026-10-10 前后**没有提交**——
最后一次提交是 `62374ed`（2026-10-08 12:01），而 gl226 是 10-10 00:46 构建的。
`git fsck --unreachable` 也确认没有 10-09/10-10 的悬空提交。

**已经做完的补救**（细节见 `RECONSTRUCT.md`，含全部检索记录）：

- `src-62374ed/` = 最后一次提交（10-08 12:01）的**逐字节导出**，作为重建基线（66 个文件）。
- 注意 `62374ed` 里**没有 `config.h`**：当时旋钮全走运行时 `recipe.env`，这正好对应 §2。
- 可量化的差距见下。

**做得到**：用二进制里的行为指纹（169 条字符串）去比对候选源码树：

```
指纹 169 条：在 62374ed 源码里逐字出现 161 条
             只在 10-08 之后才出现 4 条（都是 W3 的 aim-delta / mode-only）
             两棵树都没有 4 条（3 条是内嵌 shell 片段，1 条是 DWARF 变量名）
```

那 4 条 W3 的痕迹，最早出现在提交 `10c50c7`（2026-10-15 快照）里 ——
也就是说：**gl226 = `62374ed` + 一份 W3 改动**，差距是**有界的、可枚举的**，
不是"三千多行漂移"。

### 重建配方（可复核的路径，容忍度用指纹而不是 sha）

```bash
cd work/tools/ghostlock-app
git checkout 62374ed -- src/          # 回到 10-08 的源码
git show 10c50c7 -- src/core/main.c | grep -n "W3 aim delta\|W3 mode-only"   # 取出那两处 W3 改动
# 手工合入后构建，然后比对指纹，而不是比对 sha：
strings -a <新二进制> | grep -aE "GHOSTLOCK_|mcast|W3" | sort -u > /tmp/new.txt
comm -23 STRINGS-behaviour.txt /tmp/new.txt      # 应当为空或只剩 libc 噪声
```

**不要**用 sha256 相等当验收：`gl226` 是 2,483,440 字节，而从 `62374ed` 干净重建出来是
2,401,440 字节（2026-10-16 实测，差 82,000 字节）。这 82 KB 更可能来自链接进来的
bionic 调试信息/工具链版本，而不是业务代码 —— 这也是为什么验收要用**行为指纹**。

---

## 4. 复跑：直接用这个二进制，不要重编

```bash
adb push gl226 /data/local/tmp/gl226      # 必须先 export MSYS_NO_PATHCONV=1，否则路径会被 Git Bash 改写
adb shell "sha256sum /data/local/tmp/gl226"   # 必须是 d583e926…
# 然后用 work/afu-magisk-hunt.sh 的 RK= 那条命令（GHOSTLOCK_CORE=3;GHOSTLOCK_HANDOFF=magisk;…）
```

⚠️ **不要用 `adb shell` 直跑 payload**：shell 域能跑不代表 app/shizuku 域能跑，
success 那次是走 app + shizuku 的（`uid=2000 u:r:shell:s0` 的 shizuku 子进程里 EXEC）。

---

## 5. 那次为什么成（有实测支撑的部分）

- `GHOSTLOCK_CORE=3`：被 free 的 order-2 slab block 停在**执行 free 的那个 CPU 的 PCP**，
  而弹回它的 skb frag 分配发生在**调用 `sendmsg()` 的 CPU**。main 绑 3 ⇒ 同一个 PCP ⇒ 交接成功。
  main 在 0 时的失败签名是 `fake_lock = page+0xE80`（第 4 个 mm_struct 的 `+0x280`），
  `x0` 读出用户态 `AT_*` 指针。**这是本设备唯一一次成功里我从未传过的键。**
- `enforce=Permissive` + `u:r:magisk:s0`：SELinux 先被写成 0，cred 再换，
  最后由 magisk shim 把上下文落到 `u:r:magisk:s0`。

---

## 6. 目录内容

```
gl226                      二进制本体（sha 见上）
gl226.sha256               校验值
STRINGS-behaviour.txt      行为指纹 169 条（用于比对任何重建版本）
evidence/recipe.env        那次运行的完整配方（98 个 KEY=VALUE）
evidence/gl.log            payload 全量日志（含 build config / W1 / W2 / witness / doors open）
evidence/native.log        原生层日志
evidence/verdict-LIVE-MAGISK-3.txt   成功判定（su/magisk -v/magiskd）
evidence/root-channel.txt  root 通道自证
evidence/regime.txt        运行时的 boot_id / memfree / enforce
evidence/magisk-shim.log   magisk shim 的挂载与 su 策略
```
