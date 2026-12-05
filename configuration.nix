{
  config,
  pkgs,
  lib,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./modules/dash
    ./modules/minimal.nix
    ./modules/models.nix
    ./modules/network.nix
    ./modules/nix.nix
    ./modules/pkgs.nix
    ./modules/switcher/service.nix
    ./modules/tailscale.nix
    ./modules/users.nix
  ];

  networking.hostName = "evo-x2";

  # Minimal NetworkManager for dual 2.5G LAN and Wi-Fi 7
  networking.networkmanager.enable = true;

  # Boot with 0 VRAM used until models are downloaded to /srv/models
  services.defaultModel = null;

  # /v1/* is routed by the Rust daemon (unix socket) instead of the FastCGI switcher.sh CGI.
  services.switcher.enable = true;

  # A message log carrying images gets past a second Gufo limit, one with no CLI flag: every
  # image of a request is read against a single shared budget of *decoded* bytes
  # (`ImageReadBudget::remaining_bytes`, src/formats/image/image.hpp), and upstream compiles
  # it to 20 MiB - so ~15 screenshots answer 400 "request image byte budget exceeded" even
  # though the 512 MiB `--max-request-bytes` ceiling lets the body in. Raising it is a source
  # patch, so the first deploy compiles the engine (CI caches it afterwards).
  #
  # 1 GiB puts the budget above anything the HTTP layer can deliver: a 512 MiB body is base64,
  # so at most ~384 MiB of image bytes arrive inside it. The image budget therefore stops
  # deciding requests, and `--max-request-bytes` becomes the single ceiling it reads as.
  services.gufo.imageBudgetBytes = 1024 * 1024 * 1024;

  # Second inference domain: the XDNA 2 NPU runs its own single workload in parallel with the
  # iGPU (per-domain Rule 1). See modules/npu/README.md for what AMD still blocks.
  services.npu.enable = true;

  # Mainline's amdxdna (0.10.0-era) cannot create the buffer objects AMD's Ryzen AI 1.9.0
  # userspace asks for (DRM_IOCTL_AMDXDNA_CREATE_BO err=-14), so build the driver AMD ships
  # inside XRT. Takes effect on the next reboot; `updates/amdxdna.ko` shadows the in-tree one.
  services.npu.xrtDriver = true;

  nixpkgs.overlays = [
    (final: prev: {
      pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
        # ComfyUI uses python3.12
        (
          python-final: python-prev:
          prev.lib.optionalAttrs (python-prev.isPy312 or false) {
            buildPythonPackage = {
              __functor =
                self: args:
                (python-prev.buildPythonPackage args).overridePythonAttrs (_: {
                  doCheck = false;
                  doInstallCheck = false;
                  dontCheck = true;
                  dontUsePythonImportsCheck = true;
                  pythonImportsCheck = [ ];
                  dontCheckRuntimeDeps = true;
                  dontCheckPythonMetadata = true;
                });
              override =
                newArgs:
                let
                  base = python-prev.buildPythonPackage.override newArgs;
                in
                {
                  __functor =
                    self: args:
                    (base args).overridePythonAttrs (_: {
                      doCheck = false;
                      doInstallCheck = false;
                      dontCheck = true;
                      dontUsePythonImportsCheck = true;
                      pythonImportsCheck = [ ];
                      dontCheckRuntimeDeps = true;
                      dontCheckPythonMetadata = true;
                    });
                  override = base.override;
                };
            };
          }
        )
      ];
    })
  ];

  # Time & Locale
  time.timeZone = "Europe/Warsaw";
  i18n.defaultLocale = "en_US.UTF-8";

  system.stateVersion = "26.05";
}
