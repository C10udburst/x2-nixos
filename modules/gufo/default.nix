{
  config,
  lib,
  pkgs,
  inputs ? {},
  ...
}: let
  cfg = config.services.gufo;

  upstreamGufoPkg =
    if inputs ? gufo && inputs.gufo ? packages
    then inputs.gufo.packages.${pkgs.system}.default
    else pkgs.gufo or null;

  # One ceiling is compiled into the engine instead of being a flag: `ImageReadBudget`'s
  # shared budget for every image of one request, `remaining_bytes{kMaxEncodedImageBytes}`
  # = 20 MiB of *decoded* image bytes per request. It is what answers a long image log with
  # 400 "request image byte budget exceeded" once --max-request-bytes has raised the body
  # ceiling past it; a single image stays capped at upstream's 20 MiB per-image decode guard.
  #
  # The header lives under src/formats/image since the tree split and used to sit in
  # src/core, so patch whichever path the tree carries - and fail the build when neither
  # does, because a silent miss would ship the 20 MiB limit while every option says otherwise.
  #
  # Patching it recompiles the engine, which is why the option defaults to null: null keeps
  # upstream's constant and with it the prebuilt binary every cache already carries.
  withImageBudget = pkg: bytes:
    pkg.overrideAttrs (_final: prev: {
      postPatch = ''
        patched=0
        for header in src/formats/image/image.hpp src/core/image.hpp; do
          [ -f "$header" ] || continue
          substituteInPlace "$header" --replace-fail \
            "std::size_t remaining_bytes{kMaxEncodedImageBytes};" \
            "std::size_t remaining_bytes{${toString bytes}ULL};"
          patched=1
        done
        if [ "$patched" != 1 ]; then
          echo "gufo: ImageReadBudget header not found (src/formats/image, src/core)" >&2
          exit 1
        fi
      '' + (prev.postPatch or "");
    });

  defaultGufoPkg =
    if cfg.imageBudgetBytes == null then
      upstreamGufoPkg
    else
      withImageBudget upstreamGufoPkg cfg.imageBudgetBytes;
in {
  options.services.gufo = {
    enable = lib.mkEnableOption "Gufo native LLM inference engine base support" // {
      default = true;
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultGufoPkg;
      description = "Gufo engine package (defaults to github:gufo-org/gufo flake output).";
    };

    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 8081;
      description = "Default loopback port for Gufo backend instances.";
    };

    maxRequestBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512 * 1024 * 1024;
      defaultText = lib.literalExpression "512 * 1024 * 1024";
      description = ''
        Request body ceiling (`--max-request-bytes`) for every mkGufo unit, the number the
        engine answers 413 payload_too_large above. nginx puts no ceiling on /v1/* and the
        router accepts more, so this is the last HTTP-level limit on the path.
      '';
    };

    imageBudgetBytes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        Total *decoded* image bytes one request may carry, the shared budget
        `ImageReadBudget` hands every image of a message log. Null keeps upstream's 20 MiB -
        and the prebuilt engine - while a value patches that constant, which costs a
        compile of Gufo.
      '';
    };

    modelsDir = lib.mkOption {
      type = lib.types.str;
      default = "/srv/models";
      description = "Host directory containing GGUF model files.";
    };
  };

  config = lib.mkIf cfg.enable {
    # System user for gufo with direct hardware access
    users.users.gufo = {
      isSystemUser = true;
      group = "gufo";
      extraGroups = [
        "render"
        "video"
      ];
    };
    users.groups.gufo = {};

    # Runtime directories
    systemd.tmpfiles.rules = [
      "d ${cfg.modelsDir} 0775 gufo render - -"
      "d /run/model-lock 0777 root root - -"
    ];
  };
}
