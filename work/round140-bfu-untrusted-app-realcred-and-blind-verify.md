# round140 — BFU + untrusted_app: the *real_cred* half is the wall, and the app route is verify-blind

Date: 2026-10-10 (21:0x–21:3x)
Device: dace / TicWatch Pro 5, 5.15.144, BL `locked=1`, only `/data` `/cache` written.
Payload in play: `gl227` = `c98c7da665d177c28064a32a193e86f41779cd5415ea6792b9e0e28e599a539b`
(verified: installed APK's `lib/*/libghostlock64.so` == source jniLibs == this sha; recipe asset ==
`work/recipe/dace-5.15.144.env`, 28 keys, byte-identical).

## TL;DR

Two **independent** app-route (BFU + untrusted_app, uid 10089) defects, both now pinned:

1. **The W2 cred write LANDS; the W2 *real_cred* write MISSES.** The child's own objective check
   reads back `cred=4294967168` (= `0xFFFFFF80`, i.e. `task->cred` really is the swapped init_cred
   whose +0 head was clobbered by the relink collateral) but `real=10089` (`task->real_cred` is
   **unchanged**). `commit_creds()` requires `task->cred == task->real_cred`
   (`BUG_ON(task->cred != old)`, kernel/cred.c:459), so the child correctly *refuses to commit* and
   `_exit(3)`s. ⇒ the child is never rooted. This is not "W2 never runs" (round139's wording) — W2
   runs, the **first** half lands, the **second** half does not.
2. **The app route is verify-BLIND.** `untrusted_app` cannot read selinuxfs
   (`/sys/fs/selinux/enforce`) nor a rooted child's `/proc/<pid>/status`. So *every* stage verifier
   (`check_selinux_off`, `verify_cred_swap_stage`, `verify_realcred_stage`) returns "unknown" →
   `retry_write_stage()` treats it as failure and **re-sprays up to `MAX_ATTEMPTS` times**. With the
   shipped `GHOSTLOCK_MAX_ATTEMPTS=5`, W1 alone burns 5 full sprays (each a fresh reclaim lottery)
   and panics. Measured this session: an armed BFU boot with `MAX_ATTEMPTS=5` **panicked during the
   W1 retry loop**, before W2 was ever reached.

⇒ The recipe's `MAX_ATTEMPTS=5` is correct for the **shell** route (which verifies and stops early)
but **wrong for the app route**: there, retries are blind sprays, so 5 attempts ≈ 5 panic tickets.
`MAX_ATTEMPTS=1` is the app route's correct value (matches the existing app-side `FLUSH=1` override,
which exists for exactly the same "the app runs in a different regime than the recipe assumes" reason).

## 1. Evidence — the real_cred half misses (app route, BFU)

`work/bfu-shot-1010_212107/…` and `work/approute-bfu2.log`. The app route reaches the full chain:

```
owner pool: 6 tasks                         (rebuilt AFTER W1 -- perf works post-W1)
W2 owners: 6 fresh tasks from the pool
=== W2: cred === target=ffffff803a5c8798    (= child_task + 0x798, task->cred)
  pi_tree = {pc=init_cred right=0 left=target} -> *(target)=value  [upstream shape]   <- LANDS
  mcast route won seq=1 walk#2
second write target=ffffff803a5c8790        (= child_task + 0x790, task->real_cred)
  mcast route won seq=1 walk#3              <- reports "won" but does NOT store
...
W2 witness: beacon lead_uid=10089 lead_seccomp=2 -- NOT rooted
...
ORACLE child still running (no exit status)
cred pair never closed (cred=4294967168 real=10089) -- refusing to commit
```

- `cred=4294967168` = `0xFFFFFF80` ⇒ the **cred** half landed (getuid() returns the high half of the
  clobbered init_cred pointer — the documented success signature, main.c:4270-4279).
- `real=10089` ⇒ the **real_cred** half did **not** land: `read_realcred_uid()` reads
  `/proc/self/status` "Uid:", which the kernel fills from `get_task_cred()` = `task->real_cred`.
- Both walks printed `mcast route won` and `route done … success=1` — i.e. **"route won" ≠ "store
  landed"**, and the second store silently missed.

### The mechanics are byte-for-byte identical to the working shell route

| | shell (works) `afu-1009_232326-slot1` | app (fails) `approute-bfu2.log` |
|---|---|---|
| W2 cred target | `child_task+0x798` | identical |
| W2 cred shape | `pc=target-8 right=init_cred left=0` | identical |
| second-shot target | `child_task+0x790` (same page, no respray) | identical |
| second-shot shape | `pc=target-8 right=init_cred left=0` | identical |
| both walks | `routed=1` | `routed=1` |
| **post-W2 verdict** | `cred swap verified: child CapEff=1ffffffffff` | **no CapEff line** (parent cannot read the child) |
| beacon | `lead_uid=0` | `lead_uid=10089` |

⇒ Same primitive, same addresses, same shapes; the app route's second store just misses (and the app
parent cannot independently see that, because it cannot read the (now root) child's `/proc`).

## 2. Evidence — the app route is verify-blind (new)

Armed BFU boot with the recipe's default `GHOSTLOCK_MAX_ATTEMPTS=5` (`bfu-shot-1010_212107`):

```
GHOSTLOCK_FORCE_W1=1 -> running W1 although SELinux already reads permissive
SELinux enforce unreadable; assuming enforcing and running W1
W1: SELinux attempt 1/5
  store bytes: 00 c1 47 (enforcing/checkreqprot/initialized)
  mcast route won seq=1 walk#1
W1: SELinux attempt 2/5                    <- verify failed, blind re-spray
  store bytes: 00 81 ae …
  …
=> panic, device offline at t=105 s, during the W1 retry storm.
```

- W1's write is a reclaim lottery like every other write; when it misses, `check_selinux_off()`
  cannot confirm (untrusted_app cannot read selinuxfs), so the stage **retries blind**. Each retry is
  another ~2.5 s spray = another panic ticket. 5 of them before W2 even starts.
- The prior **non-fatal** app run (`approute-bfu2.log`) used `MAX_ATTEMPTS=1` and completed the whole
  chain without a panic — the retry storm is what kills the app route, not the chain itself.

## 3. Structural note — the port's design is *not* upstream's

Confirmed by reading the mature upstream C++ core (`work/upstream/repo`):
- `cve_2026_43499_backend.cpp:220-224` writes **only** `"W2: cred"` (`task_cred_off`). There is **no
  real_cred write** anywhere in the upstream W2 flow.
- Upstream repairs the cred-head collateral with a **fast-repair prebuilt page**
  (`w2_fast_repair_activate`, `MulticastPolicy::w2_fast_repair_prebuild`) rather than a second cred
  slot, and clears seccomp with an explicit **W3: TIF_SECCOMP + seccomp mode** write.
- Consequence: upstream's child never needs the cred pair to close and never calls
  `commit_creds()` through a userspace `setresuid` — so it never hits the "real_cred must land too"
  wall the port hits.

The port's `task->cred` **+** `task->real_cred` two-shot sequence (needed only because the port
normalises via `setresuid`/`setresgid`, main.c:3055-3084) is a **port-only design**; the app route
dies at its second half. (This is the same family as round139's finding that the port's *owner pool*
is a port-only invention: in the app domain the port leans on mechanisms upstream does not use.)

## 4. What this session changed on the device

- Enabled the app, armed BFU twice with a one-shot runner_env override, ran one `bfu-boot-shot.sh`
  per arm. **Both armed boots panicked** (1st: W1 retry storm with MAX_ATTEMPTS=5; 2nd: W2 cred walk
  with MAX_ATTEMPTS=1+FRESH=1). No doors, no root.
- Device restored to safety: **disarmed** (`disarmed by intent`), `retry_budget -> 0`,
  `armed=false` (`boot: LOCKED_BOOT_COMPLETED locked=true armed=false`), Enforcing, no payload,
  no magisk, BL `locked=1`. Final boot id this session: `6c5499de`.

## 4b. 2026-10-10 21:5x — the fix was built and installed, but W1 never lands: the pre-W1 owner is `init_task`

Built a payload with the upstream-aligned fix (repair `init_cred+4` so `getuid()` reads 0, and take
the early-out in the child's pair-wait so no `commit_creds` is needed) — `52205f1c…`, identical
`.text` to `gl227` except +248 B for the edit. Rebuilt + installed the APK, armed one BFU boot, ran
`bfu-boot-shot.sh`. **Panicked at `rt_mutex_adjust_prio_chain+0x14b0`, `Comm: libghostlock64`,
during W1** — so the new code was never reached. Full payload stream (`work/bfu-shot-1010_215108/`):

```
owner pool: nothing leaked -- falling back to init_task      (perf denied pre-W1 in the app domain)
...
=== W1: SELinux === target=0xffffff8002d240f8 mode=1 leaf=0
slot1 owner == slot0 owner (ffffff8002bc26c0); walk 2 will follow a stale PI link
                                    -- set GHOSTLOCK_TASK_LEAK=1 or use set_route_owners()
  pi_tree = {pc=<page>+0x100 right=0 left=target} -> *(target)=value  [upstream shape]
  store bytes: 00 c1 f2 (enforcing/checkreqprot/initialized)
page … stores byte … over selinux_state.initialized (bit0=0 …); taking another   (x2, safety check)
… then panic at rt_mutex_adjust_prio_chain+0x14b0
```

**The decisive fact:** in the app domain `perf_event_open` is denied *before* W1, so the W1-time
owner pool collapses to `init_task` — the payload's own warning (`slot1 owner == slot0 owner …
walk 2 will follow a stale PI link`) fires on **every app-route write**, and the crash family it names
(`+0xfa8` / `+0x14b0`) is exactly what the app route dies of. So the app route is not merely
"W2's second half misses" (section 1): **W1 itself is unstable for the same root reason** — it has no
real task owner. In the shell route the pre-W1 owner pool has 7 real tasks (uid 2000 can
`perf_event_open`), so W1 is stable there. This is round139 §7's structural finding, now shown to
bite at W1, not just W2.

**Why upstream does not have this problem:** the port's kernel-task *owner pool* is a port-only
invention (round139 §7) and upstream's write path needs no such owner. So both app-route walls —
(a) the `init_task` owner for W1 and (b) the `cred`+`real_cred` pair design — are consequences of the
port's app-domain implementation diverging from upstream's, not of anything the kernel makes
impossible.

## 4c. 2026-10-10 22:3x–22:5x — the "align with upstream" test: upstream also dies at W1

Implemented path (B): the app now ships and can drive the **mature upstream native**.
- `libglup64.so` (= `upstream/repo/build/native/ghostlock`, the 2.9 MB static arm64, built with the
  dace `MM_ORDER=2` change) in `jniLibs/{arm64-v8a,armeabi-v7a}` so PM extracts+execs it;
- the dace GLK1 profile at `assets/ghostlock/glk1/dace.bin` → extracted to the **device-protected**
  filesDir (a first attempt used `ctx.filesDir`, which at BFU is the CE dir and returned null → the
  native ran `--load-prebuilt-profile ""` and exited rc=255 cleanly with no panic);
- `jni_bridge.c` gains an `upgl=<profile>` mode → `argv = {runner, "--load-prebuilt-profile", <path>}`;
- `Jailbreak.useUpstream` flag → `ExploitService.execRunner` picks the upstream runner; upstream's
  stdout is captured (the port's self-mirror env is cleared) so its own log reaches logcat.

**Result (`work/bfu-shot-1010_224724/`):** the upstream native loads the profile and runs in the app
domain (uid 10089, BFU), reaches the **first route (W1)** and panics:

```
[spray] prepare_kernel_page retry 1/4, 2/4 (even byte over selinux_state.initialized) -> ok attempt=3
[T+6899ms] heap spray done
[route] creating waiter/owner/consumer ; consumer thread running on cpu=1
[route] waiter parked; owner started
[route] CMP_REQUEUE_PI ret=-1 errno=35; waiting route_done
=> panic:  Comm: libglup64.so  rt_mutex_adjust_prio_chain+0xe10   (device offline ~30 s in)
```

⇒ **The app-domain W1 crash is NOT the port's owner pool.** The mature upstream — which has no
kernel-task owner pool and never writes `real_cred` — dies at the *same first write*, on the same
route. So on dace the app domain (untrusted_app) is hostile to this primitive **regardless of
implementation**: the ~90 % panic rate is a property of the domain, not of the port's extra
mechanisms. (It is still a lottery, not deterministic: the port's app route did complete W1 in some
earlier runs, e.g. `approute-bfu2.log`.)

Note the upstream native *does* run — profile loads, sprays, picks a safe page, builds the route —
so the integration itself is sound; it is the W1 store that crashes first.

**Also tried the last flagged no-recompile lever:** `GHOSTLOCK_CORE=3` (the IRQ-free CPU on dace;
`/proc/cmdline` `irqaffinity=0-2`) on the port app route (`work/bfu-shot-1010_225158/`). The payload
accepted it (`owner thread … cpu=3`, `waiter … cpu=2`, `consumer … cpu=0`) and **still panicked at
W1**. So CPU affinity is not the lever either.

### Session tally (device left safe)

4 armed/attempted BFU boots this session (3 armed + 1), **all panicked**; 0 doors, 0 root. Final state:
disarmed, `retry_budget=0`, `armed=false`, Enforcing, battery 100 %, BL `locked=1`, no payload/magisk.

## 5. Conclusion & next step

- The app route's root cause is **two compounding walls**, both structural to the port's app-domain
  implementation:
  (a) the W2 **real_cred** store misses (the port's `cred`+`real_cred` pair design);
  (b) the app route cannot verify any stage → blind retries → panic (made worse by `MAX_ATTEMPTS=5`).
- **Cheap correct fix (no redesign):** force `GHOSTLOCK_MAX_ATTEMPTS=1` for the app route, exactly
  like the app already forces `GHOSTLOCK_FLUSH=1` (`Jailbreak.runnerEnv()`), so armed boots stop
  burning 5 sprays per stage and stop panic-storming.
- **Fix for the real wall:** align the app route with upstream — i.e. **do not require the cred pair
  to close**. Either (i) write only `cred` + use a prebuilt repair page (upstream's shape) and clear
  seccomp via W3, or (ii) drive the mature upstream native
  (`--load-prebuilt-profile build/kernel-profiles/5.15.144-…bin`) from the app's existing
  `NativeBridge.runExploit` subprocess path. (ii) is the round139 option 2 and is the smaller code
  change if round137's `MM_ORDER=2`/profile work holds.
- **Honest rate check:** the app route panics on most tries *independently* of the real_cred issue
  (2/2 armed boots panicked this session; round139 saw ~90 % panic). So "≥80 % BFU app self-bootstrap"
  is not reachable by knob-tuning; it needs the structural change, then re-measurement.

## 6. Artifacts
- `work/bfu-shot-1010_212107/` (armed boot #1, MAX_ATTEMPTS=5 → W1 retry-storm panic)
- `work/bfu-shot-1010_212528/` (armed boot #2, MAX_ATTEMPTS=1 + FRESH=1 → W2 cred walk panic)
- `work/approute-bfu2.log` (round139's non-fatal MAX_ATTEMPTS=1 run — the `cred pair never closed`
  line is the smoking gun reinterpreted here)
- `afu-1009_232326-slot1/gl.log` (shell route that DOES close the pair)

## 7. 2026-10-10 23:5x — PORTED upstream's synthetic credential into the fork

Per the direction "port upstream mechanisms into the fork; no rewrites": implemented upstream's
synthetic-credential model (`support/util.cpp:191 fill_profile_cred_copy`) in the fork, tailoured to
dace. The fork already had the scaffolding (`fill_init_cred_copy` @ `CRED_COPY_OFF`, called for W2
mode 2) but it was incomplete (no reference objects, no security) and **unused as the W2 value**
(W2 installed the live `init_cred`).

Changes (`src/core/util.c`, `src/core/main.c`):
- `fill_init_cred_copy(p, off, cred_kaddr)` now writes a complete dace `struct cred`:
  `usage=256`; uid/gid/… = 0; `cap_permitted/effective/bset` = full; `security` -> a synthetic
  `task_security_struct` (`osid=sid=1`) placed at `cred+0x100`; and the four reference objects
  `user/user_ns/ucounts/group_info` (`cred+0x80/0x88/0x90/0x98`) resolved to the dace `init_*`
  statics via `data_addr(KIMAGE_TEXT_BASE + off)` with offsets decoded from the dace profile's cred
  block (`init_user` 0x2AA3580, `init_user_ns` 0x2C499E0, `init_ucounts` 0x2AA3AF0,
  `init_groups` 0x2AA3628).
- W2 (mode 2, child-node) value = `payload_base + CRED_COPY_OFF` when `GHOSTLOCK_SYNTH_CRED=1`
  (else the old live `init_cred`). **The η-relink collateral then lands inside our own page, so
  `W2b` (init_cred+8) and the cred+4 repair are skipped entirely — two fewer blind writes.**
- `synth_cred_enabled()` = env `GHOSTLOCK_SYNTH_CRED` (default off; one var to revert).

Built (`95d0a531…`) and run in the **shell domain** (BFU, afu-style, fixed settle, MAX_ATTEMPTS=1).
**Mechanism verified on-device:** W2's `payload waiter … value=ffffff802d82e000` where the page base
is `ffffff802d82c000` — i.e. W2 now installs **our** synthetic cred at `page+0x2000`, not
`init_cred`; the run log shows W2b is no longer emitted.

**Status / open item:** the runs that reach W2 are still dominated by the ordinary reclaim lottery
(the shot whose walk missed panicked at `rt_mutex_adjust_prio_chain+0x4b8`, `Comm: glsynth`), so a
"W1 and W2 both land" shot has not yet been captured with the synth cred. Next: iterate shell shots
until both land and confirm the child reads uid=0/gid=0 with **no** pair-close and **no** normalise
(the round140 early-out already skips the commit), then measure the per-write rate.

### 7a. WIN (2026-10-11 00:0x) — synth cred produces a clean root on the shell route

Iterating shell-domain shots (fixed settle, `MAX_ATTEMPTS=1`, `GHOSTLOCK_SYNTH_CRED=1`), shot 3
landed W1 and W2. Evidence (`work/synth-cred-win/gl-synth-cred-doors-open.out`):

```
=== W2: cred === target=0xffffff8046964f98 mode=2 leaf=0
mcast route enter walk#2 … target=ffffff8046964f98 value=ffffff8026466000   <- OUR cred (page+0x2000)
mcast route won seq=1 walk#2
mcast route won seq=1 walk#3                                               (real_cred second shot)
waited 900ms for the cred pair (cred/real_cred now match)
payload creds normalised to uid=0 gid=0
[GLROOT] payload: doors open
uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0
W2 witness: beacon lead_uid=0 -- child_task really is uid 0 (independent of the route)
W2: chain alive -- witness=1 route_cred=1 route_real=1 (independent read confirms uid 0)
```

**No `W2b` stage** appears (skipped, as designed). So the ported synthetic-credential mechanism
works end-to-end: W2 installs a self-contained cred, the child ends up `uid=0 gid=0` with full
caps and a synthetic SID, and the root channel opens — with the init_cred repair path deleted.

Open: this shot still closed the pair via the recipe's `W2_SECOND=realcred` (same-page second shot);
the synth cred makes that optional, not required (the round140 early-out skips commit when
`getuid()==0`). Next: (1) measure the per-write rate with the synth cred vs the live-init_cred path,
(2) carry the same payload into the app/BFU domain, where the remaining wall is W1 itself.

## 8. 2026-10-11 00:2x — ported upstream's route-owner model (fake owner); result mixed

Second mechanism ported. Diffing the two implementations showed the port and upstream differ in the
**lock owner**:

- upstream (`support/util.cpp:380`): `put64(p, LOCK_OFF+0x18, heap.current.fake_task | 1)` — the PI
  walk boosts **its own crafted task_struct in the page** (body written at `fake_task_off`);
- port (util.c): owner forced to a **real** task (`S_TASKP` = init_task / leached current) — "Owner
  MUST be a real task_struct".

Because `rt_mutex_adjust_prio_chain` boosts the owner, the port's choice is exactly why it needed a
kernel-task owner pool and why, pre-W1 (perf denied → pool = init_task), it walked init_task's tree
and crashed (`+0x14b0`/`+0x1b0`, the "stale PI link" warning). Ported upstream's model under
`GHOSTLOCK_FAKE_OWNER=1` (owner = `(payload_base+S_TASK)|1`) — payload `59b93920…`.

**Measured (shell route, BFU, synth cred + fake owner, max attempts 1):**
- the `slot1 owner == slot0 owner … stale PI link` warning **disappears** (as expected); and
- **but W2 no longer lands**: shot 5 won walk#2 yet the beacon read `lead_uid=2000 … NOT rooted`
  (with the real owner the same setup had rooted). So the fake-owner scheme as ported does **not**
  transfer — the port's crafted fake task is evidently not populated to the point the walk needs
  (upstream writes the same fields, so something else — the compact-layout owner slot, or a field the
  walk requires that upstream's builder fills elsewhere — is still missing).

**App domain (armed BFU, synth cred + fake owner):** two armed boots, both panicked. Notably the run
now **reaches W2** (`W2: cred … value=ffffff801de22000` = our synth cred) — i.e. W1 landed — and then
the W2 walk panics at `rt_mutex_adjust_prio_chain+0x4b8` (reclaim miss). So in the app domain the
frontier is currently the W2 walk's reclaim, one step past the W1 problem that round140 had.

Device left safe: disarmed, `retry_budget=0`, `armed=false`, Enforcing, BL `locked=1`, no payload.

### Summary of the two ports
| mechanism | status |
|---|---|
| synthetic credential (`GHOSTLOCK_SYNTH_CRED`) | **validated** — shell-route `doors open`, `uid=0 gid=0`, no W2b |
| fake route owner (`GHOSTLOCK_FAKE_OWNER`) | **negative on landing** — warning gone, but W2 stops landing (shell); app reaches W2 then reclaim-panics |
