# GMKtec EVO-X2 Unified Workload Architecture

This document describes the design, strict contracts, and runtime lifecycle for the **GMKtec EVO-X2** (AMD Ryzen AI Max+ 395 128GB Unified Memory APU) running a bare-minimal NixOS configuration.

---

## 1. High-Level Architecture Overview

```dot
digraph EVO_X2 {
  rankdir=TB;

  // Ingress
  client -> nginx [label=":8080 /v1/* & /"];
  client -> immich_socket [label=":3003"];
  client -> comfyui_socket [label=":8188"];

  // Gateway pipeline
  nginx -> fcgiwrap -> switcher;
  switcher -> workload_lock [label="flock"];
  switcher -> active_llm [label="curl :8081"];

  // Immich pipeline (0 MB RAM idle)
  immich_socket -> wake_immich;
  wake_immich -> workload_lock [label="flock"];
  wake_immich -> immich_ml [label="nc :3004"];

  // ComfyUI pipeline (0 MB RAM idle, flake-native)
  comfyui_socket -> wake_comfyui;
  wake_comfyui -> workload_lock [label="flock"];
  wake_comfyui -> comfyui_ml [label="nc :8189"];

  // Mutual systemd conflicts across all workloads (Rule 1)
  active_llm -> immich_ml [label="conflicts", dir=both];
  active_llm -> comfyui_ml [label="conflicts", dir=both];
  immich_ml -> comfyui_ml [label="conflicts", dir=both];
}

```

### Key Principles:

1. **Single Workload In Memory Per Domain (Rule 1)**: The 128 GB unified memory pool is shared between Zen 5 CPU cores, the RDNA 3.5 iGPU, and the XDNA 2 NPU. To eliminate OOM errors and VRAM thrashing, **exactly one** memory-intensive service is active per *domain*: the GPU domain holds one active engine and the NPU domain holds one `npu-*` runner.
2. **Three Core Subsystems Supported**:
* **LLM Subsystem**: Multi-model registry, resident Rust router daemon on port 8080 (`/v1/*`), and fallback CGI switcher.
* **Immich Machine Learning**: Photo ML inference on public port 3003, proxying to loopback port 3004 on demand.
* **ComfyUI**: Generative AI studio on public port 8188, proxying to loopback port 8189 on demand, packaged declaratively via `github:utensils/comfyui-nix`.


3. **0 MB RAM Footprint on Boot**: Standalone workloads like Immich and ComfyUI use systemd socket activation.
4. **Eval-Time Calculated Conflicts & Stop Script**: Exclusive service units are collected at Nix eval time into `gpuExclusiveUnits` and `npuExclusiveUnits`. A dedicated script (`stop-other-workloads`) terminates conflicting workloads before starting the target.
5. **Independent Lock Protocol (Rule 5)**: Synchronization is decoupled via `flock` on `/run/model-lock/gpu.lock` or `/run/model-lock/npu.lock`.
6. **NPU Is A First-Class Domain (`modules/npu/`)**: Powered by OpenFlowLM (`oflm serve`) with an OpenAI-compatible interface.

---

## 2. Global Model Registry & Strict Contract

Every model is a `services.models.<model_id>` entry. Raw declarations live per hardware domain:

* `models/gpu.nix`: RDNA 3.5 iGPU models (`mkGufo`, `mkLlamaCpp`, `mkKyojin`, `mkLibosmos`)
* `models/npu.nix`: XDNA 2 models (`mkOpenFlow`)

### The Contract Schema

Every model entry in `services.models` adheres to:

* `serviceName`: Systemd service unit name.
* `remappedModel`: Identifier expected by the backend engine.
* `url`: HTTP loopback URL.
* `systemdService`: Standard NixOS systemd unit configuration.
* `description`, `type`, `sessions`, `context`, `device`, `capabilities`, `modelDir`.

### Helper Functions

* **`mkGufo`**: Gufo native ROCm service, two modalities behind one `kind` argument.
  `kind = "llm"` (the default) serves a GGUF at `/v1/chat/completions`; `kind = "image"` serves a
  Qwen-Image-2.1 Diffusers **snapshot directory** (`gufo serve image`) at `/v1/images/generations`
  and `/v1/images/edits`, publishes `capabilities = [ "images" ]`, reports `modelDir` so the router
  pre-flights the weights, and takes `aliases` as further `--served-model-name` spellings.
  `qwen-image-2.1-turbo` is the image entry; `./dl.sh qwen-image-2.1-turbo` (repo root) places
  its snapshot at the revision Gufo's `src/models/qwen_image_21/models.lock.json` pins and
  checks every SHA-256.
  `qwen4-35b-a3b` is the `qwen4exp` text entry (256 experts, 8 routed): its MTP head ships
  inside the weights at `blk.40`, so the unit passes `--speculative mtp` with no `--mtp-model`
  sidecar - the built-in head keeps 56% of its drafts at 82 tok/s, the separate Q8_0 file 51%
  at 76. `./dl.sh` keeps that sidecar behind `--with-mtp`.
* **`mkLlamaCpp`**: Standard `llama-server` GGUF service with ROCm acceleration.
* **`mkOpenFlow`**: OpenFlowLM service per model on the XDNA 2 NPU (`chat` or `asr`).
* **`mkKyojin`**: ExLlamaV3/Kyojin inference service running native ROCm on gfx1151.
* **`mkLibosmos`**: libosmos (`osmos-api` + its `osmos-serve` child) for the MoE packs that
  exceed memory: DeepSeek-V4.1-Flash streams its experts from the SSD. Its command line is
  a generated `osmos.json`, so one pack directory backs both the stock and the
  `-uncensored` entry - the abliteration is one `overlay` key over shared weights.

### Weight Placement (`./dl.sh`)

`./dl.sh <model>` (repo root) fills `/srv/models` through the Hugging Face CLI (`hf`,
`huggingface-cli`, or nixpkgs' `huggingface-hub` through `nix run` when neither is on PATH).
It pins nothing of its own: repo, revision, every file, size and SHA-256 come from Gufo's own
`src/models/<arch>/models.lock.json` at the revision `flake.lock` names - resolved with one
`nix eval` of `inputs.gufo.outPath`, no build - so `nix flake update gufo` moves these
downloads with the engine and a file whose bytes disagree with the lock is deleted, not kept.
`--list` shows what it can place, `--dry-run` prints the plan, `--verify` re-hashes what is on
disk, `--force` refetches. Placed files are remembered under `<models dir>/.verified/`, so a
second run hashes nothing, and interrupted transfers resume out of `<dir>/.cache`.

---

## 3. Workload Orchestration & Lock Protocol

* **GPU Domain**: Lock (`/run/model-lock/gpu.lock`), State (`/run/model-lock/active_gpu`), Unit Set (`gpuExclusiveUnits`).
* **NPU Domain**: Lock (`/run/model-lock/npu.lock`), State (`/run/model-lock/active_npu`), Unit Set (`npuExclusiveUnits`).

---

## 4. Main Gateway & Dashboard (`modules/dash/`)

* **Port 8080**: Serves static dashboard, content-hashed assets (`/assets/*`), telemetry API (`/api/status`), and OpenAI model listing (`/v1/models`).
* **Rust Router Daemon (`modules/switcher/`)**: Zero-dependency `std`-only router handling model resolution, request routing, streaming, and connection pooling.
* **Dashboard UI**: Tailwind CSS 4 + daisyUI 5 + Lightweight Charts™ with dual-domain controls and interactive playgrounds.
* **Reservations API (`modules/dash/reservations.py`)**: CGI on `/api/reservations*`, state in SQLite. A client (by IP) may enqueue **any number** of waitlist tasks - including entries queued behind its own active lease - there is no per-client cap. `/api/reservations` answers `client.queue_positions` (every position that client owns) plus `client.queue_position` (earliest, for older clients); `POST cancel` with an `id` drops a single entry, without one it drops them all.

### Request Payload Ceilings (image-heavy message logs)

A chat request carrying images is refused by the **HTTP layer**, not by the context window: a
message log whose base64 passes an engine's body ceiling is answered 413
`payload_too_large` at `duration_ms` near zero. The chain, loosest to tightest:

* **nginx (`modules/dash/default.nix`)**: `client_max_body_size 0` on the vhost and on `/v1/*`
  with `proxy_request_buffering off` - nginx caps nothing.
* **Router (`modules/switcher/`)**: `--max-body`, 512 MiB built in; raise it through
  `services.switcher.extraArgs` if a client sends more than an engine accepts.
* **Gufo**: `--max-request-bytes` (`services.gufo.maxRequestBytes`, default 512 MiB - upstream's
  8 MiB default is the 413 hit here). A second ceiling is compiled in with no flag to move it:
  `ImageReadBudget` reads every image of a request against one shared budget of *decoded* bytes,
  20 MiB upstream, which then answers 400 `request image byte budget exceeded`. Gufo's own
  `kMaxEncodedImageBytes` also refuses any *single* image past 20 MiB encoded. 20 MiB is roughly
  fifteen screenshots, so `configuration.nix` patches the budget to 1 GiB - above anything a
  512 MiB body can carry (~384 MiB of base64-decoded image bytes), which leaves
  `--max-request-bytes` as the single ceiling that decides a request. The module default null
  skips the patch and keeps the prebuilt binary. The patch is a `postPatch` on the unpacked
  tree, so all its build inputs (ROCm, HIP clang, curl, the Rust toolchain) are untouched and
  only Gufo itself compiles. The header moved to `src/formats/image/image.hpp` with the tree
  split and used to sit in `src/core/image.hpp`; the `postPatch` tries both and fails the build
  when neither carries the constant, so a rename cannot silently restore the 20 MiB limit.
* **Kyojin**: aiohttp's `client_max_size`, which every flavour's `serve.py` hardcodes to 64 MiB.
  `services.kyojin.maxBodyBytes` (default 512 MiB) patches only the thin `kyojinServe` wrapper,
  so the engine venv stays substituted; null keeps upstream's value.

---

## 5. NPU Driver and Artifact Constraints

* **OpenFlowLM**: Native OpenAI compatibility with kernels sourced from `openflow-kernels.nix`.
* **Out-of-Tree Driver (`services.npu.xrtDriver`)**: Builds `amdxdna.ko` from XRT to resolve pinning and buffer allocation limitations found in mainline kernel drivers.
