# Round 135 — the owner-pool `+0xfa8` wall (root-caused + fixed) and the fire lottery (2026-10-10 night)

Continues round133 / round134. Device: dace, BL `locked=1` throughout, only `/data` + `/cache`
written. Payload before this round: `gl225` (`d252add5…`). After: **`gl226`** (`d583e926…`).

## 0. TL;DR

1. **A real bug, found and fixed.** The `+0xfa8` wall (the wall the *deepest* shot of the night
   hit) is caused by the rebuilt owner pool containing **duplicate task addresses**; the second
   walk handed a duplicate dies chasing the first walk's stale waiter. Fix = dedup + clear the
   array (payload `gl226`).
2. **The "quiet ⇒ win" model is dead.** The archived **winner fired at `cpu-kwork-ji/s=41`**
   (busy), while tonight's failures fired at **0–5** (quiet). Quiet only removes the ≥116 churn
   regime (round133); inside the normal band the fire value carries no win signal.
3. **`panic:1 panic_on_rcu_stall=1` are on the kernel cmdline** ⇒ every miss is fatal ⇒ every
   failed shot reboots and takes the Shizuku server with it. Non-fatal miss is impossible without
   a bootloader change; reliability must come from **retry**, not from tuning.
4. Tonight's harness rate: **0 doors / 14 shots** (10-shot A/B + 4-shot hunt). All recent deaths at
   `+0x4b8` (reclaim miss). The device-state component of the rate is large.

## 1. The 10-shot A/B: `A0` (delivery) vs `FP` (FLUSH=3/PRESTEAL=2), quiet gate

`work/afu-early-1009_024947.log` … actually `work/afu-early-1010_000328.log`. Gate =
`GHOSTLOCK_SETTLE_MINMS=90000;MAXMS=180000`. Every shot went through `afu-shot.sh slot1`
(AFU-gated, `regime.txt` in archive).

| r | arm | fire kwork | won | landed | doors | oops |
|---|-----|-----------|-----|--------|-------|------|
| 1 | A0 | 5  | 1 | 2 | 0 | `+0x1b0` |
| 1 | FP | 6  | 0 | 0 | 0 | `+0x1b0` |
| 2 | A0 | 7  | 1 | 0 | 0 | `+0x4b8` |
| 2 | FP | 5  | 0 | 0 | 0 | `+0x4b8` |
| 3 | A0 | 14 | 0 | 0 | 0 | `+0x14bc` |
| 3 | FP | 5  | 0 | 0 | 0 | `+0x1b0` |
| 4 | A0 | 9  | 0 | 0 | 0 | `+0x4b8` |
| 4 | FP | 5  | 0 | 0 | 0 | `+0x1b0` |
| 5 | A0 | **1** | 1 | **2** | 0 | `+0xecc` |
| 5 | FP | **0** | 2 | **3** | 0 | `+0xfa8` |

- **`FP` is not better** (0/5 `won` vs A0 2/5) — the recipe's pinned `FLUSH=0/PRESTEAL=0` stays.
- **The wall MOVES as the fire gets quieter**:
  - fire ≥ 5 → die at the **reclaim miss** (`+0x4b8` / `+0x1b0`, user-VA deref = page not ours);
  - fire ≤ 1 → the reclaim **lands** (`landed=2/3`) and the run reaches the **owner / refcount
    walls** (`+0xfa8` duplicate-owner; `+0xecc` dead owner in `get_task_struct`).
  ⇒ both of tonight's deepest shots (r5 A0/FP) were the two quietest shots.

## 2. ★ `+0xfa8` root cause: DUPLICATE owner addresses in the rebuilt pool

`main.c:860-886` documents `+0xfa8` exactly: *"the SECOND walk to use a given `task_struct` dies
at `rt_mutex_adjust_prio_chain+0xfa8` chasing the first walk's stale waiter."* The pool is
supposed to hand **one unwalked owner per walk**. But afu-1010_003950 (the deepest shot) printed,
for its **rebuilt** pool:

```
owner[0]=0xffffff8030a4d980
owner[1]=0xffffff8030a4d980    ← same
owner[2]=0xffffff8030a4d980    ← same
owner[3]=0xffffff8067af0000
...
```

util.c consumes the pool **by index** (`g_owner_pool[g_walk_seq % g_owner_count]` and the lane one
past it), so a duplicate means two walks get one `task_struct` ⇒ the second dies at `+0xfa8`.
(The first pool of the same run — `owner[0..6]` — was all-distinct, so `perf_find_task()` *can*
return distinct tasks; the leakers just sometimes return the same one.)

Two defects in `gl_build_owner_pool()`:
- **no dedup** — duplicate addresses survive into the rotation;
- a **failed leak leaves its slot unwritten**, and the `if (!g_owner_pool[…] ) continue;` test then
  reads the *previous* pool's leftover address as a success (`g_owner_pool` is not cleared).

### Fix (`work/tools/ghostlock-app/src/core/main.c`)

```c
memset(g_owner_pool, 0, sizeof(g_owner_pool));        /* failed leak is visibly 0 */
...
{ /* DEDUP -- keep the FIRST occurrence of each address */
  int n = 0;
  for (int i = 0; i < g_owner_count; i++) {
    int dup = 0;
    for (int j = 0; j < n; j++) if (g_owner_pool[j] == g_owner_pool[i]) { dup = 1; break; }
    if (!dup) g_owner_pool[n++] = g_owner_pool[i];
  }
  if (n != g_owner_count) pr_warning("owner pool: dropped %d duplicate task(s)\n", g_owner_count - n);
  g_owner_count = n;
}
```

Built as **`gl226`** (`d583e92647962c60776abc7b0915685bdd95e8f01c5f2a3b4968a2a486ea7cb3`, 2 483 440 B),
pushed to `/data/local/tmp/gl226`.

**FIRST VALIDATION (afu-1010_011357-slot1, hunt attempt 3/12, 2026-10-10 01:13).** This shot was the
first deep one after the fix — `walk_won=2`, `write_landed=3` (W1 landed, W2 landed). Its **rebuilt**
pool printed all-distinct addresses:

```
owner[0]=0xffffff8030499200   owner[3]=0xffffff806816c800
owner[1]=0xffffff8030498000   owner[4]=0xffffff802a668000
owner[2]=0xffffff805864ec00   owner[5]=0xffffff8050e96f00
owner[6]=0xffffff805d1fe690   ← g_leaked_current (same value in BOTH pools)
```

No duplicates → **it did NOT die at `+0xfa8`**; it died at the *next* wall `+0x1b0` (stale-waiter NULL
deref in the PI-chain walk). Consistent with the fix working (n=1, but the signature changed exactly
as predicted: the duplicate-owner wall is gone, the walk now progresses further and dies later).

⚠️ **Residual, not yet addressed**: `owner[6]` is `g_leaked_current`, appended to **every** pool, so it
is still recycled across rebuilds — a cross-pool duplicate that can also reach `+0xfa8` if a walk lands
on index 6 in two consecutive pools. Worth excluding it from the rotation (or deduping across pools).


## 3. The fire lottery: the gate is NOT the lever

`[settle] firing` for tonight's shots and the archived win:

| shot | fire kwork | outcome |
|------|-----------|---------|
| r5 FP | **0** | deepest (landed=3), died owner wall |
| r5 A0 | **1** | deep (landed=2), died owner wall |
| hunt a1 | 4 | won=1 |
| hunt a2 | 5 | won=0 |
| **archive WIN afu-1009_232326** | **41** | **doors open + live Magisk** |

⇒ **the winner fired at 41; the quietest shots of tonight failed.** Round133's `≥116 ⇒ 0/28` is
still true (that regime is catastrophic), but **within the normal band the fire value is not a
predictor**. The 90 s floor / 180 s cap gate is fine to keep (it avoids the flood and the winner is
in-band), but it does **not** raise the per-shot rate. Retuning it is a dead end.

`alloc_pages_per_s` (the device's own allocation churn, from the payload state line) separates
win/fail a little better than CPU-kwork (wins 0–1, fails 732–2151, with one 1015 outlier), but the
signal is too weak for a gate and `memfree` overlaps completely.

## 4. Why "reliable" must mean "retry"

`/sys/fs/pstore/dmesg-ramoops-0` and the kernel cmdline both show **`panic:1` /
`panic_on_rcu_stall=1`** — this device panics on any oops *by configuration*. So:
- a miss is **always** fatal ⇒ a failed shot **always** reboots;
- the reboot **kills the Shizuku server** (whose autostart needs uid 2000), so the app route needs
  the server restored between attempts.

The only lever left that actually changes the endpoint is **many attempts**, with the handoff armed
so the first win is captured. `work/afu-magisk-hunt.sh` already does boot-wait + unlock + stop-on-
doors + handoff-report; tonight it was run with a larger budget and `BIN=gl226`.

## 5. `gl226` hunt (12 attempts, `afumagisk-1010_010628`) — depth improved, and a harness gap

| attempt | walk_won | write_landed | wall |
|---------|----------|--------------|------|
| 1 | 0 | 0 | `+0x1384` |
| 2 | 0 | 0 | `+0x5a4` |
| **3** | **2** | **3** | `+0x1b0` (owner pools all-distinct) |
| **4** | **1** | **2** | `+0x4b8` (pool rebuilt at walk_seq=8/7) |
| **5** | **3** | **4** | `+0x1b0` — **reached `[GLROOT] payload: doors open`** |
| 6 | 0 | 0 | `+0x4b8` |

- **3 of 6 got deep** (landed ≥ 2) — far better than the A/B's 2/10, consistent with the dedup
  removing the `+0xfa8` wall so deep runs progress instead of dying there.
- **Attempt 5 reached `doors open`** (root!) then died at W2b (`repair init_cred+8`, `+0x1b0`) — the
  **next wall**. Its witness line: `witness[W2b: repair init_cred+8]: … chead=1 -> HIT` — so W2b's
  own reclaim landed; the fault is the *chain walk* that follows, not the reclaim.
- **Harness gap (fixed).** `afu-shot.sh` records `result` from a 15 s poll; attempt 5's doors→panic
  happened inside that window, so a real `doors open` was logged as `PANIC` and the handoff never
  ran. The verdict line now also prints `doors=$(G 'doors open')`, so this false-negative is visible
  in the archive. (Even then, the panic reboots and the root channel dies — a doors-then-panic shot
  cannot be turned into a persistent Magisk.)
- **Next wall = `+0x1b0` at W2b** (`waiter->lock==0`, stale/retired waiter in the PI-chain walk).
  Candidate residue: `g_leaked_current` is still appended to **every** rebuild (see §2), so it is a
  guaranteed cross-pool duplicate owner.

## 6. Witness readability


| file | shell (uid 2000) |
|------|------------------|
| `/proc/slabinfo` | **READABLE** |
| `/proc/vmstat` | READABLE |
| `/proc/zoneinfo` | READABLE |
| `/proc/pagetypeinfo` | DENIED |
| `/proc/kpageflags` | DENIED |
| `/proc/buddyinfo` | DENIED |

⇒ the `mm_slab_probe` witness (slab `discard_slab` counter) IS available in-domain, but the precise
"is this page ours" witness (`/proc/kpageflags`, `KPF_BUDDY`) is **not**, so a miss still cannot be
proven-and-refused cheaply. (The mm_slab probe can only prove "never freed", not "freed but taken".)
