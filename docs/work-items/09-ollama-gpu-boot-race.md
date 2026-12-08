# 09 - Ollama GPU discovery loses boot-time race with NVIDIA driver

Status: `in-progress`
Branch: `fix/ollama-gpu-boot-race`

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

## Validation

- New flake check evaluating a NixOS configuration with
  `tesla-inference.ollama.enable = true` (evaluation only, no build).
- `nix flake check`.
