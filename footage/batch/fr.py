import sys
fn, tag, tape, a, b = sys.argv[1:6]
v = sorted(float(l.split('=')[1]) for l in open(fn) if 'YAVG=' in l)
n = len(v)
f = sum(1 for x in v if x > 14) / n
print(f"{tag}  t{tape}  {a}-{b}: n={n} p50={v[n//2]:5.1f} frac_destroyed={f:.2f}")
