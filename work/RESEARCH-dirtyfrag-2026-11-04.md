# DirtyFrag 研究简报（2026-11-04）

> 结论先行：**本机内核带这个洞，但从我们手上任何一个域都触发不了。**
> 它是"已经拿到 CAP_NET_ADMIN 的人的加速器"，不是"没有权限的人的入口"。
> 建议不转方向，继续 GhostLock。

## 1. 它是什么

两个独立的页缓存写（page-cache write）漏洞，合称 DirtyFrag：

| CVE | 子系统 | 引入 | 修复 |
|---|---|---|---|
| CVE-2026-43284 | xfrm ESP（IPsec） | 2017-01（`cac2661c53f3`） | mainline `f4c50a4034e6`（2026-05-08），stable 5.15.205/206 |
| CVE-2026-43500 | RxRPC（AFS 传输） | 2023-06 | 同上批次 |

机制一句话：`splice()` 把一个**只读文件**的页缓存页挂进 UDP socket 的 skb frag，
IPv4/IPv6 的 datagram 拼接路径**没有**给这个 frag 打 `SKBFL_SHARED_FRAG`，
于是 `esp_input()` 误判"这个 skb 是我私有的"，走 no-COW 快路径**原地解密**，
把攻击者可控的字节写进了那块页缓存。

- 不是竞态：没有时间窗、没有堆喷、没有 KASLR 泄漏，失败只返回错误码，不打 panic。
- 攻击者不需要知道 SA 的密钥：写入的字节来自 **ESN 的 `seq_hi`**（4 字节一段，明文头字段），
  HMAC 校验会失败，但"写"在失败前已经落地。这就是它比 Dirty Pipe 强的地方。
- 公开 PoC 已有（`sley-dirtyfrag.c`、Metasploit 模块），微软确认在野利用。

**受影响范围**（Ubuntu/GovCERT-HK 通告）：4.11–5.10.255、5.12–5.15.205、5.16–6.1.171、
6.2–6.6.138、6.7–6.12.87、6.13–6.18.28、7.0–7.0.5。

## 2. 本机的三项硬事实（全部来自本地存档，未上机）

配置来源：`work/attic/log/config.txt`（2026-09-24 从设备 `/proc/config.gz` 转储，
首行 `# Linux/arm64 5.15.144 Kernel Configuration`）。

```
CONFIG_INET_ESP=y            # ESP 路径编进内核
CONFIG_INET6_ESP=y
CONFIG_XFRM=y / CONFIG_XFRM_USER=y   # netlink XFRM 可用
CONFIG_NET_NS=y
# CONFIG_USER_NS is not set  # ← 关键：没有用户命名空间
# CONFIG_AF_RXRPC is not set # ← RxRPC 那条路（43500）不存在
# CONFIG_INET_ESPINTCP is not set
# CONFIG_INET_ESP_OFFLOAD is not set
```

内核 `5.15.144` 早于修复版 `5.15.205` 约 60 个 stable 版本，构建时间 2024-09，
而 CVE 披露于 2026-05 ⇒ **上游修复不可能在里面**（厂商等效回补未见证据；
5.15.144 的 esp_input 里 `skb_cow_data` 是 5.15 原有的通用 COW 分支，不是这次的补丁）。

vmlinux（`work/fw/vmlinux.elf`，符号完整）证实两条路径都在：

```
ffffffc0093e21a0 T ip_append_page        ← 拼接（pin）半边：存在
ffffffc00942f860 T udp_sendpage          ← 5.15 老路径，直接调 ip_append_page
ffffffc00947f98c t esp_input             ← 原地解密（write）半边：存在
ffffffc0094b9ae8 t xfrm_user_rcv_msg     ← 装 SA 的入口：存在
```

没有 `skb_splice_from_iter`：这台是 MSG_SPLICE_PAGES 之前的树，
所以 pin 半边走的是 `udp_sendpage → ip_append_page`，正是 CVE 描述的那条老路径。
（Android 14/6.1 上 `udp_sendpage` 被改成带 MSG_SPLICE_PAGES 的 `udp_sendmsg`，
而 honour 该 flag 的代码没回补，pin 半边反而断了；本机不是那种情况。）

## 3. 为什么我们触发不了

触发需要**两个**能力，缺一不可：

1. **装一条 XFRM SA**（`socket(AF_NETLINK, NETLINK_XFRM)` + `XFRM_MSG_NEWSA`）。
   `xfrm_user` 的 netlink 操作走 `netlink_capable(skb, CAP_NET_ADMIN)`，
   这是 **capability** 检查，不是 SELinux 检查 —— 所以**设备处于 permissive 也救不了**。
2. 我们的两个域：
   - `untrusted_app`（app 域）：capBnd 里没有 NET_ADMIN，且不在 bounding set 内（无法通过 exec 或 file cap 补回）。
   - `shell`（Shizuku 域，uid 2000）：公开探针在 Pixel 上实测 `capbnd=0x8000c0`
     （= SETGID|SETUID|SYS_NICE），NET_ADMIN 同样在 bounding set 之外。
3. 公开 PoC 靠 `unshare(CLONE_NEWUSER|CLONE_NEWNET)` 在新 userns 里当"root"拿 CAP_NET_ADMIN —
   本机 `# CONFIG_USER_NS is not set` ⇒ `unshare(CLONE_NEWUSER)` 直接 EINVAL，
   `CLONE_NEWNET` 无 CAP_SYS_ADMIN ⇒ EPERM。这条路物理不存在。
4. 备用路径 CVE-2026-43500（RxRPC，不需要 CAP_NET_ADMIN）——
   本机 `# CONFIG_AF_RXRPC is not set`，代码都不在。
5. `espintcp`（TCP_ULP）也走不了：`CONFIG_INET_ESPINTCP` 未编译，且它的 `setsockopt` 本身要求 CAP_NET_ADMIN。

**换句话：能把 DirtyFrag 打出去的人，已经不需要它了**（system_server / netd / network_stack
本来就持有 CAP_NET_ADMIN，才是能装 SA 的域）。

## 4. 如果哪天有用了

- 它是"放大器"：任何能给我们一个 **CAP_NET_ADMIN 域**（netd、system_server、或带 net_admin 的
  vendor 服务）的漏洞，都能被它升级成**确定性、不 panic** 的页缓存任意写。
- 页缓存在 Android 上的目标不是 setuid 二进制（Android 没有），
  而是"之后会被 root 进程 exec/mmap 的文件"：`/system/framework/*.jar`、
  `libselinux.so`、`app_process64` 等 —— 改的是已经在跑的 root 进程会执行到的那些页。
- 注意否定项：**重启会清掉被污染的页**（页缓存不在磁盘上），所以它天生只能做
  "会话级"效果——这一点倒是和我们的目标（会话级 magisk）同构。

## 5. 待测（设备连上后，全部只读，零成本）

```sh
adb shell 'grep Cap /proc/self/status'          # shell 的 CapBnd 是否含 bit12(NET_ADMIN)
adb shell 'unshare -U true; echo rc=$?'         # 预期 EINVAL，印证 USER_NS off
adb shell 'cat /proc/net/xfrm_stat'             # 只读；能读=/proc 未拦
```

app 域的对应判据要在 app 里跑（`capget` + `socket(AF_NETLINK, NETLINK_XFRM)` 的 errno），
但结论已由配置项决定，这一条只用于把"没验证"变成"已验证"。

## 6. 公开工具链的说法（未验证，仅记录）

`lokey0905/rootWithoutUnlockBootloaderList` 提到两个把 CVE-2026-43284 做成 Android
temporary root 的工程：**DFRoot**（页缓存写 + 载入兼容内核模块）与 **GhostSam**
（同时集成 GhostLock 与 DirtyFrag）。其 README 声称支持 android12-5.10 / android13-5.15 /
android15-6.6 / android16-6.12，并列出 Galaxy S22/S26/Fold8 为目标。

**这是项目方的支持声明，不是独立复现**；而且任何"免解锁 temporary root"方案必然要回答
上面第 3 节那三个 gate（CAP_NET_ADMIN / userns / RxRPC）。本机的 gate 全是关的。

---

# 7. 设备侧实测（2026-11-04 20:29，root 会话在场，全程只读 + 一次 loop 实验）

## 7.1 设备是纯 32 位用户空间 —— 链条必须按 32 位重做

```
ro.product.cpu.abilist = armeabi-v7a,armeabi
ro.zygote              = zygote32
/apex/com.android.runtime/bin/  -> 只有 crash_dump32，没有 crash_dump64
/system/lib64/                  -> 不存在；libc++ 只有 /system/lib/libc++.so (ELF32 ARM, 485524 B)
```

仓库自带的 `dfroot-android13-5.15.ko` 是 arm64 内核模块（内核是 aarch64，OK），
但**用户态三个 blob（splicehelper / shellcode / 应用 native 层）全部要重编 armeabi-v7a**，
`crash_dump64` 路径要换成 `/apex/com.android.runtime/bin/crash_dump32`（标签 `u:object_r:crash_dump_exec:s0`）。

## 7.2 hook 落点存在

```
init        NEEDED libc++.so（22 个依赖里有）
init        重定位里引用 sentry 3 处
crash_dump32 重定位里引用 sentry 2 处
libc++.so  _ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryC1ERS3_ @ 0x442c0 (W)
```

`std::__1::basic_ostream<char>::sentry::sentry` 是 **weak 符号**，且在 init 里被真正引用 —— 第 4 步的落点在这台设备上成立（32 位版）。

## 7.3 IpSecManager 这条路可用

```
service list -> 90  ipsec: [android.net.IIpSecService]
                120 netd: []
```

服务在，说明 app 通过 `IpSecManager` 给 socket 挂 transport 变换这条路在 Wear OS 上没被裁掉
（前提：app 侧要用 public API 实际跑一次确认，不是靠服务存在推）。

## 7.4 模块加载条件（配置）

```
CONFIG_MODULES=y  MODULE_UNLOAD=y  MODVERSIONS=y  MODULE_SIG=y  SIG_ALL=y
# CONFIG_MODULE_SIG_FORCE is not set      <- 未签名模块可加载（只 taint）
CONFIG_KPROBES=y  CRYPTO_CBC/AES/SHA256/HMAC/AUTHENC=y
```

仓库那个 `.ko` 的 `__versions` 段长度为 0、vermagic 是 `5.15.202-android13-5.15.202_r00-dirty`，
本机是 `5.15.144-android13-8-gc8ae98590581-ab151` ⇒ 必须
`finit_module(IGNORE_VERMAGIC|IGNORE_MODVERSIONS)`（要 CAP_SYS_MODULE，由被 hook 的 root 进程持有）。
模块只导入 7 个符号：`register_kprobe/unregister_kprobe/_printk/memset/snprintf/__stack_chk_fail/__ubsan_handle_cfi_check_fail_abort`。

## 7.5 已拷贝的样本（`work/dirtyfrag/`）

| 文件 | 大小 | 用途 |
|---|---|---|
| `init` | 1 684 852 | 确认 NEEDED libc++ 与 sentry 引用 |
| `libc++.so` | 485 524 | 32 位 hook 落点与偏移 |
| `crash_dump32` | 297 828 | 第 2 步的 bridge 目标 |
| `policy.bin` | 1 083 678 | 离线分析 SELinux（`/sys/fs/selinux/access` 在本机写不进去，rc=1） |
| `config-2026-11-04.gz` | 40 945 | 与 9 月存档 **sha256 完全一致**（bc3123f8） |
| `dfroot-android13-5.15.ko` | 13 504 | 符号/vermagic 分析 |

## 7.6 顺带查到的自有 bug：2c 的 SELinux 读数不可信

`/data/local/tmp/protect.log` 最后两段：

```
-- (2c) restore SELinux --
enforce_before=Permissive
sh: getenforce: inaccessible or not found
enforce_after=
```

同一次运行里 2b 全部 `RO: <dev>`、`boot_ro=1`（可信），但 2c 的"恢复成功"**没有任何读数**：
`getenforce` 第二次调用直接不存在。现在的 `enforce=1` 不能归因于 2c。
修法：2c 不要用 `getenforce/setenforce`，直接 `cat` / `echo` `/sys/fs/selinux/enforce`。

样本 sha256 前缀（完整值可用设备重取，命令见下）：

```
3e8537e4  init          60b4e35a  libc++.so      d4d02f56  crash_dump32
4b6e600f  policy.bin    bc3123f8  config.gz      027a2c6e  dfroot-android13-5.15.ko
```

重取（root）：

```sh
adb shell "su -c 'cp /system/bin/init /system/lib/libc++.so \
  /apex/com.android.runtime/bin/crash_dump32 /sys/fs/selinux/policy \
  /proc/config.gz /data/local/tmp/ && chmod 644 /data/local/tmp/{init,libc++.so,crash_dump32,policy,config.gz}'"
adb pull /data/local/tmp/init ./init   # 其余同理；注意 Git Bash 要 MSYS_NO_PATHCONV=1
```

## 7.7 更正：那个「RO 分区保护」拦不住 Magisk 的安装

设备上 `/data/adb/magisk/util_functions.sh` 的 `flash_image()`（406–419 行）写得明明白白：

```sh
if [ -b "$2" ]; then
  local img_sz=$(stat -c '%s' "$1")
  local blk_sz=$(blockdev --getsize64 "$2")
  [ "$img_sz" -gt "$blk_sz" ] && return 1
  blockdev --setrw "$2"                  # 416：先把我们设的 RO 解开
  local blk_ro=$(blockdev --getro "$2")
  [ "$blk_ro" -eq 1 ] && return 2        # 只有解不开才放弃
  eval "$CMD1" | cat - /dev/zero > "$2"  # 419：真正写进去
```

`install_magisk()`（431）→ `flash_image new-boot.img "$BOOTIMAGE"`（439）。

⇒ 用户点「安装」的后果：**Magisk 自己 `--setrw`，把我们的锁解开，然后照写。**
下一开机，锁着的 bootloader + AVB（`verifiedboot=green`）会拒绝这个 boot ⇒ 正是我们想避免的变砖。
「在 kernel 层让破坏性操作不可能」这个说法不成立：root 永远能清掉一个 bdev 标志位。

它仍然有效的场景只有：不会 `--setrw` 的工具、以及我们自己手滑。
真要挡住，只有两条路：
1. **备份 + 看门狗**：会话里把 boot/init_boot 读出来存 /data，root 循环每 ~2 s 比对前 4 KiB，变了就用备份写回；
2. **不给安装入口**：manager 只用它发 su，安装路径根本不暴露（最稳，但要改 UI/选型）。

## 7.8 让安装必然失败：把 by-name 指到 512 字节的 loop

`chattr` 不是缺指令（Toybox 0.8.6 有），是 devtmpfs 不支持 inode flag：

```
# chattr +i /dev/block/by-name/boot
chattr: read flags of '/dev/block/by-name/boot': Operation not supported on transport endpoint
```

而且即便支持，`+i` 保护的是 inode，不是块设备里的内容。

分区级 `blockdev --setro` 是真有效的（loop 分区实测：写入 `write error: Operation not permitted`，
0 字节落地）。它唯一的破口就是 Magisk 自己第 416 行的 `blockdev --setrw`。

「锁分区表」（BLKPG_DEL_PARTITION）**试过，否决**：删除表项确实成功（`ok del p6`，节点消失），
`add` 也能原样恢复；但 Magisk 的 `flash_image()` 在 `[ -b "$2" ]` 为假时走 `else` 分支——

```sh
else
  ui_print "- Not block or char device, storing image"
  eval "$CMD1" > "$2" 2>/dev/null
fi
return 0
```

也就是说它会把整张 boot 镜像当普通文件写进 `/dev`（tmpfs，等于内存），**并且返回 0 报成功**。
这条路会让设备看起来装好了、实际没写，还吃掉一份镜像大小的内存。已在真机 boot 分区上验证删除/恢复，
然后放弃该方案。

最终方案（已实测 6 条路径全部成功，随后恢复原状）：

```
by-name/{boot,init_boot,vendor_boot}  ->  512 字节文件上的 loop 设备
```

`flash_image()` 的第一条 guard 就命中：

```
[ "$img_sz" -gt "$blk_sz" ] && return 1
```

返回 1 = 安装直接失败，一个字节都不写；`blockdev --setrw` 对它无效（它不是 RO 标志，尺寸改不了）；
真实节点与 GPT 均未被触碰，重启时 ueventd 重建链接。

代码落在 `MagiskHandoff.kt` 的 step 2b2（`Jailbreak.protectBoot` 控制），编译通过，
下一次成功 handoff 自动生效。
