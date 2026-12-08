{
  description = "Tesla GPU-optimized inference tools for Nix";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    let
      # Import overlays (system-independent)
      overlays = {
        ollama-cuda = import ./overlays/ollama-cuda.nix;
        llama-cpp-tesla = import ./overlays/llama-cpp-tesla.nix;
        gpu-tools = import ./overlays/gpu-tools.nix;
        ollama-official-binaries = import ./overlays/ollama-official-binaries.nix;
        default = import ./overlays/ollama-cuda.nix;
      };
    in
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          config = {
            allowUnfree = true;  # Allow CUDA packages
          };
        };


        # Helper functions for CUDA architecture support
        lib = import ./lib { inherit (pkgs) lib; };

        # Apply all overlays to pkgs
        pkgsWithOverlays = pkgs.extend (final: prev:
          (overlays.ollama-cuda final prev) //
          (overlays.llama-cpp-tesla final prev) //
          (overlays.gpu-tools final prev) //
          (overlays.ollama-official-binaries final prev)
        );

        # Import packages with overlays applied
        teslaPackages = import ./packages {
          inherit lib;
          pkgs = pkgsWithOverlays;
        };

      in {
        # Packages for direct installation
        packages = teslaPackages // {
          # Default to official Ollama binaries (CUDA-bundled) for most users
          default = teslaPackages.ollama-official-binaries;
        };

        # Flake apps for automation
        apps = {
          update-ollama = {
            type = "app";
            program = "${pkgs.writeShellScript "update-ollama" ''
              export PATH=${pkgs.lib.makeBinPath (with pkgs; [ gh curl nix-prefetch coreutils gnused ])}:$PATH
              ./scripts/update-ollama.sh
            ''}";
          };
          default = self.apps.${system}.update-ollama;
        };


        # Development shell with full CUDA development environment
        devShells.default = pkgs.mkShell {
          # Use a CUDA-aware stdenv where available so nvcc and C++ runtimes are
          # aligned. Fall back to the default stdenv if cudaPackages has no
          # backendStdenv in this nixpkgs revision.
          stdenv = if builtins.hasAttr "backendStdenv" pkgs.cudaPackages
                   then pkgs.cudaPackages.backendStdenv
                   else pkgs.stdenv;

          buildInputs = with pkgs; [
            # Development tools
            git
            nix
            nixpkgs-fmt

            # GPU monitoring (cross-platform)
            teslaPackages.tesla-gpu-info
            teslaPackages.gpu-monitoring-tools
          ] ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
            # CUDA development tools (Linux only)
            cudaPackages.cuda_nvcc
            cudaPackages.cuda_cudart
            cudaPackages.libcublas

            # GPU monitoring (Linux-specific)
            pciutils
          ];

          shellHook = ''
            echo "Tesla Inference Flake Development Environment"
            echo "Platform: ${pkgs.stdenv.hostPlatform.system}"
            ${pkgs.lib.optionalString pkgs.stdenv.isLinux ''
              echo "CUDA Development Tools Available:"
              echo "  - nvcc: $(nvcc --version 2>/dev/null | head -1 || echo 'CUDA Compiler')"
            ''}
            ${pkgs.lib.optionalString (!pkgs.stdenv.isLinux) ''
              echo "Note: CUDA tools not available on this platform"
            ''}
            echo "  - tesla-gpu-info: Tesla GPU information tool"
            echo "Available packages: ollama-cuda-tesla, gpu-monitoring-tools"
            echo "Run 'nix flake show' to see all outputs"
          '';
        };

        # CI checks (x86_64-linux only; Ollama official binaries are x86_64-linux)
        checks = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          # Verify key packages evaluate
          packages-build = pkgs.runCommand "check-packages-build" {
            inherit (teslaPackages) ollama-official-binaries tesla-gpu-info llama-cpp-tesla;
          } ''
            echo "Checking that key packages are defined..."
            echo "✓ ollama-official-binaries: $ollama_official_binaries"
            echo "✓ tesla-gpu-info: $tesla_gpu_info"
            echo "✓ llama-cpp-tesla: $llama_cpp_tesla"
            echo "✓ Package definitions evaluate successfully"
            touch $out
          '';

          # Spike: exercise a representative Tesla CUDA build (llama-cpp-tesla-ci)
          cuda-compiler-pinning-spike = pkgs.runCommand "cuda-compiler-pinning-spike" {
            inherit (teslaPackages) llama-cpp-tesla-ci;
          } ''
            echo "Exercising CUDA compiler pinning spike with llama-cpp-tesla-ci: $llama_cpp_tesla_ci"
            touch $out
          '';

          # Evaluate a NixOS configuration with the Ollama service enabled.
          # Catches module evaluation errors (options, systemd unit wiring)
          # without a slow CUDA build; the toplevel is never built.
          module-ollama-eval =
            let
              nixos = nixpkgs.lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.tesla-inference
                  {
                    boot.loader.grub.enable = false;
                    fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
                    system.stateVersion = "25.05";
                    nixpkgs.config.allowUnfree = true;
                    tesla-inference = {
                      enable = true;
                      gpu = "P40";
                      ollama = {
                        enable = true;
                        # WHY: the GPU-mapped default package lives behind this
                        # flake's overlays, which this plain-nixpkgs check does
                        # not apply; any package works to exercise the module.
                        package = pkgs.ollama;
                      };
                    };
                  }
                ];
              };
              ollama = nixos.config.systemd.services.ollama;
              devices = [ "sys-module-nvidia.device" "sys-module-nvidia_uvm.device" ];
              units = map (d: nixos.config.systemd.units.${d}) devices;
              retrigger = nixos.config.systemd.services.ollama-nvidia-udev-retrigger;
            in
            # INVARIANT: Ollama orders after the NVIDIA module device units and
            # udev tags those module uevents, or the boot-time GPU race returns.
            assert nixpkgs.lib.all (d: builtins.elem d ollama.after && builtins.elem d ollama.wants) devices;
            assert nixpkgs.lib.all (u: u.overrideStrategy == "asDropin") units;
            # INVARIANT: a live switch re-triggers already-loaded modules before Ollama.
            assert (builtins.elem "ollama.service" retrigger.before && retrigger.restartTriggers != [ ]);
            assert nixpkgs.lib.hasInfix ''KERNEL=="nvidia|nvidia_uvm", TAG+="systemd"'' nixos.config.services.udev.extraRules;
            pkgs.runCommand "check-module-ollama-eval" { } ''
              grep -q 'udevadm trigger --action=change "$m"' ${retrigger.serviceConfig.ExecStart}
              if grep -q -- '--settle' ${retrigger.serviceConfig.ExecStart}; then echo "retrigger must not --settle"; exit 1; fi
              for f in ${nixpkgs.lib.concatMapStringsSep " " (d: "${nixos.config.systemd.units.${d}.unit}/${d}") devices}; do
                grep -qx 'JobRunningTimeoutSec=30' "$f" || { echo "$f: missing timeout"; exit 1; }
              done
              echo "tesla-inference module with ollama.enable evaluates:"
              # WHY: discard string context so the check only evaluates the system;
              # keeping it would make this check build the whole NixOS closure.
              echo "${builtins.unsafeDiscardStringContext nixos.config.system.build.toplevel.drvPath}"
              touch $out
            '';
        };
      }
    ) // {
      # Overlays for use in other flakes (system-independent)
      inherit overlays;

      # NixOS modules (system-independent)
      nixosModules = {
        tesla-inference = import ./modules/tesla-inference.nix;
        default = self.nixosModules.tesla-inference;

        # Deprecated: redirect to tesla-inference with warning
        gpu-monitoring = { lib, ... }: {
          imports = [ self.nixosModules.tesla-inference ];
          warnings = [ "nixosModules.gpu-monitoring is deprecated. Use nixosModules.tesla-inference with monitoring.enable = true instead." ];
        };
        ollama-cuda-service = { lib, ... }: {
          imports = [ self.nixosModules.tesla-inference ];
          warnings = [ "nixosModules.ollama-cuda-service is deprecated. Use nixosModules.tesla-inference with ollama.enable = true instead." ];
        };
      };

      # Templates for easy setup
      templates = {
        tesla-p40 = {
          path = ./examples/tesla-p40;
          description = "Tesla P40 inference configuration template";
        };
        tesla-p40-binaries = {
          path = ./examples/tesla-p40-binaries;
          description = "Tesla P40 inference configuration using official ollama binaries";
        };
        modern-gpu = {
          path = ./examples/modern-gpu;
          description = "Modern GPU inference configuration template";
        };
      };
    };
}
