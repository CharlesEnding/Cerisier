# Edge0-145B-q3k on the remote machine (Strata engine)

Set up 2026-11-13. Model: https://huggingface.co/Edge0/Edge0-145B-q3k

## Client access (from laptops)

- Base URL: `http://192.168.1.6:8000/v1` (OpenAI: `/v1/chat/completions`, `/v1/responses`; Anthropic: `/v1/messages`)
- Model name: `edge0_145b`
- Auth: `Authorization: Bearer <token>` or `x-api-key: <token>`. Without a valid token the server returns 401.
- Token: on this laptop in `~/.edge0_token`; on the remote in `~/edge0/api-token`. Not stored in this file.
- Plain HTTP on the LAN only; do not expose port 8000 beyond it.
- Thinking counts against `max_tokens`, so use a large limit. Server default level is `low` (set with `--reasoning-effort low` above); a request's own `reasoning_effort` overrides it.
- Levels: `none` (also `chat_template_kwargs.enable_thinking=false`) = no thinking, `low`, `medium`, and `high`/`xhigh`/`max` (all map to `xhigh`, the model's original default). The levels come from Qwen3.8-Flash-Next's chat template, which adds a reasoning-effort line to the system prompt; the server default is set per config in Strata, a request overrides it. One coding prompt, one run each: none 0.8k tokens / 14 s, low 2.7k / 42 s, medium 6.0k / 94 s, high 13.4k / 237 s. Medium varied between runs (2.8k in a later run).
- Concurrent requests queue (no 429).
- Images are supported (enabled 2026-11-15, see "Vision" below). Use `reasoning_effort: none` or a large `max_tokens`, as thinking can use the whole budget.
- Request fields that were accepted without a 400 in a non-streaming test: `reasoning_effort`, `chat_template_kwargs`, `stream_options`, `parallel_tool_calls`, `prompt_cache_key`. Other model names than `edge0_145b` were not tested.

```
curl http://192.168.1.6:8000/v1/chat/completions \
  -H "Authorization: Bearer $(cat ~/.edge0_token)" -H 'content-type: application/json' \
  -d '{"model":"edge0_145b","messages":[{"role":"user","content":"hi"}],"max_tokens":500}'
```

## Zed

One provider with one model entry is enough. Setting `reasoning_effort` on the model makes Zed show a combobox for switching the level, so separate providers or entries per level are not needed (confirmed in Zed by the user).

```json
"language_models": {
  "openai_compatible": {
    "Edge0": {
      "api_url": "http://192.168.1.6:8000/v1",
      "available_models": [{
        "name": "edge0_145b",
        "display_name": "Edge0 145B",
        "max_tokens": 262144,
        "max_output_tokens": 32768,
        "max_completion_tokens": 32768,
        "reasoning_effort": "low",
        "capabilities": { "tools": true, "images": false, "parallel_tool_calls": false, "prompt_cache_key": false, "interleaved_reasoning": true }
      }]
    }
  }
},
"agent": { "default_model": { "provider": "Edge0", "model": "edge0_145b" } }
```

- API key: enter the contents of `~/.edge0_token` in Zed's provider settings, or set `EDGE0_API_KEY` for Zed's environment. Not stored in `settings.json`.
- Use `high` sparingly: it is the model's maximum level (about 13k tokens / 4 minutes for one function in the test above); raise `max_completion_tokens` (e.g. 65536) if you use it.

## What runs where

- `edge0-infer serve` (built with the `cpu` preset; it has no GPU backend and does not need one for this model) starts `edge0-strata` on a loopback port and proxies requests to it. Strata is the engine; llama.cpp (pinned commit `3cf03257f219afbe7334045ff7c6a06ac68c627d`) is only used as the ggml library at build time. Stock llama.cpp cannot run this model.
- Service: systemd user unit `~/.config/systemd/user/edge0.service` on the remote, restart on failure, linger enabled so it starts at boot.
  - `systemctl --user status|restart|stop edge0`
  - `journalctl --user -u edge0 -f`
  - Restart reloads the model in about 20 s.
- Command in the unit: `edge0-infer serve --model ~/models/Edge0-145B-q3k --host 0.0.0.0 --port 8000 --api-key-file ~/edge0/api-token --strata-arg --reasoning-effort --strata-arg low --context 262144 --strata-arg --kv-resident --strata-arg 65536`
- Do not run `edge0-infer chat` or a second instance while the service is up (the model uses about 23.5 GiB of the 24 GiB VRAM).

## Paths on the remote (user `christian`)

- Repo: `~/edge0/repo` (clone of github.com/Edge0-AI/Edge0)
  - Engine: `~/edge0/repo/edge0-strata/build/strata`, venv `~/edge0/repo/edge0-strata/.venv`
  - Server: `~/edge0/repo/edge0-infer/build/cpu/bin/edge0-infer`
- Model: `~/models/Edge0-145B-q3k` (about 99 GB on disk)
- Logs from the install: `~/edge0/*.log`
- CUDA 13.0 toolkit (user install, no root): `~/cuda-13.0`
- User-level tools (uv, cmake, ninja, hf): `~/.local/bin`

## Build notes

- The machine had only CUDA 12.x and cmake 3.22; edge0-strata needs CUDA 13 and cmake 3.24+, so both were installed under the home directory (sudo needs a password).
- edge0-strata was built with `-DCMAKE_CUDA_ARCHITECTURES=86` (RTX 3090). The docs only report benchmarks on Blackwell/Ada cards, but the 3090 built and loads fine.
- Only the `strata` target is built, as the docs instruct. The `.venv` is made with `uv`.

## Vision

- `mmproj-BF16.gguf` (0.9 GB, added to the HF repo after our first download) is in `~/models/Edge0-145B-q3k`.
- `strata-vision` (CPU encoder, no VRAM) was built from `~/edge0/repo/edge0-strata/tools/vision` (`cmake -S tools/vision -B build-vision -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLAMA_DIR=third_party/llama.cpp -DSTRATA_PORTABLE=OFF`, then `--target strata-vision`) and copied to `edge0-strata/build/strata-vision`.
- `edge0-infer serve` builds the engine config from the template `~/edge0/repo/edge0-strata/edge0/models/edge0-145b.json`, not from the model folder's `model.json`, so the `vision` section was added there (uses `${STRATA_DIR}`, `${MODEL_DIR}`, `gpu: false`, `max_tokens: 1024`). Backup: `~/edge0/edge0-145b.template.bak`. A `git pull` in the repo will conflict with or overwrite it.
- Log shows `images on` after start. Tested with a red-square PNG via `image_url` data URL: correct answer; VRAM 23.8 GiB.

## Download size

The repo is about 105 GB, not the 41 GB quoted in the model card's speed section (that figure is only the experts).

| File | Size |
|---|---|
| `ple-fp8.gguf` (per-layer embeddings, memory-mapped) | 51.2 GB |
| `experts.bin` | 40.1 GB |
| `model-skeleton.gguf` | 6.0 GB |
| `latent_dense_q8.bin` (default `du=q8`) | 3.7 GB |
| `latent_dense_q4.bin` (only for `du=q4`) | 2.0 GB |
| `dense.bin` | 1.5 GB |
| `mtp/` (speculative decoding draft) | 0.8 GB |

## Measured results

- Model loads in about 20 s after the first load; VRAM used about 23.5 GiB.
- Decode about 49-53 tok/s on short prompts, with speculative drafting (47 of 67 draft tokens accepted in one test). Prefill about 66 tok/s on a 66-token prompt (small sample, not a real prefill benchmark).
- Context is 262144 tokens (the model's trained maximum; the default was 131072). The launch template fixes `--kv int8`, and `--strata-arg --kv` is rejected, so `--kv-resident 65536` streams the KV beyond 65536 cells per layer from pinned RAM instead. After the change: loads in about 25 s, VRAM 23.6-23.9 GiB, decode about 57-62 tok/s on a short prompt, a 40k-token prompt prefilled in about 29 s. Prompts past 65536 tokens were not tested. The previous unit is saved at `~/edge0/edge0.service.bak` on the remote.
- `--kv k8v4` or `q4_0` (smaller KV) would need editing the template `edge0-strata/edge0/models/edge0-145b.json` on the remote; not done.

## Not done / ideas

- `--model-option ple-io=ram` (loads the 51 GB embedding table into RAM; the machine has 94 GB) not tried; default is `direct` (read from disk on demand).
- `--strata-arg` tuning (`--pool-workers`, `--pcie-mode`, `--pcie-frac`, `--vram-reserve-mib`, `--kv-resident`) not tried.
- `ufw` status could not be checked (needs root).
- Not yet checked: the custom harness's request fields, streaming and tool-call requests against the Strata-forwarded endpoints (the native-server docs say unknown fields get a 400; Strata's own rules apply for this model).
