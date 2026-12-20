# 文档索引

这里的文件是研究记录。当前状态、构建步骤和复现方法见根目录的 `README.md`。

| 文件 | 内容 | 时效 |
|---|---|---|
| `APP-DOMAIN-STATUS.md` | 进程内 rt_mutex 路线（app 域）的阶段记录与失败分析 | 2026-10，历史 |
| `DIAGNOSIS.md` | `selinux_state.initialized` 被写零后的症状、根因与判据 | 2026-10 |
| `STAMP-LIFETIME.md` | mcast 路线触发 `rt_mutex_adjust_prio_chain+0x1b0` 的机制 | 2026-10，历史 |
| `EXP-2026-10-24.md` | 2026-10-24 的几组受控实验记录 | 2026-10，历史 |
| `PROFILE-CROSSCHECK.md` | 上游提取器与手写 dace profile 的逐字段核对 | 2026-10 |
| `apk-manifest.sha256` | 当前发布 APK 每个 ZIP 条目的 SHA-256 与大小 | 2026-12-21 |
| `memory/` | 按日期记录的项目日志（2026-09 至 2026-11），设备串号、PIN、MAC 已脱敏 | 持续 |

`memory/` 里的 `MEMORY.md` 是长期事实的汇总，`ARCHIVE-MEMORY.md` 是更早的归档，
`pastmemory-dirty/` 是 2026-09 之前的旧记录。旧日志里的 `.workbuddy/memory` 字样是搬迁前的路径。
