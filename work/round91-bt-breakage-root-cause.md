# Round 91 — 蓝牙这次坏了，确实是 10-02 这轮；我上次的判据错了（奇偶，不是非零）

时间：2026-10-02 23:1x

## 0. 一句话

`selinux_state.initialized` 是 **按 bit0 判**的，不是"非零即可"。今天 fire2/3/4/7/8 写进去的
**偶数**字节（`0x02 0x76 0xbc 0x4e 0x10`，全都非零）让内核认为 SELinux **未初始化**，
于是那个窗口里创建的每个 inode 都没写 security xattr（on-disk 永久 `unlabeled`），
蓝牙的 `bt_config.conf` 就是在这样一个窗口里被自己重写的 —— 这是这次坏掉的机制。
**同时它还把解药一起废掉了**：`initialized` 读作 false 时 `getfilecon()` 失败，
`restorecon` 什么都改不了（静默空转）。

## 1. 我上次错在哪（判据错了，不是结论错了）

round90 的取证表用的是 **"byte2 是否非零"**：

| run | store bytes | initialized | 我上次的判定 |
|---|---|---|---|
| fire2 | `00 41 02` | `0x02` 偶数 | "✓ 非零，安全" ← **错** |
| fire3 | `00 41 76` | `0x76` 偶数 | "✓" ← **错** |
| fire4 | `00 41 bc` | `0xbc` 偶数 | "✓" ← **错** |
| fire7 | `00 81 4e` | `0x4e` 偶数 | "✓" ← **错** |
| fire8 | `00 c1 10` | `0x10` 偶数 | "✓" ← **错** |
| fire / fire5 / fire6 / fire_surplus | `2f / 5f / b3 / 2f` | 奇数 | ✓ 真的安全 |

round90 因此写下"不能把蓝牙坏了归给今天这几次 W1"。**这句话是错的**，
错在判据：只要是非零就算过，而内核要的是 bit0。

## 2. 证据链（四条，全部免 root 可得）

1. **内核自己说了 `initialized` 是 false**（本 boot 的 console，`/sys/fs/pstore/console-ramoops-0`，
   180 条）：

   ```
   [  399.053101][ T9873] SELinux: security_sid_to_context_core:  called before
                         initial load_policy on unknown SID 1186
   ```
   这条 pr_err 只在 `!selinux_initialized()` 时打印。而 fire8 写进去的是 `0x10` —— **非零**。
   ⇒ 非零不足以让内核认，只有 **bit0** 说话。奇偶判据才是对的。

2. **时间与线程号对得上**：fire8 日志 `boot_ms=386580`（boot 内第 386.6 s 启动），
   W1 store 落在 ~390 s；首簇 SID 报错在 **t=399.05 s**，线程 **T9873** ——
   fire8 自己的线程号是 9867/9868/9869/9870/9871/9872，T9873 就是它紧接着的下一根线程。

3. **"unknown SID" 的分布就是 restorecon 的形状**：`1186×79、1142×66、85×20、1199×9、1060×4、1201×2`
   —— 这是对**一批文件**逐个解析标签时全部失败的样子。而恢复命令的第一条正是
   `restorecon -R /data/local/tmp /data/misc /data/system /persist`。
   ⇒ **那一次 restorecon 是空转的**，一个标签都没改。

4. **有效判据的正向对照**：22:43–22:48 之间（`cat policy > load` 之后）设备上新建的文件
   `ls -laZ` 回来都是 `u:object_r:shell_data_file:s0`（`.ghostlock_root.sh` 22:43、`repair.log` 22:48）；
   而 payload 自建、在坏窗口里落盘的 `su / glroot.sock / glroot.info / pt_root.txt`
   仍是 `-?????????`（无标签）。**策略重载把 `initialized` 修回来了**，标签随之恢复。

## 3. 机制（两步伤害，第二步最阴）

- **伤害一（直观）**：`initialized` 读作 false ⇒ `selinux_inode_init_security()` 不再写 xattr
  ⇒ 该窗口内创建的每个 inode 在磁盘上永久 `u:object_r:unlabeled:s0`（重启不修）。
  蓝牙栈在该窗口里重写 `bt_config.conf`（+ `.new`）就中招：enforcing 之后
  `WriteToFile: unable to commit file ... Permission denied` → 断言 → SIGABRT → 服务被挂起。
- **伤害二（阴）**：同一时刻 `security_sid_to_context_core()` 对一切 SID 都失败
  ⇒ `getfilecon()` 失败 ⇒ **`restorecon` 静默空转**。也就是说：
  **"坏窗口" 与 "修复窗口" 是互斥的。** 在 `initialized` 为 false 时抢救，
  看起来跑完、其实什么都没做 —— 这正是"修了但蓝牙还是坏的"。
  ⇒ 恢复顺序必须是 **先 `cat policy > load`（修 initialized/policycap），再 `restorecon`，最后上 enforcing**。

## 4. 本次改动（两处，最小）

1. `src/core/util.c::prepare_good_kernel_page()`
   - 默认恢复 **奇偶判据**：`reject = (byte2 & 1) == 0`（`GHOSTLOCK_INIT_PARITY=0` 才回到宽松的 `== 0`）。
     "非零"的理论依据（"字段是 bool"）被 console 直接否掉了。
   - **去掉 `pselect_child_node` 开关**，守卫只按 **stage**（`w1_target_is_selinux_state()`）判定。
     原写法里 leaf=1 臂会让守卫无痕消失（与它注释里修过的"按路由判定"是同一类缺陷）。
2. `src/core/main.c::restore_selinux_through_root()`
   - 恢复顺序改为：**`cat policy > load` → `restorecon -R …` → `checkreqprot=0` → `enforce=1`**。
     理由见 §3 伤害二：reload 之前 restorecon 一定是空转。

产物：`gl154`（静态 arm64，构建脚本 `work/build.sh`）。

## 5. 还需要 root 才能收口的三条（不把推测当结论）

1. `/data/misc/bluedroid` 的实测标签：`ls -laZ` 里 `bt_config.conf`/`.new`/目录本身
   哪个是 `-?????????` / `unlabeled`。
2. `bt_config.conf` 的 mtime 是否落在今天某个**偶数窗口**内（这是把"今天坏的"钉死的最后一步）。
3. `cmd bluetooth_manager enable` 之后 BT 进程是否稳住、`WriteToFile` 报错是否消失。

修法（root，enforcing 之前做完）：先 reload，再
`restorecon -R -v /data/misc/bluedroid`，必要时 `chown` 成目录属主 + `rm bt_config.conf.new`
（脚本已备好：`work/btfix.sh`）。
