# Compute machine setup (as of 2026-12-19)

**Host:** christian-B550-EAGLE-WIFI6, Ubuntu 22.04, Ryzen 7 5800X, 94 GB RAM,
RTX 3090 24 GB (driver 580, CUDA 12.8 toolkit). One GPU, shared by two backends.

## Backends (only one can run at a time; both need nearly all 24 GB)
- **Edge0-145B-q3k** via strata: user service `edge0.service` (port 8000, API key file,
  model at ~/models/Edge0-145B-q3k). Enabled at boot, user linger on.
- **llama.cpp router**: user service `~/.config/systemd/user/llama.service` (port 8080).
  Router mode: `--models-preset ~/.config/llama/models-preset.ini --models-max 1`.
  Has `Conflicts=edge0.service` + `After=edge0.service`, so starting either stops the other.
  No [Install] section, so it is started by hand (`systemctl --user start llama`).
  To make it the boot default: add `[Install] WantedBy=default.target`,
  `disable edge0`, then `enable llama`.

## llama.cpp
- Source/build at ~/llama.cpp (CUDA, arch 86, flash-attn on); binaries on PATH via ~/.bashrc.
- Was build 10394 (Aug 2026). Now master ~b13499, which includes #35153 (Glimmer 1.5 vision/video).
- **Open item:** PR #35154 (hybrid SWA KV cache, adds `--cache-type-k/v-swa`) is NOT yet
  merged into the local build. Plan: `git checkout -b glimmer-swa; git fetch origin
  pull/35154/head:pr-35154; git merge --no-edit pr-35154`, rebuild, confirm
  `llama-server --help | grep -- -swa`. Until then the router rejects the preset
  (`option 'cache-type-k-swa' not recognized`). Fallback: delete the two `-swa` lines from
  the Glimmer preset (4-bit KV then applies to all layers; lower quality, tighter VRAM).

## Models (~/models/)
- **muse-glimmer-1.5** (preset id): mrfakename/Muse-Glimmer-1.5-30B-abliterated-GGUF in
  `muse-glimmer-1.5-30B-abliterated/`: `...abliterated-Q4_K_M.gguf`, Meta's
  `mmproj-...-INT4.gguf` (vision), `dflash-...-INT4-Q4_K.gguf` (DFlash2 drafter).
  Preset: ctx 204800, KV q4_1 (global) / f16 (SWA), `spec-type draft-dflash`,
  `spec-draft-n-max 15`, temp 1.0 / top-p 0.95 / top-k 64, `load-on-startup = true`.
  Q4_K_M chosen over the patched INT4 file to avoid re-rounded QAT tensors; costs ~1.2 GB VRAM.
- Also in the preset (from old scripts): `qwen3.6-35b-unc`, `qwen3.8-27b-unc`.
- Other GGUFs on disk: Qwen3.6-27B variants, Qwen3.6-35B, Glimmer 1.0 heretic Q6_K.

## Status / unverified
- Router not yet confirmed loading Glimmer. Still to check: VRAM headroom at 204800
  (raise toward 262144 if free; else add `no-mmproj-offload`), image requests together with
  DFlash (older builds returned HTTP 500), draft acceptance with the abliterated target.
- Router load/unload endpoints exist (`/models/load`); exact request format not verified.
- Router mode is labeled experimental upstream. Edge0 cannot be loaded by the router.

## Notes
- Legacy: ~/start-llama.sh (manual launch, port 8080). The Cerisier harness is obsolete
  on this machine (runs on the dev machine now); a harness will later talk to both backends.
- ~/llama-audit.sh is a read-only inventory script; output saved as ~/llama-audit-*.txt.
- User preference: give commands in small steps and save long build output to a file
  (e.g. `| tee ~/build.log`), since scrolling output has hidden failures before.