#!/run/current-system/sw/bin/bash
# DV damage census v3b — dvvideo decoder damage complaints ("AC EOB marker
# is absent" / "Concealing bitstream errors", both AV_LOG_ERROR, driven by
# real DIF error flags) per sampled frame. showinfo prints at INFO level,
# so loglevel must be info; -nostats keeps the volume sane.
set -u
mkdir -p /tmp/opencode/dmg3
for t in 1 2 3; do
  IN="/ds-public/Pete DV/MiniDV/best-tape$t-full.mov"
  ffmpeg -nostdin -nostats -loglevel info -i "$IN" -an \
    -vf "select=not(mod(n\\,10)),showinfo" -f null - 2>&1 | \
    /run/current-system/sw/bin/awk '
      /showinfo/ && /pts_time:/ && /n:/ {
        n = ""; pt = ""
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^n:/)        { s = $i; sub("n:", "", s); n = s + 0 }
          if ($i ~ /^pts_time:/) { s = $i; sub("pts_time:", "", s); pt = s + 0 }
        }
        if (n != "" && pt != "") { printf "%d %.2f %d\n", n, pt, cnt; cnt = 0 }
        next
      }
      /EOB marker|Concealing/ { cnt++ }
      END { printf "END %.2f %d\n", pt, cnt }
    ' > /tmp/opencode/dmg3/t$t.tsv
  echo "t$t: $(grep -c '' /tmp/opencode/dmg3/t$t.tsv) lines"
done
echo CENSUS3B-DONE
