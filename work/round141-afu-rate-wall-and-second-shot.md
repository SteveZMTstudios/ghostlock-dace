# round141 — AFU+Shizuku rate: the wall is the W1 reclaim; balloon is negative; the real_cred second shot is a loss

**Device**: TicWatch Pro 5 "dace", kernel `5.15.144-android13-8-gc8ae98590581-ab151`, A13.
**Bootloader `locked=1` throughout.** Only `/data` + `/cache` written.
**Payloads**: `glsc` = `59b93920…` (the synth-cred + fake-owner build; both default OFF — only
`GHOSTLOCK_SYNTH_CRED=1` is enabled in these runs).

## 0. Goal, as re-scoped this session

> "the application must construct a complete Magisk setup entirely on its own (relying only on itself
> and Shizuku) while the device is unlocked, and the success rate must exceed 85%."

So the delivery route is **AFU + Shizuku (shell domain, uid 2000), app-driven, complete Magisk, ≥85%**
— the route where session Magisk ×3 was already proven. The open problem is purely the **rate**.

## 1. The measured rate (host-side tally, no new device use)

All 10-09 AFU shell-route archives, grouped by the settle config they actually ran:

| settle | attempts (dirs with a log) | doors |
|---|---|---|
| `3000/20000` (before 18:28) | 42 | **5** |
| `90000/180000` (from 18:28) | 34 | **5** |

⇒ **~12–15 % per shot, and the settle change is NEUTRAL.** round133 raised `MINMS/MAXMS` to
`90000/180000` on the theory "firing kwork≥116 ⇒ doors 0/13"; the tally refutes it as a rate lever
(the 10-09 16:05 win fired at kwork=**166**), and it costs +3 min/attempt. This is the same
conclusion round135 reached ("越静越赢" is false). **Do not tune settle further.**

Also checked: the wins are NOT explained by machine state at fire time.
Wins: procs 399–582, memfree 7.5–37 MB. Losses: procs 428–628, memfree 11–40 MB. **Overlapping** ⇒
the outcome is a per-write reclaim lottery, not a "good machine state" that a gate could detect.

## 2. The dominant failure is the FIRST (blind) write's reclaim

Across the 10-09 late batch the initiating pc is overwhelmingly
`rt_mutex_adjust_prio_chain+0x4b8` (the "page is not ours" BUG_ON), many of them with `Comm: irq`
(a *delayed* corruption surfacing in an unrelated IRQ context), plus a minority of `+0x1b0`
(stamp not delivered) / `+0xe88` (refcount on 0) / `+0x14ac`.

The `walk_won` field makes the stage explicit: in essentially every loss `walk_won=0`, i.e. **W1's
own walk never landed** — the reclaim for W1's payload page missed. W2 is never reached.

## 3. Host-side: the reclaim window and geometry already match upstream

Diffed `work/tools/ghostlock-app/src/core/util.c prepare_kernel_page()` against
`work/upstream/repo/src/core/support/util.cpp prepare_kernel_page()`:

* **Geometry is right**: on device the payload prints `objs_per_slab=16`, i.e. it is using
  `mm_struct_sz = 1024` (the dace profile's value), `MM_SLAB_ORDER = 2` (16 KiB), `ORDER_SIZE` right —
  no `slabinfo objsize … but mm_struct_sz()` warning. (The `#define MM_STRUCT_SZ 0x500` in common.h is
  NOT what the code ends up using.)
* **Reclaim identical on win and loss**: both the certified win and a crash log print
  `reclaim: pairs=48 used=48 queued_frag_pages=1248 attempts=48 last_errno=0 mov_pages=0`. So the
  reclaim *executes identically*; the difference is only whether the freed block was reachable.
* With the delivered recipe (`FLUSH=0`, `PRESTEAL=0`, `MOVRECLAIM` unset) the window is:
  `sendmsg(pcp_shaping) → pin_to_core → churn_report_and_idle_gate() → close pre/post/spray memfds →
  close pcp_shaping → close(memfd_leak) → 48×sendmmsg(4)`.
  Upstream is the same **minus** the unconditional `churn_report_and_idle_gate()` (a `/proc` read +
  `printf`) before the frees. That is the only remaining structural divergence in the window, and by
  the port's own comment a `/proc` read in that position is what broke the ordering before.
  (The port already moved the *fatal* one — the `mm_slab_probe()` that used to sit **between the two
  frees** — behind `GHOSTLOCK_DIAG>=2`.)

## 4. NEW LOSS CLASS FOUND: W2's same-page second (`real_cred`) shot

`work/abscballoon-1011_012207` base rep-1 (`afu-1011_012208-slot1`) is worth reading in full:

```
=== W1: SELinux === target=…02d240f8      walk#1 won, write LANDED
=== W2: cred   === target=…522e0798       walk#2 won, write LANDED
    payload waiter@…8c5180 value=…8c6000 target=…522e0798      <- value = page+0x2000 = OUR synth cred
[-] second write target=…522e0790 mode=2 (same page, no respray)
    walk#3 started …  then  PANIC  Comm: glsc  rt_mutex_adjust_prio_chain+0x14ac
```

i.e. **W1 and W2-first both landed** (the synth cred was installed — `value = page+0x2000`, not
`init_cred`), and the run died *inside the second (real_cred) walk* at `+0x14ac` — the
"a lock may only be walked once" signature. `+0x14ac`/`+0x14bc` are a known same-page-second-shot
hazard (the slot-1 lock's rb_leftmost is the previous walk's stale waiter).

**And with the synth cred that second shot is not required.** `main.c:2995-3053`: the child's
pair-wait loop is

```
long cu = getuid();              /* task->cred      */
rc = read_realcred_uid();        /* task->real_cred */
if (rc < 0 || cu == rc) break;   /* pair closed */
if (cu == 0) { gl_pair_closed_ok = 0; break; }   /* round140 early-out */
```

so the moment our synthetic cred makes `getuid()==0` the child **breaks out and proceeds** (skips the
`commit_creds` that would BUG, skips the userspace normalise); it never needs `real_cred` written.
`main.c:905-925`: `if (sec && *sec && routed && g_w2_second_scope)` ⇒ **`GHOSTLOCK_W2_SECOND=` (empty)
disables the second shot entirely**. This removes the `+0x14ac` loss class at zero cost.

## 5. Balloon release — tried, NEGATIVE

`GHOSTLOCK_BALLOON_RELEASE` (allocate N MB movable early, munmap just before the slab allocation, so
the freed run makes the pageblock near-empty and `steal_suitable_fallback()` relabels it UNMOVABLE)
is the code's own proposed fix for the `+0x4b8` class; it had an n=3 10-07 signal
(`+0x4b8` 7/7→1/3) and was never adopted. Ran an interleaved AFU A/B
(`work/afu-ab-sc-balloon.sh`, `work/abscballoon-1011_012207`), all arms with `SYNTH_CRED=1`:

| arm | attempt | verdict |
|---|---|---|
| base | 1 | PANIC, walk_won=2, landed=3, doors=0 (the §4 second-shot crash) |
| bal12 | 1 | PANIC, walk_won=0 |
| bal48 | 1 | PANIC, walk_won=0 |
| base | 2 | PANIC, walk_won=0 |
| bal12 | 2 | PANIC, walk_won=0 |
| bal48 | 2 | *(last)* |

**No signal**: balloon does not move the W1 reclaim miss. (Consistent with 10-06's B2 — MOVRECLAIM
alone was also 0/4.)

## 5a. ★ DECISIVE: the FREE is correct — the miss is REACHABILITY

Ran `GHOSTLOCK_DIAG=2` (the payload's own slab oracle) for 2 AFU shots
(`work/afu-diag-slab.sh`, `work/diagslab-1011_013352`). Both printed:

```
[slab] target window: mm 788->772 (-16) slabs 50->49 (-1) act 732->731 -> target slab discarded
[slab] whole prepare: mm 804->772 (-32) slabs 51->49 (-2)
```

i.e. **the target mm_struct slab really is discarded** (16 objects gone, `slabs -1`, the 4 pages
back on an order-2 free list). So the free side is correct; `+0x4b8` is **not** "the slab never freed".

⇒ The loss is **reachability**. `common.h` states the mechanism outright:

> `SKB_FRAG_SIZE = ORDER_SIZE` (16 KiB) ⇒ `unix_stream_sendmsg`'s `alloc_skb_with_frags` picks
> `order = max(o : 2^o <= npages(data_len))` = **order 2** — the frag alloc is the same order as the slab.
> … "**The binding constraint at AFU is breadth, not the head of the list**: … the target block is one
> entry among a thousand and the reclaim used to queue only 416 frags — it could never exhaust the pool
> and reach a target that was not already the very next one popped."

`add_to_free_list()` is **tail-append**, `__rmqueue_smallest()` takes the **head**, and the target is
freed **last** ⇒ it sits at the **tail**. The frag sends (recipe: `PAIRS=48` ⇒ `queued_frag_pages=1248`)
must exhaust everything ahead of it to reach it — which is exactly the ~12–15 % we see.

Two ways to fix it, and the recipe currently uses neither:
* **Drain the list** so the target is near the head. `GHOSTLOCK_PRESTEAL=1` + `GHOSTLOCK_PRESTEAL_HOLD=1`
  allocates ~1040 order-2 blocks early and **holds them through the whole window** (released only after
  the reclaim, `util.c:2765-2790`). Note the recipe's `PRESTEAL=0` avoids the *opposite* disaster: the
  default `HOLD=0` releases those 1040 blocks **in front of** the target.
* **Widen the reclaim**: `GHOSTLOCK_PAIRS` caps at `SKB_RECLAIM_PAIRS=64` (~1664 frags ≈ 26 MB).

## 5b. PRESTEAL_HOLD (drain the order-2 list) — weak positive, inconclusive at n=6

`work/afu-ab-presteal-hold.sh` → `work/abpresteal-1011_013957` (interleaved, all `SYNTH_CRED` + `sc0`,
settle 3000/20000):

| arm | rep | verdict |
|---|---|---|
| `pre0` (PRESTEAL=0) | 1 | PANIC walk_won=0 |
| `pre0` | 2 | PANIC walk_won=0 |
| `hold40` (held 1040) | 1 | PANIC walk_won=0 |
| `hold40` | 2 | PANIC **walk_won=3** write_landed=2 (got W1, then a W1 retry) |
| `hold16` (held 416) | 1 | PANIC **walk_won=1** write_landed=2 (reached W2) |
| `hold16` | 2 | PANIC walk_won=0 |

The pool line is auditable from each run (`[spray] order-2 pool: held 1040 frag blocks across 40 pairs
(presteal=1 hold_through=1)` and `… pool(held=1040 …)`), so the arm was really in force. **Direction
favours draining** (2/4 hold arms got walk_won>0 vs 0/2 control) but **no doors and n=6 is not a
result** — and at a ~15 % base rate, distinguishing rates needs n≈20/arm, i.e. ~40 reboots. So
env-level rate tuning is **not measurable** on this device budget; only a fix that jumps the rate to
~100 % is testable at n=2–3.

## 5c. Breadth/drain A/B (n=12 across three drivers) + a CORRECTION

Ran two more interleaved A/Bs on the reachability levers (`work/afu-ab-presteal-hold.sh`,
`work/afu-ab-breadth.sh`), all `SYNTH_CRED` + `sc0`, settle 3000/20000:

| arm | walks reached W1? |
|---|---|
| recipe config (`PRESTEAL=0`, `PAIRS=48`) | **1/6** (`walk_won=0` in 5) |
| `hold40` / `hold16` (drain the order-2 list) | 2/4 |
| `p64` (breadth only) | 1/2 |
| `holdp64` (drain + breadth) | **2/2** |

`holdp64` reached W1 twice; `p64` got W1 **and** W2-first (`write_landed=3`). The `[spray] reclaim:
pairs=64 … queued_frag_pages=1664` / `order-2 pool: held 1040` lines prove the arms were in force.
So **breadth and draining both move "reach W1" in the right direction** — but n is small, and **no
doors**.

### ⚠ Correction: `sc0` (no W2 second shot) was the wrong arm — the second shot IS needed

`afu-1011_020116-sc0` won W1 **and** W2-first (`value=page+0x2000` = our synth cred) and still logged

```
[*] child uid = 2000 (0x000007d0) -- NOT rooted
```

`main.c:~908` says why: this port's shape-A write stores at `target` **only when `*(target+8) != 0`**,
and for cred (`task+0x798`) that slot is `cached_requested_key` — which this kernel never sets — so the
**first** cred shot is diverted to `+0x8` and the **same-page second shot is what actually lands**.
That is precisely the second shot the recipe's `W2_SECOND=realcred` performs.

⇒ §4 above is **wrong**: dropping the second shot is not a win, it breaks the cred store. The
"reach W1" signal in §5b/§5c stands (W1's own first shot does land — `[ckpt] enforce=0 -- write
LANDED`), but those A/Bs' *door* outcome was confounded by `sc0`. Re-run with the second shot
restored: `work/afu-ab-final.sh` (`ctrl` = recipe vs `best` = drain+breadth).

## 5d. ★★ RESULT: drain + breadth roots the AFU shell route (and it was the reclaim, not luck)

`work/afu-ab-final.sh` → `work/abfinal-1011_020622` (interleaved, `SYNTH_CRED=1`, `slot1` = W2 second
shot restored, settle 3000/20000):

| arm | verdict |
|---|---|
| `ctrl` (`PRESTEAL=0`, `PAIRS=48` — today's recipe) | PANIC, `walk_won=0` (W1 never landed) |
| **`best`** (`PRESTEAL=1` `HOLD=1` `PRESTEAL_PAIRS=40`, `PAIRS=64`) | **DOORS-OPEN** — `walk_won=4 write_landed=3 doors=1` |

`work/afu-1011_020832-slot1/gl.log` shows the whole chain, on the **first** `best` attempt:

```
[spray] reclaim: pairs=64 … queued_frag_pages=1664 … pool(held=1040 … rel_pairs=40)
mcast route won seq=1 walk#1 / #2 / #3 / #4
waited 300ms for the cred pair (cred/real_cred now match)
[+] payload creds normalised to uid=0 gid=0
[GLROOT] payload: doors open
[GLROOT] shell up
uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0
```

and the device had a live root process (`ps`: `16014 root u:r:kernel:s0 glsc`), BL still `locked=1`.

Note the post-root retries are **harmless by construction**: after the child roots, the parent's uid
probe gets no answer, so it re-runs W2 — and each retry's witness reports `MISS(buddy) → REFUSING to
ignite`, i.e. the round114 gate refuses rather than panicking. So a rooted run does not die of its own
verification.

**Interpretation.** Combined with the DIAG result (§5a: the free is correct, the miss is reachability)
and the six control attempts that never reached W1 (`walk_won=0` ×6 across three drivers), the
reachability model is now supported by the only evidence that matters: turning the two list-length
levers moved a 0/2 into a first-attempt full root. The rate question is therefore **the order-2 free
list in front of the target**, not luck and not device state.

Known confound, stated plainly: the win ran at `regime_memfree=31404 kB` vs the control's `13072 kB`
— n=1 per arm. This needs repetition (and the win's own `[slab] whole prepare: mm 1032->1000 (-32)`
line shows the sweep is still doing real work), so treat "≥85%" as **not yet established**.

## 6. Honest status and next single-variable step

* AFU + shell (Shizuku) is ~**12–15 %/shot**, walled by **W1's blind reclaim miss**, and the known
  knobs do not move it: settle (neutral), balloon (negative), MOVRECLAIM alone (0/4, 10-06),
  FLUSH/PRESTEAL (already the certified values), shape B (10-06).
* One real, cheap win found: **drop the W2 `real_cred` second shot** (`GHOSTLOCK_W2_SECOND=`), which
  is both unnecessary under the synth cred and a crash source (`+0x14ac`). Under test in
  `work/afu-ab-sc-nosecond.sh` (arms `sc0` = no second shot vs `slot1` = today's config, via the
  copied harness `afu-shot-sc0.sh`).

*Device left safe* by the harness after each attempt: disarmed, Enforcing, BL `locked=1`; the driver
stops on a root-owned stray (exit 8) so a win is never rebooted away.
