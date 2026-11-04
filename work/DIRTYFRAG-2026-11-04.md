# DirtyFrag 首次落地：原语在 dace 上成立（2026-11-04 21:15）

## 结果

```
11-04 21:15:16.497 I GhostLockDF: sent spi=373962114 encap=55764 sender=58721 off=8192
11-04 21:15:16.748 I GhostLockDF: df-probe rc=0
    old=41414141414141414141414141414141
  after=4449525459465241472d50524f424521  ok=true
```

`after` 解出来是 `DIRTYFRAG-PROBE!` —— 我们指定的 16 字节，落在了一个**只读打开的文件的页缓存**里。
执行者是普通 app（`untrusted_app`，无 CAP_NET_ADMIN、无 root、无 Shizuku），32 位用户空间，Android 13，内核 5.15.144。

## 怎么做到的（组件全在 `work/GhostLockApp`）

1. `DirtyFrag.kt`
   - `IpSecManager.openUdpEncapsulationSocket()` + `allocateSecurityParameterIndex(127.0.0.1)`
   - `IpSecTransform.Builder(...).setEncryption(CRYPT_AES_CBC, key32)`
     `.setIpv4Encapsulation(encapSock, senderPort)` → `buildTransportModeTransform(loopback, spi)`
   - **SA 由 netd/system_server 代装**，app 只碰自己的 UDP socket ⇒ 不需要 CAP_NET_ADMIN
   - IV 在 Java 里算：`iv = AES_ECB_DEC(key, old_block) XOR desired`
     （解密是 `P = D(C) XOR IV`，令 `C = 文件当前内容` 就能把明文精确写成 desired）
2. `dirtyfrag_jni.c`：64 KiB 测试文件、偏移 8192，`vmsplice(24B 头)` + `splice(file→pipe,16B)` + `splice(pipe→udp,40B)`
   报文 = `SPI(4) | Seq(4) | IV(16) | ciphertext(16)`，ciphertext 就是文件那一页，skb 的 frag 直接指向页缓存。
3. 内核回环收到后 `esp_input()` 原地解密 → 写进页缓存。

## 两个坑（都在 32 位上）

| 现象 | 根因 | 修法 |
|---|---|---|
| `splice: EINVAL` / `n=0` | bionic 的 `splice()` 要 `off64_t*`，armeabi-v7a 的 `off_t` 是 32 位，内核读到 8 字节里 4 字节是栈垃圾 | `off64_t o = off;` |
| 探针崩 `ArrayIndexOutOfBounds length=15` | 常量写短了 1 字节 | `DIRTYFRAG-PROBE!`（恰好 16） |

第一个坑用一个静态小程序在 shell 里复现（同一份调用在 `/system/lib/libc++.so`、`/apex/.../crash_dump32` 上同样失败/成功），
比反复重建 APK 快得多。**这类"看起来像文件系统不支持"的错，先怀疑 ABI 类型。**

## 现在的边界

- 原语只对**能读到的文件**有效（页缓存），不改变磁盘上的内容，重启即清。
- 还没做的：把 shellcode 写进会被 root 进程执行到的位置。候选：
  - `init`（NEEDED libc++.so，重定位引用 `sentry` 3 处）→ 拿到 `u:r:init:s0` 的代码执行；
  - `crash_dump32`（引用 sentry 2 处）→ 可**按需触发**（崩一次 app 就拉起一次），但域权限弱。
- DFRoot 走的是"crash_dump 写 .ko → init 里 insmod"，我们未必需要模块：如果 init 域能 `setenforce 0`，
  目的（permissive + magisk）就到了，能省掉整个 LKM 和 KMI 匹配问题。

## 复现（一条命令）

```sh
adb logcat -c
adb shell am start -n io.github.ghostlock.dace/.MainActivity --ez dftest true
adb logcat -d -s GhostLockDF | grep df-probe
```

---

# 8. 干净开机复验（21:47，无 root、Enforcing）

重启后 `su` 不存在、magisk 进程 0 个、`getenforce` = Enforcing，同一条命令仍然成立：

```
df-probe rc=0 old=4141... after=4449525459465241472d50524f424521 ok=true
```

⇒ 原语不依赖 root 会话，也不依赖 Magisk 打过的策略。

顺带修掉一个真 bug：重启后设备仍锁着，CE 存储 `/data/user/0/...` 还不存在，
`ctx.filesDir` 建文件直接 ENOENT 把线程打死（21:41 那次）。改用
`createDeviceProtectedStorageContext().filesDir`——本来也不该依赖用户解锁。

# 9. 「日后可能要什么」——重启前抓取的清单

| 东西 | 位置 | 为什么以后要 |
|---|---|---|
| stock 策略全文（60 643 行） | `work/dirtyfrag/stock_rules.txt` | 之前所有结论都基于打过 Magisk 补丁的活策略；这份是干净开机的真实规则 |
| 谁 map 了 `libc++.so` | 见下 | 决定毒 `sentry` 会命中谁 |
| `libbase.so`、`plat_file_contexts`、`vendor_file_contexts` | `work/dirtyfrag/pull_*` | 备选 hook 目标与标签表 |

`libc++.so` 的映射者（pid / comm / domain）包含 **1 init / 137 vendor_init / 139 ueventd /
adbd / installd / gatekeeperd / surfaceflinger / traced / storaged** 等——
也就是说毒 `sentry` 确实能落进 `u:r:init:s0`，这一点从"猜"变成了"列表里有"。

# 10. 提权面的死路（全部基于 stock 策略与挂载实测）

1. `module_load` 只有四条：`vendor_modprobe`(vendor_file, system_dlkm_file)、`vendor_init`(vendor_file)、
   `ueventd`(vendor_file)。**没有 target=kernel 的规则** ⇒ 内存里的 `init_module(buf)` 对谁都不成立。
2. **没有任何域能写 vendor_file**；`/vendor`、`/system_dlkm` 都是 `ro` 挂载；
   `untrusted_app` 连读都读不到（实测 FileNotFoundException）。
3. `vendor_file` 不在 `contextmount_type` 里，`init` 也没有 `relabelto vendor_file`
   ⇒ "init 挂个 tmpfs 用 context=vendor_file 骗过 module_load" 也不成立。
4. `init` 的 security 类只有 `{ compute_av compute_create }`：**没有 setenforce、没有 load_policy**。
5. 唯一通的一环：`allow init vendor_modprobe process { transition ... }`——DFRoot 的 setexeccon 那步在 dace 上是允许的，
   但我们没有可加载的模块文件。

⇒ 结论：DirtyFrag 在 dace 上能把代码执行送进 root 域，但**送不到内核**；
而到不了内核就改不了 `selinux_state`、也 load 不了策略。要拿 magisk 还差一个内核原语。
