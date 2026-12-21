# shellcheck shell=bash
# _common.sh — shared config + helpers for the Framework 16 local-LLM stack.
# Sourced by llama-go, llama-bench-shootout, and setup.sh. Not executable on its own.
#
# Path model (all overridable via env or ~/.config/fw16-llm/config):
#   FW16_HOME   : where llama.cpp source + builds live   (default ~/.local/share/fw16-llm)
#   MODELS_DIR  : where .gguf model files live           (default $FW16_HOME/models)
#   GFX         : discrete-GPU arch target               (default gfx1102 = RX 7700S)

# repo root = parent of this file's dir
_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$_COMMON_DIR")"

# user config file (optional) overrides defaults
[ -f "${XDG_CONFIG_HOME:-$HOME/.config}/fw16-llm/config" ] && \
  . "${XDG_CONFIG_HOME:-$HOME/.config}/fw16-llm/config"

FW16_HOME="${FW16_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/fw16-llm}"
MODELS_DIR="${MODELS_DIR:-$FW16_HOME/models}"
LLAMA_SRC="${LLAMA_SRC:-$FW16_HOME/llama.cpp}"
BUILD_ROCM="$LLAMA_SRC/build-rocm"
BUILD_VULKAN="$LLAMA_SRC/build-vulkan"
GFX="${GFX:-gfx1102}"
CATALOG="${CATALOG:-$REPO_DIR/config/models.conf}"

die(){ echo "error: $*" >&2; exit 1; }
say(){ printf '\033[1;36m==>\033[0m %s\n' "$*"; }

# build dir for a backend name
build_dir(){ case "$1" in rocm) echo "$BUILD_ROCM";; vulkan) echo "$BUILD_VULKAN";; *) die "unknown backend $1";; esac; }

# resolve a catalog key (3b|7b|coder-7b|14b) -> echoes "filename|url|ngl|note|sha256"
catalog_lookup(){
  local key="$1" line
  line="$(grep -E "^${key}\|" "$CATALOG" 2>/dev/null | head -1)" || true
  [ -n "$line" ] && echo "${line#*|}" || return 1
}

# absolute path to a model by catalog key (or pass a literal path through)
model_path(){
  local key="$1"
  if [ -f "$key" ]; then echo "$key"; return; fi
  local rec; rec="$(catalog_lookup "$key")" || die "no catalog entry '$key' (try: 3b 7b coder-7b 14b, or a .gguf path)"
  echo "$MODELS_DIR/${rec%%|*}"
}
model_ngl(){ local rec; rec="$(catalog_lookup "$1")" && { rec="${rec#*|}"; rec="${rec#*|}"; echo "${rec%%|*}"; } || echo 99; }
# pinned sha256 of a catalog model's file; empty when the row has none (last field is then the note)
model_sha(){ local rec s; rec="$(catalog_lookup "$1")" || return 0; s="${rec##*|}"
  [[ "$s" =~ ^[0-9a-f]{64}$ ]] && echo "$s" || true; }
# 0 if the file has the catalog's sha256, 1 if it differs, 2 if the row pins none
verify_model(){  # key  file
  local want; want="$(model_sha "$1")"; [ -n "$want" ] || return 2
  [ "$(sha256sum "$2" | cut -d' ' -f1)" = "$want" ]
}

# llama-server router preset (--models-preset): one section per DOWNLOADED catalog model, named by its
# key, carrying its measured ngl. Everything else (ctx, device, jinja) comes from the router's own
# command line, which every model instance inherits.
write_router_preset(){  # out_file
  local key fn ngl n=0
  { echo "version = 1"
    while IFS='|' read -r key fn _ ngl _; do
      case "$key" in ''|\#*) continue;; esac
      [ -f "$MODELS_DIR/$fn" ] || continue
      printf '\n[%s]\nmodel = %s\nngl = %s\n' "$key" "$MODELS_DIR/$fn" "$ngl"; n=$((n+1))
    done < "$CATALOG"
  } > "$1"
  [ "$n" -gt 0 ] || die "no catalog model is downloaded under $MODELS_DIR — run: setup.sh model <key>"
}

# ROCm: HIP ordinal of the discrete GPU (its position among gfx agents in rocminfo)
hip_idx(){
  # Agent-level "Name: gfxNNNN" lines only: each GPU's ISA list repeats its name twice more
  # (amdgcn-amd-amdhsa--gfx1102, --gfx11-generic), which tripled the ordinal of every GPU but the first.
  local i; i="$(rocminfo 2>/dev/null | grep -E '^[[:space:]]*Name:[[:space:]]+gfx[0-9]+[[:space:]]*$' | grep -oE 'gfx[0-9]+' | grep -n "^${GFX}$" | head -1 | cut -d: -f1)"
  [ -n "$i" ] && echo $((i-1)) || echo 0
}
# Vulkan: device id (VulkanN) of the discrete GPU, matched by NAVI33; falls back to highest index
vk_dev(){
  local bin="$1" d
  d="$( "$bin" --list-devices 2>/dev/null | grep -i 'NAVI33' | grep -oE 'Vulkan[0-9]+' | head -1)"
  [ -n "$d" ] && echo "$d" || echo "Vulkan1"
}

# true if a built binary can't load its shared libs — e.g. a ROCm major bump on a Fedora
# upgrade (6→7 renamed libhipblas.so.2→.3) leaves it present but dead (exit 127).
binary_broken(){ local out; out="$(ldd "$1" 2>/dev/null || true)"; case "$out" in *"not found"*) return 0;; esac; return 1; }

# ensure a backend's binary (llama-server|llama-cli|llama-bench) exists and loads; build if not
ensure_binary(){
  local backend="$1" tool="$2" bdir; bdir="$(build_dir "$backend")"
  if [ -x "$bdir/bin/$tool" ]; then
    binary_broken "$bdir/bin/$tool" || return 0
    # stale CMakeCache would re-link the old libs; reconfigure from scratch
    say "$tool ($backend) links libraries that no longer exist (toolchain upgraded) — rebuilding clean"
    rm -rf "$bdir"
  fi
  [ -d "$LLAMA_SRC" ] || die "llama.cpp not found at $LLAMA_SRC — run setup.sh first"
  say "building $tool ($backend) — first use, one-time"
  if [ ! -e "$bdir/CMakeCache.txt" ]; then
    if [ "$backend" = rocm ]; then
      HIP_PATH="$(hipconfig -R)" HIPCXX="$(hipconfig -l)/clang" \
      cmake -S "$LLAMA_SRC" -B "$bdir" -DGGML_HIP=ON -DAMDGPU_TARGETS="$GFX" \
        -DCMAKE_BUILD_TYPE=Release -DLLAMA_CURL=OFF -DCMAKE_PREFIX_PATH=/usr >/dev/null
    else
      cmake -S "$LLAMA_SRC" -B "$bdir" -DGGML_VULKAN=ON \
        -DCMAKE_BUILD_TYPE=Release -DLLAMA_CURL=OFF >/dev/null
    fi
  fi
  cmake --build "$bdir" --target "$tool" -j "$(nproc)"
}
