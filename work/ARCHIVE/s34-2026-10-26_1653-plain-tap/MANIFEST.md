# s34 — **2-0**：回退版 + 点击点火（2026-10-26 16:53:22）

回退（`2259092` + `97817bd`）后的源码重建产物与 `s33` 存档**逐字节相同**，
所以这一发验证的是"回退能不能复现成功" —— 答案：**能**。

## 点火方式（真实用户路径）

`work/tap-fire.sh`：`am start MainActivity` → 校验 `mFocusedApp` →
`uiautomator dump` 按文字找按钮 → `input tap 155 361` → 校验 payload 进程起来。
```
[16:52:58] attempt 1: button=[一键越狱] at (155,361)
[16:53:05]   the tap did not start a run
[16:53:15] attempt 2: button=[一键越狱] at (155,361)
[16:53:22] run started by the tap
```
（第一轮 UI 尚未渲染完、点击无效；重试机制兜住。）

## 判据

```
$ adb shell "su -c 'id; getenforce; magisk -v'"
uid=0(root) gid=0(root) groups=0(root) context=u:r:magisk:s0
Permissive                      ← ★ SELinux 没有还原（待修）
30.7:MAGISK:R

$ ps -A | grep magiskd
27578 magiskd

$ tail magisk-handoff.log        (16:57，本发新写)
-- (3) verdict --
magiskd=1
30.7:MAGISK:R
uid=0(root) … context=u:r:magisk:s0
```

payload 侧：`[*] [T+61693ms] exploit complete`

## 产物

| 文件 | 说明 |
|---|---|
| `app-release.apk` | 3,405,047 B，与 `s33` 逐字节相同；内嵌 .so = `cc06729b` |
| `recipe.env` | 29 键，未改动 |
| `native.log` | payload 逐步记录 |
| `magisk-handoff.log` | 交接自己的 transcript（16:57） |
| `verdict.txt` | 上面那三条命令的原始输出 |

## 结论

- **PoC 2-0 成立**（02:16 + 16:53），且第二发是**点击**触发的，不是 `am start RunActivity`。
- **交接后 SELinux 未还原**（`Permissive`）——这是三条后续接口里唯一"已经被验证为缺失"的一条。
  修复只需在交接成功后 `su -c setenforce 1`，位置在 `MagiskHandoff.run` 的 `ok` 分支。
