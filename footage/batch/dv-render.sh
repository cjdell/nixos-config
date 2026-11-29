#!/run/current-system/sw/bin/bash
# Pete DV MiniDV -> watch copies. $1 = EDL tsv rows "TAPE FROM TO"
# (seconds, file-local; FROM=0 keeps the kit's no-intermediate fast path),
# $2 = workdir, $3 = per-tape output dir.
# One row = one kit render (--from/--to trim in-source), PCM kept, uniform
# params so multi-row tapes concat by stream copy. Per-seg duration assert;
# final assert vs sum. F@H parked around the run. Markers: DONE/FAIL.
set -uo pipefail
export PATH=/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin
export TMPDIR=/home/cjdell/dvtmp
mkdir -p "$TMPDIR"
FF=/nix/store/9qh7i54hk78czcdvxwd78q4i1idc9mc3-ffmpeg-9.0.2-bin/bin/ffmpeg
KIT=$HOME/nixos-config/result/bin/footage-clean
FP=$(sed -n "s|^FFPROBE=||p" $HOME/nixos-config/result/bin/footage-clean | tr -d "\"")
SUDO=/run/wrappers/bin/sudo
SRC=/ds-public/Pete\ DV/MiniDV
EDL=$1; W=$2; OUTD=$3
mkdir -p "$W"
# House watch recipe (tape12-era) + measured bff parity for these DV masters.
ARGS=(--deint qtgmc --field bff --denoise none --codec nvenc-hevc --crf 16
      --preset slow --single-pass --source-color --me-search 5
      --me-searchparam 3 --me-range 32 --me-divide --me-rblk 16
      --deint-degrain 0)
echo "$(date +%F_%T) DVV-START stopping fah"
$SUDO -n systemctl stop fah-client
declare -A SUM CNT ROWS
i=0; ok=1
while IFS=$'\t' read -r -u 9 tape from to; do
  [ -n "${tape:-}" ] || continue
  i=$((i+1))
  ROWS[$tape]="${ROWS[$tape]:-} $i"
  IN="$SRC/best-tape$tape-full.mov"
  len=$(awk -v a="$from" -v b="$to" 'BEGIN{printf "%.3f", b-a}')
  if [ -s "$W/dv$i.mkv" ]; then
    d0=$($FP -v error -show_entries format=duration -of default=nw=1:nk=1 "$W/dv$i.mkv" 2>/dev/null)
    if [ -n "$d0" ]; then
      SUM[$tape]=$(awk -v a="${SUM[$tape]:-0}" -v b="$d0" 'BEGIN{printf "%.3f", a+b}')
      CNT[$tape]=$(( ${CNT[$tape]:-0} + 1 ))
      echo "$(date +%F_%T) seg $i resume-skip tape=$tape dur=$d0"; continue
    fi
    rm -f "$W/dv$i.mkv"
  fi
  pd=$($FP -v error -show_entries format=duration -of default=nw=1:nk=1 "$IN" 2>/dev/null)
  awk -v f="$from" -v t="$to" -v d="$pd" 'BEGIN{exit !(f>=0 && t<=d+0.5)}' || \
    { echo "SEGFAIL $i range $from-$to vs dur=$pd"; ok=0; break; }
  echo "$(date +%F_%T) seg $i tape=$tape from=$from to=$to"
  EXTRA=()
  [ "$from" != 0 ] && EXTRA+=(--from "$from")
  EXTRA+=(--to "$to")
  if ! "$KIT" "${ARGS[@]}" "${EXTRA[@]}" "$IN" "$W/raw$i.mkv" < /dev/null > "$W/rlog$i.txt" 2>&1; then
    echo "SEGFAIL $i render"; tail -3 "$W/rlog$i.txt"; ok=0; break
  fi
  $FF -nostdin -v error -y -i "$W/raw$i.mkv" -map 0:v:0 -map 0:a:0 \
      -c:v copy -c:a pcm_s16le "$W/dv$i.mkv" 2>>"$W/rlog$i.txt" || \
    { echo "SEGFAIL $i audio"; tail -3 "$W/rlog$i.txt"; ok=0; break; }
  rm -f "$W/raw$i.mkv"
  d=$($FP -v error -show_entries format=duration -of default=nw=1:nk=1 "$W/dv$i.mkv")
  good=$(awk -v a="$d" -v b="$len" 'BEGIN{d2=a-b; if(d2<0)d2=-d2; print (d2<0.35)?1:0}')
  [ "$good" = 1 ] || { echo "SEGFAIL $i dur=$d want=$len"; ok=0; break; }
  SUM[$tape]=$(awk -v a="${SUM[$tape]:-0}" -v b="$d" 'BEGIN{printf "%.3f", a+b}')
  CNT[$tape]=$(( ${CNT[$tape]:-0} + 1 ))
  echo "  seg$i ok dur=$d sumT$tape=${SUM[$tape]}"
done 9< "$EDL"
# assemble per tape: single seg -> rename, multi -> stream-copy concat
for tape in 1 2 3; do
  n=${CNT[$tape]:-0}
  [ "$n" = 0 ] && continue
  out="$OUTD/DV Tape $tape.mkv"
  if [ $n = 1 ]; then
    set -- ${ROWS[$tape]}
    mv "$W/dv$1.mkv" "$out" || ok=0
  else
    : > "$W/list$tape.txt"
    for idx in ${ROWS[$tape]}; do printf "file '%s'\n" "$W/dv$idx.mkv" >> "$W/list$tape.txt"; done
    $FF -nostdin -v error -y -f concat -safe 0 -i "$W/list$tape.txt" -c copy -avoid_negative_ts make_zero "$out" || ok=0
  fi
  tot=$($FP -v error -show_entries format=duration -of default=nw=1:nk=1 "$out" 2>/dev/null)
  g=$(awk -v s="${SUM[$tape]}" -v t="$tot" -v n="$n" 'BEGIN{d=t-s; if(d<0)d=-d; print (d < 0.1+0.1*n) ? 1 : 0}')
  echo "$(date +%F_%T) tape$tape dur=$tot sum=${SUM[$tape]} segs=$n gate=$g"
  [ "$g" = 1 ] || ok=0
done
$SUDO -n systemctl start fah-client && echo "$(date +%F_%T) fah restarted"
[ $ok = 1 ] && echo "$(date +%F_%T) DONE" || echo "$(date +%F_%T) FAIL"
