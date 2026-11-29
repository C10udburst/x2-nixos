#!/usr/bin/env bash
#
# push_local.sh — publish what THIS machine built to the project's GHCR binary cache.
#
# The evo-x2 has the NPU/ROCm/torch closure and 128 GB of RAM; a GitHub runner does not. So
# build here, push here, and let CI only ever rebuild the delta it cannot substitute.
#
# What it does: resolve the flake outputs, build what is missing, diff the closure against
# the cache index already on GHCR, sign the new paths with the same key CI uses, and upload
# their NARs. Paths that came from cache.nixos.org / cachix are skipped: they already carry
# that cache's signature.
#
#   sudo -E ./push_local.sh               # build + push everything (default refs)
#   ./push_local.sh --dry-run             # list what would be uploaded, upload nothing
#   ./push_local.sh --no-build            # push only what is already in the store
#   ./push_local.sh --ref .#packages.x86_64-linux.libosmos
#
# Secrets, first match wins (never committed; --key/--token override everything):
#   signing key  $X2_CACHE_KEY_FILE, ~/.config/x2-nixos/signing.key, ./signing.key
#                or the inline value in $NIX_SIGNING_KEY  (same secret as NIX_SIGNING_KEY)
#   GHCR token   $GH_TOKEN / $GITHUB_TOKEN, ~/.config/x2-nixos/gh-token, or `gh auth token`
#                (classic PAT: write:packages · fine-grained: Actions/GHCR packages write)
#
# `nix store sign` talks to nix-daemon, so run as root unless your user is in trusted-users
# (modules/nix.nix puts @wheel there).
set -euo pipefail

# ── Tooling ───────────────────────────────────────────────────────────
# jq, xz, python3 and curl are not all on this host's PATH; re-exec once inside a shell
# that has them instead of asking the user to install anything.
if [[ -z "${X2_PUSH_REEXECED:-}" ]]; then
  export X2_PUSH_REEXECED=1
  exec nix shell nixpkgs#jq nixpkgs#xz nixpkgs#python3 nixpkgs#curl nixpkgs#git \
    --command bash "${BASH_SOURCE[0]}" "$@"
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DEFAULT_REFS=(
  ".#nixosConfigurations.evo-x2.config.system.build.toplevel"
  ".#packages.x86_64-linux.switcher"
  ".#packages.x86_64-linux.openflowlm"
  ".#packages.x86_64-linux.libosmos"
)

REFS=()
DRY_RUN=0
DO_BUILD=1
KEEP_WORKDIR=0
KEY_FILE="${X2_CACHE_KEY_FILE:-}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

usage() {
  sed -n '3,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref) REFS+=("$2"); shift 2 ;;
    --key) KEY_FILE="$2"; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-build) DO_BUILD=0; shift ;;
    --keep-workdir) KEEP_WORKDIR=1; shift ;;
    -h | --help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 2 ;;
  esac
done
[[ ${#REFS[@]} -gt 0 ]] || REFS=("${DEFAULT_REFS[@]}")

# ── Signing key ───────────────────────────────────────────────────────
if [[ -z "$KEY_FILE" ]]; then
  for candidate in "$HOME/.config/x2-nixos/signing.key" "./signing.key" "$SCRIPT_DIR/signing.key"; do
    [[ -r "$candidate" ]] && { KEY_FILE="$candidate"; break; }
  done
fi

# NARs in $NIXCACHE_WORK_DIR: /tmp is tmpfs here, so keep the dump on the data pool.
export NIXCACHE_WORK_DIR="${X2_CACHE_WORKDIR:-/var/tmp/x2-nixos-cache}"
rm -rf "$NIXCACHE_WORK_DIR" && mkdir -p "$NIXCACHE_WORK_DIR"
WORK_DIR="$NIXCACHE_WORK_DIR"
if [[ $KEEP_WORKDIR -eq 0 ]]; then
  trap 'rm -rf "$WORK_DIR"' EXIT
fi

if [[ -z "$KEY_FILE" && -n "${NIX_SIGNING_KEY:-}" ]]; then
  KEY_FILE="$WORK_DIR/signing.key"
  printf '%s\n' "$NIX_SIGNING_KEY" >"$KEY_FILE"
  chmod 600 "$KEY_FILE"
fi
if [[ -z "$KEY_FILE" ]]; then
  echo "No signing key found. Pass --key FILE or set X2_CACHE_KEY_FILE / NIX_SIGNING_KEY." >&2
  echo "Generate one once with:" >&2
  echo "  nix-store --generate-binary-cache-key x2-nixos-1 signing.key signing.key.pub" >&2
  exit 1
fi

# The library reads the public half from "<key>.pub"; stage both next to each other so the
# original file is never written to, and so an unsigned cache never happens by accident.
export NIXCACHE_SIGNING_KEY_FILE="$WORK_DIR/signing.key"
cp "$KEY_FILE" "$NIXCACHE_SIGNING_KEY_FILE"
chmod 600 "$NIXCACHE_SIGNING_KEY_FILE"
PUB_KEY=$(nix key convert-secret-to-public <"$NIXCACHE_SIGNING_KEY_FILE")
printf '%s\n' "$PUB_KEY" >"$NIXCACHE_SIGNING_KEY_FILE.pub"
KEY_NAME="${PUB_KEY%%:*}"
echo ">>> Signing key: $PUB_KEY"

# ── Registry coordinates ──────────────────────────────────────────────
cd "$SCRIPT_DIR"
REMOTE_URL=$(git remote get-url origin 2>/dev/null || true)
OWNER_REPO=$(sed -E -e 's#^[^@]*@([^:]+):##' -e 's#^https?://[^/]+/##' -e 's#\.git$##' <<<"$REMOTE_URL")
[[ -n "$OWNER_REPO" ]] || OWNER_REPO="C10udburst/x2-nixos"
NIXCACHE_REPO_LOWER=$(tr '[:upper:]' '[:lower:]' <<<"$OWNER_REPO")
export NIXCACHE_REPO="$NIXCACHE_REPO_LOWER"
export NIXCACHE_REGISTRY="ghcr.io"
export NIXCACHE_IMAGE="ghcr.io/${NIXCACHE_REPO}/nix-cache"

if [[ -z "$TOKEN" && -r "$HOME/.config/x2-nixos/gh-token" ]]; then
  TOKEN=$(tr -d '[:space:]' <"$HOME/.config/x2-nixos/gh-token")
fi
if [[ -z "$TOKEN" ]] && command -v gh >/dev/null 2>&1; then
  TOKEN=$(gh auth token 2>/dev/null || true)
fi
if [[ -z "$TOKEN" ]]; then
  echo "No GitHub token: pass --token, set GH_TOKEN, or write a write:packages PAT to" >&2
  echo "  ~/.config/x2-nixos/gh-token   (chmod 600)" >&2
  exit 1
fi
export GH_TOKEN="$TOKEN"
export GITHUB_TOKEN="$TOKEN"

# ── The cache builder, from the locked flake input ────────────────────
NIXCACHE_SRC=$(nix eval --raw --impure --expr '(builtins.getFlake (toString ./.)).inputs.nixcache-oci.outPath')
# shellcheck source=/dev/null
source "${NIXCACHE_SRC}/lib/cache-builder.sh"

echo ">>> Cache image: $NIXCACHE_IMAGE"

# ── 1. Output paths (build what is missing) ───────────────────────────
OUTPUTS=()
for ref in "${REFS[@]}"; do
  if [[ $DO_BUILD -eq 1 ]]; then
    info "Building $ref"
    # Assign first: a failing process substitution would slip past `set -e`.
    built=$(nix build --no-link --print-out-paths "$ref")
    while IFS= read -r out; do
      [[ -n "$out" ]] && OUTPUTS+=("$out")
    done <<<"$built"
  else
    out=$(nix eval --raw "${ref%.outPath}.outPath")
    if ! nix path-info "$out" >/dev/null 2>&1; then
      echo "!!! $ref is not in the local store ($out). Drop --no-build or build it first." >&2
      exit 1
    fi
    info "Using already-valid $out"
    OUTPUTS+=("$out")
  fi
done
printf '    %s\n' "${OUTPUTS[@]}"

# ── 2. Closure minus what the cache already has, or another cache signed ──
oci_get_token
INDEX_HASHES="$WORK_DIR/index-hashes.txt"
: >"$INDEX_HASHES"
existing_manifest=$(oci_get_manifest "cache-index" || true)
if [[ -n "$existing_manifest" ]]; then
  index_digest=$(echo "$existing_manifest" | jq -r '.layers[0].digest // empty')
  if [[ -n "$index_digest" ]]; then
    oci_get_blob "$index_digest" | jq -r '.entries | keys[]?' >"$INDEX_HASHES" || true
  fi
fi
info "GHCR index already holds $(wc -l <"$INDEX_HASHES") store paths"

PATH_INFO="$WORK_DIR/path-info.json"
nix path-info --json --recursive "${OUTPUTS[@]}" >"$PATH_INFO"

# The path info comes in through a file: the heredoc below owns python's stdin (`-`), so a
# pipe into it would be silently discarded.
CANDIDATES_FILE="$WORK_DIR/candidates.txt"
KEY_NAME="$KEY_NAME" INDEX_HASHES="$INDEX_HASHES" PATH_INFO="$PATH_INFO" python3 - >"$CANDIDATES_FILE" <<'PY'
import json, os

own = os.environ["KEY_NAME"]
with open(os.environ["INDEX_HASHES"]) as f:
    indexed = {l.strip() for l in f if l.strip()}

with open(os.environ["PATH_INFO"]) as f:
    info = json.load(f)
if isinstance(info, dict):
    info = [{"path": k, **v} for k, v in info.items()]

for entry in info:
    path = entry["path"]
    h = os.path.basename(path)[:32]
    if h in indexed:
        continue
    sigs = entry.get("signatures") or []
    # No signature: built here. Our own signature: signed here earlier, maybe never uploaded.
    # Any other name: it came from an upstream cache, which already serves it.
    if sigs and any(not s.startswith(own + ":") for s in sigs):
        continue
    print(path)
PY

mapfile -t CANDIDATES <"$CANDIDATES_FILE"
echo ">>> Locally built and not yet cached: ${#CANDIDATES[@]} store paths"
if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
  echo ">>> Nothing to push — the cache already covers this closure."
  exit 0
fi
# No `| head` here: SIGPIPE into printf would trip `set -o pipefail` on any big closure.
printf '      %s\n' "${CANDIDATES[@]:0:30}"
if [[ ${#CANDIDATES[@]} -gt 30 ]]; then
  echo "      … and $(( ${#CANDIDATES[@]} - 30 )) more"
fi
if [[ $DRY_RUN -eq 1 ]]; then
  printf '%s\0' "${CANDIDATES[@]}" | du -cs --files0-from=- 2>/dev/null | tail -1 |
    awk '{print ">>> dry run: about " $1/1024/1024 " GB of store data would be NARred and pushed"}' || true
  exit 0
fi

# ── 3. Sign, NAR, upload (all from cache-builder.sh) ──────────────────
export_paths_directly "${CANDIDATES[@]}"
upload_to_oci "${OUTPUTS[@]}"

echo ">>> Done. $NIXCACHE_IMAGE now covers ${#CANDIDATES[@]} additional path(s)."
echo ">>> modules/nix.nix must carry this public key for the host to substitute:"
echo "    $PUB_KEY"
