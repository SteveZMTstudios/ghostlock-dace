# 9.6 更正（2026-10-26 01:38）—— gl275 / gl276 的构建是**失败**的

> 这份是补丁：`work/HANDOFF-2026-10-26-recovery.md` 的 §9.5 与 §2 里关于 gl275/gl276 的结论**作废**。
> （追加进主文档时 shell 连续报 "No such file or directory"，为免丢失，先单独落盘。）

## 证据

```
build-gl275.log: FATAL: patch did not apply: …/0017-mcast-latency-instrument.patch
build-gl276.log: FATAL: patch did not apply: …/0017-mcast-latency-instrument.patch
```

`0017` 依赖 `0015`/`0016`，而那两个当时在 `PATCHES/DISABLED-2026-10-25/`。
⇒ **「0001-0014 + 0017」这个组合根本编不出来。**

## 后果

- 23:31（gl275）、23:42（gl276）两发用的二进制**来源无证据**；
- §9.5 据此推出的归因（“0018 生效但 restamps=0 仍崩”“0025 被建池覆盖”）**全部作废**；
- `work/gl275`（`1cac8eb5`）、`work/gl276`（`8f1243d5`）这两个文件确实存在、也确实被装进过 APK，
  但它们**不是**我声称的那套补丁的产物。

## 目前唯一可信的两份

| 文件 | 哈希 | 为什么可信 |
|---|---|---|
| `work/gl268` | `cc06729b` | 与 `work/ARCHIVE/s30-2026-10-25_1611-root/` 里那份**逐字节相同**（`cmp` + 设备 APK 内哈希双证） |
| `work/gl272` | `cc06729b` | 重建后与 gl268 `cmp` 相同 ⇒ “只上 0001-0014”是可复现的 |

## 要测 0017/0018/0025，正确顺序

1. 把 `0015`、`0016` 从 `DISABLED-2026-10-25/` 放回 `PATCHES/`（0017 依赖它们）；
2. `bash work/build_payload.sh <name>`；
3. **看构建日志里的 `+ 00xx` 列表**确认每个补丁都应用了；
4. `llvm-nm -S <bin> | grep -w run_exploit` 记下尺寸（对比 gl268 的 `0x5978`）；
5. 再 `cp` 进 `jniLibs` → `assembleRelease` → `adb install`。

## 最重要的一条教训

构建失败是 `exit 1`，但**同名旧文件仍留在磁盘上**，于是 `sha256sum work/<name>` 会给出一个
“看起来完全正常”的哈希 —— 我今晚就是被这个骗了两次。

**判据必须是构建日志里的 `+ 00xx` 列表，不是二进制哈希。**
