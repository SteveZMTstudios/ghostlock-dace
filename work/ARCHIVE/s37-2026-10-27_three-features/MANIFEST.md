# s37 — 含三项能力的版本（boot 保护 / SELinux 复位 / 软重启走 su）

源码 = `d5b7b29`（`f1d62d1` + runner_env 转发），**这是 master 当前状态**。

```
apk md5 = b34ec36a…      dex = 6aa37e1e      payload .so = cc06729bc47f195a
```

三项能力的位置：
- **boot 冻结**：`MagiskHandoff.kt` 交接命令 step (2b) —— `blockdev --setro` 六个分区
- **SELinux 复位**：step (2c) —— `setenforce 1` + `getenforce` 读回
- **软重启**：`JailbreakUi.kt` `softReboot()` 先试 `su -c '(sleep 1; setprop ctl.restart zygote)'`

**验证记录**：2026-10-26 17:47 那一发（`ARCHIVE/s36-...`）实测
`getenforce`=Enforcing、`blockdev --getro boot`/`init_boot`=1、zygote 重启后 `su` 仍在。
**但那一发的 APK 没有存档**，本文件是事后用 `d5b7b29` 重建的产物（dex 与任何已存产物都不同，见 handoff §12）。

**注意**：该版本的落地率**未做统计**（只有 1 发）。已存档的 4 次成功用的是 s33，**不含**这三项。
