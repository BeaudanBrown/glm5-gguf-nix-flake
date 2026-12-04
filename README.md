# HPC LLM Test Environment

Serve open-weight models with llama.cpp on HPC L40S nodes (no root required),
and try coding tasks against them by hand with the
[pi](https://github.com/numtide/llm-agents.nix) coding agent on the same node.
Each model is a **profile**: one env file that pins the weights, GPUs, port,
context, sampling and pi settings.

```
  HPC SLURM node (L40S, Ada)
  ┌──────────────────────────────────────────────────────────────┐
  │  tmux pane 1                     tmux pane 2                 │
  │  llm-serve qwen27b-pi  ◀──────── pi --model local-qwen27b-pi/│
  │  llama-server :8081    127.0.0.1    qwen3.8-27b-pi           │
  │  GPU 0                                                       │
  │                                                              │
  │  llm-serve inkling2-mini ◀────── pi --model local-inkling2-  │
  │  llama-server :8082                 mini/inkling-2-mini      │
  │  GPU 1   (GPUS=1)                                            │
  └──────────────────────────────────────────────────────────────┘
     optional: llm-tailscale-up + HOST=<ts ip> for remote clients
```

## Profiles

| Profile | Model | GPUs | Context | Port | Notes |
|---|---|---|---|---|---|
| `qwen27b-pi` | Qwen3.8-27B Q8_0 + [pi LoRA](https://huggingface.co/harness-hub/Qwen3.8-27B-pi-adapted-GGUF) | 1 | 128K, 1 slot | 8081 | Thinking off. Context checkpoints on (hybrid model). |
| `inkling2-mini` | [Inkling 2 Mini](https://huggingface.co/unsloth/Inkling-2-Mini-GGUF) UD-Q8_K_XL, mainline layout | 1 | 128K, 1 slot | 8082 | pi's thinking level sets `reasoning_effort`. Text only. |
| `qwen4-35b` | Qwen4-35B-A3B UD-Q4_K_XL, n-gram table in RAM | 1 | 128K, 1 slot | 8083 | Needs llama.cpp b12973+. Thinking via `reasoning_effort`. |
| `glm5` | GLM-5.3-Flash UD-IQ4_XS | 4 | 64K, 2 slots | 8080 | Baseline. Mainline `glm5-next` support; see GPU checklist. |

Caveats:

- **Pi adapter:** its reported scores (SWE-bench Pro 39% → 65%) come from vLLM at BF16 with 64K context. The GGUF/llama.cpp path and context above 64K are not validated by its authors.
- **Inkling 2 Mini:** the model card warns of long reasoning loops when debugging, so the pi entry caps output at 32K tokens. Inkling's compute buffer at 128K is an extrapolation; check VRAM on first load.

## Requirements

- Nix with flakes (installed via [nixsa](https://github.com/numtide/nixsa) on HPC)
- NVIDIA L40S GPUs (the CUDA build targets sm_89 only)
- Optional: a Tailscale/Headscale auth key for remote access

## Quick start

```bash
# 1. Login node: get a GPU shell sized for the profile
./scripts/slurm-interactive.sh qwen27b-pi

# 2. Inside it (tmux new -s llm)
llm-download qwen27b-pi          # first time only (~29 GB)
llm-serve qwen27b-pi             # pane 1; writes the pi provider entry

# 3. Pane 2, same node
nix develop
pi --model local-qwen27b-pi/qwen3.8-27b-pi
```

Preview any profile without a GPU or downloads:

```bash
DRY_RUN=1 llm-serve inkling2-mini
```

### Two models side by side

On a 2-GPU allocation, pin each server to its own GPU:

```bash
./scripts/slurm-interactive.sh qwen27b-pi --gres=gpu:L40S:2
GPUS=0 llm-serve qwen27b-pi       # pane 1, port 8081
GPUS=1 llm-serve inkling2-mini    # pane 2, port 8082
pi                                # pane 3; /model switches between them
```

There is no supervisor or queue: each `llm-serve` is one foreground process.

### Batch jobs

`pi` is interactive, so batch jobs only serve:

```bash
mkdir -p logs
sbatch scripts/slurm-batch.sh qwen27b-pi
sbatch --gres=gpu:L40S:4 --cpus-per-task=96 --mem=512G scripts/slurm-batch.sh glm5

# then attach next to the server and run pi:
srun --jobid <jobid> --overlap --pty bash
cd <project> && nix develop
pi --model local-qwen27b-pi/qwen3.8-27b-pi
```

`sbatch` reads `#SBATCH` lines before the script runs, so the script defaults
fit the 1-GPU profiles; pass larger resources on the command line as above.
Set `USE_TAILSCALE=1` to also join the tailnet and bind to the Tailscale IP.

## Commands

All are on `$PATH` inside `nix develop`, and also available with `nix run`:

| Command | `nix run` | Description |
|---|---|---|
| `llm-download <profile>` | `.#download` | Fetch the profile's pinned GGUF files (and LoRA) into `cache/gguf/<profile>/` |
| `llm-serve <profile>` | `.#serve` | Start llama-server; `DRY_RUN=1` prints the command and a VRAM estimate |
| `llm-health [profile]` | `.#health` | Health, slots and throughput metrics |
| `pi` | `.#pi` | Coding agent; config in project-local `.pi-agent/` |
| `llm-tailscale-up` / `-down` | `.#tailscale-up` / `-down` | Optional userspace Tailscale (no root) |

`llm-serve` binds `127.0.0.1` by default. To serve tailnet clients, run
`llm-tailscale-up` then `HOST=<tailscale ip> llm-serve <profile>`, and use
`scripts/connect.sh` from your machine.

### Overrides

Any profile key can be overridden from the environment or `.env`, e.g.
`CTX_SIZE=65536 llm-serve qwen27b-pi` or `CACHE_TYPE_K=q8_0 CACHE_TYPE_V=q8_0`.
Useful keys: `GPUS`, `HOST`, `PORT`, `CTX_SIZE`, `PARALLEL`, `CACHE_TYPE_K/V`,
`THREADS`, `THREADS_BATCH`, `EXTRA_ARGS`, `MODEL_PATH`.

## Adding a profile

Copy an existing file in `profiles/` to `profiles/<name>.env`. No flake rebuild
is needed. Keys (see `scripts/lib-profile.sh` for the full list):

| Key | Purpose |
|---|---|
| `DESCRIPTION` | One line shown by the commands |
| `DISABLED` | If set, commands refuse the profile (reason text); `LLM_FORCE=1` overrides |
| `MODEL_REPO`, `MODEL_REVISION`, `MODEL_FILE` | Hugging Face repo, **pinned commit**, and the file to load (first shard for split models) |
| `MODEL_INCLUDE` | Download glob when it differs from `MODEL_FILE` (split models) |
| `LORA_REPO`, `LORA_REVISION`, `LORA_FILE` | Optional LoRA adapter, passed with `--lora` |
| `MODEL_ALIAS` | Model ID served and registered with pi |
| `GPU_COUNT`, `PORT`, `CTX_SIZE`, `PARALLEL`, `CACHE_TYPE_K/V` | Server shape; `CTX_SIZE` is per slot |
| `SAMPLING` | JSON of `temperature`, `top_p`, `top_k`, `min_p`, `presence_penalty`, `repeat_penalty`; used as server defaults and pi `samplingParams` |
| `CHAT_TEMPLATE_KWARGS` | JSON for `--chat-template-kwargs` |
| `SERVER_ARGS` | Extra llama-server flags the model needs |
| `PI_REASONING`, `PI_MAX_TOKENS`, `PI_THINKING_LEVEL_MAP`, `PI_COMPAT` | pi `models.json` fields |
| `EST_WEIGHTS_GB`, `EST_KV_GB`, `EST_COMPUTE_GB` | Rough VRAM estimate for `DRY_RUN` |
| `JOB_CPUS`, `JOB_MEM`, `JOB_TIME` | `slurm-interactive.sh` resources |

Pin a commit with
`curl -s https://huggingface.co/api/models/<repo> | jq -r .sha`. Note in a
comment where each sampling value comes from.

## llama.cpp and pi versions

- **llama.cpp:** mainline release tag `b12973`, built from its own Nix
  expressions against this flake's nixpkgs, CUDA for sm_89, web UI off (the web
  UI build exhausts nixsa's sandbox file descriptors). nixpkgs-unstable ships
  b12359, which predates Inkling 2 Mini support (b12611+). Bump the tag in
  `flake.nix` and run `nix flake lock --update-input llama-cpp`.
- **pi:** from [`numtide/llm-agents.nix`](https://github.com/numtide/llm-agents.nix).
  The input does not follow our nixpkgs, so `cache.numtide.com` serves a
  prebuilt binary (`nix develop --accept-flake-config`, or add the cache to
  your nix.conf). Without the cache pi builds from source.

## Renamed in this version

The project was GLM-5 specific. Commands are now `llm-*` (no `glm5-*` aliases):
`glm5-serve` → `llm-serve <profile>`, `glm5-health` → `llm-health`,
`glm5-tailscale-up/down` → `llm-tailscale-up/down`,
`download-glm53-flash` → `llm-download glm5`. `run.sh` was removed. The default
tailnet name is now `hpc-llm`; set `TS_HOSTNAME=hpc-glm5` in `.env` to keep the
old one. The server now binds `127.0.0.1` unless `HOST` is set.

## Tailscale userspace mode

Tailscale is optional. It runs in **userspace networking mode**: no root, no
kernel modules, no `/dev/net/tun`, works inside SLURM allocations, and state
persists in `.tailscale-state/`. Inbound connections need the server bound to
the Tailscale IP (`HOST=...`).

## Files

```
flake.nix                  llama.cpp (mainline pin), pi, llm-* commands, devShell
profiles/*.env             one file per model
scripts/lib-profile.sh     shared profile loading + pi config generation
scripts/llm-serve.sh       llm-serve
scripts/llm-download.sh    llm-download
scripts/health-check.sh    llm-health
scripts/start-tailscale.sh / stop-tailscale.sh
scripts/slurm-interactive.sh <profile>
scripts/slurm-batch.sh <profile>
scripts/connect.sh         run on your machine to test a tailnet endpoint
nixsa-gpu-setup.sh         NVIDIA device passthrough for nixsa
config/client-openai.env   OpenAI-compatible client settings for remote tools
```

## Router mode: serve to the tailnet (T3 on grill)

One llama-server in router mode serves every 1-GPU profile on port 8090. A
client chooses a model by its alias (`qwen3.8-27b-pi`, `inkling-2-mini`), the
router loads that model (one at a time; switching takes about a minute) and
every request must carry the API key.

```bash
# .env on M3 (chmod 600):
#   LLM_API_KEY=<same value as grill's pi/local_llm_api>
#   TS_AUTHKEY=<headscale preauth key>    # first login only
#   TS_HOSTNAME=hpc-llm
mkdir -p logs
sbatch scripts/slurm-batch.sh --router
tail -f logs/llm-<jobid>.out
```

- Tailnet URL: `http://hpc-llm.lan:8090/v1`. Userspace Tailscale forwards
  tailnet connections to loopback, so the router never binds a public address.
- Auto-shutdown: after the first request, `IDLE_TIMEOUT_MIN` (default 60)
  minutes without activity stop the router and end the job; `--time` (8 h)
  caps it regardless. Activity is a load or a request (token counters moving).
- `DRY_RUN=1 llm-router` prints the generated presets.
- On the node itself, `llm-router` also writes an `hpc` provider for the local
  `pi`.
