# lib-profile.sh — shared helpers for the llm-* commands.
#
# Not executable on its own: flake.nix prepends this file to each llm-*
# script. Profiles live in $LLM_PROFILES_DIR (default: ./profiles) as
# bash-sourceable files, so they can be edited without rebuilding the flake.

PROJECT_DIR="${PROJECT_DIR:-$PWD}"
MODELS_DIR="${MODELS_DIR:-$PROJECT_DIR/cache}"
LLM_PROFILES_DIR="${LLM_PROFILES_DIR:-$PROJECT_DIR/profiles}"
PI_CODING_AGENT_DIR="${PI_CODING_AGENT_DIR:-$PROJECT_DIR/.pi-agent}"
export PROJECT_DIR MODELS_DIR LLM_PROFILES_DIR PI_CODING_AGENT_DIR

red()    { printf '\033[1;31m%s\033[0m\n' "$*"; }
green()  { printf '\033[1;32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[1;33m%s\033[0m\n' "$*"; }
blue()   { printf '\033[1;34m%s\033[0m\n' "$*"; }

# Every key a profile may set. A key already set in the environment wins
# over the profile, so `CTX_SIZE=32768 llm-serve qwen27b-pi` works.
PROFILE_KEYS=(
  DESCRIPTION DISABLED
  MODEL_ALIAS MODEL_REPO MODEL_REVISION MODEL_FILE MODEL_INCLUDE MODEL_SUBDIR
  LORA_REPO LORA_REVISION LORA_FILE
  GPU_COUNT GPUS HOST PORT CTX_SIZE PARALLEL BATCH_SIZE UBATCH_SIZE
  CACHE_TYPE_K CACHE_TYPE_V THREADS THREADS_BATCH
  SAMPLING CHAT_TEMPLATE_KWARGS SERVER_ARGS EXTRA_ARGS
  PI_REASONING PI_MAX_TOKENS PI_THINKING_LEVEL_MAP PI_COMPAT
  EST_WEIGHTS_GB EST_KV_GB EST_COMPUTE_GB
  JOB_CPUS JOB_MEM JOB_TIME
)

list_profiles() {
  echo "Available profiles (in $LLM_PROFILES_DIR):"
  local f name desc
  for f in "$LLM_PROFILES_DIR"/*.env; do
    [ -e "$f" ] || continue
    name=$(basename "$f" .env)
    desc=$(sed -n 's/^DESCRIPTION="\(.*\)"$/\1/p' "$f" | head -1)
    if grep -q '^DISABLED=' "$f"; then
      printf '  %-16s %s [disabled]\n' "$name" "$desc"
    else
      printf '  %-16s %s\n' "$name" "$desc"
    fi
  done
}

# load_profile <name>: source profiles/<name>.env, keep environment overrides,
# apply defaults and derive MODEL_PATH / LORA_PATH.
load_profile() {
  local name="${1:-${LLM_PROFILE:-}}"
  if [ -z "$name" ]; then
    red "ERROR: no profile given."
    list_profiles
    exit 2
  fi
  local file="$LLM_PROFILES_DIR/$name.env"
  if [ ! -f "$file" ]; then
    red "ERROR: unknown profile '$name' ($file not found)."
    list_profiles
    exit 2
  fi

  local k
  local -A saved=()
  for k in "${PROFILE_KEYS[@]}"; do
    if [ -n "${!k+x}" ]; then saved[$k]="${!k}"; fi
  done
  # shellcheck source=/dev/null
  source "$file"
  for k in "${!saved[@]}"; do printf -v "$k" '%s' "${saved[$k]}"; done

  PROFILE="$name"
  : "${MODEL_ALIAS:=$PROFILE}"
  : "${MODEL_INCLUDE:=$MODEL_FILE}"
  : "${MODEL_SUBDIR:=$PROFILE}"
  : "${GPU_COUNT:=1}"
  : "${HOST:=127.0.0.1}"
  : "${PORT:=8080}"
  : "${CTX_SIZE:=65536}"
  : "${PARALLEL:=1}"
  : "${BATCH_SIZE:=2048}"
  : "${UBATCH_SIZE:=512}"
  : "${CACHE_TYPE_K:=f16}"
  : "${CACHE_TYPE_V:=f16}"
  : "${SAMPLING:={\}}"
  : "${PI_REASONING:=false}"
  : "${PI_MAX_TOKENS:=32768}"
  : "${JOB_CPUS:=16}"
  : "${JOB_MEM:=96G}"
  : "${JOB_TIME:=24:00:00}"

  local cores
  cores=$(nproc 2>/dev/null || echo 8)
  : "${THREADS:=$(( cores / 2 ))}"
  : "${THREADS_BATCH:=$cores}"

  MODEL_DIR="$MODELS_DIR/gguf/$MODEL_SUBDIR"
  # Unsloth publishes some GGUFs as *.gguf_file; llm-download links them to *.gguf.
  if [ -z "${MODEL_PATH:-}" ]; then
    MODEL_PATH="$MODEL_DIR/${MODEL_FILE%.gguf_file}"
    case "$MODEL_FILE" in *.gguf_file) MODEL_PATH="$MODEL_PATH.gguf" ;; esac
  fi
  LORA_PATH=""
  if [ -n "${LORA_FILE:-}" ]; then
    # shellcheck disable=SC2034  # used by the scripts that include this file
    LORA_PATH="$MODEL_DIR/$LORA_FILE"
  fi
}

# Refuse disabled profiles unless LLM_FORCE=1.
check_enabled() {
  if [ -n "${DISABLED:-}" ]; then
    if [ "${LLM_FORCE:-0}" = "1" ]; then
      yellow "WARNING: profile '$PROFILE' is disabled: $DISABLED"
      yellow "Continuing because LLM_FORCE=1."
    else
      red "Profile '$PROFILE' is disabled: $DISABLED"
      echo "Set LLM_FORCE=1 to try it anyway."
      exit 3
    fi
  fi
}

pi_provider_id() { echo "local-$PROFILE"; }

# Write (or replace) this profile's provider in $PI_CODING_AGENT_DIR/models.json.
write_pi_config() {
  local cfg="$PI_CODING_AGENT_DIR/models.json"
  local base_url="http://127.0.0.1:$PORT/v1"
  mkdir -p "$PI_CODING_AGENT_DIR"
  [ -s "$cfg" ] || echo '{"$schema":"https://pi.dev/schemas/models.schema.json","providers":{}}' > "$cfg"

  local tmp
  tmp=$(mktemp "$cfg.XXXXXX")
  jq \
    --arg id "$(pi_provider_id)" \
    --arg name "HPC $PROFILE" \
    --arg url "$base_url" \
    --arg alias "$MODEL_ALIAS" \
    --argjson reasoning "$PI_REASONING" \
    --argjson ctx "$CTX_SIZE" \
    --argjson maxTokens "$PI_MAX_TOKENS" \
    --argjson sampling "$SAMPLING" \
    --argjson levels "${PI_THINKING_LEVEL_MAP:-null}" \
    --argjson compat "${PI_COMPAT:-null}" \
    '.providers[$id] = {
        name: $name,
        baseUrl: $url,
        api: "openai-completions",
        apiKey: "none",
        models: [
          ({ id: $alias, name: $alias, reasoning: $reasoning,
             contextWindow: $ctx, maxTokens: $maxTokens,
             samplingParams: $sampling }
           + (if $levels then { thinkingLevelMap: $levels } else {} end)
           + (if $compat then { compat: $compat } else {} end))
        ]
      }' "$cfg" > "$tmp"
  mv "$tmp" "$cfg"
}

# Convert the profile's SAMPLING JSON into llama-server flags.
sampling_args() {
  jq -r '
    def flag: {
      temperature: "--temp", top_p: "--top-p", top_k: "--top-k", min_p: "--min-p",
      presence_penalty: "--presence-penalty", repeat_penalty: "--repeat-penalty"
    }[.] // error("unsupported sampling key: \(.)");
    to_entries[] | (.key | flag), (.value | tostring)
  ' <<<"$SAMPLING"
}
