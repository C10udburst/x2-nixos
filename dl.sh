#!/usr/bin/env bash
#
# Place the weights the Gufo entries of models/gpu.nix expect under /srv/models, through the
# Hugging Face CLI.
#
# Nothing here is pinned by hand. Every repo, revision, file, size and SHA-256 is read out of
# Gufo's own `src/models/<arch>/models.lock.json` at the revision flake.lock names - the same
# table `gufo model install` resolves - so `nix flake update gufo` moves these downloads with
# the engine, and a file whose bytes disagree with the lock is deleted rather than kept.
#
#   ./dl.sh --list
#   ./dl.sh qwen4-35b-a3b                    # 36 GB: two shards + the BF16 vision projector
#   ./dl.sh qwen4-35b-a3b --with-mtp         # + the 2 GB Q8_0 sidecar head (opt-in, slower)
#   ./dl.sh qwen-image-2.1-turbo             # 32.5 GB Diffusers snapshot
#   ./dl.sh all --dir /mnt/models --verify
#
# Runs from anywhere: the checkout it reads pins from is $GUIFO_REPO, else this script's own
# directory, else /etc/nixos/configuration.
#
# Downloads resume (hf keeps its incompletes under <dir>/.cache) and every placed file is
# remembered in <dir>/.verified/, so a second run costs two hashes and no bytes.
set -euo pipefail

# The checkout whose flake.lock pins Gufo, which `resolve_gufo_src` below feeds to `getFlake`.
# Tried in order: an explicit $GUIFO_REPO, this script's own directory (the repo, once dl.sh is
# committed there), then this host's NixOS checkout - on the evo-x2 dl.sh lives in ~, and a home
# directory is not a flake.
find_repo() {
  local candidate
  # An explicit override that is not a checkout is an error, never a silent fallback: the
  # pins a bogus path would resolve to are not the ones asked for.
  if [ -n "${GUIFO_REPO:-}" ] && [ ! -f "$GUIFO_REPO/flake.nix" ]; then
    echo "dl.sh: GUIFO_REPO=$GUIFO_REPO has no flake.nix" >&2
    return 1
  fi
  for candidate in "${GUIFO_REPO:-}" \
                   "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)" \
                   /etc/nixos/configuration; do
    [ -n "$candidate" ] && [ -f "$candidate/flake.nix" ] && { printf '%s' "$candidate"; return 0; }
  done
  echo "dl.sh: no flake.nix beside this script - put it in the repo, or set GUIFO_REPO=/path/to/checkout" >&2
  return 1
}

ROOT_DIR="$(find_repo)" || exit 1
MODELS_DIR="${MODELS_DIR:-/srv/models}"
GUIFO_SRC="${GUIFO_SRC:-}"
WITH_MTP=0
DRY_RUN=0
DO_VERIFY=0
DO_FORCE=0
ONLY=""
TARGETS=()

usage() {
  # The banner comment above the code, verbatim minus the leading `#`.
  awk 'NR == 1 { next } /^set -euo/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
  cat <<'EOF'
options:
  --dir DIR        models root (default /srv/models, or $MODELS_DIR)
  --with-mtp       also place the separate MTP head a registry entry does not load
  --only SUBSTR    restrict to files whose path contains SUBSTR (smoke-test one file)
  --verify         re-hash what is already on disk instead of trusting .verified/
  --force          re-download even a file that verified before
  --dry-run        print the plan (repo, revision, path, size) and fetch nothing
  --list           list the models this script can place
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
    --with-mtp)
      WITH_MTP=1
      shift
      ;;
    --only)
      [ $# -ge 2 ] || die "--only wants a substring"
      ONLY="$2"
      shift 2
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
qwen4-35b-a3b          UD-Q4_K_XL (2 shards) + mmproj-BF16  -> qwen4-35b-a3b/         gufo-qwen4-35b-a3b.service
qwen-image-2.1-turbo   Diffusers snapshot (27 files)       -> qwen-image-2.1-turbo/  gufo-qwen-image-2.1-turbo.service
EOF
      exit 0
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    all)
      TARGETS+=(qwen4-35b-a3b qwen-image-2.1-turbo)
      shift
      ;;
    -*) die "unknown option: $1 (try --help)" ;;
    *)
      TARGETS+=("$1")
      shift
      ;;
    esac
done

[ ${#TARGETS[@]} -gt 0 ] || {
  usage
  exit 1
}

command -v python3 >/dev/null 2>&1 || die "python3 is needed to read Gufo's models.lock.json"

# The registry id -> (lock file, lock key, destination directory, file groups) table. Groups
# are the sections of the lock entry; `mtp` is only pulled when --with-mtp asks for it.
spec_for() {
  case "$1" in
    qwen4-35b-a3b)
      printf '%s\n' "qwen4_35b_a3b|qwen4-35b-a3b-q4|qwen4-35b-a3b|weights,mmproj|mtp"
      ;;
    qwen-image-2.1-turbo)
      printf '%s\n' "qwen_image_21|qwen-image-2.1|qwen-image-2.1-turbo|weights|"
      ;;
    *) return 1 ;;
  esac
}

# Gufo's source tree at the locked revision: an explicit $GUIFO_SRC, else whatever this flake
# locks. `getFlake` reads the inputs straight out of flake.lock and hands back the store path,
# so this is an eval, not a build.
resolve_gufo_src() {
  [ -z "$GUIFO_SRC" ] || {
    printf '%s' "$GUIFO_SRC"
    return
  }
  local out
  out=$(GUIFO_REPO="$ROOT_DIR" nix eval --raw --impure \
    --extra-experimental-features 'nix-command flakes' \
    --expr '(builtins.getFlake (toString (builtins.getEnv "GUIFO_REPO"))).inputs.gufo.outPath' 2>/dev/null) ||
    die "could not resolve the locked gufo input; run this from the repo root or set GUIFO_SRC=/path/to/gufo"
  printf '%s' "$out"
}

GUIFO_SRC="$(resolve_gufo_src)"
[ -d "$GUIFO_SRC/src/models" ] || die "$GUIFO_SRC is not a Gufo source tree (no src/models)"
log "Gufo pins: ${GUIFO_SRC##*/}"

# One row per file the lock pins: repo, revision, path, bytes, sha256, group.
lock_rows() {
  python3 - "$@" <<'PY'
import json, sys

lock_path, key, groups = sys.argv[1], sys.argv[2], sys.argv[3].split(",")
with open(lock_path) as fh:
    entry = json.load(fh)["models"][key]
for group in groups:
    if group not in entry:
        sys.exit(f"{lock_path}: model {key} has no '{group}' section")
    source = entry[group]["source"]
    if source.get("type", "hf") != "hf":
        sys.exit(f"{lock_path}: {group} is not an hf source")
    for f in entry[group]["files"]:
        print("\t".join([source["hf"], source["revision"], f["path"],
                         str(f["size"]), f["sha256"], group]))
PY
}

# The hf CLI of huggingface-hub (1.x). `huggingface-cli` is the older spellings of the same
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

HF=()
for target in "${TARGETS[@]}"; do
  spec="$(spec_for "$target")" || die "unknown model '$target' (see --list)"
  IFS='|' read -r lock_dir lock_key dest_prefix groups optional_groups <<<"$spec"
  lock_file="$GUIFO_SRC/src/models/$lock_dir/models.lock.json"
  [ -f "$lock_file" ] || die "missing $lock_file"

  [ "$DRY_RUN" = 1 ] || {
    mkdir -p "$MODELS_DIR/$dest_prefix" 2>/dev/null ||
      die "$MODELS_DIR is not writable by $(id -un); re-run as root (sudo ./dl.sh $target)"
  }
  mkdir -p "$MODELS_DIR/.verified/$dest_prefix" 2>/dev/null || true

  want_groups="$groups"
  if [ "$WITH_MTP" = 1 ] && [ -n "$optional_groups" ]; then
    want_groups="$groups,$optional_groups"
  fi

  # Pass 1: what is actually missing, and what it weighs.
  planned=0
  planned_bytes=0
  while IFS=$'\t' read -r repo rev path size sha group; do
    [ -n "$repo" ] || continue
    [ -z "$ONLY" ] || [[ "$path" == *"$ONLY"* ]] || continue
    marker="$MODELS_DIR/.verified/$dest_prefix/$path.sha256"
    if [ "$DO_FORCE" != 1 ] &&
      already_placed "$MODELS_DIR/$dest_prefix/$path" "$size" "$sha" "$marker"; then
      printf '  cached  %13s  %s\n' "$size" "$path"
      continue
    fi
    printf '  fetch   %13s  %s@%s %s\n' "$size" "$repo" "${rev:0:12}" "$path"
    planned=$((planned + 1))
    planned_bytes=$((planned_bytes + size))
  done < <(lock_rows "$lock_file" "$lock_key" "$want_groups")

  log "$target: $planned file(s), $((planned_bytes / 1024 / 1024 / 1024)) GiB to fetch"
  if [ "$DRY_RUN" = 1 ]; then continue; fi

  if [ "$planned" -gt 0 ]; then
    avail=$(df -B1 --output=avail "$MODELS_DIR" | tail -n 1 | tr -d ' ')
    [ "$avail" -gt "$planned_bytes" ] ||
      die "$MODELS_DIR holds $((avail / 1024 / 1024 / 1024)) GiB free, $target needs $((planned_bytes / 1024 / 1024 / 1024)) GiB"
    [ ${#HF[@]} -gt 0 ] || read -r -a HF < <(hf_cmd)
  fi

  # Pass 2: fetch, then hold every byte against the lock before it is marked good.
  while IFS=$'\t' read -r repo rev path size sha group; do
    [ -n "$repo" ] || continue
    [ -z "$ONLY" ] || [[ "$path" == *"$ONLY"* ]] || continue
    file="$MODELS_DIR/$dest_prefix/$path"
    marker="$MODELS_DIR/.verified/$dest_prefix/$path.sha256"
    if [ "$DO_FORCE" != 1 ] && already_placed "$file" "$size" "$sha" "$marker"; then continue; fi
    mkdir -p "$(dirname "$file")" "$(dirname "$marker")"
    log "hf download $repo $path"
    "${HF[@]}" download "$repo" "$path" --revision "$rev" --local-dir "$MODELS_DIR/$dest_prefix"
    [ -f "$file" ] || die "$repo/$path did not land at $file"
    got="$(sha_of "$file")"
    if [ "$got" != "$sha" ] || [ "$(stat -c %s "$file")" != "$size" ]; then
      rm -f "$file" "$marker"
      die "$path is $got, the lock wants $sha - deleted, fix the pin or re-run"
    fi
    printf '%s\n' "$sha" >"$marker"
  done < <(lock_rows "$lock_file" "$lock_key" "$want_groups")

  # Root-placed weights would otherwise stay root-owned in a tree the engine user writes to.
  if [ "$(id -u)" = 0 ] && [ -d "$MODELS_DIR/$dest_prefix" ]; then
    chown -R gufo:gufo "$MODELS_DIR/$dest_prefix" 2>/dev/null || true
  fi

  log "$target placed under $MODELS_DIR/$dest_prefix"
  log "start it with: systemctl start gufo-$target.service"
done
