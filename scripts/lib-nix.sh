# shellcheck shell=bash
# lib-nix.sh — sourced by the SLURM scripts on the login node.
#
# Resolves how to run `nix` so the compute node can use it. With nixsa, `nix`
# exists only inside the nixsa sandbox (or as NIXSA/bin/nix when that is on
# PATH), so a plain `nix` in an srun/sbatch shell is not found. Resolve an
# absolute command here and pass it through as NIX_CMD.
#
# Override with NIX_CMD in .env, e.g. NIX_CMD="/home/me/nixsa/bin/nixsa nix".

resolve_nix_cmd() {
  if [ -n "${NIX_CMD:-}" ]; then
    return
  fi
  local p
  if p=$(command -v nixsa 2>/dev/null); then
    NIX_CMD="$(readlink -f "$p") nix"
  elif p=$(command -v nix 2>/dev/null); then
    NIX_CMD="$(readlink -f "$p")"
    # NIXSA/bin/nix is a symlink to nixsa, which then needs the nix argument.
    case "$(basename "$NIX_CMD")" in nixsa) NIX_CMD="$NIX_CMD nix" ;; esac
  else
    echo "ERROR: neither nixsa nor nix is on PATH. Set NIX_CMD in .env." >&2
    exit 1
  fi
}
