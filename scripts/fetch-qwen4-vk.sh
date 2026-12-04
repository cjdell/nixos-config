#!/usr/bin/env bash
# Fetch the official weights the qwen4-vk lane packs: Qwen/Qwen4-35B-A3B-FP8
# (the ~57 GB source the NVFP4/FP8 pack reads) + RadixArk/Qwen4-35B-A3B-Dflash2
# (the 5-layer DFlash2 drafter behind the 147 tok/s decode).
#
# Why the OFFICIAL FP8 repo and not the Unsloth GGUFs: qwen4-vk (MIT) is a
# from-scratch Vulkan engine with zero GGUF support — it packs safetensors
# directly into GPU-native NVFP4 (group-16 E2M1 + E4M3 scales) + per-row FP8.
# The same UD-Q4_K_XL files the Strata lane reads are not readable here.
#
# Size + SHA-256 pins (the HF LFS oids as read 2026-12-04): a truncated or
# corrupted download cannot pass. Same REVISION lesson as
# scripts/fetch-strata-qwen4-35b-a3b.sh — the release is days old and repos
# still get re-uploaded, so REV defaults to HEAD and `--rev <sha>` re-pins;
# the sha256 pins are the real integrity gate. Non-LFS files (config, index,
# tokenizer_config) carry a size pin only ("-" sha = skip the hash check).
#
# Layout mirrors what the upstream pack scripts expect so they run with
# QWEN4_VK_MODELS=/models-nvme/qwen4-vk/models (the /home partition is 99 %
# full — everything lives on /models-nvme):
#   /models-nvme/qwen4-vk/models/Qwen4-35B-A3B-FP8/     (33 shards + meta)
#   /models-nvme/qwen4-vk/models/Qwen4-35B-A3B-Dflash2/ (config + 1 safetensors)
#   /models-nvme/qwen4-vk/models/qwen4-nvfp4-bf16/      (pack output, by
#                                                        scripts/pack-qwen4-vk.sh)
#
# Idempotent: a file already present at the right size and hash is skipped, so
# re-running resumes (`curl -C -`) and re-verifies. Nothing here deletes anything.
#
# Usage:
#   scripts/fetch-qwen4-vk.sh                # both repos, the live set
#   scripts/fetch-qwen4-vk.sh --rev <sha>    # pin an HF revision
#   scripts/fetch-qwen4-vk.sh --list         # what is pinned
#   scripts/fetch-qwen4-vk.sh --check        # verify what is on disk, no network
set -euo pipefail

REV=HEAD # --rev <sha> pins it; see the REVISION note above
BASE_FP8="https://huggingface.co/Qwen/Qwen4-35B-A3B-FP8/resolve/$REV"
BASE_DF2="https://huggingface.co/RadixArk/Qwen4-35B-A3B-Dflash2/resolve/$REV"
MODELS=/models-nvme/qwen4-vk/models

# name -> "bytes sha256" ("-" sha = non-LFS file, size pin only)
declare -A FP8=(
  [config.json]="62190 -"
  [generation_config.json]="201 -"
  [encoding_qwen4.py]="32745 -"
  [model.safetensors.index.json]="7340981 -"
  [model-00001-of-00033.safetensors]="1920045114 590b39795890b183ec2611a98426cb940769ab4ed0ec99d37c1483dc93250554"
  [model-00002-of-00033.safetensors]="1920044992 1b259768572b67f4d552398fd02d9392c6b97541473bcac720cdfd80357d8a0d"
  [model-00003-of-00033.safetensors]="1920044992 7232efe5ad1b509f5395b4161fb53de238432e35c72b0e97ff441ccac0840053"
  [model-00004-of-00033.safetensors]="1920044992 4edb8b804706f1c2c079846688cdeb317cbd71517e5f66626a48f4e31899f3ca"
  [model-00005-of-00033.safetensors]="1920044992 2f7cf2fbc45bb3a070e7a1fe06d351485a2ce24078a211986a6af3b68989aa1b"
  [model-00006-of-00033.safetensors]="1920044992 65b02d642526b9c88498b226e6fe268ad28013e8885ed325847d1e49e758376d"
  [model-00007-of-00033.safetensors]="1920044992 14c77631d60cf2bbcf18de77ed508943194b52a5653a3f1777d02fce7002f95f"
  [model-00008-of-00033.safetensors]="1920044992 0c1f67f91b7427f3302d025fb83e82e06664c39dec09d894b2ac0014b78611a3"
  [model-00009-of-00033.safetensors]="1920045000 f4e6292823969e6255073f9d4512ee1b9730ccf5514c1bbafc4beab2f39dbba6"
  [model-00010-of-00033.safetensors]="1920045000 25bca5d4e2298594af8968bea60b4ca6031c2d7f97aafb47b41636114c349d8d"
  [model-00011-of-00033.safetensors]="1841239424 dcf8a4a0de7b8ec037346419730efa457c6c9af816e0e1b7793c3e2f3612e3f8"
  [model-00012-of-00033.safetensors]="1880020064 0fe1c383327a46b88fb6d5b575b625a9bf25de4186c2944186655846d6c4eef0"
  [model-00013-of-00033.safetensors]="1611445048 1ccd75d58b0acbbcd293bf880ff22cd9410a2af8ae8cd0c3d7e506f57b085d8c"
  [model-00014-of-00033.safetensors]="1611445048 7fedd361d91743099116970af1618aed011337eab391bc9ea4910cb3a485fee5"
  [model-00015-of-00033.safetensors]="1611445048 1f701e139138ea97f8d78224f15a4238906cc8bdff7a636cf98e41159eabe6cb"
  [model-00016-of-00033.safetensors]="1611446584 994f5895c63e83e04094fe0d1de00d1952c5d9fcf1ed6a0aa8e2456e54868027"
  [model-00017-of-00033.safetensors]="1611513792 e18e5f4039ec4a64fa876679544cddde10a9391a229a42c3f49b73f7e825d5cf"
  [model-00018-of-00033.safetensors]="1611448120 c8064280afc7f6f5db62a0b440fab295143bbb733206c70c0fdcc9ba03f34d25"
  [model-00019-of-00033.safetensors]="1628225560 2638b74dec33c509cc40747582221690321afc7a137ad73e23e6b603033745da"
  [model-00020-of-00033.safetensors]="1613611120 a7a852d73d7f667ec5dc8134e905aefc481bcaf37c59be99cc637cd76f5a1274"
  [model-00021-of-00033.safetensors]="1615642608 b274bbd769a5336ae1d0349429d559f5d3856359be3bded0ae24b6801f055fb2"
  [model-00022-of-00033.safetensors]="1611448120 4688193b50b7c161d9eec8c54517f7daa780efce5e55b6d91b2943bc430de7f4"
  [model-00023-of-00033.safetensors]="1611464648 c0b41f8fdcea2908d02fb919d16251b13c7a8cb8e9ed0b474a5ec5dcf855f596"
  [model-00024-of-00033.safetensors]="1611448120 0f751896eeb14d9a1d2b1d5e06d5bcff6286ac2dd9c42c6f19a53184c0d1b1ab"
  [model-00025-of-00033.safetensors]="1612496832 1fcc83952a05816836530bce4eb7157a4205b88bb6f98a115b2b92c5ace8c9b9"
  [model-00026-of-00033.safetensors]="1611448120 eea002917b42fc5943672758014f188b0367834ae89e05c25703580045292891"
  [model-00027-of-00033.safetensors]="1682752024 99c8abd88da7007b948b3f247c7376b1fb57caf6cb2c6a47ccb68589f5820180"
  [model-00028-of-00033.safetensors]="1613545432 90df3470c7652c5e9afd5a9b31df9dc249fd0d5e08314d50fde5f8bda69f81f5"
  [model-00029-of-00033.safetensors]="1611513808 fb4b395a1b844972323c5d23963643b5a014373f0ed5ebe0f958e6bfdd0900f5"
  [model-00030-of-00033.safetensors]="1611464648 056888b2ef57e7e69a7ca0af343189f766272c7984835fb486ba40edae4ffe92"
  [model-00031-of-00033.safetensors]="2380878184 6385e3652e9c88b27815a6691cbae6fec1050d811df4241acfd972b3f8a62b13"
  [model-00032-of-00033.safetensors]="3983573400 7ad456cde15e2595153a58985c5fc7adc7173f0d848b1b80d83d8cb65d4c82b7"
  [model-00033-of-00033.safetensors]="1775814456 bce1b59b7063c104c42f02f646120f041233cf26f05ecaf59ad9e7207a96cc4c"
  [tokenizer-compat/tokenizer.json]="13305274 acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e"
  [tokenizer-compat/tokenizer_config.json]="8645 -"
)

declare -A DF2=(
  [config.json]="2072 -"
  [model.safetensors]="790326352 50dd263ecee4e8e8ec26c1a7c3d3b9630450305483c35cad2f4b60cb7ad3dc9d"
)

# ---- args ----
check_only=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check) check_only=1 ;;
    --list)
      for f in "${!FP8[@]}"; do echo "FP8  $f ${FP8[$f]}"; done | sort
      for f in "${!DF2[@]}"; do echo "DF2  $f ${DF2[$f]}"; done | sort
      exit 0 ;;
    --rev) REV="${2:-HEAD}"; shift ;;
    -h|--help) sed -n '2,48p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
BASE_FP8="https://huggingface.co/Qwen/Qwen4-35B-A3B-FP8/resolve/$REV"
BASE_DF2="https://huggingface.co/RadixArk/Qwen4-35B-A3B-Dflash2/resolve/$REV"

verify_one() { # base out_root rel expected
  local base="$1" root="$2" rel="$3" exp="$4"
  local want_bytes="${exp%% *}" want_sha="${exp##* }"
  local path="$root/$rel"
  mkdir -p "$(dirname "$path")"
  if [ -f "$path" ]; then
    local have; have=$(stat -c %s "$path")
    if [ "$have" = "$want_bytes" ] && { [ "$want_sha" = "-" ] || [ "$(sha256sum "$path" | cut -d' ' -f1)" = "$want_sha" ]; }; then
      echo "OK   $rel (already complete)"
      return 0
    fi
  fi
  [ "$check_only" = 1 ] && { echo "MISS $rel (expected $want_bytes bytes)"; return 1; }
  echo "GET  $rel <- $base/$rel (~$((want_bytes / 1073741824 + 1)) GiB, resumable)"
  # curl, not wget: the HF CDN throttles wget's request pattern to 35-150
  # KB/s on the very shards where curl (HTTP/2, IPv4-pinned, `curl -C -`
  # append-resume) sustains 5.7 MB/s — measured side by side 2026-12-04 on
  # this box. Same lesson as the earlier IPv6-vs-IPv4 note: the fast edge
  # family is IPv4. 20 retries; `-C -` appends to the partial file. The
  # size+sha256 check below still gates every file.
  curl -fL -4 --retry 20 --retry-delay 2 -C - -o "$path" "$base/$rel" \
    || { echo "download failed for $rel (re-run to resume)" >&2; return 1; }
  local have; have=$(stat -c %s "$path")
  [ "$have" = "$want_bytes" ] || { echo "SIZE MISMATCH $rel: $have != $want_bytes" >&2; return 1; }
  if [ "$want_sha" != "-" ]; then
    [ "$(sha256sum "$path" | cut -d' ' -f1)" = "$want_sha" ] \
      || { echo "HASH MISMATCH $rel" >&2; return 1; }
  fi
  echo "OK   $rel"
}

rc=0
for f in $(printf '%s\n' "${!FP8[@]}" | sort); do
  verify_one "$BASE_FP8" "$MODELS/Qwen4-35B-A3B-FP8" "$f" "${FP8[$f]}" || rc=1
done
for f in $(printf '%s\n' "${!DF2[@]}" | sort); do
  verify_one "$BASE_DF2" "$MODELS/Qwen4-35B-A3B-Dflash2" "$f" "${DF2[$f]}" || rc=1
done
exit $rc
