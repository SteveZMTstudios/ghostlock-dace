# GhostLock — Android app wrapper for the CVE-2026-43499 PoC

Packages the GhostLock W1 PoC (SELinux enforcing → permissive) as an ordinary
unprivileged APK. No shell, no `adb root`, no system modification, no
persist writes, no bootloader unlock.

Target validated so far: **TicWatch Pro 5 (Mobvoi `dace` / SW5100)**,
`5.15.144-android13-8-gc8ae98590581-ab151`, Android 13, `user` build.

---

## Why the app is a shim, not a straight JNI port

`dace` runs a **32-bit userspace on an arm64 kernel**:

```
ro.zygote                 = zygote32
ro.product.cpu.abilist    = armeabi-v7a,armeabi
```

Two consequences make a native 32-bit port of the PoC wrong, not just awkward:

1. **Addresses.** The payload is full of 64-bit kernel virtual addresses
   (`0xffffff8002d240f8`, `0xffffff80690d0e80`, …). `uintptr_t` is 32 bits in an
   armeabi-v7a build, so they simply do not fit.
2. **Stack geometry.** Every offset the PoC relies on (`off = 0x60`, entry depth
   `0x1F0`, `rt_waiter @ sp+0x98`, `greqs @ sp+0x18`) was measured on the
   **64-bit** syscall entry path. A 32-bit caller enters through
   `el0t_32_sync` → `__arm64_compat_sys_*`, whose frame sizes differ, so the
   whole arithmetic shifts.

The kernel *is* arm64, so a 64-bit ELF still executes — that is exactly why the
standalone `gl_dace42` works from `adb shell`. So:

```
   untrusted_app (32-bit)
        └── libghostlock.so        : thin JNI shim, compiled for both ABIs
                └── posix_spawn()
                        └── libghostlock64.so   : the real PoC, 64-bit, exec'd
```

`libghostlock64.so` is shipped under **both** `jniLibs/arm64-v8a/` and
`jniLibs/armeabi-v7a/` so PackageManager always extracts it, and
`packaging.jniLibs.useLegacyPackaging = true` keeps it uncompressed and on disk.
The shim gives the child a pipe and forwards every stdout line to logcat under
the PoC's own tag, so zero diagnostics are lost.

**Rebuild the runner** (after changing anything under `src/core/`):

```bash
bash ../build_runner.sh     # -> app/src/main/jniLibs/*/libghostlock64.so
```

---

## Two non-obvious requirements

### `INTERNET` permission — the exploit needs it, the network does not

The multicast route calls

```c
socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);   /* fops.c:412 */
```

to reach `setsockopt(IPPROTO_IP, MCAST_BLOCK_SOURCE, …)`. In the app domain this
returns **EPERM (errno=1)** without `android.permission.INTERNET`, and the route
silently never starts. Symptom in the log:

```
[-] mcast route socket errno=1
```

### A foreground service — otherwise lmkd SIGKILLs the run

The heap spray holds ~1000 order-2 (16 KiB) blocks plus several hundred queued
fragmentation pages. As a background app the process sits high in lmkd's kill
order; the runner was observed dying mid-spray with
`runner exited rc=-2009` (i.e. `WTERMSIG == 9`). `ExploitService` holds
foreground priority for the duration.

---

## Build / install / run

`./gradlew` is unusable under MSYS2 (classpath mangling), so drive the cached
distribution directly:

```bash
export MSYS_NO_PATHCONV=1
export JAVA_HOME="C:/Program Files/Java/jdk-21.0.11"
export ANDROID_HOME="C:/Users/stevezmt/AppData/Local/Android/Sdk"
GD=$(ls -d ~/.gradle/wrapper/dists/gradle-9.1.0-bin/*/gradle-9.1.0 | head -1)
"$GD/bin/gradle" --no-daemon :app:assembleDebug
```

`local.properties` **must use forward slashes**. Java's `Properties` loader
treats `\` as an escape, so `sdk.dir=C:\Users\…` silently becomes
`C:Users…` and AGP dies with
`文件名、目录名或卷标语法不正确` from `SdkLocator.validateSdkPath`.

Install and drive:

```bash
bash ../gl_app.sh install     # installs and grants POST_NOTIFICATIONS
bash ../gl_app.sh run w1      # am start --ez autorun true --es mode w1
bash ../gl_app.sh log         # tail google_poc_app + GhostLock + magica
```

Or by hand:

```bash
adb shell am start -n io.github.ghostlock.dace/.MainActivity \
     --ez autorun true --es mode w1
adb logcat -s google_poc_app GhostLock
```

Modes: `w1` (`--w1-only`), `dry` (`--dry-run`), `spray` (`--spray-only`).

Caveat while **enforcing**: `untrusted_app` cannot read
`/sys/fs/selinux/enforce`, so the PoC's own checkpoints print
`enforce unreadable`. That is a permission artefact, not a failure — judge the
result with `adb shell getenforce`.

---

## Run routes

`RunActivity` takes `--es route <name>` together with `--ez autorun true`. Two of
these are delivery paths, two are diagnostics:

| route | what it runs | notes |
|---|---|---|
| `shizuku` | CVE-2026-43499 payload in the shell domain — the 「一键越狱」 button | needs the Shizuku server; judge with `su -c id` |
| `df` | the DirtyFrag chain (CVE-2026-43284) — the 「App 域（DirtyFrag）」 button | see below |
| `dfprobe` | read-only: is the module still in the carrier's page cache | patches nothing, execs nothing |
| `dfscript` | write the hand-off script and `sh -n` it | pre-flight only, patches nothing |

### `route=df` — DirtyFrag

An IpSec ESP datagram writes 16 bytes at a time into the page cache of
`/vendor/lib/libbinderdebug.so` (a `vendor_file`); the module reaches it through
the `crash_dump` domain, `insmod` loads it as `vendor_modprobe`, and a hook in
`libc++.so`'s `ostream::sentry` constructor lets init's main thread start a root
child that execs a script in the app's device-protected storage. That script is
`MagiskHandoff.buildCommand()` — the same bring-up the Shizuku route runs over
its root channel, so both routes cannot drift.

Operational facts, all measured (evidence and timings in
`../DF-ROUTE-2026-11-04.md`):

- **One run per boot.** The payload's first act is
  `open("/dev/df", O_CREAT|O_EXCL)`, so a second tap in the same boot returns
  immediately and does nothing. Retrying means rebooting -- and the entry is
  **hidden** once that is true (or once the badge already says 已越狱), because a
  chip that looks pressable and silently does nothing is worse than no chip. It
  reappears by itself after a reboot, the only state in which it can act.
- **About two minutes, and it needs the watch unlocked.** At BFU no activity can
  start, so the chain never begins; `RunActivity` logs `autorun? …` either way,
  which is how to tell a broken route from a locked watch.
- **Most of it is the carrier write** (~80 s of 733 datagrams). The screen does
  not need to be on, and the run does not need to be watched.
- **Judge in three places, not one:** `/dev/df` exists (payload ran),
  `/proc/modules` contains `dfr0` (module loaded), and
  `ps -A -o NAME,LABEL | grep magiskd` shows `u:r:magisk:s0` with `su -c id`
  answering from uid 2000. The transcript at `<DE>/files/df-handoff.log` carries
  the verdict lines.
- **`enforce=1` at the end is the intended state** — the script restores it. The
  proof that the write landed is the transcript's first line,
  `enforce=Permissive`.
- **Both patched files are put back afterwards.** `restorePatches()` rewrites the
  hook, the payload and `crash_dump32`'s first 2192 bytes from copies taken before
  the write, and reads every block back (`libc++ sent=21 ok=true |
  crash_dump32 blocks=137/137 all_ok`). Nothing stays patched, so a crash after a
  run still produces a tombstone -- which it did not, the first time round.
- **Soft reboot is safe, and it is the point of the exercise.**
  `setprop ctl.restart zygote` is how a Magisk module gets a post-fs-data round.
  It used to kill the watch: the payload left a descriptor open **in init**
  (fd 16 -> `/dev/df`, no `O_CLOEXEC`), `exec` kept it, the restarted zygote
  inherited it and `FileDescriptorInfo::CreateFromFd` rejected it against the
  `fd_utils.cpp` allowlist, so zygote aborted in `ForkCommon` and system_server
  never started. Measured, fixed by closing that descriptor, and every run now
  prints the judge before you try:

  ```
  df-init-fd: clean (16 fds, nothing outside the allowlist)
  ```

---

## Magica module (`:libmagica`) — permissive → uid 0

Vendored from <https://github.com/Howard20181/Magica>, mechanism per
`libmagica/src/main/jni/magica.cpp`:

1. `android:zygotePreloadName` makes Android fork a per-app zygote for us;
   `AppZygote.doPreload()` loads `libmagica.so` **there** — i.e. before
   specialisation, while the full capability set is still held.
2. `JNI_OnLoad` uses LSPlt to PLT-hook `capset()` in `libandroid_runtime.so`
   into a no-op, so the capability drop that normally accompanies an isolated
   fork **cannot happen**.
3. `MagicaRoot.root()` raises `CAP_SETUID`/`SETGID`/`SETPCAP` and calls
   `setresuid(0,0,0)` → uid 0.

Everything is in memory: nothing on `/system`, nothing in `persist`, bootloader
untouched. Its only precondition is **SELinux permissive**, which is precisely
what W1 delivers — so W1 and Magica compose into a full
"unprivileged app → root" chain with no persistent footprint.

**Open risk on this device:** Magica upstream states it needs *seccomp
disabled*. All app processes here report `Seccomp: 2` (`SECCOMP_MODE_FILTER`),
so `setresuid` may draw `SIGSYS`. `magica.cpp` installs a `SIGSYS` handler for
exactly this case; whether it is sufficient here is still untested. Note also
that an isolated `useAppZygote` service on a 32-bit userspace needs the 32-bit
`libmagica.so`, hence `abiFilters += ["arm64-v8a", "armeabi-v7a"]`.

---

## Layout

```
app/src/main/
  cpp/jni_bridge.c                 32-bit shim: posix_spawn + logcat pump
  cpp/runner/libghostlock64.so     build output of the 64-bit PoC
  jniLibs/{arm64-v8a,armeabi-v7a}/libghostlock64.so   packaged runner
  java/io/github/ghostlock/dace/
      MainActivity.kt              status + controls + log view
      ExploitService.kt            foreground service that owns the run
      NativeBridge.kt              JNI declarations
      AppZygote.kt                 ZygotePreload entry (Magica)
      RootService.kt               isolated app-zygote service (Magica)
libmagica/                         vendored Magica + LSPlt
../build_runner.sh                 rebuilds the 64-bit runner
../gl_app.sh                       install / run / log helpers
```
