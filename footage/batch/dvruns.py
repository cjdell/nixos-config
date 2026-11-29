#!/usr/bin/env python3
"""Heavy-damage runs from a dvdmg3b census tsv ("<frame> <pts_time> <errs>").
usage: dvruns.py [--thresh H] [--gap G] [--min M] TSV...
Merge adjacent over-thresh samples when the gap < G seconds; report runs
>= M seconds. Cross-check every run visually (dvfrac.sh) before cutting —
the decoder over-reports on dark scenes.
"""
import sys

THRESH, GAP, MINLEN = 8, 6.0, 1.0
args = []
for a in sys.argv[1:]:
    if a.startswith("--thresh"): THRESH = float(a.split("=")[1])
    elif a.startswith("--gap"): GAP = float(a.split("=")[1])
    elif a.startswith("--min"): MINLEN = float(a.split("=")[1])
    else: args.append(a)

for fn in args:
    S = []
    for l in open(fn):
        p = l.split()
        if len(p) == 3:
            S.append((float(p[1]), int(p[2])))
    runs, cur, pt = [], None, None
    for t, c in S:
        if c >= THRESH:
            if cur and t - pt < GAP:
                cur[1] = t
            else:
                if cur: runs.append(cur)
                cur = [t, t]
            pt = t
    if cur: runs.append(cur)
    tot = sum(r[1] - r[0] for r in runs if r[1] - r[0] >= MINLEN)
    R = [r for r in runs if r[1] - r[0] >= MINLEN]
    print(f"== {fn}: {len(R)} runs >= {MINLEN}s, {tot:.0f}s total (thresh {THRESH})")
    for r in R:
        print(f"  {r[0]:8.1f}-{r[1]:8.1f} ({r[1]-r[0]:5.1f}s)")
