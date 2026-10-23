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

---

## 结果（2026-10-24 02:0x–02:1x，dace shell 域，纯上游二进制 + 我们导出的 profile）

三发，全部走到 W1，**没有一次把 `enforce` 写成 0**：

| 发 | 结局 | 关键行 |
|---|---|---|
| up5 | `Write 1 failed`，rc=1，设备存活 | `multicast route status=0 clean=1/1 step=0` / `route_done … calls=1 success=1` |
| up6 | 同上（复现） | 同上 |
| up7 | route 创建期间设备重启 | 日志止于 `heap spray done` |

同一时刻的 A/B（同一台设备、同一 profile）：

```
纯上游   route 报 clean=1/1 success=1  →  Write 1 failed（enforce 仍是 1）
fork     gl269 --w1-only               →  走到 rt_mutex_adjust_prio_chain+0x1b0（NULL read）
                                            pstore: 'called before initial load_policy' = 0
```

⇒ **纯上游的 mcast 根本不消费我们伪造的节点**（路由的 syscall 都成功，但没有一次 store 落地）；
fork 的 stamp 里多带的那 24 字节 `{pc,right,left}` 才是让 walk 真的走到节点上的东西 ——
正是 `core/…/fops.c` 里那条实测注释描述的（"removing it makes W1 oops … the stamp really
does carry the node"）。所以**纯上游在 dace 上不是"能跑的候选"，它连一发都打不出去**；
fork 的 mcast 适配不是可选项。

代价同时也在 A/B 里：fork 那条路会死在 `+0x1b0`（stamp 被改写 ⇒ `waiter->lock == NULL`），
所以现在真正的墙是 **stamp 存活期**，不是"用哪个二进制"。

## CPU 亲和性：两个独立的坑（都会致命）

1. **dace 的 active CPU 集合是动态的。** 同一分钟内 `sched_getaffinity` 会返回
   `0x9 = {0,3}`、`0xb = {0,1,3}`，而 `/proc/self/status` 始终写 `Cpus_allowed_list: 0-3`；
   `sched_setaffinity({c})` 对被临时 park 的核返回 **EINVAL**（实测 c1/c2/c3 都各自出现过）。
2. **上游把这个失败当致命错误**：`pin_to_core()` → `SYSCHK` → `pr_error` → `exit(-1)`，
   所以只要 consumer 那一刻被 park，整发立刻 rc=255 退出（up4 就是这样，日志停在
   `[route] creating waiter/owner/consumer`）。

**改 profile 没用**，原因有两层，都在上游自己的代码里：

- `profile-core/.../ProfileExporter.kt:74` 把 CPU 对**写死**成 `CpuPairView(0, 1)`，
  所以 conf 里写 `execution.selected_cpus` / `recommended_cpus` 都不会进 .bin
  （实测三次运行的日志都还是 `selected_cpus.consumer=1`）。
- 运行期 `core/session/runtime_config.cpp:21-24` 的"回退"把值重新赋成 **同样的 0/1**，
  于是当 1 号核被 park 时它救不了自己。

⇒ 目前只能靠**重试**（0/1/3 多数时刻是 active 的）；要根治得改上游
（把 pin 改成"从 allowed 集合里挑"而不是失败即退），那就不再是纯上游了。
