#!/usr/bin/env python3
# Join each archived run's REGIME (shell-controllable machine state) with its OUTCOME,
# to find the necessary-and-sufficient condition for the exploit to land.
import os, re, glob, sys

ROOT = os.path.dirname(os.path.abspath(__file__))
def g(pat, txt, d=None):
    m = re.search(pat, txt, re.M)
    return m.group(1) if m else d

rows = []
for d in sorted(glob.glob(os.path.join(ROOT, "appshot-*"))):
    nl = os.path.join(d, "native.log")
    if not os.path.isfile(nl):
        continue
    t = open(nl, "r", errors="replace").read()
    name = os.path.basename(d)
    full = "real_cred store verified" in t
    doors = "doors open" in t
    chan = "root channel USABLE" in t
    perm = "SELinux permissive" in t
    won = t.count("mcast route won")
    settle_cap = "[CAP -- never found a quiet moment]" in t
    settle_val = g(r"\[settle\] firing: ([^\n]+)", t, "")
    metric = "psi" if "psi-full-stall" in settle_val else ("kwork" if "kwork" in settle_val else "?")
    sval = g(r"firing: [a-z-]+/s=(\d+)", t, "?")
    # W2 fresh-page witness
    wit = g(r"witness\[W2: real_cred \(fresh page\)\]: page=(\S+) pfn=(\S+) flags=(\S+) slab=(\S+) buddy=(\S+) chead=(\S+) -> (\S+)", t)
    witmiss = g(r"witness\[W2: real_cred \(fresh page\)\]:.*-> (MISS\([a-z-]+\)|OK\S*)", t, "-")
    # spray: is leaked == slab_base ?
    leaked = g(r"\[spray\] leaked=(\S+) slab_base=(\S+)", t)
    lk_eq = "-"
    if leaked:
        m = re.search(r"\[spray\] leaked=(\S+) slab_base=(\S+)", t)
        lk_eq = "eq" if m.group(1) == m.group(2) else "ne"
    # lowest perf vote
    votes = [int(x) for x in re.findall(r"\((\d+)/1024 votes", t)]
    minv = min(votes) if votes else -1
    # regime (shell-controllable)
    rf = os.path.join(d, "regime.txt")
    reg = {}
    if os.path.isfile(rf):
        for line in open(rf, errors="replace"):
            if "=" in line:
                k, _, v = line.strip().partition("=")
                reg[k] = v
    rows.append(dict(name=name, full=full, doors=doors, chan=chan, perm=perm, won=won,
                     cap=settle_cap, metric=metric, sval=sval, witmiss=witmiss,
                     lk_eq=lk_eq, minv=minv, memfree=reg.get("memfree","-"),
                     procs=reg.get("procs","-"), uptime=reg.get("uptime","-"),
                     mf=reg.get("memfree","-")))

rows.sort(key=lambda r: (not r["full"], r["name"]))
hdr = f'{"run":<24}{"FULL":<5}{"doors":<6}{"chan":<5}{"perm":<5}{"won":<4}{"settle":<7}{"val":<5}{"W2miss":<14}{"lk":<4}{"minvote":<8}{"memfree":<9}{"procs":<6}'
print(hdr)
print("-"*len(hdr))
for r in rows:
    print(f'{r["name"]:<24}{"Y" if r["full"] else ".":<5}{"Y" if r["doors"] else ".":<6}'
          f'{"Y" if r["chan"] else ".":<5}{"Y" if r["perm"] else ".":<5}{r["won"]:<4}'
          f'{("CAP" if r["cap"] else "QUIET"):<7}{r["sval"]:<5}{r["witmiss"]:<14}{r["lk_eq"]:<4}'
          f'{r["minv"]:<8}{r["memfree"]:<9}{r["procs"]:<6}')
print()
print("FULL = real_cred store verified (whole chain landed)")
