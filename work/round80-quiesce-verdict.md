# Round 80 — 「凿一个空闲窗口」的实测判决：shell 层办不到，churn 是内核侧的

日期：2026-10-01 19:0x–19:2x　|　脚本：`work/dace-artifacts-20261001/scripts/quiesce_afu.sh`

---

## 1. 做了什么

按"不等窗口、主动凿窗口"的思路，把 **Shizuku 能给的 shell 权限内所有相关手段**试了一遍：

| 手段 | 归属 |
|---|---|
| `svc wifi disable` / `svc bluetooth disable` / airplane mode | shell ✓ |
| `am kill-all` | shell ✓ |
| 逐包 `am set-standby-bucket <pkg> restricted` | shell ✓ |
| `dumpsys deviceidle force-idle`（Doze） | shell ✓ |
| 熄屏 `input keyevent 26` | shell ✓ |

度量尺与工具内部 settle 门一致：`/proc/vmstat` 的 `pgalloc_*` 增量/秒。

## 2. 结果：一点用都没有

| 状态 | pages/s |
|---|---|
| 基线（AFU、屏幕亮、Wi-Fi/BT 已关） | 595 / 599 / 732 |
| kill-all + restricted + force-idle | 663 / 1308 / 604 / 594 / 592 |
| **再熄屏 + Doze** | **585 / 590 / 597 / 589 / 591 / 585** |

**churn 地板纹丝不动。** 对照：18:38 那轮工具自己的 settle 读数到了 **1 page/s**
（并且那轮 3 次 walk 全部存活）——说明安静窗口**确实存在**，但**不是靠压制造出来的**，
而是撞上了天然低谷。

## 3. 为什么凿不动：churn 不是 app 的

```
total = 1492/s
  pgalloc_dma32   = 1486/s     ← 全部在这里
  pgalloc_normal  = 0/s
  pgalloc_movable = 0/s
```

arm64 上 **ZONE_DMA32 = 低内存区**，这一千多个页/秒**几乎全是内核侧分配**
（slab、页表、驱动缓冲），**不是任何 app 的匿名内存**。所以：
* 杀后台应用、限制 standby bucket、进 Doze —— 都动不了它；
* 熄屏也没用（显示管线的分配只占很小一部分）。

## 4. 顺带确认：app 也读不到分配器状态

| 文件 | shell 可读？ |
|---|---|
| `/proc/vmstat` | ✅（所以 settle 门这套"检测"能搬进 app） |
| `/proc/pagetypeinfo` | ❌ Permission denied |
| `/proc/kpageflags` | ❌ Permission denied |

Shizuku 给的是 shell（uid 2000），**不是 root**，所以 app 侧无法自诊断
migratetype / pcp 状态——只能"检测忙闲 + 重试"。

## 5. 结论与两条真实出路

1. **app 侧能做的**：用 `/proc/vmstat` 做忙闲门（现有 settle 门），
   等在天然低谷再点火；配跨重启重试。（18:38 证明这样能成。）
2. **摆脱依赖安静的唯一办法是修根因**：让目标块落进 frag 能弹的链表
   （UNMOVABLE / LIFO 头部），而不是靠运气撞低谷。
   这需要**在真 AFU 下带 root 测量**，而这件事现在可以做到：

## 6. 下一步（可行且不需要重启保持 root）

```
① BFU 跑已验证配方取 root（今日 4/4，零 panic）
② 你只解锁屏幕（不重启）→ root 一直活着 → 进入真 AFU + root
③ root 下测量：
   /proc/pagetypeinfo                     各 migratetype/order 空闲数 + steal 计数（点火前后）
   /proc/kpageblockmigratetype + PFN      目标块所在页块的真实 migratetype
   /proc/kpageflags                       目标 4 页 free 后落在 pcp 还是 buddy
   /proc/slabinfo                         mm_struct 活动数（核对"几何"）
④ 用 ③ 的结论直接验证/否定 §5.2 的 relabel 方案，再决定是否动代码
```
