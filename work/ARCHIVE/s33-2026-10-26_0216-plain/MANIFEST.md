# s33 — 零参数单发成功（2026-10-26 02:16:52 点火）

**这是“SRC 装完点一下”形状的那一发：没有任何运行参数、没有 POSTBOOT_WAIT、没有 runner_env 覆盖。**

## 判据（设备自己的回答，不是日志的自述）

```
$ adb shell "su -c id"
uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
$ adb shell "ps -A -o PID,NAME | grep magiskd"
20337 magiskd
```

hot.sh 的判定行：
```
[02:16:52] == fire (ovr=[]) ==
[02:20:45] RESULT=MAGISK after 180s id=[uid=0(root) … context=u:r:magisk:s0]
```
墙钟：点火 → root = **233 s**（含 settle 180 s）。

## 产物

| 文件 | 字节 | sha256（前 16） |
|---|---|---|
| `app-release.apk`（实测装的就是它） | — | `419eae578dfc2779` |
| 其中 `lib/armeabi-v7a/libghostlock64.so` | 2,487,392 | `cc06729bc47f195a`（= `work/gl268`，与 `s30` 存档逐字节相同） |
| `recipe.env`（29 键，未改动） | — | 见文件 |
| `native.log`（payload 逐步记录，366 行） | — | 见文件 |
| `hot.out`（harness 全量输出） | — | 含 `RESULT=MAGISK` 与判定依据 |

## 复现（三条命令，零参数）

```
adb install -r -d app-release.apk
bash work/hot.sh            # 它会自己 clean boot / 解锁 / 起 shizuku / 点火 / 判定
adb shell "su -c id"        # 期望 uid=0(root) … context=u:r:magisk:s0
```

## 这一发之前的两处 app 修复（都已在这份 APK 里）

1. `ShizukuJailbreak.kt`：shizuku 路补 `GHOSTLOCK_STATUS_FILE` / `GHOSTLOCK_PAYLOAD_LOG`
   （指向 app 私有目录）——交接不再依赖会卡死的日志 tailer。
2. `ShizukuUserService.kt`：`idleMs 180s → 420s`——不再把健康的 payload 当死的掐掉
   （01:20 实测：payload 在 spray 阶段被 “no payload output for 180s” 释放，结局 `exited=1`）。

**payload 一个字节没动**：`cc06729b` 就是 10-23/24 那五连成功用的同一份字节。
