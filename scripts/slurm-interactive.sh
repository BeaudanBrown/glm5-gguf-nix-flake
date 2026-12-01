#!/usr/bin/env bash
# slurm-interactive.sh <profile> [srun args...] — request an interactive
# allocation sized for a profile and open a shell inside the Nix devShell.
#
# Usage (from the project root on the HPC login node):
#   ./scripts/slurm-interactive.sh qwen27b-pi
#   ./scripts/slurm-interactive.sh glm5 --time=4:00:00
#
# Resources come from the profile (GPU_COUNT, JOB_CPUS, JOB_MEM, JOB_TIME).
# The partition defaults to `gpu` and the GPU type to `L40S` (M3 names).
# Override with SLURM_PARTITION, SLURM_GPU_TYPE, SLURM_GPUS, SLURM_CPUS,
# SLURM_MEM, SLURM_TIME, SLURM_ACCOUNT, SLURM_QOS (in .env or the environment).
#
# Inside the shell, run the server in the background and pi in front, e.g.
# with tmux (tmux new -s llm):
#   llm-serve qwen27b-pi        # pane 1
#   pi --model local-qwen27b-pi/qwen3.8-27b-pi   # pane 2
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PROFILE="${1:-}"
if [ -z "$PROFILE" ] || [ ! -f "$PROJECT_DIR/profiles/$PROFILE.env" ]; then
  echo "Usage: $0 <profile> [srun args...]"
  echo "Profiles: $(cd "$PROJECT_DIR/profiles" && ls ./*.env | sed 's#^\./##; s/\.env$//' | tr '\n' ' ')"
  exit 2
fi
shift
EXTRA_SRUN_ARGS=("$@")

# Load .env first so SLURM_* overrides set there apply.
if [ -f "$PROJECT_DIR/.env" ]; then
  set -a; source "$PROJECT_DIR/.env"; set +a
fi

# Read only the job sizing keys from the profile.
job_key() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}.*/\1/p" "$PROJECT_DIR/profiles/$PROFILE.env" | head -1; }
GPU_COUNT="$(job_key GPU_COUNT)"
SLURM_PARTITION="${SLURM_PARTITION:-gpu}"
SLURM_GPU_TYPE="${SLURM_GPU_TYPE:-L40S}"
SLURM_GPUS="${SLURM_GPUS:-gpu:$SLURM_GPU_TYPE:${GPU_COUNT:-1}}"
ACCOUNT_ARGS=()
[ -n "${SLURM_ACCOUNT:-}" ] && ACCOUNT_ARGS+=(--account="$SLURM_ACCOUNT")
[ -n "${SLURM_QOS:-}" ] && ACCOUNT_ARGS+=(--qos="$SLURM_QOS")
SLURM_CPUS="${SLURM_CPUS:-$(job_key JOB_CPUS)}"
SLURM_MEM="${SLURM_MEM:-$(job_key JOB_MEM)}"
SLURM_TIME="${SLURM_TIME:-$(job_key JOB_TIME)}"
SLURM_TIME="${SLURM_TIME:-24:00:00}"
SLURM_JOB_NAME="${SLURM_JOB_NAME:-llm-$PROFILE}"

echo "=== Interactive session: $PROFILE ==="
echo "  Job name: $SLURM_JOB_NAME"
echo "  Partition: $SLURM_PARTITION${SLURM_ACCOUNT:+ (account $SLURM_ACCOUNT)}${SLURM_QOS:+ (qos $SLURM_QOS)}"
echo "  GPUs:     $SLURM_GPUS"
echo "  CPUs:     ${SLURM_CPUS:-16}"
echo "  Memory:   ${SLURM_MEM:-96G}"
echo "  Duration: $SLURM_TIME"
echo ""
echo "Waiting for allocation..."
echo ""

# shellcheck source=lib-nix.sh
source "$SCRIPT_DIR/lib-nix.sh"
resolve_nix_cmd
echo "  Nix:      $NIX_CMD"
echo ""

export PROJECT_DIR LLM_PROFILE="$PROFILE" NIX_CMD

exec srun \
  --job-name="$SLURM_JOB_NAME" \
  --partition="$SLURM_PARTITION" \
  "${ACCOUNT_ARGS[@]}" \
  --time="$SLURM_TIME" \
  --gres="$SLURM_GPUS" \
  --cpus-per-task="${SLURM_CPUS:-16}" \
  --mem="${SLURM_MEM:-96G}" \
  "${EXTRA_SRUN_ARGS[@]}" \
  --pty bash -c '
    set -euo pipefail
    cd "$PROJECT_DIR"
    echo "=== Inside SLURM allocation on $(hostname) ==="
    [ -f nixsa-gpu-setup.sh ] && source nixsa-gpu-setup.sh
    echo ""
    echo "Next steps (tmux recommended: tmux new -s llm):"
    echo "  llm-download $LLM_PROFILE      # first time only"
    echo "  llm-serve $LLM_PROFILE         # in one pane"
    echo "  pi --model local-$LLM_PROFILE/<alias>   # in another (alias shown by llm-serve)"
    echo ""
    # NIX_CMD is a command line (e.g. "/path/nixsa nix"); split it on purpose.
    # shellcheck disable=SC2086
    exec $NIX_CMD develop
  '
