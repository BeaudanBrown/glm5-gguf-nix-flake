# llm-download <profile> — fetch a profile's pinned GGUF files from Hugging Face.
#
# Files go to $MODELS_DIR/gguf/<profile>/. Every profile pins a revision;
# unpinned downloads are refused. Extra arguments are passed to `hf download`.

case "${1:-}" in
  -h|--help|"")
    echo "Usage: llm-download <profile> [hf download args...]"
    echo ""
    list_profiles
    [ -n "${1:-}" ]; exit $? ;;
esac

load_profile "$1"
shift
check_enabled

for v in MODEL_REPO MODEL_REVISION MODEL_FILE; do
  if [ -z "${!v:-}" ]; then
    red "ERROR: profile '$PROFILE' does not set $v."
    exit 1
  fi
done
if [ -n "${LORA_FILE:-}" ] && { [ -z "${LORA_REPO:-}" ] || [ -z "${LORA_REVISION:-}" ]; }; then
  red "ERROR: profile '$PROFILE' sets LORA_FILE without LORA_REPO and LORA_REVISION."
  exit 1
fi

mkdir -p "$MODEL_DIR"
blue "=== llm-download: $PROFILE ==="
echo "  Into: $MODEL_DIR"
echo ""

green "Model: $MODEL_REPO@${MODEL_REVISION:0:10}  ($MODEL_INCLUDE)"
hf download "$MODEL_REPO" \
  --revision "$MODEL_REVISION" \
  --include "$MODEL_INCLUDE" \
  --local-dir "$MODEL_DIR" \
  "$@"

if [ -n "${LORA_FILE:-}" ]; then
  echo ""
  green "LoRA:  $LORA_REPO@${LORA_REVISION:0:10}  ($LORA_FILE)"
  hf download "$LORA_REPO" \
    --revision "$LORA_REVISION" \
    --include "$LORA_FILE" \
    --local-dir "$MODEL_DIR" \
    "$@"
fi

# Unsloth's mainline-layout files are published as *.gguf_file so tools don't
# mix them up with the Unsloth-layout files. Link them under a .gguf name.
case "$MODEL_FILE" in
  *.gguf_file)
    ln -sfn "$(basename "$MODEL_FILE")" "$MODEL_PATH"
    echo "Linked $MODEL_PATH"
    ;;
esac

echo ""
green "Done. Start the server with: llm-serve $PROFILE"
