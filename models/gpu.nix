# GPU domain model registry (RDNA 3.5 iGPU, unified memory pool).
#
# Raw declarations only: the schema (`services.models`), the engine factories and the
# orchestration live in ../modules/models.nix. `mkGufo`, `mkLlamaCpp`, `mkKyojin` and
# `mkNpuModel` are handed to every module through `_module.args`, so this file adds no
# imports of its own.
#
# Rule 1: every unit declared here conflicts with every other GPU workload - see
# modules/workload-manager.nix. NPU models live in ./npu.nix and never displace them.
{
  pkgs,
  mkGufo,
  mkLlamaCpp,
  mkKyojin,
  mkLibosmos,
  ...
}:
{
  services.models = {
    # Primary Model: Qwen 3.8 Flash Next with MTP speculative decoding & vision
    "qwen3.8-flash-next" = mkGufo {
      modelId = "qwen3.8-flash-next";
      description = "Qwen 3.8 Flash Next UD-Q4_K_XL with MTP speculative decoding & vision";
      modelPath = "qwen3.8-flash-next/UD-Q4_K_XL";
      mmprojPath = "qwen3.8-flash-next/mmproj-BF16.gguf";
      mtpModelPath = "qwen3.8-flash-next/MTP/mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf";
      context = 262144;
      sessions = 2;
    };

    # Qwen 3.8 27B with DFlash2 speculative decoding & vision
    "qwen3.8-27b" = mkGufo {
      modelId = "qwen3.8-27b";
      description = "Qwen 3.8 27B UD-Q4_K_XL with DFlash2 speculative decoding & vision";
      modelPath = "qwen3.8-27b/Qwen3.8-27B-UD-Q4_K_XL.gguf";
      mmprojPath = "qwen3.8-27b/mmproj-BF16.gguf";
      speculative = "dflash2";
      dflashModelPath = "qwen3.8-27b/Qwen3.8-27B-DFlash2-Q4_K_M.gguf";
      context = 32768;
      sessions = 8;
    };

    # Qwen4 35B-A3B: the `qwen4exp` architecture Flash-Next grew out of - 40 layers, 256
    #     experts with 8 routed per token, and the model's own MTP head inside the weights
    #     (`blk.40`), so `--speculative mtp` needs no sidecar file. The built-in head keeps
    #     56% of its drafts and decodes 82 tok/s; the separate Q8_0 file 51% at 76, so this
    #     unit passes no `--mtp-model` (./dl.sh keeps that sidecar behind --with-mtp).
    #
    # Native window is 1,048,576 and the hybrid DeltaNet/attention cache is cheap (~2.7 GiB
    # per session at 256K), which leaves room for two sessions beside the 36 GB of weights.
    "qwen4-35b-a3b" = mkGufo {
      modelId = "qwen4-35b-a3b";
      description = "Qwen4 35B-A3B UD-Q4_K_XL with built-in MTP speculative decoding & vision";
      modelPath = "qwen4-35b-a3b/UD-Q4_K_XL"; # two shards; the launcher takes the first
      mmprojPath = "qwen4-35b-a3b/mmproj-BF16.gguf";
      speculative = "mtp";
      context = 524288;
      sessions = 4;
    };

    # Qwen4 35B-A3B abliterated (SC117): a tensor transplant of the official unsloth UD
    #     quants - 78 residual-stream writers abliterated, everything else byte-identical -
    #     placed under qwen4-35b-a3b-uncensored/ by ./dl.sh at the repo revision it pins.
    #     UD-Q4_K_XL is the exact quant of the stock entry, and the 2026-12-07 official MTP
    #     weight sync grafts blk.40.* into shard 1 (verified against the pinned shard), so
    #     `--speculative mtp` needs no sidecar exactly as on the stock entry; the repo's
    #     mtp_patch/ files are redundant. IQ quants do not load at all: Gufo's qwen4exp
    #     probe only binds Q4_K/Q5_K/Q6_K/Q5_1/Q8_0 experts.
    "qwen4-35b-a3b-uncensored" = mkGufo {
      modelId = "qwen4-35b-a3b-uncensored";
      description = "Qwen4 35B-A3B Abliterated UD-Q4_K_XL with built-in MTP speculative decoding & vision";
      modelPath = "qwen4-35b-a3b-uncensored/UD-Q4_K_XL/Qwen4-35B-A3B-abliterated-UD-Q4_K_XL-00001-of-00002.gguf"; # two shards; the launcher takes this one
      mmprojPath = "qwen4-35b-a3b-uncensored/mmproj-BF16.gguf";
      speculative = "mtp";
      context = 524288;
      sessions = 4;
    };

    # Multimodal OCR: GLM-OCR 0.9B
    "glm-ocr" = mkLlamaCpp {
      modelId = "glm-ocr";
      description = "GLM-OCR 0.9B (Q8_0) - Document OCR";
      modelPath = "glm-ocr/GLM-OCR-Q8_0.gguf";
      mmprojPath = "glm-ocr/mmproj-GLM-OCR-Q8_0.gguf";
      context = 8192;
      parallel = 16;
      temp = 0.0; # deterministic OCR
    };

    # Uncensored Flash-Next (Q4 Mix) with MTP speculative decoding & vision
    "qwen3.8-flash-next-uncensored" = mkGufo {
      modelId = "qwen3.8-flash-next-uncensored";
      description = "Qwen 3.8 Flash Next Uncensored Q4 Mix with MTP speculative decoding & vision";
      modelPath = "qwen3.8-flash-next-uncensored/Qwen3.8-Flash-Next-Uncensored-Gufo-Q4Mix.gguf";
      mmprojPath = "qwen3.8-flash-next-uncensored/mmproj-BF16.gguf";
      speculative = "mtp";
      draftTokens = 6;
      mtpModelPath = "qwen3.8-flash-next-uncensored/mtp/Qwen3.8-Flash-CIRU-STRIX-Orca-MTP-Q8_0.gguf";
      context = 262144;
      sessions = 2;
    };

    # Liquid AI LFM2.5-8B-A1B (hybrid conv/attention MoE, 1.5B active params)
    "lfm2.5-8b-a1b" = mkLlamaCpp {
      modelId = "lfm2.5-8b-a1b";
      description = "LFM2.5 8B A1B (Q4_K_M) - fast MoE chat/coder, 1.5B active params";
      modelPath = "lfm2.5-8b-a1b/LFM2.5-8B-A1B-Q4_K_M.gguf";
      # 128000 = lfm2moe.context_length in the GGUF (native ceiling, rope base 5e6)
      context = 128000;
      parallel = 16;
    };

    # GLM-5.3-Flash EXL3 (320B total, 18B active) with MTP speculative decoding & vision
    "glm-5.3-flash" = mkKyojin {
      modelId = "glm-5.3-flash";
      description = "GLM-5.3-Flash EXL3 (320B total, 18B active) with MTP speculative decoding & vision";
      modelPath = "glm-5.3-flash";
      flavor = "glm";
      context = 524288; # Max context fitting in 128GB unified RAM (~118 GiB footprint)
      numDraft = 2;
      sessions = 1;
      uncensor = false;
    };

    # GLM-5.3-Flash EXL3 Uncensored (shares base weights via runtime refusal-direction ablit hook)
    "glm-5.3-flash-uncensored" = mkKyojin {
      modelId = "glm-5.3-flash-uncensored";
      remappedModel = "glm-5.3-flash-uncensored";
      description = "GLM-5.3-Flash EXL3 Uncensored (320B, runtime refusal-direction ablit hook)";
      modelPath = "glm-5.3-flash"; # Zero duplicate weights; reuses base EXL3 pack
      flavor = "glm";
      context = 524288;
      numDraft = 2;
      sessions = 1;
      uncensor = true;
    };

    # Humanizer 12B v2 (fine-tuned Gemma 4 12B) text humanization model
    "humanizer" = mkLlamaCpp {
      modelId = "humanizer";
      description = "Humanizer 12B v2 (Q8_0) - Text humanizer via llama-server";
      modelPath = "humanizer/humanizer-12b-Q8_0.gguf";
      context = 8192;
      parallel = 1;
    };


    "mimo-v2.6-flash-mopd" = mkLlamaCpp {
      modelId = "mimo-v2.6-flash-mopd";
      description = "MiMo V2.6 Flash MOPD mixed IQ2_XXS/XS + Q8 (309.8B) with vision, audio and video";
      modelPath = "mimo-v2.6-flash-mopd"; # first shard; llama.cpp pulls the other three via split metadata
      mmprojPath = "mimo-v2.6-flash-mopd/mmproj-MiMo-V2.6-Flash-MOPD-BF16.gguf";
      context = 1048576; # selected profile; native ceiling is 1048576 but OOMs on 128 GB
      parallel = 2;
      # native MiMo chat template: think blocks, tool calls, enable_thinking kwarg
      temp = 0.2; # agentic tool-calling; raise toward 1.0 for creative chat
      extraArgs = [
        "-b"
        "2048"
        "-ub"
        "512"
        "-tb"
        "32" # 32 threads only for batch/prefill
        "-fit"
        "off" # keep the full 256K window, do not auto-shrink it
        "-lm"
        "none" # recipe ran with --no-mmap: no page-cache mappings on top of the shared LPDDR5x pool
        "-rea"
        "on"
        "--chat-template-kwargs"
        "{\"enable_thinking\":true}"
      ];
    };

    # Ripple-65B Preview (Ricursive Intelligence) - dense 65B agentic coder
    "ripple-65b" = mkLlamaCpp {
      modelId = "ripple-65b";
      description = "Ripple-65B Preview AD-Q6_K - dense 65B agentic coder (SWA + NoPE, ricursive arch)";
      modelPath = "ripple-65b/Ripple-65B-Preview-AD-Q6_K-00001-of-00002.gguf";
      # ricursive was merged upstream on 2026-11-05 (ggml-org/llama.cpp#31692); the
      # nixpkgs llama-cpp this flake pins predates it.
      package = pkgs.callPackage ../modules/llama-cpp/packages/ricursive.nix {
        rocmPackages = pkgs.rocmPackages.gfx1151;
      };
      context = 262144; # native ceiling is 2097152; 256K keeps the KV cache under ~9 GiB
      parallel = 1; # single slot: dense 65B decode is bandwidth-bound
      # ChatML template with tool calls + <think> reasoning is embedded
      extraArgs = [
        "-b"
        "4096"
        "-ub"
        "1024"
        "-fit"
        "off"
      ];
    };

    # DeepSeek V4.1 Flash UD-IQ1_M on libosmos: a ~768B MoE that does not fit in
    #     memory at all. 140 GB of quantized experts beside a 203 GB MXFP8 Engram table,
    #     read from the SSD while it runs (7.1 GB/s prompts on this box), drafted by a
    #     4.7 GB DSpark, at the model's own 1M window. Placed once by
    #     modules/libosmos/dl.sh; the pack directory keeps upstream's own name.
    "deepseek-v4.1-flash" = mkLibosmos {
      modelId = "deepseek-v4.1-flash";
      description = "DeepSeek V4.1 Flash UD-IQ1_M (140 GB + a 203 GB streamed Engram table) with DSpark drafting, 1M context";
      modelPath = "ud-iq1_m/DeepSeek-V4.1-Flash-1017-UD-IQ1_M-00001-of-00005.gguf";
      picksPath = "ud-iq1_m/osmos-picks.bin";
      drafterPath = "ud-iq1_m/dspark";
      context = 1048576; # the window the pack ships with; --ctx 512k is the shorter run
      maxTokens = 4096; # the pack's own step: an answer is produced 4096 tokens at a time
      noGuess = true; # the pack's pick profile needs no experts guessed a layer ahead
      sessions = 1;
    };

    # The same bytes with huihui-ai's abliteration laid over them at load time:
    #     `overlay` is one 0.6 GB GGUF whose tensors stand in for the model's of the same
    #     names, so the uncensored model costs no extra weights - only the 0.2-0.5%
    #     perplexity an abliteration costs, at the same speed. Loading it evicts the stock
    #     one: same GPU domain, Rule 1.
    "deepseek-v4.1-flash-uncensored" = mkLibosmos {
      modelId = "deepseek-v4.1-flash-uncensored";
      description = "DeepSeek V4.1 Flash UD-IQ1_M Uncensored (runtime abliteration overlay, shared weights)";
      modelPath = "ud-iq1_m/DeepSeek-V4.1-Flash-1017-UD-IQ1_M-00001-of-00005.gguf";
      picksPath = "ud-iq1_m/osmos-picks.bin";
      drafterPath = "ud-iq1_m/dspark";
      overlayPath = "ud-iq1_m/DeepSeek-V4.1-Flash-1017-UD-IQ1_M-patch.gguf";
      context = 1048576;
      maxTokens = 4096;
      noGuess = true;
      sessions = 1;
    };

    # Image domain: Qwen-Image-2.1-Turbo, Gufo's native BF16 DiT (no GGUF, no llama.cpp).
    #     `kind = "image"` swaps `gufo serve llm` for `gufo serve image`, so `modelPath` is a
    #     Diffusers *snapshot directory* - transformer/, vae/, text_encoder/, processor/,
    #     scheduler/ beside model_index.json - placed by `./dl.sh qwen-image-2.1-turbo` at the
    #     revision Gufo's own src/models/qwen_image_21/models.lock.json pins (32.5 GB; the DiT
    #     is 14.2, the Qwen3-VL text encoder 17.5, the image VAE 0.7).
    #
    # Answers on POST /v1/images/generations (JSON) and POST /v1/images/edits (multipart, up
    "qwen-image-2.1-turbo" = mkGufo {
      modelId = "qwen-image-2.1-turbo";
      description = "Qwen-Image-2.1-Turbo BF16 - eight-step image generation & editing (/v1/images)";
      kind = "image";
      modelPath = "qwen-image-2.1-turbo";
      sessions = 1;
    };

    # Same Turbo snapshot with the consistency LoRA registered at startup and applied by
    # default (`--lora-default`); requests can override via "loras", `[]` applies none.
    "qwen-image-2.1-turbo-consistency" = mkGufo {
      modelId = "qwen-image-2.1-turbo-consistency";
      description = "Qwen-Image-2.1-Turbo BF16 + consistency LoRA - eight-step image generation & editing (/v1/images)";
      kind = "image";
      modelPath = "qwen-image-2.1-turbo";
      sessions = 1;
      extraArgs = [
        "--lora"
        "consistency=/srv/models/qwen-image-2.1-turbo/lora/qwen-image-2.1-consistency.safetensors"
        "--lora-default"
        "consistency:1"
      ];
    };
  };
}
