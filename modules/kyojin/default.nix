{
  config,
  lib,
  pkgs,
  inputs ? { },
  ...
}:
let
  cfg = config.services.kyojin;

  rawKyojinPkg =
    if inputs ? kyojin && inputs.kyojin ? packages then
      inputs.kyojin.packages.${pkgs.system}.kyojin
    else
      pkgs.kyojin or null;

  # Upstream `kyojinServe` now ships the *entire* `tools/` tree into
  # $out/share/kyojin (`cp -rL`, dereferencing the ../strix_halo symlinks) and puts that
  # directory on PYTHONPATH in every kyojin-serve-* wrapper, so serve_compat.py and
  # strix_halo/image_cache.py are already installed. Copying them in a `postInstall`
  # hook is not only redundant: the store output is made read-only by makeBinaryHolder's
  # rightsHook before postInstall runs, so the copy fails with "Permission denied".
  #
  # The one limit worth moving lives in those same Python sources: every flavour builds its
  # app as `web.Application(client_max_size=64 * 1024**2)`, with no flag for it and an
  # explicit value that overrides aiohttp's own env default. A message log replaying a dozen
  # screenshots passes 64 MiB of base64 and aiohttp answers 413 before the engine sees a
  # token. `kyojinServe` installs from `$src/tools/*`, so patching the *source* is the only
  # hook that reaches it - and only that thin wrapper (a `cp` plus makeWrapper) rebuilds:
  # the engine venv, torch and the ROCm SDK stay substituted. The replacement tree needs
  # exactly what installPhase reads: `tools/` and `exllamav3/util/hip_compiler.py`.
  maxBodySrc = bytes: srcPath: pkgs.runCommand "kyojin-src-max-body-${toString bytes}" { } ''
    mkdir -p "$out/exllamav3/util"
    cp -rL ${srcPath}/tools "$out/tools"
    cp ${srcPath}/exllamav3/util/hip_compiler.py "$out/exllamav3/util/hip_compiler.py"
    chmod -R u+w "$out"
    for f in "$out"/tools/*/serve.py; do
      if grep -qF 'client_max_size=64 * 1024**2' "$f"; then
        substituteInPlace "$f" --replace-fail 'client_max_size=64 * 1024**2' \
          'client_max_size=${toString bytes}'
      elif grep -qF 'client_max_size=64 * 1024 * 1024' "$f"; then
        substituteInPlace "$f" --replace-fail 'client_max_size=64 * 1024 * 1024' \
          'client_max_size=${toString bytes}'
      fi
    done
  '';

  defaultKyojinPkg =
    if cfg.maxBodyBytes == null || !(inputs ? kyojin && inputs.kyojin ? outPath) then
      rawKyojinPkg
    else
      # `lib.overrideDerivation`, not `pkgs.overrideDerivation`: upstream writes
      # `kyojinServe` with a bare `stdenv.mkDerivation`, which carries no `.overrideDerivation`
      # method of its own (only `callPackage`d packages do), and it is unstructured, so `src`
      # is an ordinary argument a plain override can stand in for.
      lib.overrideDerivation rawKyojinPkg (_final: {
        src = maxBodySrc cfg.maxBodyBytes inputs.kyojin.outPath;
      });
in
{
  options.services.kyojin = {
    enable = lib.mkEnableOption "Kyojin exllamav3 inference engine base support" // {
      default = true;
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultKyojinPkg;
      description = "Kyojin inference server package (defaults to github:Yamz-Labs/kyojin flake output).";
    };

    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 8085;
      description = "Default loopback port for Kyojin backend instances.";
    };

    maxBodyBytes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 512 * 1024 * 1024;
      defaultText = lib.literalExpression "512 * 1024 * 1024";
      description = ''
        Request body ceiling of every kyojin-serve flavour, patched into
        `web.Application(client_max_size = ...)`. Upstream hardcodes 64 MiB; null keeps it
        and rebuilds nothing.
      '';
    };

    modelsDir = lib.mkOption {
      type = lib.types.str;
      default = "/srv/models";
      description = "Host directory containing EXL3 model files.";
    };
  };

  config = lib.mkIf cfg.enable {
    # System user for kyojin with direct hardware access
    users.users.kyojin = {
      isSystemUser = true;
      group = "kyojin";
      home = "/var/lib/kyojin";
      createHome = true;
      extraGroups = [
        "render"
        "video"
      ];
    };
    users.groups.kyojin = { };

    # Runtime directories
    systemd.tmpfiles.rules = [
      "d ${cfg.modelsDir} 0775 kyojin render - -"
      "d /var/lib/kyojin 0775 kyojin render - -"
      "d /run/model-lock 0777 root root - -"
    ];
  };
}
