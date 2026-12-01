#!/usr/bin/env bash
#
# nix-cache.sh — runner-side glue for the project's GHCR binary cache (nixcache-oci).
#
# Why this exists: `cache-builder.sh` starts its own proxy and appends it to nix.conf, but a
# long-lived nix-daemon reads nix.conf once at startup, so the append is invisible to the
# builds that follow — the runner then recompiles ROCm/LLVM from source for six hours. Every
# subcommand below ends with the daemon restart that makes the cache actually visible, and
# `preseed` sidesteps the question entirely by pulling the cached NARs into the store first.
#
#   proxy      start nixcache-proxy, wait for it, prove its signing key matches the secret
#   configure  write substituters + keys to /etc/nix/nix.conf, restart nix-daemon, print all
#   preseed    nix copy every store path the cache index lists (skips already-valid ones)
#   status     show what the daemon believes right now
#   stop       kill the proxy started by `proxy`
#
# Needs in the environment: NIXCACHE_REPO (lowercase owner/repo), NIXCACHE_SRC (the
# nixcache-oci source tree), GH_TOKEN or GITHUB_TOKEN, optionally a key at
# NIXCACHE_SIGNING_KEY_FILE (or $RUNNER_TEMP/signing-key).
#
# Actions does not export secrets into a `run` step by itself, so the workflow has to map
# the token in a job-level `env:` block (GITHUB_TOKEN: secrets.GITHUB_TOKEN). An
# unauthenticated proxy otherwise starts fine and then silently serves nothing.
set -euo pipefail

PORT="${NIXCACHE_PROXY_PORT:-37515}"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
PID_FILE="$RUNNER_TEMP/nixcache-proxy.pid"
PROXY_LOG="$RUNNER_TEMP/nixcache-proxy.log"
NIX_BIN="$(command -v nix)"

: "${NIXCACHE_REPO:?set NIXCACHE_REPO to the lowercase owner/repo}"
: "${NIXCACHE_SRC:?set NIXCACHE_SRC to the nixcache-oci source path}"
PROXY_SCRIPT="$NIXCACHE_SRC/proxy/main.py"
PROXY_URL="http://127.0.0.1:$PORT"

# The caches modules/nix.nix gives the host, kept in one place. The runner is not a NixOS
# host, so nothing but this file feeds them to nix here.
SUBSTITUTERS=(
  https://comfyui.cachix.org
  https://nix-community.cachix.org
  https://cache.nixos-cuda.org
  https://numtide.cachix.org
  https://nix-amd-ai.cachix.org
)
PUBLIC_KEYS=(
  "comfyui.cachix.org-1:33mf9VzoIjzVbp0zwj+fT51HG0y31ZTK3nzYZAX0rec="
  "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
  "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
  "numtide.cachix.org-1:psk1bDfU1UhVfiVNyPCxyhR+FtmpNkamWT0DwIK+jic="
  "nix-amd-ai.cachix.org-1:F4OU4vw/lV2oiG6SBHZ+nqjl4EFJuqI4X9A7pvaBmhQ="
)

log() { echo ">>> $*"; }
die() { echo "::error::$*" >&2; exit 1; }

# Fail here rather than 401 once per blob: an unset token looks identical to an empty cache.
require_token() {
  [[ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ]] && return 0
  die "no GHCR token in the environment:" \
      "map GITHUB_TOKEN: \${{ secrets.GITHUB_TOKEN }} into the job's env block" \
      "(Actions does not export secrets into a run step by itself)"
}

signing_key_file() {
  if [[ -n "${NIXCACHE_SIGNING_KEY_FILE:-}" && -r "$NIXCACHE_SIGNING_KEY_FILE" ]]; then
    echo "$NIXCACHE_SIGNING_KEY_FILE"
  elif [[ -r "$RUNNER_TEMP/signing-key" ]]; then
    echo "$RUNNER_TEMP/signing-key"
  fi
}

proxy_up() { curl -fs --max-time 3 "$PROXY_URL/nix-cache-info" >/dev/null 2>&1; }

cmd_proxy() {
  require_token
  [[ -f "$PROXY_SCRIPT" ]] || die "proxy not found at $PROXY_SCRIPT"

  # NIXCACHE_UPSTREAM="" so the proxy never blocks on an upstream lookup: nix queries
  # cache.nixos.org and the cachix caches itself, in parallel.
  NIXCACHE_REPO="$NIXCACHE_REPO" NIXCACHE_PORT="$PORT" NIXCACHE_LISTEN=127.0.0.1 \
  NIXCACHE_UPSTREAM="" GITHUB_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}" \
    nohup python3 "$PROXY_SCRIPT" >"$PROXY_LOG" 2>&1 &
  echo $! >"$PID_FILE"

  for _ in $(seq 1 20); do
    proxy_up && break
    sleep 1
  done
  proxy_up || { cat "$PROXY_LOG" || true; die "cache proxy did not come up on :$PORT"; }

  local key_file want have
  key_file=$(signing_key_file)
  want=$(curl -fs --max-time 10 "$PROXY_URL/public-key" || true)
  log "proxy serving $NIXCACHE_REPO, cache key: ${want:-<unsigned>}"
  if [[ -n "$key_file" ]]; then
    have=$(nix key convert-secret-to-public <"$key_file")
    [[ "$want" == "$have" ]] || die "cache is signed with '$want' but NIX_SIGNING_KEY is '$have' — nothing would substitute"
    log "signing key matches NIX_SIGNING_KEY"
  fi
  echo "CACHE_PUBKEY=${want:-}" >>"${GITHUB_ENV:-/dev/null}"
}

cmd_configure() {
  local subs=("${SUBSTITUTERS[@]}") keys=("${PUBLIC_KEYS[@]}")
  if proxy_up; then
    # trusted-substituters lets an untrusted client pass --option substituters=... and have
    # the daemon honour it; without it the daemon drops the setting in silence.
    subs=("http://127.0.0.1:$PORT" "${subs[@]}")
    printf 'extra-trusted-substituters = http://127.0.0.1:%s\n' "$PORT" | sudo tee -a /etc/nix/nix.conf >/dev/null
    local key_file
    key_file=$(signing_key_file)
    [[ -z "$key_file" ]] || keys=("$(nix key convert-secret-to-public <"$key_file")" "${keys[@]}")
  else
    echo "::warning::cache proxy is not up — the runner will rebuild whatever the host pushed"
  fi

  printf 'extra-substituters = %s\n' "${subs[*]}" | sudo tee -a /etc/nix/nix.conf >/dev/null
  printf 'extra-trusted-public-keys = %s\n' "${keys[*]}" | sudo tee -a /etc/nix/nix.conf >/dev/null

  # The whole point: nix-daemon caches its config from startup.
  sudo systemctl restart nix-daemon.service || sudo systemctl restart nix-daemon.socket || true
  sleep 1

  log "effective nix.conf:"
  sudo grep -E 'substitut|public-keys|require-sigs|max-jobs|cores' /etc/nix/nix.conf || true
  log "as nix sees it:"
  nix show-config 2>/dev/null | grep -E '^(substituters|extra-substituters|trusted-public-keys|require-sigs) ' || true
}

cmd_status() { nix show-config 2>/dev/null | grep -E '^(substituters|extra-substituters|trusted-public-keys) ' || true; }

cmd_preseed() {
  require_token
  proxy_up || die "run 'proxy' before 'preseed'"

  # The index is the host's own closure: everything the runner would otherwise rebuild.
  source "$NIXCACHE_SRC/lib/cache-builder.sh"
  local manifest digest
  oci_get_token
  manifest=$(oci_get_manifest "cache-index")
  if [[ -z "$manifest" ]]; then
    echo "::notice::no cache-index on GHCR yet — nothing to preseed"
    return 0
  fi
  digest=$(echo "$manifest" | jq -r '.layers[0].digest // empty')
  [[ -n "$digest" ]] || die "cache-index has no layer"

  local list="$RUNNER_TEMP/cache-paths.txt"
  oci_get_blob "$digest" | jq -r '.entries[].narinfo' |
    grep -oE '^StorePath: /nix/store/[a-z0-9]{32}-[^ ]+' | cut -d' ' -f2 | sort -u >"$list"

  local total present=0
  total=$(wc -l <"$list")
  while IFS= read -r p; do [[ -e "$p" ]] && present=$((present + 1)); done <"$list"
  log "cache index lists $total store paths, $present already valid on this runner"
  [[ $total -gt $present ]] || { log "nothing to preseed"; return 0; }

  # --no-check-sigs is belt-and-braces for a forgotten secret; --substitute-on-destination
  # lets refs that live on cache.nixos.org come from there instead of failing the copy.
  local started=$SECONDS
  if sudo "$NIX_BIN" copy --no-check-sigs --substitute-on-destination --from "$PROXY_URL" --stdin <"$list"; then
    local now
    now=$(while IFS= read -r p; do [[ -e "$p" ]] && echo x; done <"$list" | wc -l)
    log "preseed done in $((SECONDS - started))s: $now/$total paths now valid"
  else
    echo "::warning::preseed incomplete — the build will fall back to compiling the rest"
  fi
}

cmd_stop() {
  if [[ -f "$PID_FILE" ]]; then
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    rm -f "$PID_FILE"
    log "proxy stopped"
  fi
}

case "${1:-}" in
  proxy) cmd_proxy ;;
  configure) cmd_configure ;;
  preseed) cmd_preseed ;;
  status) cmd_status ;;
  stop) cmd_stop ;;
  *) die "usage: nix-cache.sh {proxy|configure|preseed|status|stop}" ;;
esac
