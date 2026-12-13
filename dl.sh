#!/usr/bin/env bash
#
# Place the weights the qwen4-35b-a3b-uncensored entry of models/gpu.nix expects under
# /srv/models, pulled from https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF
# through the Hugging Face CLI.
#
# Nothing here is resolved at runtime. Every file, size and SHA-256 is pinned by hand to one
# immutable revision of that repo (the REV below, whose files cannot change), so the manifest
# below is the whole contract - a file whose bytes disagree with it is deleted rather than
# kept. To move the pins, bump REV and refresh the table from the repo's tree API.
#
#   ./dl.sh                       # UD-Q4_K_XL (33.7 GiB) + the BF16 vision projector
#   ./dl.sh --quant UD-Q5_K_XL    # a different quant (see --list)
#   ./dl.sh --with-lora           # + the 66 MB rank-2 abliteration LoRA
#   ./dl.sh --dry-run --verify
#
# SC117's UD quants are tensor transplants of the official unsloth/Qwen4-35B-A3B-GGUF: the
# MTP head (blk.40.*) is synced inside shard 1 (2026-12-07 official MTP weight sync), so
# --speculative mtp needs no sidecar and the repo's mtp_patch/ files are not needed here.
# Shard 2 is the model's PLE n-gram table (per_layer_token_embd): both shards must sit in the
# same directory and the engine opens shard 1. Downloads resume (hf keeps its incompletes
# under <dir>/.cache) and every placed file is remembered in <dir>/.verified/, so a second
# run costs hashes and no bytes.
set -euo pipefail

REPO="SC117/Qwen4-35B-A3B-abliterated-UD-GGUF"
REV="4506910f25535c114bb2139213518677e6c1335e"
DEST="qwen4-35b-a3b-uncensored"
DEFAULT_QUANT="UD-Q4_K_XL"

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
  --quant NAME     pick a quant; default UD-Q4_K_XL (see --list for the nine)
  --no-mmproj      skip the BF16 vision projector (text-only placement)
  --with-lora      also place the rank-2 abliteration LoRA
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
quant        shard 1      shard 2      note
UD-IQ2_XS    12.1 GiB     10.7 GiB     IQ expert - does NOT load under Gufo
UD-IQ4_XS    19.1 GiB     10.7 GiB     IQ expert - does NOT load under Gufo
UD-Q2_K_XL   15.1 GiB     10.7 GiB
UD-Q3_K_XL   18.0 GiB     10.7 GiB
UD-Q4_K_M    22.0 GiB     10.7 GiB
UD-Q4_K_XL   23.0 GiB     10.7 GiB     default: same quant as the stock entry
UD-Q5_K_XL   25.9 GiB     14.3 GiB
UD-Q6_K_XL   28.4 GiB     20.3 GiB
UD-Q8_K_XL   37.7 GiB     20.3 GiB
plus mmproj-BF16.gguf (0.84 GiB, vision) and the 66 MB rank-2 LoRA.
IQ experts are refused by Gufo's qwen4exp probe, which binds only
Q4_K/Q5_K/Q6_K/Q5_1/Q8_0 expert tensors - every UD-K quant above loads.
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
# asked for. Sizes and hashes are the repo's at $REV (lfs oid / lfs size).
shard1_of() {
  case "$1" in
    UD-IQ2_XS) printf '12954108000\te26fdebdf2c17325c33a98760aabfa2f3f5e4ebcca2097b8b9c89f03ff2e4839' ;;
    UD-IQ4_XS) printf '20516282464\t7cfc30e5159a67346061c2084cf4e65f068b2b0ad17c12f255903767acdf317f' ;;
    UD-Q2_K_XL) printf '16161538144\td0ddbf1635bbb9fc23172aeb1d9782d3634bab620a6869268a13f3fe01218339' ;;
    UD-Q3_K_XL) printf '19360743520\t4abe69b9844d2e5ec4f1eb91af014cf32d789277d19cc67126c8b149ce5bc9e7' ;;
    UD-Q4_K_M) printf '23664328800\t93808e18f16e4b34ed3a40d016f1eaa4464e520ccc4b247cba1d842d71137f4a' ;;
    UD-Q4_K_XL) printf '24719106144\ta61b69570bf33ed81ba1b6c43e634df5c3c89bcb9ac954b3b2c5f81b2060eb7d' ;;
    UD-Q5_K_XL) printf '27838636640\t2b7f55d6115eb64d3fefa73ff98a590feb1f52ea37ca2d0fb2fd1c43028e91f5' ;;
    UD-Q6_K_XL) printf '30450999392\t220d5281bcbc33e5efdd568163f38e7e36bae3bbd2cc59803ddc5b35bdef3f66' ;;
    UD-Q8_K_XL) printf '40530169952\t547cc05a95fef0ba62db3e4fb516025509f27e09ee9f6f86fd031a3841ecd967' ;;
    *) return 1 ;;
  esac
}

# Shard 2 carries the PLE n-gram table; six builds share one byte-identical file each.
shard2_of() {
  case "$1" in
    UD-IQ2_XS | UD-IQ4_XS | UD-Q2_K_XL | UD-Q3_K_XL | UD-Q4_K_M | UD-Q4_K_XL)
      printf '11520258240\t419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4'
      ;;
    UD-Q5_K_XL)
      printf '15360344256\t936673997e4764f046df6db5b59875c26b2b7cd0dfeb4e369458b02bb9c2f25e'
      ;;
    UD-Q6_K_XL | UD-Q8_K_XL)
      printf '21760487616\t537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e'
      ;;
    *) return 1 ;;
  esac
}

manifest() {
  local q="$1" s1 s2
  s1="$(shard1_of "$q")" || die "unknown quant '$q' (see --list)"
  s2="$(shard2_of "$q")"
  printf '%s/Qwen4-35B-A3B-abliterated-%s-00001-of-00002.gguf\t%s\n' "$q" "$q" "$s1"
  printf '%s/Qwen4-35B-A3B-abliterated-%s-00002-of-00002.gguf\t%s\n' "$q" "$q" "$s2"
  if [ "$WITH_MMPROJ" = 1 ]; then
    printf 'mmproj-BF16.gguf\t902822144\tdb3ccef727493272bd338ca87a3e186caaf5fe442118de1c561f7e07ac15a70e\n'
  fi
  if [ "$WITH_LORA" = 1 ]; then
    printf 'Qwen4-35B-A3B-abliterated-P3-LoRA-r2-F16.gguf\t69074656\tbd882a4729b672d2e96becee21d554a4661d319ae9b67c38b823aabf60af2281\n'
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