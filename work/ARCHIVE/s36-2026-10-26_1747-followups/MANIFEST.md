# s36 — 三条后续接口全部实测成立（2026-10-26 17:47:48 点火）

判据全部来自设备自己的回答，不是日志自述：

## ① 交接后还原 SELinux

```
$ su -c 'getenforce'
Enforcing
# transcript: enforce_before=Permissive   →  之后 Enforcing
```
**怎么修的**：原先 payload 的 restore agent 跑在通道建立之前就放弃（`SELinux restore through root FAILED (enforce=0 checkreqprot=1)`），
而 app 里用 `su` 也不行（Magisk 的 policy 表按 UID，只写了 manager 的 UID，本 app 被静默拒绝）。
最终把 `setenforce 1` 放进**通道命令本身**（以 root 执行）——`MagiskHandoff.run()` 的 step (2c)。

## ② boot 分区只读（Magisk 保护）

```
$ blockdev --getro /dev/block/by-name/boot        → 1
$ blockdev --getro /dev/block/by-name/init_boot   → 1
# transcript: 10 个设备 RO:
  RO: /dev/block/by-name/{init_boot,vbmeta,vbmeta_system,dtbo,recovery}
  RO: /dev/block/bootdevice/by-name/{同上}
  boot_ro=1
```
**为什么以前从来没生效**：这段逻辑原本在 `from_app.sh` 里，而 assembler **只在 runtime 不存在时才跑**
（`if [ ! -x $M/magiskpolicy ]`）⇒ Magisk 装好后永远跳过（`magisk-deploy.log` 是 0 字节就是证据）。
现在它作为交接的 step (2b) **无条件执行**（受 `Jailbreak.protectBoot` 开关控制）。

## ③ 软重启（`ctl.restart zygote`）

```
$ su -c '(sleep 1; setprop ctl.restart zygote) &'
$ sleep 45; su -c 'id'; uptime
uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
 17:53:09 up 9 min          ← 框架重起，设备没有重启
```
**根还在。** UI 上的按钮原先第一步就要求"有活的 root 通道"，而 payload 结束就跑完了 ⇒ 永远弹"已取消"；
现在它先试 `su`（`JailbreakActions.suExec`），通道只作为后备。

## 判据收紧（同批）

`ok = suOk || ver != null` → `ok = magiskd >= 1 && suOk`。
`magisk -v` 打印的是二进制里的版本号，**magiskd 死了也照样打印**，不能用来声明成功。
