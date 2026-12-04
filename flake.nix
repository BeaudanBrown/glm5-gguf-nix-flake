{
  description = "HPC LLM test environment: llama.cpp model profiles plus the pi coding agent on L40S nodes";

  # Prebuilt pi from numtide. Nix asks before using a flake's nixConfig unless
  # accept-flake-config is set; without the cache, pi builds from source.
  nixConfig = {
    extra-substituters = [ "https://cache.numtide.com" ];
    extra-trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    # nixpkgs-unstable's llama-cpp (b12359) predates Inkling 2 Mini support
    # (needs b12611+) and always builds the web UI. Pin a mainline release
    # tag instead; only its Nix expressions are used, with our nixpkgs.
    llama-cpp = {
      url = "github:ggml-org/llama.cpp/b12973";
      flake = false;
    };

    # Not following our nixpkgs, so the numtide binary cache still hits.
    llm-agents.url = "github:numtide/llm-agents.nix";
  };

  outputs = { self, nixpkgs, flake-utils, llama-cpp, llm-agents }:
    flake-utils.lib.eachSystem [ "x86_64-linux" ] (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          config = {
            allowUnfree = true;
            cudaSupport = true;
            # Target hardware is L40S (Ada, sm_89) only. Building for one
            # architecture cuts the CUDA compile time several-fold.
            cudaCapabilities = [ "8.9" ];
          };
        };

        llamaPackages = pkgs.callPackage "${llama-cpp}/.devops/nix/scope.nix" {
          llamaVersion = "b12973";
        };

        llama = (llamaPackages.llama-cpp.override {
          # The bundled web UI pulls hundreds of npm derivations into the
          # closure and can exhaust nixsa's per-user sandbox file descriptors
          # on HPC nodes. Pi talks to the OpenAI-compatible API instead.
          useWebUi = false;
        }).overrideAttrs (_old: {
          # The derivation keeps the web UI as an attribute even when unused.
          webui = null;
        });

        pi = llm-agents.packages.${system}.pi;

        py = pkgs.python3.withPackages (ps: [ ps.huggingface-hub ]);

        # All runtime dependencies the llm-* scripts need on PATH.
        runtimeDeps = [
          llama
          py
          pkgs.tailscale
          pkgs.curl
          pkgs.jq
          pkgs.bc
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.procps # pgrep / pkill
          pkgs.tmux # panes stay inside the nixsa sandbox
        ];

        wrapScript = drv: pkgs.symlinkJoin {
          name = drv.name;
          paths = [ drv ];
          nativeBuildInputs = [ pkgs.makeWrapper ];
          postBuild = ''
            for f in $out/bin/*; do
              wrapProgram "$f" --prefix PATH : ${pkgs.lib.makeBinPath runtimeDeps}
            done
          '';
        };

        # Profile-aware commands: shared helpers prepended to the script body.
        mkProfileScript = name: file: wrapScript (pkgs.writeShellScriptBin name ''
          set -euo pipefail
          ${builtins.readFile ./scripts/lib-profile.sh}
          ${builtins.readFile file}
        '');

        mkScript = name: file: wrapScript (pkgs.writeShellScriptBin name (builtins.readFile file));

        commands = {
          llm-serve = mkProfileScript "llm-serve" ./scripts/llm-serve.sh;
          llm-router = mkProfileScript "llm-router" ./scripts/llm-router.sh;
          llm-download = mkProfileScript "llm-download" ./scripts/llm-download.sh;
          llm-health = mkProfileScript "llm-health" ./scripts/health-check.sh;
          llm-tailscale-up = mkScript "llm-tailscale-up" ./scripts/start-tailscale.sh;
          llm-tailscale-down = mkScript "llm-tailscale-down" ./scripts/stop-tailscale.sh;
        };

        mkApp = name: {
          type = "app";
          program = "${commands.${name}}/bin/${name}";
        };
      in
      {
        packages = commands // {
          default = llama;
          llama-cpp = llama;
          inherit pi;
        };

        apps = {
          serve = mkApp "llm-serve";
          router = mkApp "llm-router";
          download = mkApp "llm-download";
          health = mkApp "llm-health";
          tailscale-up = mkApp "llm-tailscale-up";
          tailscale-down = mkApp "llm-tailscale-down";
          pi = {
            type = "app";
            program = "${pi}/bin/pi";
          };
        };

        devShells.default = pkgs.mkShell {
          packages = runtimeDeps ++ [ pi ] ++ builtins.attrValues commands;

          shellHook = ''
            export PROJECT_DIR="$PWD"
            export MODELS_DIR="$PROJECT_DIR/cache"
            export LLM_PROFILES_DIR="$PROJECT_DIR/profiles"

            export HF_HOME="$MODELS_DIR/hf"
            export HF_HUB_CACHE="$HF_HOME/hub"
            export HUGGINGFACE_HUB_CACHE="$HF_HUB_CACHE"
            export TRANSFORMERS_CACHE="$HF_HOME/transformers"
            mkdir -p "$HF_HUB_CACHE" "$TRANSFORMERS_CACHE" "$MODELS_DIR/gguf"

            # Project-local pi config, so llm-serve can register local models
            # without touching ~/.pi. Sessions and settings live here too.
            export PI_CODING_AGENT_DIR="$PROJECT_DIR/.pi-agent"
            mkdir -p "$PI_CODING_AGENT_DIR"

            # Host NVIDIA driver libraries (non-NixOS / HPC).
            #
            # On this HPC the NVIDIA .so files live in /lib64 alongside the
            # system glibc/libstdc++.  Adding all of /lib64 to LD_LIBRARY_PATH
            # shadows the Nix-provided C library and causes
            #   "GLIBC_2.38 not found" errors.
            #
            # Fix: create a private directory containing symlinks to *only* the
            # NVIDIA/CUDA driver libraries, and put that on LD_LIBRARY_PATH.
            _nv_stubs="$PROJECT_DIR/.nv-driver-libs"
            rm -rf "$_nv_stubs"
            mkdir -p "$_nv_stubs"
            _found=0
            for _src in /lib64 /usr/lib64 /usr/lib/x86_64-linux-gnu; do
              for _so in \
                "$_src"/libcuda.so* \
                "$_src"/libcudadebugger.so* \
                "$_src"/libcuda_wrapper.so* \
                "$_src"/libnvidia*.so* \
                "$_src"/libnvcuvid.so* \
                "$_src"/libvdpau_nvidia.so* ; do
                [ -e "$_so" ] && ln -sf "$_so" "$_nv_stubs/" && _found=1
              done
            done
            if [ "$_found" -eq 1 ]; then
              export LD_LIBRARY_PATH="''${_nv_stubs}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
            fi
            unset _nv_stubs _found _src _so

            # Tailscale state directory (persists across SLURM jobs)
            export TS_STATE_DIR="$PROJECT_DIR/.tailscale-state"
            export TS_SOCKET="$TS_STATE_DIR/tailscaled.sock"
            mkdir -p "$TS_STATE_DIR"

            # Load secrets / overrides from .env if present
            if [ -f "$PROJECT_DIR/.env" ]; then
              set -a
              source "$PROJECT_DIR/.env"
              set +a
            fi

            echo "=== HPC LLM test environment ==="
            echo ""
            echo "Profiles  : $LLM_PROFILES_DIR"
            echo "Model dir : $MODELS_DIR/gguf"
            echo "pi config : $PI_CODING_AGENT_DIR"
            echo ""

            if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
              echo "GPUs detected:"
              nvidia-smi --query-gpu=index,name,memory.total --format=csv,noheader 2>/dev/null | while read -r line; do
                echo "  $line"
              done
            else
              echo "WARNING: nvidia-smi not available."
              echo "Make sure NIXSA_BWRAP_ARGS is set (see nixsa-gpu-setup.sh)."
            fi

            echo ""
            echo "Commands:"
            echo "  llm-download <profile>   Fetch a profile's pinned GGUF files"
            echo "  llm-serve <profile>      Start llama-server (DRY_RUN=1 to preview)"
            echo "  llm-router               All profiles behind one API-key port (8090)"
            echo "  llm-health [profile]     Health check + metrics"
            echo "  pi --model local-<profile>/<alias>   Coding agent against it"
            echo "  llm-tailscale-up / -down Optional remote access"
            echo ""
            ls "$LLM_PROFILES_DIR"/*.env 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.env$//; s/^/  profile: /'
            echo ""
          '';
        };
      });
}
