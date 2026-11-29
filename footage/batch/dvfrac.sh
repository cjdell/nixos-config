#!/run/current-system/sw/bin/bash
# For each heavy run (from the decoder census), measure the FRACTION of
# frames that are visibly destroyed: residual metric (down/up blend diff
# YAVG) > 14 = mosaic. Windows = run +-2s, sample every 2nd frame.
set -u
cd /tmp/opencode
rm -rf fr; mkdir -p fr
while IFS=$'\t' read -r tag t a b; do
  ffmpeg -nostdin -v quiet -ss "$a" -t "$(awk -v x="$b" -v y="$a" 'BEGIN{print x-y+4}')" \
    -i "/ds-public/Pete DV/MiniDV/best-tape$t-full.mov" -an -lavfi \
    "select=not(mod(n\\,2)),scale=192:144,split=2[a][b];[b]scale=48:36:flags=bicubic,scale=192:144:flags=bicubic[b2];[a][b2]blend=all_mode=difference,signalstats,metadata=print:file=fr/$tag.txt" \
    -f null - 2>/dev/null
  /home/cjdell/.nix-profile/bin/python3 fr.py fr/$tag.txt "$tag" "$t" "$a" "$b"
done <<'EOF'
r1a	1	310	334
r1b	1	371	417
r1c	1	4671	4742
r1d	1	5018	5466
r2a	2	0	58
r2b	2	81	101
r2c	2	1582	1601
r2d	2	4136	4172
r2e	2	4184	4214
r2f	2	4226	4486
r3a	3	560	572
r3b	3	2026	2047
r3c	3	2247	2263
r3d	3	4784	4844
r3e	3	5439	5543
EOF
echo FR-DONE
