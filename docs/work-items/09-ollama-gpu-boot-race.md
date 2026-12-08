# 09 - Ollama GPU discovery loses boot-time race with NVIDIA driver

Status: `done`
Branch: `fix/ollama-gpu-boot-race` (#29), `fix/ollama-nvidia-device-units`

## Problem

Ollama discovers GPUs once at service startup and caches the result for the
life of the process. The NVIDIA kernel module is loaded by udev PCI modalias
during boot, so `/dev/nvidia*` nodes can appear *after* `ollama.service`
starts (the unit only has `After=network.target`).

Observed on a Tesla P40 host (emerald, nix-clan-homelab): ollama ran
discovery in the same second NVRM loaded, found no GPU, and served CPU-only
inference for days despite a healthy driver (`nvidia-smi` fine) and a
working CUDA runner (manual `ollama serve` discovered `Tesla P40`,
`compute=6.1`, `libdirs=ollama,cuda_v12`, 24 GiB VRAM).

## Fix

Add a bounded wait for `/dev/nvidiactl` and `/dev/nvidia-uvm` in
`systemd.services.ollama.preStart` before `ollama serve` runs. On timeout,
warn and start anyway (preserves today's CPU-only fallback when the driver
is genuinely broken). Timeout configurable via a new
`tesla-inference.ollama.gpuDeviceWaitTimeout` option (default 30s, 0
disables).

### Follow-up: systemd device units instead of polling

The first fix polled for the nodes in `preStart`. It now uses systemd
ordering: a udev rule tags the `nvidia` and `nvidia_uvm` module uevents
(`SUBSYSTEM=="module"`) with `TAG+="systemd"`, creating
`sys-module-nvidia.device` and `sys-module-nvidia_uvm.device`. systemd marks
a device active only after udev finishes its event, including the NixOS
`RUN+=` rules that `mknod` `/dev/nvidiactl` and `/dev/nvidia-uvm`, so
`Wants=` + `After=` on both units replaces the loop. Both modules are
waited on because their uevents are siblings and udev may process them in
parallel. `gpuDeviceWaitTimeout` keeps its meaning by setting
`JobRunningTimeoutSec=` on the device units (drop-in); `Wants=` lets Ollama
start CPU-only if the job times out. Verified on emerald: with the rule,
both units show `active (plugged)` for `/sys/module/nvidia{,_uvm}`.

## Validation

- `checks.module-ollama-eval` evaluates a NixOS configuration with
  `tesla-inference.ollama.enable = true` and asserts the udev tag, Ollama's
  ordering on both device units, and the drop-in timeout.
- `nix flake check`.
