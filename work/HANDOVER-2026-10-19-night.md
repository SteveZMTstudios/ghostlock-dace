# HANDOVER — 2026-10-19 night (authoritative, verified only)

**Everything in this file is either measured on device or read from a checked-out
source/binary. Anything I could not verify is in the OPEN section, not stated as
fact. If you are continuing this work, read this file first and do not
re-derive.**

---

## 1. Objective and current status

- **Goal**: TicWatch Pro 5 (`dace`, kernel `5.15.144-android13-8-gc8ae98590581-ab151`,
  build `379`, BL locked) gets root + **session-level Magisk** through the app
  itself (shizuku route first, pure app domain later).
- **Status: no root, no Magisk.**
- **Furthest reached today**: `enforce=0 -- write LANDED` (W1) and W2-cred both
  landed **twice** — shots `c3b` and hunt `attempt-2`. The chain dies at
  W2-cred/W2b.

---

## 2. Repo state (all committed, working tree clean)

| repo | HEAD | what |
|---|---|---|
| `security-audit` | `38904a0` | whole-workspace snapshot; `63f31ec` = hot.sh + hunt script |
| `work/tools/ghostlock-app` | `387f874` | handshake opt-in; `edc2c2b` = config reverted to the verified shape |

**Payload currently in the APK**: built from **current source** (has the
force-consumer=1 fix). `tools/ghostlock-app/gl226` (sha `d583e926`, the only
binary with a live-root record) is still on disk and can be swapped back with:

```bash
cd "E:/Users/Documents/Agent Workspace/security-audit/work"
for d in GhostLockApp/app/src/main/jniLibs/arm64-v8a \
         GhostLockApp/app/src/main/jniLibs/armeabi-v7a \
         GhostLockApp/app/src/main/cpp/runner; do
  cp tools/ghostlock-app/gl226 "$d/libghostlock64.so"
done
cd GhostLockApp && rm -f app/build/outputs/apk/debug/app-debug.apk \
  && ./gradlew assembleDebug -q --offline
```

To fire one shot:

```bash
export MSYS_NO_PATHCONV=1
cd "E:/Users/Documents/Agent Workspace/security-audit/work"
POSTBOOT_WAIT=0 timeout 700 bash hot.sh "" "<tag>"
adb shell "cat /data/local/tmp/.ghostlock_native.log"
adb shell "cat /sys/fs/pstore/dmesg-ramoops-0"     # the Oops, always fresh
```

**`MSYS_NO_PATHCONV=1` is mandatory for `adb push`** — without it Git Bash
rewrites `/data/local/tmp/...` into a Windows path and the push reports success
while writing nothing.

---

## 3. The decisive variable: `GHOSTLOCK_CORE=3`

It is in the `RK` of the one command line that produced a live root
(`work/afu-magisk-hunt.sh`, attempt 8/12, evidence `work/afu-1010_013546-slot1/`)
and **every shot from this tree omitted it**. `work/hot.sh` now defaults to it.

| shot | cpu pair | result |
|---|---|---|
| c3b | `main=3 consumer=0` | W1 + W2-cred landed |
| hunt attempt 2 | `main=0 consumer=1` | W1 + W2-cred landed |
| hunt attempt 1 | `main=0 consumer=2` | failed |
| src1 (current source) | `main=0 consumer=1` | walk#1 panicked |

The app parses `runner_env` as **one line** (`Jailbreak.kt`,
`raw.substringBefore('#')`), so a semicolon-separated list collapses into a
single bogus key and nothing lands. **One key per invocation.**

---

## 4. The failure mechanism (proved by BTF arithmetic, not inferred)

`struct mm_struct` (anonymous struct, BTF type 55, 59 members, size `0x3e0`):

```
+0x148  arg_start   +0x150  arg_end   +0x158  env_start   +0x160  env_end
+0x168  saved_auxv  []        <-- spans 0x168..0x2d8
+0x2d8  rss_stat
```

A 16 KiB order-2 slab holds 16 mm_structs of `0x400`, and
`fake_lock = page + 0xE80 = 3*0x400 + 0x280`, i.e. the **4th mm_struct's
+0x280 — inside `saved_auxv`**. So `x0 = *(fake_lock+0x10)` reads an `AT_*`
entry, which is a **user-space pointer**. Measured twice:
`0x000007fe93d7f87` and `0x000007fe3d95f87`, both `0x000007fe...`.

`rt_mutex_adjust_prio_chain+0x4b8` is `ldr x8, [x0, #0x38]`, faulting at
`x0+0x38`; `x27` (== `fake_lock` exactly) comes from `waiter->lock`, which the
**stamp** writes and which is correct. So: **the stamp lands, the page does not
hold the template.** The freed order-2 block was not handed to the skb frag
pages.

**This is why every shot printed identical spray numbers**
(`flush_poked(pre=0 post=0)`, `queued_frag_pages=1248`,
`early collision screen 16/7 at 31%`) and still failed — it looked like a
lottery and was not.

---

## 5. FALSIFIED — do not retry

| hypothesis | evidence |
|---|---|
| the machine needs to be quiet | screen off + settle reached a genuine quiet point: `cpu-kwork=2`, `quiet=3/3` (quieter than the landing run's 3) — the walk still died |
| sleeping the screen helps | shot c3c: `[-] core 3 not active; remapping main -> 0` — the payload's own `sched_getaffinity()` lost CPU 3. All cpuset groups are `0-3`, so it is not the cgroup |
| MemFree / procs regime | hunt attempt 3: `memfree=10208kB procs=481` ≈ the landing run's `10644kB / 472` — still failed |
| app-side drift | clean `dd45b5e` app + gl226 also failed (and the clean app does not pass the recipe, so settle degrades to 3000/20000) |
| presteal pool | both runs print `pool(held=0 seed=0 rel_pairs=0)` — the pool is off; the "1040 blocks" comment only applies to `use_presteal==1` |
| `waiter_off` / shape / tri knobs | those all govern the stamp, and the stamp is proven correct |

---

## 6. Config restored to the verified shape (`edc2c2b`, `387f874`)

`GHOSTLOCK_FLUSH=0` (had drifted to 1 → `flush_poked(pre=8)` vs the landing
run's `pre=0`), `MCAST_SHAPE` default A (my invented shape C removed),
`STAMP_EXACT`/`PAGE_LOCK`/`MOVRECLAIM` all off, `WTASK=pool`
(`waiter->task = page+0x1280`), stamp handshake off (62374ed has none — its
restamp loop runs 50000 rounds **concurrently** with the walk; the handshake I
added serialised it down to one chance).

---

## 7. OPEN — not yet answered

1. **Why the payload's affinity mask sometimes excludes CPU 1 and CPU 3.**
   `init_cpu_config` reads `sched_getaffinity(0,...)` of its own thread; the
   payload runs in a Shizuku UserService process forked by `shizuku_server`
   (measured `Cpus_allowed: 0-3`, `cpuset:/`). The mask was never captured
   while the payload was alive — its window is short and the background hunt
   was reaped twice. **This is the first thing to measure**: poll
   `/proc/<pid>/status` for `Cpus_allowed_list` during a run.
2. **The consumer-core rule.** Landing happened with consumer 0 and 1;
   consumer 2 failed. `gl226` (= `62374ed`) has no force-consumer=1 logic
   (added 2026-10-13/15) and picks 2 when CPU 1 is absent. The current-source
   payload forces 1 — but shot src1 still panicked, so consumer=1 is not
   sufficient on its own.
3. **W2-cred / W2b is where the chain dies.** Each hop needs its own page to be
   reclaimed, so the per-page hit rate multiplies through the chain.
4. Shot `s1` (current-source payload) produced `rt_mutex_adjust_prio_chain+0x1b0`
   — the old `waiter->lock == 0` signature, **unexplained**; it is a different
   failure from `+0x4b8` and was not analysed.

---

## 8. Device health

`getenforce` = Enforcing, `/data` spot-check of 40 files shows **zero**
`unlabeled`; every panic today left the SELinux labels intact. Boot reason after
each failure is `kernel_panic,oops:_fatal_exception` (expected — `panic_on_oops=1`).
