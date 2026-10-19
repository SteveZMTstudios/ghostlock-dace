# PATCHES — 打给 gl226 还原源码的补丁

`GL226-PROVENANCE/` 是**只读**的，任何改动都不许写进去（它已被 Steve 指定为不可动）。
本目录只放补丁：每条补丁以 `GL226-PROVENANCE/src-gl226-reconstructed/` 为基线，
可用 `patch -p1` 重放，重放结果逐字节可校验。

基线完整性随时可复核：

    cd GL226-PROVENANCE && sha256sum -c SHA256SUMS.txt

## 0001-wake-before-remap.patch

对象：`src/core/main.c`，96 行 diff。
作用：**请求的核只是被 park 时，先唤醒再重采样，四次都失败才允许 remap。**
来源：实测 shot b1（2026-10-20 01:12，**未经改动的 gl226** + 成功那次的配方）：

    [-] core 3 not active; remapping main -> 0
    [*] cpu pair: main=0 consumer=2

`core 3 not active` 这行只有 `g_core_main == 3` 才可达 ⇒ 配方通道确实送达
（配方 8/8，`--es runner_env` 只有 2/9）。CPU 3 当时被 park，
而 gl226 的 `ensure_active_cpus()` 判据是 `na >= 2`，空闲掩码恰好两个核 ⇒ 它
early-out、一次突发都不跑，于是 main 被静默降到 0，配上 consumer=2。
`main=0 + consumer=2` 是实测中从不落地的一对。

`work/probe-affinity` 在 payload 真正的域（uid 2000 / `u:r:shell:s0`）实测：

    t0 initial:     allowed=[0,1] count=2
    t1 after-burst: allowed=[0,1,2,3] count=4

改动把 `ensure_active_cpus()` 里的 250 ms 四线程突发**原样抽出**成
`wake_spin_burst()`，那个函数的行为因此逐字节不变；新代码只多一个调用点。

### 验收（已在改动上跑过）

- 行为指纹 **170/170**，零缺失零多余（对 `STRINGS-behaviour.txt`）
- 13 个自有函数里 **9 个编译尺寸与 gl226 逐字节相同**，且**不含**本补丁改动的
  `init_cpu_config` / `ensure_active_cpus`
- 掩码**只在 payload 进程内自愈**，绝不靠点亮屏幕（Steve 的设备红线）