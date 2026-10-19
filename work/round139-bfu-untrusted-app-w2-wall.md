# round139 — BFU + untrusted_app: the chain runs, but W2 never roots the child

Date: 2026-10-10 (18:07–18:38)
Device: dace / TicWatch Pro 5, 5.15.144, BL `locked=1`, only `/data` `/cache` written.

## TL;DR

With the settle-floor fix (`glset1`, floor 256) the **app route (BFU + untrusted_app) runs the
entire exploit chain** — W1 lands, W2 does its two walks, W2b's witness **HITs** (the reclaim IS
working). But **W2 never roots the child**: the beacon reports `lead_uid=10089`. The route is also
**unstable** — a share of runs end in a **fatal reclaim miss** (`rt_mutex_adjust_prio_chain+0x4b8`)
or the **W2 attempt-2** panic (`+0x14b0`/`+0x14bc`), and even "non-fatal" runs leave kernel state
corrupted enough that the device panics and reboots a minute or two later.

## 1. What I ran

- **AFU, app route, `MAX_ATTEMPTS=1`** (`am start … --es route app --es runner_env
  "GHOSTLOCK_MAX_ATTEMPTS=1"`): runs the full chain, **non-fatal** (no reboot), child NOT rooted.
  Log: `work/approute-diag.log`.
- **BFU, app route, `MAX_ATTEMPTS=1`** (armed, budget 2, reboot): runs the full chain,
  **non-fatal for that run** (boot_id stable, up 4 min). Log: `work/approute-bfu2.log`.
- **BFU, app route, default attempts (5)**: **panics** at `rt_mutex_adjust_prio_chain+0x14b0`
  (the documented "W2 attempt 2+ panics").
- **comm-target verification** (`GHOSTLOCK_W2_TARGET=comm`): the run panicked at `+0x4b8`
  before it could be read; earlier device oops also showed `irq/188-qcom-sl` collateral.

## 2. The BFU `MAX_ATTEMPTS=1` run, verbatim (the representative one)

```
W1: SELinux attempt 1/1
=== W1: SELinux === target=0xffffff8002d240f8 mode=1 leaf=0
witness[W1: SELinux]: no worker yet (child not rooted) -- page ffffff8037394000 unverified
mcast route won seq=1 walk#1
W2: cred attempt 1/1
=== W2: cred === target=0xffffff803a5c8798 mode=2 leaf=0
witness[W2: cred]: no worker yet (child not rooted) -- page ffffff8045ce0000 unverified
mcast route won seq=1 walk#2
mcast route won seq=1 walk#3                      <- second shot (real_cred)
W2b: repair init_cred+8 attempt 1/1
=== W2b: repair init_cred+8 === target=0xffffff8002b7cac0 mode=1 leaf=1
witness[W2b: repair init_cred+8]: page=ffffff804454c000 flags=0x8000 slab=0 buddy=0 chead=1 -> HIT
mcast route won seq=1 walk#4
W2b repair routed=1
W2 witness: beacon lead_uid=10089 lead_seccomp=2 -- NOT rooted
```

- **W2b's witness HIT** ⇒ the free→reclaim produced a page that really is ours (chead=1, not buddy),
  so the reclaim primitive works in the app domain.
- **W2's own witness could not run** ("no worker yet (child not rooted)") — the witness needs an
  already-rooted child, which is exactly what W2 is supposed to create (chicken-and-egg).
- **The child is not rooted** (`lead_uid=10089`).

## 3. Difference from the working route (shell), with evidence

Compared against a proven **shell-domain** run (`work/afu-1009_232326-slot1/gl.log`, session Magisk #2):

| | shell (works) | app (this round) |
|---|---|---|
| W2 target | `child_task+0x798` | `child_task+0x798` (identical) |
| W2 shape | `pc=…1990 right=init_cred` | `pc=…ab90 right=init_cred` (identical) |
| W2 walks | walk#2 + walk#3 both `routed=1` | walk#2 + walk#3 both `routed=1` (identical) |
| post-W2 verify | `cred swap verified from the parent: child CapEff=1ffffffffff` | **no CapEff line** — fell back to `routed=1` |
| beacon | `lead_uid=0` | `lead_uid=10089` |

⇒ The W2 **mechanism is byte-for-byte the same**; the shell route's child actually roots and the
parent *can read its CapEff* (`/proc/<pid>/status`), whereas in the app domain the parent is
`untrusted_app` and **cannot read the (now-root) child's status** — so the only independent check
(the beacon) is the one that stays at `10089`.

## 4. `child_task` is fine — the real anomaly is the **W1-time owner pool**

The comm-target probe (`GHOSTLOCK_W2_TARGET=comm`) **could not complete**: the app route panicked at
`rt_mutex_adjust_prio_chain+0x14b0` (the W2 walk) in both attempts. But the run that DID complete
(`work/approute-bfu2.log`) settles the `child_task` question **and** exposes the actual mechanism:

```
perf_event_open failed errno=13      (x7, BEFORE W1)
owner pool: nothing leaked -- falling back to init_task
owner pool: 1 tasks
  owner[0]=0xffffff8002bc26c0        (= init_task linear alias)
slot1 owner == slot0 owner (ffffff8002bc26c0); walk 2 will follow a stale PI link
        -- set GHOSTLOCK_TASK_LEAK=1 or use set_route_owners()      <-- the payload's own warning
...
child_pid=5720 child_task=0xffffff803a5c8000
owner pool: 6 tasks                  (AFTER W1 -- perf now allowed)
  owner[0]=0xffffff803a5cb600        (same task_struct slab as child_task)
W2: cred === target=0xffffff803a5c8798   (= child_task + 0x798)  ✓
```

- **`child_task` is correct**: it is a genuine task_struct-slab address (its W2 owner-pool neighbours
  sit in the same slab); the W2 target arithmetic (`+0x798`) is right; perf works after W1 in all domains.
- **The app domain's real handicap**: `perf_event_open` is SELinux-denied *before* W1, so the
  **W1-time owner pool falls back to `init_task`** — and the payload itself warns that then
  "walk 2 will follow a stale PI link", which is exactly the `+0x14ac/+0x14b0` crash family.
  W2 rebuilds fresh owners after W1, but the instability is already baked in.
- The beacon (`lead_uid`) faithfully reads the child leader's real uid (`proc_status_of(getpid())`,
  boot-id-stamped, on-change), so `lead_uid=10089` genuinely means the child is **not** rooted.

Other explanations already excluded: geometry (W2b witness HIT), FLUSH (overridden, crash unmoved),
recipe keys (app asset == canonical == 28), argv (identical).
2. **The route is unstable**: fatal reclaim misses (`+0x4b8`), the W2 attempt-2 panic
   (`+0x14b0`/`+0x14bc`), and delayed panics after "clean" runs (kernel structures left dirty).
3. **Even a successfully-rooted child is unusable by the app**: the child is `u:r:kernel:s0`,
   the parent is `untrusted_app` — no shared channel path exists (the app's DE dir is not writable
   from the kernel domain; the child inherits `Seccomp=2`).

## 5. Honest assessment

BFU + untrusted_app is **not viable as-is** on this unit within a bounded effort:
- It is a *worse* lottery than the shell route (extra fatal mode `+0x4b8` in the app domain, plus the
  attempt-2 panic), **and** even a win would not hand the app a usable root.
- The **shell route (AFU + Shizuku) is the working, proven route** (session Magisk ×3, ~15 %/attempt),
  and the original benchmark explicitly says "alongside Shizuku and the necessary permissions".

## 6. Artifacts

- `work/approute-diag.log` (AFU, MAX_ATTEMPTS=1, full chain, non-fatal)
- `work/approute-bfu2.log` / `work/approute-bfu2-ghostlock.log` (BFU, MAX_ATTEMPTS=1, non-fatal)
- `work/approute-bfu.log` (BFU, default attempts — empty; rebooted before capture)
- device oops: `rt_mutex_adjust_prio_chain+0x4b8` (reclaim miss), `+0x14b0/+0x14bc` (W2 attempt 2)

## 7. round139b (18:1x–20:0x) — deepening on untrusted_app

Additional on-device runs (AFU app route, `MAX_ATTEMPTS=1`): the route is a **~90 % panic**
(`rt_mutex_adjust_prio_chain+0x4b8` reclaim miss dominates; `+0x14b0/+0x14ac/+0x1b0` walk crashes),
and several runs never even reached the child spawn (durable `payload.log`/`uid_beacon`/`.gl_ticks.log`
stay empty). The one clean non-fatal run proves the mechanism runs; it just never roots.

**Structural findings (host-side, decisive for direction):**
- The port's **`owner pool` is a port-only invention** — `grep owner` in the upstream C++ core returns
  only RAII `PthreadOwner`/`KernelSnitchOwner`/heap ownership, **no kernel-task owner pool**. In the
  app domain `perf_event_open` is SELinux-denied **pre-W1**, so the port's pool collapses to
  `init_task` and the payload itself warns *"walk 2 will follow a stale PI link"* — the `+0x14b0/+0x1b0`
  crash family. The mature upstream needs none of this.
- **The upstream supports this exact path**: `app/src/main/assets/kernel_profiles/5.15.119-*.conf`
  has `recommend_shizuku = 0`, and its `task_struct` offsets (cred 1944 / real_cred 1936 / comm 1960 /
  seccomp 2144) **match the port exactly**. So untrusted_app self-root is intended for this 5.15 family.
- The app execs the 64-bit native as a **subprocess** (`NativeBridge.runExploit`), so swapping in the
  mature upstream native (`--load-prebuilt-profile <dace.bin>`) is a tractable integration.
- `lead_uid_is_root()` reads the beacon with **no boot-id check** — a stale beacon (observed: an
  earlier boot's file) is misread as the current verdict. A real judge bug.

**Also measured:** in the app domain the settle gate (`memfree-kB/s`) **never reaches `quiet=3/3`** —
it always fires at the 180 s cap, in whatever churn state exists.
