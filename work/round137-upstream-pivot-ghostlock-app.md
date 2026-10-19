# Round 137 — PIVOT: the project is a fork of a mature upstream (`YuKongA/ghostlock-app`)

**Trigger**: Steve's directive — app must bootstrap Magisk **≥80%**, zero prerequisites; stop shovelling
lottery shots; examine the code and the reference yourself.

## 0. What I had been missing (the root of "we keep tuning knobs")

`work/tools/ghostlock-app` and `work/upstream/repo` have the **same git remote**
(`https://github.com/YuKongA/ghostlock-app`). They are **the same project at two times**:

| | our port | upstream |
|---|---|---|
| base | `10001ae` (#172, 2026-09-23) | `3d4306c` (#335, 2026-10-07) |
| native core | `src/core/*.c` (our C dace port) | `src/core/**/*.cpp` (mature C++ core) |
| profiles | `src/kernels/*/offsets.h` | HOCON `.conf` per kernel + a resolver |
| 5.15 support | our hand-port | **`5.15-template.conf` + 5 real 5.15 profiles**, listed as "Shizuku recommended" |
| devices | dace only | 60+ kernels, CI, an offset extractor, a profile exporter |

So the "keep tuning 20 reclaim knobs at 12%" work was happening **163 PRs behind the project's own
current code**. The upstream README even says it in one line: *"the 5.15 kernels use the multicast
waiter"* — dace's exact configuration.

## 1. What I built (all reproducible on this host)

1. **Upstream native for arm64** — `make -C src ghostlock` with NDK 27. One source fix was needed:
   bionic NDK r27 `#define PAGE_SIZE 4096` collides with the upstream's
   `constexpr PAGE_SIZE` (`src/core/kernel/constants.hpp`) → added `#undef PAGE_SIZE`.
   Then relinked **fully static** (`LDFLAGS="-fPIE -pie -pthread -flto -static"`) because dace's
   userland is **32-bit with no `/system/bin/linker64`** — a dynamic arm64 binary cannot run.
   Output: `work/upstream/repo/build/native/ghostlock`, 2.9 MB, `ELF static`, **runs on dace**.
2. **Upstream offset extractor** (`tools/extract_rs`, Rust, `cargo build --release`) → on
   `work/fw/boot.img` (+ `--xbl-config work/fw/xbl.img`) it produced a full dace profile
   (`work/dace-5.15.144.conf`): route `multicast_waiter{waiter_off=96, buffer_size=264,
   task_offset=48, lock_offset=56, compact_waiter=1}`, the full `task_struct`/`cred`/`offset` tables.
   It even independently re-derived `waiter_off = 0x60` and noted the `task_struct` table is
   **identical to the shipped 5.15.119 profile** (same kernel family).
3. **GLK1 `.bin`** — `./gradlew :profile-core:exportKernelProfiles` (`profile-core` is a plain
   Kotlin/JVM module, no Android SDK needed). Registered the dace profile in `index.conf`; output
   `build/kernel-profiles/5.15.144-android13-8-gc8ae98590581-ab151.bin`.
4. **Ran it on dace**: `./upgl --load-prebuilt-profile /data/local/tmp/dace.bin`.

## 2. Result so far — correct addresses, crashes at W1

First run (profile with `kernel_phys_*` as hex) used the **compiled defaults** `0xa8000000`
(`delta=0x28000000`) — wrong for dace. Root cause: **typesafe-config HOCON has no hex integer
literals**, so `kernel_phys_load = 0x40000000` parsed as a *string* and the exporter dropped it.
Fixed by writing it **decimal** (`1073741824`); after that the native printed:

```
soc: qcom/other; kernel_phys_load=0x40000000
init_cred image=ffffffc082b7cab8 alias=ffffff8002b7cab8      <- matches our port exactly
p0 profile phys_offset=0000000040000000 kernel_phys_load=0000000040000000 delta=0000000000000000
```

i.e. the upstream is now addressing dace correctly. It then ran W1 + the heap spray
(payload ready at T+1.7 s) and **panicked**:

```
Comm: upgl
pc : queued_spin_lock_slowpath+0x308/0x3a0
rt_mutex_adjust_prio_chain+0x1384
```

— the fake lock's `wait_lock` was not clean at the W1 chain walk. (Our port hits
`rt_mutex_adjust_prio_chain+0x1384` too, as one of its "shallow" signatures.) The extractor itself
labelled dace's profile an **unverified candidate**, so this is the expected frontier: dace's 5.15
route needs the same kind of tuning our port got.

## 3. Why this matters for the ≥80% goal- The reference implementation for dace's kernel family **exists**, is actively maintained, and has
  a **Shizuku** path for exactly this kernel — so "the exploit is only 12%" is a property of our old
  fork, not of the technique.
- The profile pipeline (`extract_rs` → `.conf` → `exportKernelProfiles` → `.bin`) makes dace
  first-class: we can tune fields and re-run without touching C/C++.
- Next: characterize whether the W1 crash is consistent, then tune the profile (multicast geometry /
  timing) the way the upstream's real 5.15 devices are tuned.

## 4. Characterization + the dace constant gap (`MM_ORDER`)

Running the upstream repeatedly on dace (with the corrected profile):
- It runs the setup + heap spray reliably, then the **multicast W1 write**. The outcome varies:
  sometimes it **fails cleanly** — `[-] Write 1 failed`, the process exits, **no panic**, device still
  Enforcing (this is a big structural difference from our port, whose W1 miss *panics*); sometimes it
  **panics** in the W1 chain walk (`queued_spin_lock_slowpath+0x308` /
  `rt_mutex_adjust_prio_chain+0x1384`). 0 successes observed.
- **★ The likely root cause is a compiled constant, not the profile.** The upstream hardcodes
  `kernel::MM_ORDER = 3` (`src/core/kernel/constants.hpp`), and derives `ORDER3_SIZE = PAGE<<3`
  (32 KB), `SKB_SEND_SIZE = 2*ORDER3_SIZE` (64 KB) and `mm_objs_per_slab = ORDER3_SIZE/stride`.
  That is right for the **8-CPU** devices upstream ships (20 objects × 0x500 → order 3). **dace is
  4-CPU**: `/proc/slabinfo` shows `mm_struct 202 240 1024 16 4` → 16 objects × 0x400 = **16 KB =
  order 2**. An order-3 skb frag can *never* be satisfied by a freed order-2 slab block, so the
  reclaim cannot land — which is exactly the W1 failure. (Our port already fixed this; its dace
  `offsets.h` carries `mm_slab_order = 2` and its comment says the upstream's MM_ORDER 3 "does not
  describe this cache".)
- The profile exposes only `mm_struct_sz` (the stride), **not the slab order** — so dace cannot be
  supported by a profile alone; it needs an `mm_slab_order` field on the profile (or a build).
  I set `MM_ORDER = 2` in a dace-only build (commented), rebuilt, and the crash signature moved
  (`+0x1384` → `+0xe10`) — i.e. the geometry change took effect and the failure moved, though it is
  not yet a win. The clean fix is to make `MM_ORDER` a **profile field** so dace and the 8-CPU
  devices share one binary.

## 5. Honest state- **Discovered + built the right thing** (upstream native + extractor + dace GLK1 profile), and it
  addresses dace **correctly** (`delta=0`, init_cred alias matches).
- **Not yet rooting dace.** The remaining gap is dace-specific geometry (starting with the mm_struct
  slab order) plus, likely, multicast-route tuning — all of which live in the profile system the
  upstream already has, so the work is field-driven, not guesswork.
- The single most valuable structural fact for the goal: **the upstream detects a missed write and
  fails non-fatally** (its `route ... clean=1/1` accounting), whereas our port panics — so on the
  upstream path, retrying is cheap and within-boot, which is what a ≥80% endpoint needs.

## 6. Upstream sync — 2026-10-10

`work/upstream/repo` was on `main` @ `3d4306c` (#335, 2026-10-07). Per Steve: switched to `main`,
`git fetch --depth=200 origin main`, fast-forwarded to **`9cdc4ac` (#368, 2026-10-09)**. Only **two**
new commits: `11abc7a fix(profiles): Incorrect route on MEIZU 21` (+ its merge). That fix changes a
**6.1** device's route (`select_stack` → `tcp_zerocopy`) — **nothing that affects dace**. My dace edits
(`#undef PAGE_SIZE`, `MM_ORDER = 2`, the `index.conf` registration) were stashed, the merge applied,
and popped back cleanly. The dace-only build was rebuilt on the new main.

**Re-characterization with `MM_ORDER = 2`**: the crash signature has now moved all the way to the
canonical **`rt_mutex_adjust_prio_chain+0x4b8`** (the reclaim miss, `Comm: upgl2`) — i.e. after the
geometry fix the upstream hits the **same wall as our own port**, which is exactly what "dace is now
addressed correctly, the remaining problem is the reclaim race" predicts. So the geometry gap is
closed; the frontier is now the same heap-grooming reclaim the whole technique turns on.

