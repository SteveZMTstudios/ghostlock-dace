# 纯上游 payload 的独立构建（work/upstr）

目标：**一行都不改 `../upstream-ghostlock/`**，把它编译成一个可以在 dace 上直接跑的
aarch64 可执行文件。上游的 Gradle 只是 `make -C src ghostlock` 的包装，所以这里也只调它。

```
bash build.sh            # → ./ghostlock-upstream
```

## 已经踩过的两个坑

1. **NDK 27 编不过**：`core/kernel/constants.hpp:10` 声明 `PAGE_SIZE`，
   而 NDK 27 的 `bits/page_size.h` 把 `PAGE_SIZE` 定义成宏（API 34/35 都一样）⇒
   `error: expected unqualified-id`。
   **NDK 28.2 / 29.0 没有这个宏**，所以 build.sh 默认钉 **29.0.13113456**，源码零改动。
   （我们 fork 当初在 NDK 27 上手工 `#undef PAGE_SIZE`，同一个坑。）

2. `make` 在这台机器上叫 `mingw32-make`，build.sh 已处理。

## 产物

```
ghostlock-upstream   2,657,224 B   ELF64 AArch64, DYN(PIE), -static-libstdc++
```

## 跑起来还差什么：profile

上游没有为 dace 编译内置表，必须从命令行喂：

```
ghostlock [--ghostlock-app-call | --load-prebuilt-profile <bin>] \
          [--dump-kernel-log <dir>] [--force-attack] [--enable-status-record]
```

`<bin>` 是 **glk1 二进制 profile**（不是 HOCON）。生成方式（全用上游工具）：

1. 把 `../fw/dace-extract.conf` 复制到
   `../upstream-ghostlock/app/src/main/assets/kernel_profiles/5.15.144-android13-8-gc8ae98590581-ab151.conf`
   （文件名必须是设备 `uname -r`）；
2. 在 `kernel_profiles/index.conf` 的 `profiles` 数组登记
   `{ release = "5.15.144-android13-8-gc8ae98590581-ab151", file = "<同名>.conf" }`；
3. `JAVA_HOME=<jdk21> ../upstream-ghostlock/gradlew :profile-core:exportKernelProfiles`
   → 产物在 `../upstream-ghostlock/build/kernel-profiles/<release>.bin`；
4. `adb push` 那个 .bin 和 `ghostlock-upstream` 到 `/data/local/tmp/`，
   以 shell/shizuku 身份跑
   `./ghostlock-upstream --load-prebuilt-profile /data/local/tmp/<release>.bin`。

注意：第 1/2 步会**改上游仓库的 assets**（只是加文件与登记，不改代码）。
如果连这个也不想动，就在 `work/upstr/` 里复制一份 profile-core 的导出逻辑——但那是另一件事。

---

## 里程碑（2026-10-24 02:0x）：纯上游在 dace 上跑起来了

```
$ /data/local/tmp/ghostlock-upstream --load-prebuilt-profile /data/local/tmp/dace.bin
[*] kernel: 5.15.144-android13-8-gc8ae98590581-ab151
[+] resolved profile loaded: 5.15.144-android13-8-gc8ae98590581-ab151
[*] soc: qcom/other; kernel_phys_load=0x40000000
[+] p0 profile … delta=0000000000000000
[*] === W1: SELinux === target=0xffffff8002d240f8        ← 地址完全正确
[-] page … stores an even byte over selinux_state.initialized; taking another   ← 上游也有奇偶闸门
[*] prepare_kernel_page ok attempt=4 +7813ms
[*] [route] creating waiter/owner/consumer
[!] SYSCHK(sched_setaffinity(0, sizeof(cpu_set_t), &cpuset)): Invalid argument   ← 当前卡点
```

### 三个必须记住的坑

1. **`kernel_phys_load` 必须写成十进制**。HOCON 里 `0x40000000` 是**字符串**，
   Kotlin 侧 `value(path)?.toULong()` 只认十进制 ⇒ 静默变成 null，
   运行期回落到 `P0_KERNEL_PHYS_LOAD=0xa8000000`，`delta=0x28000000`，
   **所有内核地址整体偏 0x28000000**（W1 打到 `ffffff802ad240f8` 而不是 `ffffff8002d240f8`）。
   正确写法：`kernel_phys_load = 1073741824`、`kernel_phys_offset = 1073741824`。
2. **必须静态链接**（`-static`）。dace 用户空间是 32 位，盘上没有 `/system/bin/linker64`；
   动态链接的 aarch64 程序会报 "No such file or directory"。build.sh 已改成静态。
3. NDK 27 编不过（`PAGE_SIZE` 宏），用 28.2/29。

### 对上游仓库做的唯一改动（数据，不是代码）

- `app/src/main/assets/kernel_profiles/5.15.144-android13-8-gc8ae98590581-ab151.conf`（新增）
- `app/src/main/assets/kernel_profiles/index.conf`（追加一行登记）

### 当前卡点

`[route] creating waiter/owner/consumer` 之后立刻
`SYSCHK(sched_setaffinity(0, sizeof(cpu_set_t), &cpuset)): Invalid argument`。
最小探针 `cpuprobe.c`（同 NDK29、同静态）在同一设备上返回
`sizeof(cpu_set_t)=128 rc=0 is0=1 is1=1 count=2 / setaffinity(0,1) rc=0`，
说明 **cpu_set_t 与 syscall 本身没问题**，问题在上游那段 cpuset 判定/回退逻辑里。
