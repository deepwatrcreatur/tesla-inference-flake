{ config
, lib
, pkgs
, ...
}:

let
  cfg = config.tesla-inference;
  isMaxwell = lib.elem cfg.gpu [ "M40" "M60" ];
  nvidiaPackages = config.boot.kernelPackages.nvidiaPackages;
  maxwellDriverPackage =
    if nvidiaPackages ? legacy_580 then
      nvidiaPackages.legacy_580
    else if lib.hasPrefix "580." nvidiaPackages.production.version then
    # Keep Maxwell on the 580 line until nixpkgs exposes an explicit legacy_580
    # attribute. This prevents a silent jump to a newer branch that may drop
    # Maxwell support.
      nvidiaPackages.production
    else
      throw ''
        tesla-inference: Maxwell GPUs (M40/M60) must stay on NVIDIA's 580 driver branch.
        Current production driver version is ${nvidiaPackages.production.version}, and nixpkgs
        does not expose nvidiaPackages.legacy_580 yet. Pin nixpkgs to a revision where
        production is still 580.x or provide a 580-based driver package override.
      '';
  teslaLib = import ../lib { inherit lib; };
  allowedCudaArchitectures = lib.flatten (lib.attrValues teslaLib.teslaArchitectures);
  gpuArchitectures = teslaLib.getArchitectures cfg.gpu;

  # WHY: Ollama discovers GPUs once at startup and caches the result. The
  # NVIDIA kernel modules load via udev PCI modalias during boot, so
  # /dev/nvidia* nodes can appear after ollama.service starts, pinning
  # inference to CPU until a restart. NixOS's nvidia udev rules create the
  # nodes (RUN+= mknod) on the `nvidia` and `nvidia_uvm` module uevents; tag
  # those events for systemd so they become sys-module-*.device units, which
  # turn active only after udev has run those rules. Ollama orders after them.
  nvidiaDeviceUnits = [
    "sys-module-nvidia.device"
    "sys-module-nvidia_uvm.device"
  ];
  waitForNvidia = cfg.ollama.enable && cfg.ollama.gpuDeviceWaitTimeout > 0;
  nvidiaUdevRule = ''
    SUBSYSTEM=="module", KERNEL=="nvidia|nvidia_uvm", TAG+="systemd"
  '';
in
{
  options.tesla-inference = {
    enable = lib.mkEnableOption "Tesla GPU inference configuration";

    gpu = lib.mkOption {
      type = lib.types.enum [ "K20" "K40" "K80" "M40" "M60" "P40" "P100" ];
      description = "Tesla GPU model to optimize for";
    };

    cudaArchitectures = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Custom CUDA compute architectures for advanced setups (multi-GPU, legacy cards).
        Used for validation and to inform Ollama's CUDA_* environment; leave empty to
        derive architectures from the selected GPU.
      '';
    };

    ollama = {
      enable = lib.mkEnableOption "Ollama inference service";

      package = lib.mkOption {
        type = lib.types.package;
        default =
          let
            packageMap = {
              "P40" = pkgs.ollama-cuda-tesla-p40;
              "P100" = pkgs.ollama-cuda-tesla-pascal;
              "M40" = pkgs.ollama-cuda-tesla-maxwell;
              "M60" = pkgs.ollama-cuda-tesla-maxwell;
            };
          in
            packageMap.${cfg.gpu} or pkgs.ollama-cuda-tesla;
        defaultText = lib.literalMD ''
          GPU-specific package selected based on `gpu`:
          - `P40` → `pkgs.ollama-cuda-tesla-p40`
          - `P100` → `pkgs.ollama-cuda-tesla-pascal`
          - `M40`/`M60` → `pkgs.ollama-cuda-tesla-maxwell`
          - K-series → `pkgs.ollama-cuda-tesla`
        '';
        description = ''
          Ollama package to use. Defaults to a GPU-optimized variant based on the `gpu` setting:
          - P40: `ollama-cuda-tesla-p40`
          - P100: `ollama-cuda-tesla-pascal`
          - M40/M60: `ollama-cuda-tesla-maxwell`
          - K-series (default): `ollama-cuda-tesla`
        '';
      };

      modelsPath = lib.mkOption {
        type = lib.types.str;
        default = "/models/ollama";
        description = "Path where Ollama models are stored";
      };

      modelsDirMode = lib.mkOption {
        type = lib.types.strMatching "^[0-7]{3,4}$";
        default = "0770";
        example = "0777";
        description = ''
          File mode used for cfg.ollama.modelsPath and its models/ subdirectory in
          systemd.tmpfiles rules. On shared storage (virtiofs, NFS) you may need
          a more permissive mode like 0777.
        '';
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 11434;
        description = "Port for Ollama service";
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Host address for Ollama service";
      };

      environmentVariables = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Additional environment variables for Ollama";
      };

      gpuDeviceWaitTimeout = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 30;
        description = ''
          Seconds to wait for the NVIDIA kernel modules (`nvidia`,
          `nvidia_uvm`) and their device nodes before starting Ollama.
          Ollama discovers GPUs only once at startup; without this wait, a
          boot-time race with NVIDIA module loading leaves Ollama CPU-only
          until it is restarted. Ollama orders after the modules'
          `sys-module-*.device` units; this sets their job timeout. On
          timeout Ollama starts anyway (falling back to CPU-only). Set to 0
          to disable the wait.
        '';
      };
    };

    monitoring = {
      enable = lib.mkEnableOption "GPU monitoring tools";

      tools = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = with pkgs; [
          gpu-monitoring-tools
          nvtop-tesla
          tesla-gpu-info
        ];
        defaultText = lib.literalExpression "with pkgs; [ gpu-monitoring-tools nvtop-tesla tesla-gpu-info ]";
        description = "GPU monitoring packages to install. Note: the default packages require the flake's overlays to be applied.";
      };

      aliases = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {
          gpuinfo = "tesla-gpu-info";
          gputop = "nvtop";
          gpumem = "nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits";
          gpuwatch = "watch -n 1 nvidia-smi";
          gputemp = "nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits";
        };
        description = "Shell aliases for GPU monitoring commands";
      };

      enableSystemdService = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable systemd service for periodic GPU monitoring";
      };

      monitoringCommand = lib.mkOption {
        type = lib.types.str;
        default = "${pkgs.tesla-gpu-info}/bin/tesla-gpu-info";
        description = "Command to run for periodic GPU monitoring";
      };

      monitoringInterval = lib.mkOption {
        type = lib.types.str;
        default = "30s";
        description = "Interval for GPU monitoring service";
      };
    };

    optimizations = {
      enableKernelParams = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Apply recommended kernel parameters for Tesla GPUs.";
      };

      kernelParams = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "List of kernel parameters to apply when optimizations.enableKernelParams is true.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.monitoring.enableSystemdService && !cfg.monitoring.enable);
        message = "tesla-inference: monitoring.enableSystemdService = true has no effect when monitoring.enable = false";
      }
      {
        assertion = lib.hasPrefix "/" cfg.ollama.modelsPath;
        message = "tesla-inference: ollama.modelsPath must be an absolute path (got \"${cfg.ollama.modelsPath}\")";
      }
      {
        assertion = lib.all (arch: lib.elem arch allowedCudaArchitectures) cfg.cudaArchitectures;
        message = ''
          tesla-inference: cudaArchitectures must be a list of known Tesla compute
          capabilities (one of: ${lib.concatStringsSep ", " allowedCudaArchitectures}).
        '';
      }
      {
        assertion = cfg.cudaArchitectures == [ ] || lib.all (arch: lib.elem arch cfg.cudaArchitectures) gpuArchitectures;
        message = ''
          tesla-inference: cudaArchitectures does not include the compute capabilities
          for GPU ${cfg.gpu}. Either clear tesla-inference.cudaArchitectures or include
          ${lib.concatStringsSep ", " gpuArchitectures}.
        '';
      }
    ];

    # Note: nixpkgs overlays should be applied by the flake that uses this module.
    # This module expects the tesla-inference overlays to already be available.
    # See the example templates for how to properly apply overlays.

    # Enable hardware acceleration
    hardware.graphics.enable = true;
    services.xserver.videoDrivers = [ "nvidia" ];

    boot.kernelParams = lib.optionals cfg.optimizations.enableKernelParams cfg.optimizations.kernelParams;

    hardware.nvidia = {
      modesetting.enable = true;
      open = false; # Tesla GPUs need proprietary driver
      nvidiaSettings = true;
      # Maxwell support lives on the maintained 580 branch. Keep M40/M60 off the
      # generic stable path so a future nixpkgs bump does not silently move them
      # to a branch that dropped Maxwell support.
      package = if isMaxwell then maxwellDriverPackage else nvidiaPackages.stable;
    };

    # Configure Ollama service if enabled
    services.ollama = lib.mkIf cfg.ollama.enable {
      enable = true;
      package = cfg.ollama.package;
      host = cfg.ollama.host;
      port = cfg.ollama.port;
      environmentVariables =
        cfg.ollama.environmentVariables
        // ({
          OLLAMA_HOST = "${cfg.ollama.host}:${toString cfg.ollama.port}";
          OLLAMA_MODELS = "${cfg.ollama.modelsPath}/models";
        } // lib.optionalAttrs (cfg.cudaArchitectures != [ ]) {
          CUDA_ARCHITECTURES = teslaLib.buildArchString cfg.cudaArchitectures;
          GGML_CUDA_ARCHITECTURES = teslaLib.buildArchString cfg.cudaArchitectures;
        });
    };

    # Open firewall port if needed (check IPv4, IPv6, and hostname loopback forms)
    networking.firewall.allowedTCPPorts = lib.mkIf (cfg.ollama.enable && !(lib.elem cfg.ollama.host [ "127.0.0.1" "::1" "localhost" ])) [ cfg.ollama.port ];

    services.udev.extraRules = lib.mkIf waitForNvidia nvidiaUdevRule;
    # GOTCHA: udev applies a new rule only to new events. On a live switch the
    # NVIDIA modules are already loaded, so their device units would stay
    # inactive and every Ollama restart would wait out the timeout until the
    # next boot. Re-trigger the two module events when the rule changes.
    systemd.services.ollama-nvidia-udev-retrigger = lib.mkIf waitForNvidia {
      description = "Apply the systemd udev tag to already-loaded NVIDIA modules";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-udevd.service" ];
      before = [ "ollama.service" ];
      restartTriggers = [ nvidiaUdevRule ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # WHY: trigger each loaded module on its own (nvidia may be loaded
        # before nvidia_uvm), and skip --settle: a stalled udev queue must not
        # hold Ollama past gpuDeviceWaitTimeout, which bounds the device jobs.
        ExecStart = pkgs.writeShellScript "ollama-nvidia-udev-retrigger" ''
          for m in /sys/module/nvidia /sys/module/nvidia_uvm; do
            if [ -e "$m" ]; then
              ${config.systemd.package}/bin/udevadm trigger --action=change "$m"
            fi
          done
        '';
      };
    };
    # WHY: Wants= on a device that never appears (broken driver) blocks only
    # until the device job times out; then Ollama starts CPU-only.
    systemd.units = lib.mkIf waitForNvidia (
      lib.genAttrs nvidiaDeviceUnits (_: {
        overrideStrategy = "asDropin";
        text = ''
          [Unit]
          JobRunningTimeoutSec=${toString cfg.ollama.gpuDeviceWaitTimeout}
        '';
      })
    );

    # Model storage configuration
    systemd.services.ollama = lib.mkIf cfg.ollama.enable {
      environment.HOME = lib.mkForce cfg.ollama.modelsPath;
      wants = lib.mkIf waitForNvidia nvidiaDeviceUnits;
      after = lib.mkIf waitForNvidia nvidiaDeviceUnits;
      serviceConfig = {
        ReadWritePaths = lib.mkForce [ cfg.ollama.modelsPath ];
        WorkingDirectory = lib.mkForce cfg.ollama.modelsPath;
        StateDirectory = lib.mkForce "";

        # Security hardening
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;

        # GPU access
        SupplementaryGroups = [ "video" ];
        DevicePolicy = "closed";
        DeviceAllow = [
          "/dev/nvidia* rw"
          "/dev/nvidiactl rw"
          "/dev/nvidia-uvm rw"
          "/dev/nvidia-modeset rw"
        ];
      };
    };

    # Ensure parent and models directory exist and have correct ownership.
    # The mode for the Ollama-owned directories is configurable via
    # cfg.ollama.modelsDirMode to better support shared storage backends.
    systemd.tmpfiles.rules = lib.mkIf cfg.ollama.enable [
      "d ${builtins.dirOf cfg.ollama.modelsPath} 0755 root root -"
      "d ${cfg.ollama.modelsPath} ${cfg.ollama.modelsDirMode} ollama ollama -"
      "d ${cfg.ollama.modelsPath}/models ${cfg.ollama.modelsDirMode} ollama ollama -"
    ];

    # Add monitoring tools if enabled
    environment.systemPackages = lib.optionals cfg.monitoring.enable cfg.monitoring.tools;

    # Add shell aliases if monitoring is enabled
    programs.bash.shellAliases = lib.mkIf cfg.monitoring.enable cfg.monitoring.aliases;
    programs.zsh.shellAliases = lib.mkIf cfg.monitoring.enable cfg.monitoring.aliases;
    programs.fish.shellAliases = lib.mkIf cfg.monitoring.enable cfg.monitoring.aliases;

    # Optional systemd monitoring service
    systemd.services.gpu-monitor = lib.mkIf (cfg.monitoring.enable && cfg.monitoring.enableSystemdService) {
      description = "GPU Monitoring Service";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = cfg.monitoring.monitoringCommand;
        # Use nobody for unprivileged run, but grant video group access for GPU metrics
        User = "nobody";
        Group = "video";
        # Grant GPU device access
        DeviceAllow = [
          "/dev/nvidia* r"
          "/dev/nvidiactl r"
          "/dev/nvidia-uvm r"
        ];
      };
    };

    systemd.timers.gpu-monitor = lib.mkIf (cfg.monitoring.enable && cfg.monitoring.enableSystemdService) {
      description = "GPU Monitoring Timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.monitoring.monitoringInterval;
        OnUnitActiveSec = cfg.monitoring.monitoringInterval;
        Persistent = true;
      };
    };

    # Ensure video group exists for GPU access
    users.groups.video = { };

    # Allow unfree packages (NVIDIA drivers, CUDA)
    nixpkgs.config.allowUnfree = true;
  };
}
