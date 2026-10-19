# MILESTONE — 2026-10-10: session Magisk #3, and why the owner-pool dedup got us there

**Device**: TicWatch Pro 5 "dace", kernel `5.15.144-android13-8-gc8ae98590581-ab151`, A13.
**Bootloader `locked=1` the entire time.** Only `/data` and `/cache` written.
**Payload**: `gl226` (`d583e926…`) — `gl225` + the owner-pool dedup fixed this session (see
`work/round135-owner-pool-dedup-and-the-fire-lottery.md`).
**Harness**: `work/afu-magisk-hunt.sh 12` → `afumagisk-1010_010628`, **attempt 8/12 = DOORS-OPEN**.

## The live evidence (`work/afu-1010_013546-slot1/`)

```
boot_id = 671c56eb-b5dc-4caa-8ae6-9498063916d5   (stable, live now)
ro.boot.flash.locked = 1                          (bootloader still locked)
getenforce = Permissive
[GLROOT] payload: doors open                      (harness verdict: DOORS-OPEN, walk_won=3)
su -c id  ->  uid=0(root) gid=0(root) groups=0(root) context=u:r:kernel:s0   rc=0
glroot.info: pid=10647 uid=0 euid=0 gid=0
/data/local/tmp/{glroot.info,glroot.sock,su}   root.root

# then, on that live root, the APP's Magisk shim (== ExploitService.runHandoffViaChannel):
magiskd (pid 27167, root)                         u:r:magisk:s0
/debug_ramdisk/magisk -v  ->  30.7:MAGISK:R       rc=0
/debug_ramdisk/magisk su -c id -> uid=0 ... context=u:r:magisk:s0    rc=0
shim log: stages --post-fs-data/--service/--boot-complete  rc=0
          stub.apk: CONSUMED_ok
          magic mount inodes MATCH: /debug_ramdisk/magisk ino=12 == /product/bin/magisk ino=12
          su policies: uid=10089 policy=1 ; uid=2000 policy=2 (Allow)
          bare 'su' from PATH -> uid=0 ... context=u:r:magisk:s0
          magisk-shim: /data/local/tmp/magisk-enable.sh rc=0
```

Artifacts: `verdict-LIVE-MAGISK-3.txt`, `magisk-shim.log` (18 584 B), `root-channel.txt`, `gl.log`,
`regime.txt`, `ramoops.txt`.

## What actually changed (why this win, after 0/14)

The `+0xfa8` wall is *"the second walk handed a task_struct another walk already used"*. The rebuilt
owner pool was printing **duplicate addresses** (afu-1010_003950: `owner[0]==owner[1]==owner[2]`),
because `gl_build_owner_pool()` had **no dedup** and could count a stale slot from the previous pool.
`gl226` adds `memset` + dedup. Effect on the hunt:

| attempt | landed | wall |
|---------|--------|------|
| 1,2 | 0 | `+0x1384` / `+0x5a4` |
| 3 | 3 | `+0x1b0` (pools all-distinct) |
| 4 | 2 | `+0x4b8` |
| 5 | 4 | `+0x1b0` — **`doors open`**, then died at W2b |
| 6,7 | 0 | `+0x4b8` |
| **8** | **3** | **DOORS-OPEN (survived)** ⇒ live root |

At AFU the harness reached doors **once in 8 deep-or-shallow attempts** — versus **0 doors in 14**
shots immediately before the fix. The dedup lets a deep run progress past the owner wall instead of
dying there.

## Honest scope

- The exploit itself is still a **lottery** (`+0x4b8` reclaim misses dominate the shallow shots;
  `+0x1b0` at W2b dominates the deep ones). "Reliable" = **retry**, and failures are **fatal**
  (`panic:1` is on the kernel cmdline) so every loss is a reboot.
- This win's shim was invoked over the live root from the **shell domain** — the *same* domain and
  uid as the app's Shizuku UserService, so it validates the app's `RootChannel.exec` handoff path,
  but it was **driver-invoked**, not the app's own `ExploitService`. The remaining "pure self" step
  is the app triggering its own run + handoff (the Shizuku server lifetime across reboots is the
  structural blocker — see `round133` §7 / `round135` §4).
- A doors-open shot that panics before the harness poll (attempt 5) is a **false negative** — fixed
  in `afu-shot.sh` (verdict now prints `doors=`).
