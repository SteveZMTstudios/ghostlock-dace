# 四局 UI 按钮实测：1 胜 3 负 的真实差异

> Steve 质疑「一胜三负看起来不对」。这个质疑是对的——我上一轮把它写成
> 「reclaim 抽签」违反了项目纪律（memory：**不承认偶然失败**）。
> 本文只列可核对的量，结论留给判据。

## 双样本对照表

| 项 | res286/287/288/289（10-24，5 胜中的 4 局） | shot1–4（10-25，UI 按钮） |
|---|---|---|
| 触发方式 | `hot.sh` → `am start .RunActivity --es route shizuku` | 手点主按钮 → `ShizukuJailbreak.launch` |
| **APK 形态** | **`app-debug.apk`（未混淆）** | **`app-release.apk`（R8 + shrinkResources）** |
| payload | gl268（2487392 B） | gl268（同一 sha256 `cc06729bc47f195a`） |
| recipe | 29 键 | 29 键 + app 侧 5 个（`env applied: 38 keys`） |
| trim 前 MemFree | 15.9–27.0 MB | 27.9 MB（shot1） |
| **trim 后 MemFree** | **301 788 – 322 736 kB** | **170 916 kB**（shot1） |
| settle 判据 | `cpu-kwork-ji/s`，11–14 | `cpu-kwork-ji/s`，4（shot1） |
| W2 阶段 churn | 8–223（res287: 140/24/33） | 8–24（shot2: 24/8/24） |
| W2 阶段 memfree | 121–209 MB | 152–156 MB |
| 结果 | 3 胜 1 负（唯一负是 res286 的 5×MISS） | 1 胜 3 负（1×5MISS + 2×panic） |

## 已排除的项（有数）

- **W2 阶段内存**：历史 121–209 MB，今天 152–156 MB，**完全重叠** ⇒ 不是差异。
- **cpu pair**：两边都是 `main=3 consumer=0`（`GHOSTLOCK_CORE=3` 生效）。
- **payload 二进制**：`cc06729bc47f195a` 逐字节相同。
- **`pagetype unreadable`**：所有局都有（shot1=1, res287=1, shot2=5）⇒ 常态，不是差异。
- **settle 判据/阈值**：两边同一条 `cpu-kwork-ji/s`，历史还有过 `[CAP]`（res287）却赢。
- **页闸门**：两边 `prepare_kernel_page ok attempt=1`，没有重试。

## 剩下的两个差异

### 1. 空闲内存基线少 130–150 MB（确定，方向待定）

```
res286  15856 -> 322736
res287  27044 -> 312096
res288  25132 -> 308640
res289  20408 -> 301788
shot1   27936 -> 170916      ← 今天
```

差 ~140 MB。可能是 app **热态**（我已操作界面很久，Compose/JIT/图片缓存全在）
对比 hot.sh 的 `am force-stop $PKG` 冷启动。

⚠ 方向与 memory 里那条「深水区（空闲多）目标轮不到、浅水区（空闲少）轮得到」**矛盾**：
按那条应有 171 MB 更容易，实测反而更差。**所以该条记忆的适用性要重估，不能直接套。**

### 2. APK 形态：debug vs release（确定，未验证影响）

`hot.sh:19` 硬编码装 `app-debug.apk`；UI 测试装的是我 R8 后的 release（5.78 MB）。
同一个 payload `.so`，但宿主 app 是两个不同的 dex：
R8 重命名/内联/裁剪，`proguard-rules.pro` 是我新写的（此前不存在）。

shot1 赢了说明 AIDL/binder/env 没被 R8 弄坏，但**这不等于行为等价**。

## 取证失败（这才是"1 胜 3 负说不清"的直接原因）

```
shot1  429 行（cpu_pair=1, startup_ctx=1）
shot2  144 行（只有尾部，无启动段）
shot3    0 行
shot4    0 行（未落盘）
```

panic 之后 logcat 环形缓冲被重启冲掉。而 payload **自己**的持久日志在
`/data/local/tmp/jailbreak/payload.log`（`GHOSTLOCK_PAYLOAD_LOG`），我一次都没去拉。

⇒ 三次失败里，两次（shot3/shot4 的 panic）**完全没有日志**，一次（shot2）只有尾部。
在这种证据条件下说"抽签"，等价于把"我没取到证据"写成"设备随机"。

## 已知且已知属于抽签的一项（有历史依据，不是本文的新结论）

`second shot` 的 witness HIT/MISS：同二进制同配方，res286 五发全 MISS、res287 第一发 HIT。
memory 2026-10-24 已记录，且明确指出「一次 5/5 MISS 不许改二进制/配方」。
shot2 的 5 次 attempt 形态（`0x8080 slab=1` / `0x0400 buddy=1`）与 res286 同类。

## 要做的判据（未执行）

1. **拉 shot3/shot4 的 `/data/local/tmp/jailbreak/payload.log`**，解码那两次 panic
   （pstore 已给 `+0x1364`、`x27` = 我们的页锁）到具体阶段与 owner。
2. **同 APK 形态对照**：用 release APK 跑 `hot.sh`（或把 UI 用的 APK 换回 debug），
   把「APK 形态」这一个变量单独切出来。
3. 只有在 1、2 都做完、失败仍无法归因时，才允许谈概率。
