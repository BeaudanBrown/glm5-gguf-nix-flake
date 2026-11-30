# llm-serve <profile> — start llama-server for a model profile.
#
# Reads profiles/<profile>.env, pins the server to the profile's GPUs, writes
# a pi provider entry to $PI_CODING_AGENT_DIR/models.json and execs
# llama-server. Binds to 127.0.0.1 unless HOST is set (llm-tailscale-up users
# set HOST to the Tailscale IP or 0.0.0.0).
#
# Any profile key can be overridden from the environment, e.g.
#   CTX_SIZE=65536 GPUS=1 llm-serve qwen27b-pi
#
# DRY_RUN=1 prints the resolved command and a VRAM estimate without starting.

usage() {
  echo "Usage: llm-serve <profile>"
  echo ""
  list_profiles
}

case "${1:-}" in
  -h|--help|"") usage; [ -n "${1:-}" ]; exit $? ;;
esac

load_profile "$1"
check_enabled

if [ ! -f "$MODEL_PATH" ] && [ "${DRY_RUN:-0}" != "1" ]; then
  red "ERROR: model file not found: $MODEL_PATH"
  echo "Download it with: llm-download $PROFILE"
  exit 1
fi
if [ -n "$LORA_PATH" ] && [ ! -f "$LORA_PATH" ] && [ "${DRY_RUN:-0}" != "1" ]; then
  red "ERROR: LoRA file not found: $LORA_PATH"
  echo "Download it with: llm-download $PROFILE"
  exit 1
fi

# ── GPU selection ───────────────────────────────────────────────────────
# GPUS (explicit list) wins. Otherwise keep CUDA_VISIBLE_DEVICES from SLURM,
# or take the first GPU_COUNT devices.
if [ -n "${GPUS:-}" ]; then
  export CUDA_VISIBLE_DEVICES="$GPUS"
elif [ -z "${CUDA_VISIBLE_DEVICES:-}" ]; then
  CUDA_VISIBLE_DEVICES=$(seq -s, 0 $(( GPU_COUNT - 1 )))
  export CUDA_VISIBLE_DEVICES
fi

# ── Server binary ───────────────────────────────────────────────────────
if command -v llama-server >/dev/null 2>&1; then
  SERVER=(llama-server)
elif command -v llama >/dev/null 2>&1; then
  SERVER=(llama serve)
else
  red "ERROR: neither llama-server nor llama is on PATH."
  exit 1
fi

CMD=(
  "${SERVER[@]}"
  -m "$MODEL_PATH"
  --alias "$MODEL_ALIAS"
  --host "$HOST"
  --port "$PORT"
  --ctx-size "$(( CTX_SIZE * PARALLEL ))"
  --parallel "$PARALLEL"
  --batch-size "$BATCH_SIZE"
  --ubatch-size "$UBATCH_SIZE"
  --threads "$THREADS"
  --threads-batch "$THREADS_BATCH"
  --flash-attn auto
  --cache-type-k "$CACHE_TYPE_K"
  --cache-type-v "$CACHE_TYPE_V"
  --metrics
  --fit on
)
[ -n "$LORA_PATH" ] && CMD+=(--lora "$LORA_PATH")
[ -n "${CHAT_TEMPLATE_KWARGS:-}" ] && CMD+=(--chat-template-kwargs "$CHAT_TEMPLATE_KWARGS")
mapfile -t _sampling < <(sampling_args)
CMD+=("${_sampling[@]}")
# shellcheck disable=SC2206  # word splitting is intended for these flag strings
[ -n "${SERVER_ARGS:-}" ] && CMD+=($SERVER_ARGS)
# shellcheck disable=SC2206
[ -n "${EXTRA_ARGS:-}" ] && CMD+=($EXTRA_ARGS)

# ── Summary ─────────────────────────────────────────────────────────────
blue "=== llm-serve: $PROFILE ==="
echo "  $DESCRIPTION"
echo ""
echo "  Model:     $MODEL_PATH"
[ -n "$LORA_PATH" ] && echo "  LoRA:      $LORA_PATH"
echo "  Alias:     $MODEL_ALIAS"
echo "  GPUs:      CUDA_VISIBLE_DEVICES=$CUDA_VISIBLE_DEVICES"
echo "  Listen:    http://$HOST:$PORT/v1"
echo "  Context:   $CTX_SIZE per slot x $PARALLEL slot(s)"
echo "  KV cache:  K=$CACHE_TYPE_K V=$CACHE_TYPE_V"
if [ -n "${EST_WEIGHTS_GB:-}" ]; then
  est=$(( EST_WEIGHTS_GB + ${EST_KV_GB:-0} * PARALLEL + ${EST_COMPUTE_GB:-0} ))
  avail=$(( GPU_COUNT * 48 ))
  echo "  VRAM est.: ~${est} GB (weights ${EST_WEIGHTS_GB} + KV ${EST_KV_GB:-?}x$PARALLEL + compute ${EST_COMPUTE_GB:-?}) of ${avail} GB on $GPU_COUNT L40S"
  if [ "$est" -gt "$avail" ]; then
    yellow "  WARNING: estimate exceeds VRAM; --fit will offload to CPU (slower)."
  fi
fi
echo ""
echo "  ${CMD[*]}"
echo ""

if [ "${DRY_RUN:-0}" = "1" ]; then
  yellow "DRY_RUN=1: not starting the server or writing pi config."
  exit 0
fi

write_pi_config
green "pi provider written to $PI_CODING_AGENT_DIR/models.json"
echo "  In another shell on this node:"
echo "    pi --model $(pi_provider_id)/$MODEL_ALIAS"
echo ""

exec "${CMD[@]}"
