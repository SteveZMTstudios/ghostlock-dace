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
