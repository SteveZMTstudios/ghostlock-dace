# 里程碑：magiskd 起来了（落在 `u:r:magisk:s0`）+ 分区写保护交付

日期：2026-10-05 · 设备 `C101X36101815`（dace / TMDB.240925.002 / 内核 ab151 / BL 锁定）
本次会话全部证据：`work/bench-2026-10-05_stage1..5/`、`work/bench-2026-10-05_magisk/`

---

## 一、Steve 的第 2 项要求：分区写保护 —— **已交付并实测验证**

```
[protect] boot=1 init_boot=1 vbmeta=1 dtbo=1 recovery=1
[protect] VERDICT: boot+init_boot read-only at the block layer -- a mis-click on Install/Uninstall fails with EPERM
[protect] control(must all be 0): userdata=0 persist=0 cache=0 metadata=0
```

- 由 `work/glstage.sh` 调用 `work/tools/magisk_from_app.sh --protect-boot` 完成，
  **挂在唯一的 permissive 窗口里**（`restore_selinux_through_root()` 的 `su -c`）⇒ **每次拿到 root 会话自动上锁**。
- 两条路径都设了：`/dev/block/by-name/*` 与 `/dev/block/bootdevice/by-name/*`。
- **`control` 行全 0** ⇒ 没碰承载 `/data` 的 `userdata`，也没碰已挂载的 `persist/cache/metadata`。
- ⚠️ 过程中我犯过一次过界：v1 脚本"跳过已挂载分区"的写法被**换行**破坏
  （`MOUNTED=" $(mounted_names) "` 而 `mounted_names` 返回换行分隔），
  导致 `persist/cache/metadata` 也被设了 ro。后果有限（fs 写路径不查该标志、标志重启即清），
  但已改为**直接委托工具的窄名单**，并加 `control(must all be 0)` 作为回归判据。

## 二、magiskd：**起来了，而且在正确的域** —— 四条件配方

```
11474 root  magiskd  u:r:magisk:s0
/debug_ramdisk/.magisk/device/socket   u:object_r:magisk_file:s0
/debug_ramdisk/.magisk/device/log      u:object_r:magisk_log_file:s0
magisk -v -> 30.7:MAGISK:R
/cache/magisk.log: Magisk 30.7(30700) daemon started / * Device API level: 33
```

**四条件，每一条都是踩出来的**（前三条只要缺一条，daemon 都只吐同一句话 `Start daemon on magisk tmpfs`）：

| # | 条件 | 怎么发现的 |
|---|---|---|
| 1 | **magisk tmpfs 必须存在**：`mount -t tmpfs tmpfs /debug_ramdisk` + `mkdir .magisk/device` | 二进制里有 `Start daemon on magisk tmpfs` / `.magisk/device/socket` / `/debug_ramdisk/.magisk`；设备上这三处**都不存在**。`/debug_ramdisk` 是**只读根 fs 上的空目录**（不在 `/proc/mounts`），所以要在它上面**叠一个 tmpfs**（mount over 只要求挂载点存在）。这正是 `magiskinit` 开机做的。 |
| 2 | **策略里要有 Magisk 规则**：`magiskpolicy --magisk --live` | 否则 `runcon u:r:magisk:s0` 直接 `Invalid argument`（域不存在）。 |
| 3 | **daemon 必须从 tmpfs 上启动**：`$MT/magisk`，不是 `/data/adb/magisk/magisk` | 同一次窗口内 5 变体对照：`/data/adb/magisk/magisk` 失败，`/debug_ramdisk/.magisk/magisk` 成功。`magiskinit` 也把运行时拷到 tmpfs 上再跑。 |
| 4 | **`MAGISKTMP=<tmpfs>` + `runcon u:r:magisk:s0`** | 真机安装靠 `.rc` 里的 `seclabel u:r:magisk:s0` 显式指定域；运行期等价物就是 `runcon`。（`magiskpolicy` 里没有可搭的 `type_transition`。） |

**且 `magisk su` 对 root 调用者已经能用**：

```
MAGISKTMP=… magisk su -c 'id'
→ uid=0(root) gid=0(root) … context=u:r:magisk:s0     rc=0
```

## 三、还差什么：`su` 的**管理员签名闸门**

从 shell（uid 2000）调用被拒，**magiskd 自己说出了原因**：

```
E : pkg: APK signature mismatch: /data/app/~~7fn…==/com.topjohnwu.magisk-…/base.apk
W : su: request rejected (2000)
```

- magiskd 通过 **Magisk app 的 APK 签名**来授权 `su`；它判为"签名不符"。
- **光插策略行不够**：已写 `policies(uid=2000, policy=1, until=2147483647)` 并重启 magiskd，仍被拒。
- ⇒ 下一步要查的是：magiskd 期望的签名从哪来（`stub.apk` 的密钥 vs DB 里的记录 vs 已装 APK 实际签名），
  以及**已装 APK 是否被重签过**（宿主侧可用 `apksigner verify --print-certs` 对照）。

## 四、一个必须报告的设备状态事件

会话中途发现 **Magisk app 从设备上消失了**（`pm list packages` 无 `com.topjohnwu.magisk`、
`/data/app/*/com.topjohnwu.magisk*` 不存在）。

- **已排查：不是我方脚本干的** —— 全部脚本里没有 `pm uninstall` / `pm hide` / `rm -rf /data/app`。
- 最可能是**长时间 permissive 的连锁后果**：代码注释早就警告过"enforce=0 + checkreqprot≠0
  ⇒ audit 洪水 ⇒ logd/auditd 饱和 ⇒ system_server watchdog 每 2–12 分钟重启"。
  确实观察到 `pm` 与 `/data/app` 读取异常。
- **已处置**：① 立刻 `echo 1 > /sys/fs/selinux/enforce` 恢复 enforcing；
  ② 用工作区里的官方 `Magisk-v30.7.apk`（11,613,864 B，**与消失前那个 base.apk 同尺寸**）重装，
  `pm path` 已恢复。
- **恢复后健康门**：`Enforcing`、蓝牙 `state: ON` / `crashed 0` / l2cap `LST_CONNECTED`、
  `system_server`+`zygote` 在、未重启。
- **教训**：permissive 窗口要按"分钟"计，不能按"小时"计。**调试完必须立刻恢复 enforcing。**

## 五、本轮修掉的真 bug（都不是"加约束"，是改根因）

1. `magisk_from_app.sh`：窗口里 `pm path` 不可用（root 子进程在 `kernel` 域，连不上 servicemanager）
   ⇒ 第 0 步 `die()`，`--protect-boot`/`--apply-policy` 全没跑。**加磁盘布局回退** `/data/app/*/<pkg>*/base.apk`。
2. **`hunt.sh` 的配方推送一直是失败的**：脚本 `export MSYS_NO_PATHCONV=1` 之后又用 `adb push /tmp/hunt.recipe`
   ⇒ adb 拿字面路径找不到文件，`>/dev/null 2>&1` 吃掉错误 ⇒ **设备上一直是旧 recipe.env，
   `GHOSTLOCK_PAIRS` / `GHOSTLOCK_KEEP_PERMISSIVE` 从未生效**。改为暂存 `$ROOT/.hunt.recipe` +
   **push 后强校验**（`1 file pushed`、行数相等、每个覆盖键 grep 得到；否则 `REFUSING` 退出）。
3. `main.c`：`>>"$HOME_DIR/gl.out"` 在 `su -c` 里 `HOME_DIR` 未导出 ⇒ `>>/gl.out` ⇒ 只读 fs 报错。改字面路径。
4. `glstage.sh` 守卫改**原子锁**（`mkdir`）；并加 **exec 自检**（`uname -r` 的 rc），
   把"神秘一行报错"变成一行明说。
5. `hunt.sh` 判据 bug：设备离线被当成 boot_id 变化，白烧 3 发 ⇒ 加 `wait_device()` + `is_bootid()`。

## 六、下一步（依赖本配方）

1. 装回 app 后**先查签名闸门**（`apksigner verify --print-certs` 对照已装 APK 与 `stub.apk`），
   目标是让 uid 2000 的 `su` 通过 ⇒ 才有**enforcing 下可用的 root**。
2. 然后才做 **zygote 软重启**（`kill -9 $(pidof zygote)` 或 `setprop ctl.restart zygote`），
   三条前置判据：①magiskd 的域 ②`system_server` 恒为 1 ③新 app 进程 `mountinfo` 能看到模块。
3. 全程按上游门禁记率（同构建 + 冷机 + 复跑），单发不作为归因依据。
