# Round 136 — strategic honesty: are we on a dead end, and where are we actually wrong?

Prompted by Steve (2026-10-10 ~03:00): *"we've only got session Magisk a handful of times — short
of the benchmark. Is the approach sound? Where exactly are we going wrong? Are we destined for a
dead end like the previous researcher?"* — and a correction: the prior-researcher doc is **old**, and
the PoC already solved what it said was missing.

## 0. The correction (I was using a stale document)

`poc/README.md` is dated **2026-09-24**. Its conclusion — *"a full PoC isn't achievable without a
stack-control primitive"* — is **superseded**. The later deliverable
`dist/ghostlock-su-20261003/` (2026-10-03) states plainly:

| capability | status |
|---|---|
| BFU root shell (`su -c id` → uid=0) on dace | ✅ **verified on device** |
| assemble `/data/adb/magisk` from the installed Magisk APK | ✅ verified |
| `magisk --daemon` + `magiskpolicy --live` | ✅ verified |
| **pure-app (no adb) end-to-end** | ⚠️ **not done** — W3 + phantom limiter |

So: **the feasibility dead end is behind us, not ahead.** We are not repeating it — we re-derived it
and then went past it (session Magisk ×3). The primitive the Sep-24 doc called missing (reclaiming
the freed *kernel stack* into a controlled fake waiter) exists in this port and works.

## 1. The honest numbers

| scope | shots (with fire line) | reached `doors open` | rate |
|---|---|---|---|
| whole project (`work/afu-*`) | 126 | 15 | **11.9 %** |
| 2026-10-09 | 76 | 10 | 13.2 % |
| 2026-10-10 (tonight) | 32 | 2 | **6.3 %** |

Session-Magisk total: **3** (2 on 10-09 + #3 tonight). Full Magisk is doors **×** the W2b stage, so
its rate is lower still (~5 %).

**Variance is enormous**: the *same* `gl226` payload gave **1/8** doors in the first hunt and **0/10**
in the second, tonight. A single ~12 % lottery.

## 2. Is the approach sound? — yes on mechanism, and the fault is precise

The mechanism is verified end-to-end. The wall is **reliability**, and it decomposes as a product of
independent ~0.5–0.7 reclaims (W1, W2-first, W2b), each of which is **fatal on a miss** because the
kernel cmdline carries `panic:1 panic_on_rcu_stall=1`. So:

- **the exploit is intrinsically a lottery on this device**, and
- **every loss costs a reboot** (there is no "fail cleanly" — the oops *is* the panic).

Both of those are device facts, not bugs in our code.

## 3. Where we are going wrong (ranked, with the evidence for each)

### 3.1 ★ We are chasing reliability in the *worst* state, and may be able to avoid it
The verified-reliable state is **BFU** (device idle: the deliverable's whole §3 flow runs at BFU and
is marked ✅ verified). We deliver at **AFU** (device unlocked, background apps live) — the payload's
own state lines show AFU at ~12–40 MB free vs BFU's ~195 MB, i.e. the AFU machine is running direct
reclaim *during our free→alloc window*. That is exactly the "interloper" the reclaim loses to.
⇒ **The reliability ceiling may be a property of AFU, not of the exploit.** This is the single most
important open question and it has not been measured head-to-head.

### 3.2 We keep tuning knobs against a lottery
~20 reclaim knobs tried across rounds, all landing at p≈0.5; tonight's `A0 vs FP` A/B was 0/10 both
arms, and the fire-kwork "quiet gate" turned out **not** to predict wins (the one archived winner
fired at kwork=41, busy). Knob-tuning is not the lever; **the number of fatal reclaims** is.

### 3.3 The port dropped upstream's reliability primitive for W2b
Upstream (`src/core/route/multicast_waiter_route.cpp:121-151`, `support/util.cpp:282-296`) builds the
W2b repair page **early, while the machine is calm** (`w2_fast_repair_prebuild` →
`stash_prebuilt_page`), and later just **swaps the pre-built page in** (`activate_prebuilt_page`) —
the repair costs *no fresh reclaim under pressure*. The port's own comment
(`main.c:5597-5601`) admits it dropped this: *"we cannot reuse that page machinery here, so the
repair simply runs first"* — i.e. the port pays a **fresh reclaim at the worst moment (after W1+W2
have pressurised the heap)**. That is a concrete, unexplored, mechanism-level reliability lever.

### 3.4 Config divergence from the verified-BFU run
The ✅ verified BFU command uses `GHOSTLOCK_MAX_ATTEMPTS=1 … GHOSTLOCK_W2_SECOND_FRESH=1 … CHILD_EXIT_SECS=60`;
our AFU recipe uses `MAX_ATTEMPTS=5 … W2_SECOND=realcred (FRESH=0) … CHILD_EXIT_SECS=45`. Some of this
was re-tuned for AFU (the `fresh` second write was measured to lose its consumer at AFU), but
`MAX_ATTEMPTS` in particular has never been A/B'd at AFU under the *fixed* payload: it controls how
many walks run, hence how often the owner pool is rebuilt.

### 3.5 The "pure app" target is the deliverable's own stated-unfinished corner
Both routes that avoid adb have structural blockers already documented: the **app domain** hits
**W3** (seccomp inherited across fork/exec; its failure signature is the *same* `+0x4b8`, reading a
user-stack address — `dist/.../README.md` §7.1), and **Android 12+ phantom-process trimming** needs
`WRITE_SECURE_SETTINGS` (adb-only). Shizuku sidesteps W3 (payload runs as uid 2000/shell) but needs
the Shizuku server, which **dies on every panic-reboot** and can only be restarted by uid 2000.

## 4. Are we destined for a dead end?

**No.** The failure modes are all *known-shape* (reclaim race, one PI-chain consistency wall, one
seccomp wall, one process-limiter wall) — none is an unknown unknown, and the exploit itself is
proven. What is genuinely hard, and what we have **not** yet attacked properly, is:

> **making the app-reachable path stable enough** — either by raising per-shot p (3.3, 3.1) or by
> making the loss non-fatal / the retry cheap (impossible without bootloader changes), or by
> re-examining whether an app can ever get a BFU-like quiet machine.

The dead end would be *"keep tuning knobs at AFU forever"*. The way out is to attack the **number
and timing of fatal reclaims** (3.3) and to **measure AFU vs BFU reliability directly** (3.1).

## 5. Concrete next experiments (in order)

1. **E1 — port upstream's `w2_fast_repair` prebuilt page** (3.3). This removes a reclaim from the
   post-W2 pressure window. Highest mechanism-level leverage; needs a payload change.
2. **E2 — AFU vs BFU head-to-head** (3.1). Same payload, same settle gate; measure doors rate at
   AFU vs at BFU (bfu_hunt.sh / bfu-boot-shot.sh exist). If BFU is materially better, the whole
   "app must run at AFU" premise needs revisiting (can the app-arm happen at BFU? Shizuku can't, but
   maybe a boot-time arm can).
3. **E3 — `MAX_ATTEMPTS` A/B at AFU** under the fixed payload (3.4): {1, 5} × n≥8, judging doors and
   `owner pool exhausted` frequency.

---

## 6. ★ First concrete attack: `am kill-all` (E2-lite) — IN FLIGHT

**Measured 2026-10-10 03:1x, on this device, uid 2000:**

```
before am kill-all : MemFree ≈ 12–40 MB   (every AFU shot tonight: 12 072–46 572 kB)
after  am kill-all : MemFree = 221 348 kB  (≈ 216 MB — BFU-like)
```

So `am kill-all` (rc=0 as shell) turns the AFU machine's memory picture into something close to the
**verified-reliable BFU state** (BFU ≈ 195 MB). This is the cheapest possible test of §3.1: if the
reclaim loses to *direct reclaim / order-2 interlopers* on a low-memory machine, then removing those
background apps should raise p — and it is the one lever with prior in-project evidence (ultragoal
2026-10-06: `adb + am kill-all` W2→W2b 2/6 vs 1/10 on the same payload).

**Wired as a knob, not a rewrite:** `afu-shot.sh` runs `am kill-all` before the settle window when
`KILL_ALL=1`; `afu-early.sh` got a `KA` arm (= A0 + KILL_ALL=1). A/B running: `A0 KA`, ROUNDS=5, BIN=gl226.

⚠️ **One honest caveat, stated before the data:** the settle gate then waits 90–180 s for quiet, and
Android restarts background apps in that window — so kill-all's freed memory may partly refill before
the fire. If KA shows no effect, the follow-up is a **short-settle KA** arm (`MINMS` small) so the
fire happens while the memory is still free; if KA *does* help, that pins §3.1 (AFU pressure) as the
mechanism behind the low rate.

