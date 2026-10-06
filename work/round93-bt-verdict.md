# Round 93 — 蓝牙结论（有现场证据，不再靠推理）

采集时间：2026-10-02 23:5x，原始证据存 `work/bt-evidence-20261002.txt`

## 1. 症状（设备正在发生的事）

`dumpsys bluetooth_manager`：

```
Bluetooth Status
  enabled: false
  state: OFF
Enable log:
  10-02 23:48:01  Enabled  due to APPLICATION_REQUEST
  10-02 23:48:03 Disabled  due to CRASH
  10-02 23:48:05  Enabled  due to RESTARTED
  10-02 23:48:05 Disabled  due to CRASH
  ...（一路 CRASH / RESTARTED 循环）
```

即：**每次尝试开蓝牙 → 栈立刻 abort → 被 RESTARTED → 再 abort**。服务进程只剩
`android.hardware.bluetooth@1.0-service-qti`（HAL），`com.android.bluetooth` 起不来。

## 2. 根因（logcat 现场，permissive=0 = 正在 enforcing 下被拒）

```
avc: denied { read }  comm="bt_stack_manage" name="bt_config.conf" dev="dm-12" ino=35797
     scontext=u:r:bluetooth:s0  tcontext=u:object_r:unlabeled:s0  tclass=file permissive=0
avc: denied { unlink } comm="bt_stack_manage" name="bt_config.conf" ... 同上
avc: denied { read }  comm="bt_stack_manage" name="bt_config.bak"  dev="dm-12" ino=35798
     scontext=u:r:bluetooth:s0  tcontext=u:object_r:unlabeled:s0  tclass=file permissive=0

E bluetooth: packages/modules/Bluetooth/system/gd/os/linux_generic/files.cc:172
   WriteToFile: unable to commit file from '/data/misc/bluedroid/bt_config.conf.new'
   to '/data/misc/bluedroid/bt_config.conf', error: Permission denied
E bluetooth: .../legacy_config_file.cc:39 Read: unable to open file
   '/data/misc/bluedroid/bt_config.conf', error: Permission denied
W bluetooth: .../storage_module.cc:172 Start: cannot load config ... using backup at bt_config.bak
W bluetooth: .../storage_module.cc:177 Start: cannot load backup config ...; creating new empty ones
```

dropbox 里 `com.android.bluetooth` 的 tombstone 与之对应，崩在
`bluetooth::storage::StorageModule::SaveImmediately()` / `Stop()` —— 写配置失败后的断言。

**一句话**：`/data/misc/bluedroid/bt_config.conf`（ino 35797）与 `bt_config.bak`（ino 35798）
**两个文件都成了 `u:object_r:unlabeled:s0`**。`u:r:bluetooth:s0` 既读不了也 unlink 不了它们，
于是配置永远写不下去（rename 到已存在且无权限的文件上失败）→ 断言 → SIGABRT →
CRASH/RESTARTED 循环 → 蓝牙永远 OFF。备份文件同样中招，所以连"用备份启动"这条退路也没有。

## 3. 为什么它们是 unlabeled（责任链）

inode 没有 security xattr 只有一个来源：**它被创建的时刻 `selinux_state.initialized` 读作 false**，
于是 `selinux_inode_init_security()` 不写 xattr。而 `initialized` 读 false 是因为 W1 的
8 字节 store 把「page 地址」写进了 `selinux_state`，字节 2 落在 `initialized` 上，
且该字段内核是按 **bit0** 判的 —— **偶数字节即 false**（详见 round91/92 与上游
`memory/payload_builder.cpp:99-103` 的原始注释）。

今天（10-02）确实有 5 次这样的窗口（`store bytes` 的 byte2 全为偶数）：

| 运行 | store bytes | byte2 |
|---|---|---|
| fire2 | `00 41 02` | `0x02` 偶 |
| fire3 | `00 41 76` | `0x76` 偶 |
| fire4 | `00 41 bc` | `0xbc` 偶 |
| fire7 | `00 81 4e` | `0x4e` 偶 |
| fire8 | `00 c1 10` | `0x10` 偶 |

内核侧的证明：本 boot console 里 180 条
`SELinux: security_sid_to_context_core:  called before initial load_policy on unknown SID N`
（只在 `!selinux_initialized()` 时打印，而 fire8 写进去的是非零的 `0x10`）。

⇒ 蓝牙这两个文件的**创建时刻落在上述某个偶数窗口内**，这与"10-02 这轮坏的"完全一致。
精确到秒的 mtime 需要 root 才能读（shell 对 `/data/misc/bluedroid` 无权限），**这一点我没有证据，不下结论**。

## 4. 修法（需要 root 或一个 permissive 窗口）

顺序不能换（理由见 round91 §3：`initialized` 为 false 时 `getfilecon()` 全失败，restorecon 会静默空转）：

```sh
# ① 让标签查找重新可用（修 initialized + 陈旧 policycap）
echo 0 > /sys/fs/selinux/checkreqprot
# 上游配方：dump policy → 补 byte 23 的 Android netlink 位(30/31) → load_policy（带 status 计数校验）
# ② 这时 restorecon 才真的有效（.conf 和 .bak 两个都要）
restorecon -R -v /data/misc/bluedroid
# ③ 兜底：残留的半成品与属主
rm -f /data/misc/bluedroid/bt_config.conf.new
chown "$(stat -c %u:%g /data/misc/bluedroid)" /data/misc/bluedroid/bt_config.conf \
      /data/misc/bluedroid/bt_config.bak 2>/dev/null
# ④ 上 enforcing
echo 1 > /sys/fs/selinux/enforce
```

脚本已备好：`work/btfix.sh`（含前后 `ls -laZ` 对照），gl155 的内建恢复已把 ①② 做进
`restore_selinux_through_root()`（顺序：reload → restorecon → enforce）。

## 5. 验收（**不需要 root**，我现在就能做）

```sh
cmd bluetooth_manager enable
sleep 10
# a) 不该再出现这些行：
logcat -b all -d | grep -E 'bt_config.*unlabeled|WriteToFile: unable to commit'
# b) 应看到：
dumpsys bluetooth_manager | head -5          # enabled: true, state: ON
# c) dropbox 不该再新增 com.android.bluetooth 的 tombstone
```

判据很硬：**只要 a) 里还有 `tcontext=u:object_r:unlabeled:s0` 的 bt_config 行，就是没修好**。

## 6. 预防（已落地）

`selinux_state.initialized` 的守卫已按上游判据改回 **bit0（拒偶数）**，
并去掉 `pselect_child_node` 开关（只按 stage 判定）——见 gl154/gl155 的
`util.c::prepare_good_kernel_page()` 与 `work/round92-poc-vs-upstream-drift.md`。
