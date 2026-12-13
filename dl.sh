#!/usr/bin/env bash
#
# Place the weights the qwen4-35b-a3b-uncensored entry of models/gpu.nix expects under
# /srv/models, pulled from https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF
# through the Hugging Face CLI.
#
# Nothing here is resolved at runtime. Every file, size and SHA-256 is pinned by hand to one
# immutable revision of that repo (the REV below, whose files cannot change), so the manifest
# below is the whole contract - a file whose bytes disagree with it is deleted rather than
# kept. To move the pins, bump REV and refresh the table from the repo's tree API.
#
#   ./dl.sh                       # AD-IQ4_XS (35.4 GB) + the BF16 vision projector
#   ./dl.sh --quant AD-Q4_K_M     # a different quant (38.6 GB), see --list
#   ./dl.sh --with-lora           # + the 4 MB Repair LoRA the v6 quants want
#   ./dl.sh --dry-run --verify
#
# Shard 2 is the model's PLE n-gram table (per_layer_token_embd): both shards must sit in the
# same directory and the engine opens shard 1. Downloads resume (hf keeps its incompletes
# under <dir>/.cache) and every placed file is remembered in <dir>/.verified/, so a second
# run costs hashes and no bytes.
set -euo pipefail

REPO="AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF"
REV="dbc6fe05b1d4f517c2a7f166f092b7ff91c844fd"
DEST="qwen4-35b-a3b-uncensored"
DEFAULT_QUANT="AD-IQ4_XS"

MODELS_DIR="${MODELS_DIR:-/srv/models}"
QUANT="$DEFAULT_QUANT"
WITH_MMPROJ=1
WITH_LORA=0
DRY_RUN=0
DO_VERIFY=0
DO_FORCE=0

usage() {
  # The banner comment above the code, verbatim minus the leading `#`.
  awk 'NR == 1 { next } /^set -euo/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
  cat <<'EOF'
options:
  --dir DIR        models root (default /srv/models, or $MODELS_DIR)
  --quant NAME     pick a quant; default AD-IQ4_XS (see --list for the eight)
  --no-mmproj      skip the BF16 vision projector (text-only placement)
  --with-lora      also place the rank-8 Repair LoRA the v6 quants pair with
  --verify         re-hash what is already on disk instead of trusting .verified/
  --force          re-download even a file that verified before
  --dry-run        print the plan (repo, revision, path, size) and fetch nothing
  --list           list the quants and their weights
  -h, --help       this text
EOF
}

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31m!!\033[0m %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)
      [ $# -ge 2 ] || die "--dir wants a directory"
      MODELS_DIR="$2"
      shift 2
      ;;
    --quant)
      [ $# -ge 2 ] || die "--quant wants a quant name"
      QUANT="$2"
      shift 2
      ;;
    --no-mmproj)
      WITH_MMPROJ=0
      shift
      ;;
    --with-lora)
      WITH_LORA=1
      shift
      ;;
    --verify)
      DO_VERIFY=1
      shift
      ;;
    --force)
      DO_FORCE=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --list)
      cat <<'EOF'
quant        weights        note
AD-IQ2_XXS   21.6 GiB       smallest; shard 2 is the shared PLE table
AD-IQ2_XS    22.6 GiB       shard 2 is the shared PLE table
AD-IQ3_S     28.9 GiB       shard 2 is the shared PLE table
AD-IQ4_XS    33.0 GiB       default: 0/20 refusals, closest to the stock entry's size
AD-Q4_K_M    35.9 GiB
AD-Q5_K_M    40.7 GiB
AD-Q6_K      50.4 GiB       shard 2 is the shared PLE table (with Q8_0)
Q8_0         55.9 GiB       shard 2 is the shared PLE table (with AD-Q6_K)
plus mmproj-Qwen4-35B-A3B-BF16.gguf (0.84 GiB, vision) and the 4 MB Repair LoRA.
EOF
      exit 0
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "unknown argument: $1 (this script places one model; try --help)" ;;
  esac
done

# One row per file: path, bytes, sha256 - the manifest for the chosen quant plus the extras
# asked for. Sizes and hashes are the repo's at $REV (x-linked-etag / x-linked-size).
shard1_of() {
  case "$1" in
    AD-IQ2_XXS) printf '11619170592\t826c0e808837462bef133e96af5e3d32d36ad73d2b55aa73287af796e2ae1597' ;;
    AD-IQ2_XS) printf '12709689632\tea8aebb0039f5473b6c36191a45b71465df6c14935201aea24a77a38cac508ba' ;;
    AD-IQ3_S) printf '19568091424\t62aff77b4b3e26b23c6e1e50c3e9eb6f185585a4b9d5f2361789377de966d0dc' ;;
    AD-IQ4_XS) printf '22629933344\t75b95aff33b71cbe5d90eb971aa3e98864f77eb46bb27321ff096f10f5f51135' ;;
    AD-Q4_K_M) printf '24496398624\t0348b2cef11d8364a3c24da4ff85bcedda56e1d2bf32a8c6920f3045b107eb82' ;;
    AD-Q5_K_M) printf '28292243744\t59f5ab174851114b90f556ecd40520cbaa04dd2053b5c89bf5bdc78f9cff57bc' ;;
    AD-Q6_K) printf '32381690144\t1567876b00be7705c993669d9df6244cf72d26de0f6803975e30d577c119768b' ;;
    Q8_0) printf '38232744224\t66e3792b6bfccd284bc29cf8d59f436e01962caef4c3bb77940f2a4e09c14e98' ;;
    *) return 1 ;;
  esac
}

# Shard 2 carries the PLE n-gram table; three builds share one byte-identical file each.
shard2_of() {
  case "$1" in
    AD-IQ2_XXS | AD-IQ2_XS | AD-IQ3_S)
      printf '11520258240\t49b857ad091ade192fedea77effbb613853803ec78cfef2a021d0502106ad089'
      ;;
    AD-IQ4_XS)
      printf '12800286912\te9fc67c0527a3c4f3e38f58da39378a276bd32f9b4583968964c75e45ac0b1f4'
      ;;
    AD-Q4_K_M)
      printf '14080315584\t4efe6316660dd33f098820555c7f94b5c4d8c895421185b228314be08c8fd651'
      ;;
    AD-Q5_K_M)
      printf '15360344256\t936673997e4764f046df6db5b59875c26b2b7cd0dfeb4e369458b02bb9c2f25e'
      ;;
    AD-Q6_K | Q8_0)
      printf '21760487616\t537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e'
      ;;
    *) return 1 ;;
  esac
}

manifest() {
  local q="$1" s1 s2
  s1="$(shard1_of "$q")" || die "unknown quant '$q' (see --list)"
  s2="$(shard2_of "$q")"
  printf 'Qwen4-35B-A3B-Uncensored-%s-00001-of-00002.gguf\t%s\n' "$q" "$s1"
  printf 'Qwen4-35B-A3B-Uncensored-%s-00002-of-00002.gguf\t%s\n' "$q" "$s2"
  if [ "$WITH_MMPROJ" = 1 ]; then
    printf 'mmproj-Qwen4-35B-A3B-BF16.gguf\t902822048\t50f12922161be273b5c369663863f9e6f9d64023eaabc367905154fa5a8a7ae1\n'
  fi
  if [ "$WITH_LORA" = 1 ]; then
    printf 'Qwen4-35B-A3B-Uncensored-Repair-LoRA.gguf\t4006208\t3b7dcd443e382f838a2e39a8a20d499bee2adf2f1095d1e99e263975618fb1ae\n'
  fi
}

# The hf CLI of huggingface-hub (1.x). `huggingface-cli` is the older spelling of the same
# command; with neither on PATH, run the nixpkgs one so this still works on a bare NixOS host.
hf_cmd() {
  if [ -n "${HF_BIN:-}" ]; then
    printf '%s\n' "$HF_BIN"
  elif command -v hf >/dev/null 2>&1; then
    printf 'hf\n'
  elif command -v huggingface-cli >/dev/null 2>&1; then
    printf 'huggingface-cli\n'
  elif command -v nix >/dev/null 2>&1; then
    warn "no hf CLI on PATH, running nixpkgs' huggingface-hub through nix"
    printf 'nix run nixpkgs#python3Packages.huggingface-hub --\n'
  else
    die "no hf CLI and no nix to fall back on (pip install huggingface_hub[cli] or set HF_BIN)"
  fi
}

sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# True when the file is there, the right size, and either hash-verified now (--verify) or
# marked verified by an earlier run.
already_placed() {
  local file="$1" size="$2" want="$3" marker="$4"
  [ -f "$file" ] || return 1
  [ "$(stat -c %s "$file")" = "$size" ] || return 1
  if [ "$DO_VERIFY" = 1 ]; then
    [ "$(sha_of "$file")" = "$want" ] || return 1
    printf '%s\n' "$want" >"$marker"
    return 0
  fi
  [ -f "$marker" ] && [ "$(cat "$marker")" = "$want" ]
}

shard1_of "$QUANT" >/dev/null 2>&1 || shard2_of "$QUANT" >/dev/null 2>&1 ||
  die "unknown quant '$QUANT' (see --list)"

log "$REPO @ ${REV:0:12} (quant $QUANT)"

[ "$DRY_RUN" = 1 ] || {
  mkdir -p "$MODELS_DIR/$DEST" 2>/dev/null ||
    die "$MODELS_DIR is not writable by $(id -un); re-run as root (sudo ./dl.sh)"
}
mkdir -p "$MODELS_DIR/.verified/$DEST" 2>/dev/null || true

# Pass 1: what is actually missing, and what it weighs.
planned=0
planned_bytes=0
while IFS=$'\t' read -r path size sha; do
  [ -n "$path" ] || continue
  marker="$MODELS_DIR/.verified/$DEST/$path.sha256"
  if [ "$DO_FORCE" != 1 ] &&
    already_placed "$MODELS_DIR/$DEST/$path" "$size" "$sha" "$marker"; then
    printf '  cached  %13s  %s\n' "$size" "$path"
    continue
  fi
  printf '  fetch   %13s  %s@%s %s\n' "$size" "$REPO" "${REV:0:12}" "$path"
  planned=$((planned + 1))
  planned_bytes=$((planned_bytes + size))
done < <(manifest "$QUANT")

log "$planned file(s), $((planned_bytes / 1024 / 1024 / 1024)) GiB to fetch"
if [ "$DRY_RUN" = 1 ]; then exit 0; fi

if [ "$planned" -gt 0 ]; then
  avail=$(df -B1 --output=avail "$MODELS_DIR" | tail -n 1 | tr -d ' ')
  [ "$avail" -gt "$planned_bytes" ] ||
    die "$MODELS_DIR holds $((avail / 1024 / 1024 / 1024)) GiB free, this quant needs $((planned_bytes / 1024 / 1024 / 1024)) GiB"
  read -r -a HF < <(hf_cmd)
fi

# Pass 2: fetch, then hold every byte against the manifest before it is marked good.
while IFS=$'\t' read -r path size sha; do
  [ -n "$path" ] || continue
  file="$MODELS_DIR/$DEST/$path"
  marker="$MODELS_DIR/.verified/$DEST/$path.sha256"
  if [ "$DO_FORCE" != 1 ] && already_placed "$file" "$size" "$sha" "$marker"; then continue; fi
  mkdir -p "$(dirname "$file")" "$(dirname "$marker")"
  log "hf download $REPO $path"
  "${HF[@]}" download "$REPO" "$path" --revision "$REV" --local-dir "$MODELS_DIR/$DEST"
  [ -f "$file" ] || die "$REPO/$path did not land at $file"
  got="$(sha_of "$file")"
  if [ "$got" != "$sha" ] || [ "$(stat -c %s "$file")" != "$size" ]; then
    rm -f "$file" "$marker"
    die "$path is $got, the manifest wants $sha - deleted, fix the pin or re-run"
  fi
  printf '%s\n' "$sha" >"$marker"
done < <(manifest "$QUANT")

# Root-placed weights would otherwise stay root-owned in a tree the engine user writes to.
if [ "$(id -u)" = 0 ] && [ -d "$MODELS_DIR/$DEST" ]; then
  chown -R gufo:gufo "$MODELS_DIR/$DEST" 2>/dev/null || true
fi

log "weights placed under $MODELS_DIR/$DEST"
log "start it with: systemctl start gufo-qwen4-35b-a3b-uncensored.service"