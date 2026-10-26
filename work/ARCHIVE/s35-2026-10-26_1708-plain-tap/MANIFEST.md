# s35 — **3-0**（2026-10-26 17:08:19 点击点火）

第三发成功，APK 与 `s34` **逐字节相同**（即回退后的 02:16 那份）。

## 判据

```
uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
Permissive            ← 交接后 SELinux 仍未还原（已两次确认）
30.7:MAGISK:R
magiskd 进程数 = 2
payload: [+] root channel USABLE … / [*] [T+52543ms] exploit complete
```

## 这一发顺带测出来的两件事

### 1. 日志通路（文件 + tailer）**是好的** —— 逐秒采样

| 时刻 | 文件字节 | 屏幕最后一行 |
|---|---|---|
| 17:08:20 | 451 | `cpu pair: main=3` |
| 17:09:57 | 1,726 | `[settle] +100.0s` |
| 17:11:20 | 5,581 | `[spray] mm spray` |
| 17:11:40 | 18,145 | `=== W2: real_cred` |
| 17:11:54 | 24,655 | `<b> payload exited code=…` |
| 17:12:08 | 24,792 | `<b> finished rc=0` |

文件持续增长，屏幕一行不落跟到 `finished rc=0`；payload 自己退出（rc=0）。
⇒ **“屏幕停在 settle”不是必然的 tailer 停滞**，要么是 UI 侧行数上限/翻滚，要么是更早那个（未回退的）包。

### 2. `settle` 走满 175 s（CAP）仍然落地

从 +10 s 到 +175 s 都是 settle，最后按 180 s 上限放行，**结果照样拿到 root**。
⇒ **CAP 不是失败的判据**（与 10-24 res287 在 CAP 下取胜一致）。
