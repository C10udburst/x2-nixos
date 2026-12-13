# Plan: From "One Workload Per Domain" to Memory-Reservation Scheduling

Migrate the EVO-X2 workload orchestration from **Rule 1** (exactly one memory-intensive
workload resident per domain, enforced by systemd `Conflicts=` and `stop-other-workloads`)
to a **memory-reservation model**: every workload declares how much unified memory it will
occupy (weights + KV cache at max context + engine overhead), and a Rust allocator inside the
switcher decides what to unload when a new request does not fit.

---

## 1. Current State (what we are replacing)

| Piece | Today's role |
|---|---|
| `modules/workload-manager.nix` | Eval-time `gpuExclusiveUnits` / `npuExclusiveUnits`, the `stop-other-workloads` script, flock files, `active_<device>` state files, sudo rules |
| `modules/models.nix` | Registry schema; wires intra-domain `Conflicts=` into every model unit |
| `modules/switcher/src/workload.rs` | `Workload::ensure()`: lock domain → `stop_other_workloads()` → `systemctl start` → poll health → write state file |
| `modules/on-demand/mkWakeScript.nix` | immich / comfyui socket activation: flock → stop script → start → netcat relay |
| `modules/dash/dash.py` | `/api/switch`: manual domain switch, same protocol |
| `modules/dash/reservations.py` | SQLite-backed time-boxed leases / waitlist for exclusive access |

Problems this fixes:

- A 300 GB model load unloads a 2 GB model even when both would fit side by side.
- The unit of exclusion is "the domain", not "the memory". On a 128 GB unified pool that is
  massive over-eviction.
- Three orchestrators (switcher, wake scripts, dash) each reimplement the eviction dance.

---

## 2. Target Design

### 2.1 Memory footprint in the contract

New field on `services.models.<id>` (and mirrored for on-demand units):

```nix
memory = {
  # Bytes the process is expected to hold resident once loaded, at max context.
  totalBytes = <int>;          # required, or derivable
  # Optional breakdown, for the dashboard and for calibration:
  weightsBytes = <int>;
  kvCacheBytes = <int>;        # context * sessions * per-token cost
  overheadBytes = <int>;       # engine runtime, CUDA/HIP graphs, scratch
};
```

Estimates are produced **by the factories at eval time**, not typed by hand:

- `mkGufo` / `mkLlamaCpp`: weights = `pathInfo` size of the GGUF shard(s) + mmproj + MTP/draft
  sidecars; KV = `context * sessions * kvBytesPerToken(engine, arch)` from a small per-arch
  table (llama.cpp-style hybrid caches like DeltaNet get their measured per-session figure,
  e.g. ~2.7 GiB @ 256K for qwen4); overhead = per-engine constant.
- `mkKyojin` / `mkLibosmos`: weights from file size; note `osmos-serve`'s SSD-streaming packs
  count only the *resident* expert window, not the full pack.
- `mkOpenFlow` / NPU runners: NPU buffer allocations per runner (they already know their
  buffer sizes in `runners/*.py`); export a constant each runner reports.
- `immich-ml` and `comfyui` modules: declare a static estimate each (their module adds a
  `services.<x>.memory` option; defaults tuned once from measured `cgroup memory.current`).

Anything whose estimate is missing gets a conservative default (`memory.fallbackBytes`,
default 32 GiB) and logs a warning on the dashboard — unknowns are treated as expensive,
never free.

### 2.2 The budget

```nix
services.workload-manager = {
  memoryBudgetBytes = <int>;        # pool we schedule against, default = 118 GiB
                                    # (128 physical - firmware/hugepage reserve)
  breathingRoomBytes = lib.mkOption {
    type = lib.types.int;
    default = 4 * 1024 * 1024 * 1024;   # 4 GiB, the user-facing knob
    description = "Memory never scheduled: OS, desktop, failsafes, estimate error.";
  };
  # Optional per-domain split; default: one shared ledger.
  domainBudgets = { gpu = null; npu = null; };  # null => shared
};
```

Invariant the allocator enforces at every decision point:

```
sum(resident footprint) + incoming footprint <= memoryBudgetBytes - breathingRoomBytes
```

Eviction happens per *ledger*: with shared budgets the allocator evicts across domains only
when a domain has no evictable candidates and the global budget is the binding constraint
(the XDNA/NPU buffers also come out of the same physical pool, so a shared ledger is the
physically honest default; `domainBudgets` remains available for isolation experiments).

### 2.3 The allocator (new `modules/switcher/src/alloc.rs`)

Pure std, no deps — same discipline as the rest of the router. State:

```
Resident { id, service, devices, footprint, since: Instant, pinned: bool }
```

Decision function for a request naming model `X`:

1. **Fast path**: `X` resident → forward (unchanged, still zero syscalls).
2. **Fits**: `used + X.footprint <= budget` → start `X`, no eviction.
3. **Doesn't fit**: choose victims from *evictable* residents (not pinned, no in-flight
   request, idle ≥ `evictionIdleSec`, not protected by a reservation lease). Order:
   a. smallest footprint first that makes it fit (minimize reload churn), tie-break
      longest-idle-first;
   b. if no single victim suffices, accumulate victims in that order until it fits;
   c. if still not enough (everything pinned/active), answer **503 `memory_pressure`**
      with the list of what is holding memory. Never OOM by optimism.
4. Eviction is **synchronous**: stop all victims in one `systemctl stop` transaction,
   wait for them to be really gone (same lesson as today's `stop-other-workloads` —
   `Type=simple` starts race `hipMalloc` otherwise), then start `X`.

Protection / pinning:

- **In-flight pin**: the switcher knows which entry a live connection is talking to; a
  resident with an open client stream is never a victim.
- **Lease pin**: `reservations.py` leases (and any manual hold) register the target as
  pinned for the lease duration — see 2.4.
- **Boot default**: `services.defaultModel` may pre-load at boot (unchanged), treated as
  an ordinary resident (evictable), so a first request can still displace it.

### 2.4 One allocator API, every caller (new `modules/switcher/src/bin/alloc-cli` + unix socket)

The switcher grows a small **admin listener** on
`/run/model-lock/alloc.sock` (0666, like today's lock dir):

```
ensure <id> [--force]     # allocate footprint (evicting as needed), start, wait healthy;
                          # exit 0 + JSON summary, or 503-style error for "cannot fit"
release <id>              # mark not-resident / unpin after a unit stopped
pin <id> <ttl-sec>        # hold against eviction (reservation leases)
unpin <id>
status                    # JSON: budget, used, residents, pins — replaces the
                          # hand-rolled active_<device> reads in dash.py
```

Every current entry point becomes a thin client of this:

- **Switcher request path** (`workload.rs`): `ensure()` calls the allocator logic
  in-process (no socket hop for the hot path).
- **Wake scripts** (`mkWakeScript.nix`, immich/comfyui): replace
  `${stopScript} ${device} ${serviceName}` with
  `alloc-cli ensure <workload-id>` (a tiny wrapper binary, sudo'd via the same
  `security.sudo.extraRules` pattern). The netcat relay and health-wait stay, or move into
  the switcher later (phase 4).
- **dash.py `/api/switch`**: calls `alloc-cli ensure <id>` instead of the stop script.
- **reservations.py**: when a lease is promoted to active → `alloc-cli pin <id>`; on
  release/expiry → `unpin`. The lease semantics (time-box, waitlist, per-client queues)
  are unchanged — they now pin instead of assuming exclusivity.

The flock protocol and `active_<device>` files **stay** during and after migration: the
allocator serializes decisions per ledger under the same locks the wake scripts hold, so a
wake script and a chat request can never interleave a half-made decision. `active_<device>`
degrades to a dashboard nicety (multiple residents possible → it becomes a JSON list file,
`active_<ledger>`, read only by dash).

### 2.5 The estimate as a systemd limit (second layer of defense)

The allocator decides *admission*; the estimate is **also enforced by the kernel**, so a bug
in the allocator (or a workload started by hand, bypassing it) cannot turn into a machine-wide
OOM. Each workload unit gets, derived at eval time from the same `memory.totalBytes`:

```nix
systemd.services.<unit> = {
  MemoryHigh = "${floor * safetyFactor}";   # soft: throttle+reclaim pressure at the estimate
  MemoryMax  = "${ceil  * safetyFactor}";   # hard: cgroup OOM kill, never earlier
};
```

- `safetyFactor` default ~1.25, configurable via
  `services.workload-manager.limitSafetyFactor`; the gap between `MemoryHigh` and `MemoryMax`
  is deliberate: `MemoryHigh` applies reclaim pressure (which for a GGUF engine mostly means
dropping page cache, not killing it), `MemoryMax` is the fuse.
- The budget arithmetic gets one adjustment because of this: the allocator schedules against
  `totalBytes`, but the *sum of MemoryMax* across residents can exceed the budget only in the
  transient where both an old and a new workload are up during eviction — which the synchronous
  stop in 2.3 already prevents. No change needed, just noted.
- **OOM-kill is a signal, not an accident**: a unit killed by `MemoryMax` is logged, its
  footprint is re-recorded at the killed level × safety factor for the rest of the session
  (in-process), and the phase-4 calibration loop persists it.
- Caveat to verify in phase 1: on this APU, HIP/XRT device allocations must actually be
  cgroup-accounted (they are system RAM on a unified-memory APU, so they should be) —
  confirmed per engine by loading a model and watching `memory.peak` vs `memory.max` effect.
  NPU entries get their fuse from the runners' declared buffer sizes; if XRT allocations turn
  out not to be cgroup-accounted, NPU units keep `MemoryHigh` only.

### 2.6 What gets deleted

- `Conflicts=` wiring in `modules/models.nix` and `workload-manager.nix`.
- `stop-other-workloads` as an eviction mechanism (its synchronous-stop + reset-failed
  logic moves into the allocator; the script itself is deleted once all callers migrated).
- Rule 1 prose in AGENTS.md (replaced by the budget invariant).

---

## 3. Phases

### Phase 1 — Footprints in the contract (no behavior change)
1. Add `memory` option to the `services.models` schema in `modules/models.nix` (+ validation:
   `totalBytes > 0`, breakdown sums checked with tolerance).
2. Populate it in every factory: `mkGufo`, `mkLlamaCpp`, `mkKyojin`, `mkLibosmos`,
   `mkOpenFlow`/`mkNpuModel`; add `memory` options to `modules/immich/default.nix` and
   `modules/comfyui/default.nix`.
3. Emit a `memory` column in `modules/switcher/registry.nix` wire format (bump the field
   count in `src/registry.rs`; old lines without the column parse as fallback estimate).
4. Wire `MemoryHigh`/`MemoryMax` from the estimate onto every workload unit (2.5).
5. Dashboard `/api/status` shows each model's declared footprint.

Verification: `nix eval` of every entry's `memory`; compare against one measured
`memory.peak` per engine on the real box; adjust per-engine overhead constants and
confirm cgroup accounting actually covers HIP/XRT allocations before trusting `MemoryMax`.

### Phase 2 — Allocator in the switcher
6. Implement `alloc.rs` (ledger, fits-check, victim selection, pin registry) with full unit
   tests: fits / single-victim / multi-victim / all-pinned→503 / eviction ordering.
7. Config: `breathingRoomBytes` (4 GiB default), `memoryBudgetBytes`,
   `limitSafetyFactor`, per-domain override; wire through `config.rs` + `service.nix`.
8. Admin socket + `alloc-cli` binary; `status` output.

### Phase 3 — Migrate callers, flip the switch
9. `mkWakeScript.nix`: wake scripts call `alloc-cli ensure` (immich-ml, comfyui get stable
   registry ids like `immich-machine-learning`, `comfyui` so the allocator knows their
   footprints too — on-demand units are injected into the ledger at eval time).
10. `dash.py` `/api/switch` → `alloc-cli ensure`.
11. `reservations.py` lease promote/release → `alloc-cli pin/unpin`.
12. Remove `Conflicts=` and switch `defaultModel` boot load to go through the allocator;
    the budget path is the only path — there is no legacy mode to fall back to at runtime
    (rollback is a rollback of the whole generation, see §5).

### Phase 4 — Cleanup & nice-to-haves
13. Delete `stop-other-workloads`, Rule 1 docs; update AGENTS.md.
14. **Dashboard memory chart** (nice-to-have): a stacked bar / Lightweight-Charts area showing
    `budget` vs `sum(resident footprints)` vs `breathingRoom`, one segment per resident model
    colored by domain, hatched segments for pinned/leased workloads, and the reservation
    waitlist drawn as pending segments at the top of the bar. Fed by `alloc-cli status` JSON
    (budget, used, per-resident footprint, pins, queue) exposed through
    `GET /api/memory` on the dash — the chart polls it like `/api/status` today.
15. Optional: fold the wake-script netcat relay into the switcher (unix-socket front for
    :3003/:8188) so *all* request routing is one process.
16. Optional: calibration loop — after each successful load, compare declared footprint with
    cgroup `memory.peak`; dashboard surfaces models that consistently under/over-report.

---

## 4. Edge cases & failsafes

- **Estimate too low** (the real risk): the workload hits its own `MemoryMax` and is
  cgroup-OOM-killed *before* it can drag the machine down — the unit goes `failed`, today's
  "failed immediately after starting" detection answers 502, the allocator retries once with
  the overshoot remembered in-process, and (phase 4) the estimate is flagged. This is exactly
  why 2.5 exists: the kernel enforces the estimate even when the allocator's admission check
  was wrong.
- **Everything pinned and still doesn't fit**: 503 `memory_pressure` with a JSON body
  listing residents and their footprints; the client (or reservations queue) can wait.
- **Switcher restart**: ledger rebuilt from `systemctl show ActiveState` of all known units +
  registry footprints; pins recovered from a small state file the allocator writes to
  `/run/model-lock/alloc-state` (tmpfs, same lifetime rules as today).
- **Model unloaded by hand** (`systemctl stop`): `ExecStopPost` releases the ledger entry;
  a manual `start` that bypasses the allocator is tolerated — the allocator reconciles on
  next decision (it treats unknown residents as fallback-footprint residents).
- **NPU buffers are not process RSS**: `memory.current` under-reports XRT allocations; NPU
  footprint estimates come from the runners' declared buffer sizes, and NPU entries keep a
  higher default overhead constant (verify cgroup accounting per 2.5 before setting `MemoryMax`
  on NPU units).
- **Hard ceiling exists independently of the allocator**: every unit's `MemoryMax` (2.5) is
  enforced by the kernel, so even a hand-started workload or an allocator bug cannot exceed
  its declared envelope — it dies alone instead of taking the box.

## 5. Rollout / rollback

- Phase 1 is the risky-but-visible step (footprints + `MemoryHigh`/`MemoryMax`): ship it with
  `limitSafetyFactor = 1.5` and the per-engine overhead constants measured on the real box,
  watch for a week of `memory.peak` data before tightening to 1.25.
- Phase 2 deploys inert (allocator present, not yet the eviction path; extra registry column
  is backward compatible).
- Phase 3 has no runtime legacy mode by design: rollback is `nixos-rebuild switch` to the
  previous generation. To keep that cheap, phase 3 lands as one commit touching
  `configuration.nix` + the three callers together.
- Success criteria: (a) two small models co-resident where today one would evict the other;
  (b) big-model request still never OOMs — and if an estimate is wrong, the victim dies alone
  at its `MemoryMax`, not the machine; (c) immich/comfyui/reservation flows unchanged from
  the user's seat.