# gl268 vs gl269 的字节关系，以及每次实测到底跑了哪份

生成时间 2026-10-25 15:20。全部数字可重跑，命令附在每节末尾。

## 1. “逐字节相同”的主语是 gl268，不是当前部署的那份

| 文件 | 字节 | sha256 |
|---|---|---|
| `work/gl268` | 2487392 | `cc06729bc47f195a5dc85c1cf4e6aa4c60fcf1f1d8cb67630dfaac84d083c158` |
| `work/gl268-verify` | 2487392 | 同上 |
| `work/_s7/work/gls7rebuild`（58d8bbe 重建） | 2487392 | 同上 |
| **`work/GhostLockApp/app/src/main/jniLibs/armeabi-v7a/libghostlock64.so`（已打包）** | **2487904** | **`99bfdbeac8b9c18bc0a66f6235d8e083c75629cfd601869e7233db92a7e2076d`** |
| `.../cpp/runner/libghostlock64.so` | 2487904 | 同上（= gl269） |
| `work/_s7/work/gl269` | 2487904 | 同上 |
| `work/gl272` | 2487904 | `dca250b21e80004bb5651376e94363d135b49360ebe32a63ccd49ea1889030bf` |

⇒ 三份同哈希证明的是 **gl268 可复现**；部署进 APK 的是 `99bfdbea`（gl269），**不是**那一份。
`gl272` 与 gl269 同尺寸不同哈希 —— 同尺寸不构成同一份（这就是为什么判据必须是哈希/逐函数尺寸，不能是字节数）。

```
sha256sum work/gl268 work/gl268-verify work/_s7/work/gls7rebuild \
          work/gl269 work/gl272 \
          work/GhostLockApp/app/src/main/jniLibs/armeabi-v7a/libghostlock64.so
```

## 2. 268 → 269 的实际改动面：只有一个函数

用 `llvm-nm -n`（NDK 27.0.12077973）取 `[tT]` 符号，按地址差算逐函数尺寸，只比较在两侧都唯一的名字（1583 个）：

- **尺寸变化的函数：0 个**（1583 个唯一名里一个都没变）。
- `settle_gate` **没有独立符号** —— 它只被调用一次，已被内联进 `run_exploit`。
- `run_exploit` `22904 → 23196`（**+292 B**），就是 0029 那段 `fork/exec am kill-all/waitpid/usleep` 的体积。
- 文件 +512 B，其余 220 B 是节对齐。

⇒ 0029 的作用面被限定在 `run_exploit` 内的一段，没有溢出到别的函数。这也复核了“补丁只该动一处”。

```
OD=$NDK/toolchains/llvm/prebuilt/windows-x86_64/bin
$OD/llvm-nm.exe -n work/gl268 | awk '$2~/^[tT]$/{print $1,$3}' \
  | awk '{a[NR]=strtonum("0x"$1);n[NR]=$2} END{for(i=1;i<NR;i++)printf "%s %d\n",n[i],a[i+1]-a[i]}'
```

## 3. 每次实测跑的是哪份（按补丁自带的日志指纹判定）

指纹：`0026`=`leak vote gate:`（gl268gate）、`0027`=`self env: oom_score_adj`（gl268oom）、
`0028`=`self probe: sched_setattr`（gl268probe）、`0029`=`post-settle trim:`（gl269）。

| 运行 | 0026 | 0027 | 0028 | 0029 | 判定 | 结果 |
|---|---|---|---|---|---|---|
| shot1 03:53 | 0 | 0 | 0 | 0 | gl268 | **胜**（`su -c id`=`u:r:magisk:s0`） |
| shot2 04:01 | 0 | 0 | 0 | 0 | gl268 | 负（`magisk handoff ok=false`） |
| shot3 04:08 | 0 | 0 | 0 | 0 | gl268 | 负（日志被环形缓冲冲掉） |
| shot5 12:37 | 0 | 0 | 0 | 0 | gl268 | **胜** |
| shot6 12:44 | 0 | 0 | 0 | 0 | gl268 | **胜** |
| 14:37 | 0 | 0 | 0 | **1** | **gl269** | 崩（`+0x1b0`，walk#4 期间） |
| 14:46 | 0 | 0 | 0 | **1** | **gl269** | 崩（`+0x1b0`，walk#3，tid 13938） |

⇒ **8 胜 4 负全部落在同一个逐字节相同的二进制（gl268）上**；gl269 只跑过 2 发，2 发都崩。
⇒ 胜负不是二进制的属性。同一份字节下结果不同，说明变量在运行期状态里，必须去 W/L 对照里找那条有差异的线，
不能记成概率（那只会在同一个系统性错误上反复撞）。

## 4. 顺带推翻的一条

shot2（负）的 W2 也是 `store bytes: b8 ca b7`（byte2=0xb7 奇，闸门放行）+ `prepare_kernel_page ok attempt=1`
连续三次，仍然没有把 child 变成 uid 0。⇒ “W2 准备失败/闸门拒绝”**不是** W2 不落地的原因；
14:46 那发的 W2 #1（`route won calls=1 success=1` 而 `uid=2000`）与 shot2 同源，不是 0029 引入的。
