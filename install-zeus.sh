#!/usr/bin/env bash
# ZEUS installer for CachyOS / Arch. Idempotent: safe to re-run; finished steps are skipped.
# Usage: ./install-zeus.sh [--quant IQ4_XS] [--model-dir PATH] [--no-deepseek] [--skip-model] [--yes]
set -Eeuo pipefail

ZEUS_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA="${ZEUS_DATA:-$HOME/.local/share/zeus}"
CONF="${ZEUS_CONFIG:-$HOME/.config/zeus/config.json}"
VENV="$DATA/venv"
LLAMA_DIR="$DATA/llama.cpp"
MIN_LLAMA_BUILD=10896           # Qwen3.8 GGUFs were made with llama.cpp b10896; older builds can't load them
ZEUS_VERSION="$(cat "$ZEUS_HOME/VERSION" 2>/dev/null || echo unknown)"
HF_REPO="bartowski/Qwen3.8-27B-GGUF"
DS_REPO="bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF"
DS_FILE="DeepSeek-Coder-V2-Lite-Instruct-Q4_K_M.gguf"; DS_SIZE=10360000000   # 16B MoE, 27 layers
DS_KV=$(( 2300*1048576 ))   # f16 KV cache at 8192 tokens (no MLA in these 2024 GGUFs)
QUANT="IQ4_XS"; MODEL_DIR=""; SKIP_MODEL=0; YES=0; WITH_DS=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --quant) QUANT="$2"; shift 2;;
    --model-dir) MODEL_DIR="$2"; shift 2;;
    --skip-model) SKIP_MODEL=1; shift;;
    --no-deepseek) WITH_DS=0; shift;;
    --yes|-y) YES=1; shift;;
    -h|--help) sed -n 2,3p "$0"; exit 0;;
    *) echo "Unknown option: $1"; exit 2;;
  esac
done

mkdir -p "$DATA/logs"
LOG="$DATA/logs/install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
REPORT="$DATA/install-report.md"

c_ok=$'\e[32m'; c_warn=$'\e[33m'; c_err=$'\e[31m'; c_h=$'\e[1;33m'; c_0=$'\e[0m'
step() { echo; echo "${c_h}==> $*${c_0}"; }
ok()   { echo "  ${c_ok}✓${c_0} $*"; }
warn() { echo "  ${c_warn}!${c_0} $*"; }
die()  { echo "  ${c_err}✗ $*${c_0}"; echo "Log: $LOG"; exit 1; }
trap 'die "Failed at line $LINENO: $BASH_COMMAND"' ERR
ask()  { [[ $YES -eq 1 ]] && return 0; read -r -p "  $1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }
rpt()  { echo "$*" >> "$REPORT"; }

[[ $EUID -eq 0 ]] && die "Do not run as root. The script asks for sudo only for pacman."
"$ZEUS_HOME/launch-zeus.sh" --status 2>/dev/null | grep -q "running at" && die "ZEUS is running. Stop it first: $ZEUS_HOME/launch-zeus.sh --stop"

# quant sizes in bytes (from the bartowski model card) for the storage and memory checks
declare -A QSIZE=([Q4_K_M]=17440000000 [Q4_K_S]=16360000000 [IQ4_XS]=15480000000 [IQ3_M]=14860000000
                  [Q3_K_L]=14120000000 [Q3_K_M]=13400000000 [IQ3_XS]=12800000000)
[[ -n "${QSIZE[$QUANT]:-}" ]] || die "Unsupported --quant $QUANT. Choose: ${!QSIZE[*]}"
MODEL_FILE="Qwen3.8-27B-$QUANT.gguf"
if [[ -z "$MODEL_DIR" && -f "$CONF" ]]; then
  MODEL_DIR="$(python3 -c "import json;print(json.load(open('$CONF')).get('model_dir',''))" 2>/dev/null || true)"
fi
MODEL_DIR="${MODEL_DIR:-$DATA/models}"
mkdir -p "$MODEL_DIR"

echo "# ZEUS installation report — $(date -Is)" > "$REPORT"

# ---------------------------------------------------------------- 1. OS
step "1/11 Checking operating system (ZEUS $ZEUS_VERSION)"
. /etc/os-release
command -v pacman >/dev/null || die "pacman not found. This installer targets CachyOS/Arch."
[[ "${ID:-}" == "cachyos" ]] && ok "CachyOS detected ($PRETTY_NAME)" || warn "Not CachyOS ($PRETTY_NAME); continuing because pacman exists"
rpt "- OS: $PRETTY_NAME, kernel $(uname -r)"

# ---------------------------------------------------------------- 2. Hardware
step "2/11 Inspecting hardware"
CPU="$(lscpu | sed -n 's/^Model name:\s*//p')"; CORES="$(lscpu -p=core | grep -v '^#' | sort -u | wc -l)"
AVX2=$(grep -qw avx2 /proc/cpuinfo && echo yes || echo no)
ok "CPU: $CPU ($CORES cores, AVX2: $AVX2)"
GPU="$(lspci -nn 2>/dev/null | grep -Ei 'vga|display|3d' | sed 's/^[^ ]* //' | head -3 | paste -sd ';' || true)"
ok "GPU: $GPU"
VRAM_T=0; VRAM_U=0
for d in /sys/class/drm/card[0-9]*/device; do
  [[ -r "$d/mem_info_vram_total" ]] || continue
  t=$(cat "$d/mem_info_vram_total"); if (( t > VRAM_T )); then VRAM_T=$t; VRAM_U=$(cat "$d/mem_info_vram_used"); fi
done
KDRV="$(lsmod | awk '$1=="amdgpu"{print "amdgpu loaded"}')"
ok "Kernel driver: ${KDRV:-amdgpu NOT loaded}"
ok "VRAM: $((VRAM_T/1048576)) MiB total, $((VRAM_U/1048576)) MiB used"
MESA="$(pacman -Q mesa vulkan-radeon 2>/dev/null | paste -sd ', ' || true)"; ok "Mesa/RADV: ${MESA:-not installed}"
if [[ -e /opt/rocm/bin/rocminfo ]]; then ROCM="system ROCm at /opt/rocm ($(/opt/rocm/bin/rocminfo 2>/dev/null | grep -m1 -o 'gfx[0-9a-f]*' || echo 'no agent'))"; else ROCM="no system ROCm (not needed for the llama.cpp Vulkan engine)"; fi
ok "ROCm: $ROCM"
RAM_T=$(awk '/MemTotal/{print $2*1024}' /proc/meminfo); RAM_A=$(awk '/MemAvailable/{print $2*1024}' /proc/meminfo)
ok "RAM: $((RAM_T/1073741824)) GiB total, $((RAM_A/1073741824)) GiB available"
SWAP="$(swapon --show --noheadings --bytes 2>/dev/null | awk '{printf "%s %s %.1fGiB; ", $1, $2, $3/1073741824}')"
ok "Swap/zram: ${SWAP:-none}"
PYV="$(python3 --version 2>&1)"; ok "Python: $PYV"
rpt "- CPU: $CPU ($CORES cores, AVX2 $AVX2)"; rpt "- GPU: $GPU"; rpt "- Driver: ${KDRV:-amdgpu not loaded}; ${MESA:-no mesa info}"
rpt "- VRAM: $((VRAM_T/1048576)) MiB (used at install: $((VRAM_U/1048576)) MiB)"; rpt "- ROCm: $ROCM"
rpt "- RAM: $((RAM_T/1048576)) MiB, available $((RAM_A/1048576)) MiB; swap/zram: ${SWAP:-none}"; rpt "- $PYV"
[[ $VRAM_T -gt 0 ]] || warn "No amdgpu VRAM info found: GPU offload will likely not work (CPU-only fallback)"

# ---------------------------------------------------------------- 3. Packages
step "3/11 Checking system packages"
PKGS=(git cmake base-devel python curl ripgrep vulkan-headers vulkan-icd-loader shaderc spirv-headers vulkan-radeon vulkan-tools)
MISSING=()
for p in "${PKGS[@]}"; do pacman -Qq "$p" &>/dev/null || pacman -Qqg "$p" &>/dev/null || MISSING+=("$p"); done
if (( ${#MISSING[@]} )); then
  warn "Missing: ${MISSING[*]}"
  echo "  These are only added (pacman --needed); nothing existing is replaced or removed."
  ask "Run: sudo pacman -S --needed ${MISSING[*]} ?" || die "Packages are required. Install them and re-run."
  sudo pacman -S --needed "${MISSING[@]}" || die "pacman failed. If it reports missing versions, run 'sudo pacman -Syu' first (full upgrade), then re-run."
fi
ok "All system packages present"

# ---------------------------------------------------------------- 4. Storage
step "4/11 Verifying storage"
need=$(( ${QSIZE[$QUANT]} + 3*1024**3 ))     # model + llama.cpp build + venv + margin
[[ -f "$MODEL_DIR/$MODEL_FILE" ]] && need=$(( 3*1024**3 ))
(( WITH_DS )) && [[ ! -f "$MODEL_DIR/$DS_FILE" ]] && need=$(( need + DS_SIZE ))
avail=$(df -B1 --output=avail "$MODEL_DIR" | tail -1)
ok "Model dir: $MODEL_DIR ($(df -h --output=source "$MODEL_DIR" | tail -1 | xargs)), free $((avail/1073741824)) GiB, need ~$((need/1073741824)) GiB"
(( avail > need )) || die "Not enough disk space in $MODEL_DIR. Free space or use --model-dir on another drive."
rpt "- Storage: model dir $MODEL_DIR, free $((avail/1073741824)) GiB, needed ~$((need/1073741824)) GiB"

# ---------------------------------------------------------------- 5. Python venv
step "5/11 Python environment ($VENV)"
[[ -x "$VENV/bin/python" ]] || python3 -m venv "$VENV"
"$VENV/bin/pip" install -q --upgrade pip
"$VENV/bin/pip" install -q -r "$ZEUS_HOME/requirements.txt"
ok "Installed: $("$VENV/bin/pip" list 2>/dev/null | grep -Ei '^(fastapi|uvicorn|httpx|huggingface.hub) ' | awk '{print $1"="$2}' | paste -sd ' ')"

# ---------------------------------------------------------------- 6. llama.cpp (Vulkan)
step "6/11 llama.cpp with Vulkan backend"
TAG="$(git ls-remote --tags --refs https://github.com/ggml-org/llama.cpp 'b*' | sed 's#.*/##' | grep -E '^b[0-9]+$' | sort -V | tail -1)"
[[ -n "$TAG" ]] || die "Could not list llama.cpp releases (network?)"
(( ${TAG#b} >= MIN_LLAMA_BUILD )) || die "Latest llama.cpp $TAG is older than b$MIN_LLAMA_BUILD"
BIN="$LLAMA_DIR/build/bin/llama-server"
if [[ -x "$BIN" && "$(cat "$LLAMA_DIR/.zeus-tag" 2>/dev/null)" == "$TAG" ]]; then
  ok "llama.cpp $TAG already built"
else
  rm -rf "$LLAMA_DIR.new"
  git clone -q --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp "$LLAMA_DIR.new"
  cmake -S "$LLAMA_DIR.new" -B "$LLAMA_DIR.new/build" -DGGML_VULKAN=ON -DLLAMA_CURL=OFF -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release >/dev/null
  cmake --build "$LLAMA_DIR.new/build" -j"$(nproc)" --target llama-server llama-bench llama-cli
  echo "$TAG" > "$LLAMA_DIR.new/.zeus-tag"
  rm -rf "$LLAMA_DIR.old"; [[ -d "$LLAMA_DIR" ]] && mv "$LLAMA_DIR" "$LLAMA_DIR.old"
  mv "$LLAMA_DIR.new" "$LLAMA_DIR"; rm -rf "$LLAMA_DIR.old"
  ok "Built llama.cpp $TAG"
fi
"$BIN" --version &>/dev/null || { rm -f "$LLAMA_DIR/.zeus-tag"; die "llama-server does not run: $("$BIN" --version 2>&1 | tail -1). Re-run the installer to rebuild."; }
DEVICES="$("$BIN" --list-devices 2>&1 || true)"
echo "$DEVICES" | sed 's/^/    /'
if echo "$DEVICES" | grep -qi 'vulkan'; then GPU_OK=1; ok "Vulkan device visible to llama.cpp"; else GPU_OK=0; warn "No Vulkan device visible: ZEUS will run CPU-only (much slower)"; fi
rpt "- llama.cpp: $TAG (Vulkan). Devices: $(echo "$DEVICES" | grep -i vulkan | head -2 | xargs || echo none)"

# ---------------------------------------------------------------- 7. GPU offload config
step "7/11 Configuring GPU offload"
MSIZE=${QSIZE[$QUANT]}
# layers that fit: (free VRAM - buffers/KDE reserve) / (bytes per layer incl. that layer's KV cache); 99 = all
ngl() { local size=$1 layers=$2 kv=$3 free
  (( GPU_OK )) || { echo 0; return; }
  free=$(( VRAM_T - VRAM_U - 1000*1048576 )); (( free < 0 )) && free=0
  local n=$(( free * layers / (size + kv) )); (( n >= layers )) && n=99; echo $n; }
NGL=$(ngl "$MSIZE" 64 $(( 400*1048576 )))
# DeepSeek is MoE: attention, shared experts and KV cache all go on the GPU (-ngl 99); routed experts (~92% of
# the file, 26 MoE layers) stay in RAM for the first CPU_MOE layers and fill the remaining VRAM for the rest.
cpu_moe() { local free per fixed=$(( 1400*1048576 + DS_KV ))  # non-expert weights + compute buffers + KV
  (( GPU_OK )) || { echo 27; return; }
  free=$(( VRAM_T - VRAM_U - 1000*1048576 - fixed )); (( free < 0 )) && free=0
  per=$(( DS_SIZE * 92 / 100 / 26 ))
  local on_gpu=$(( free / per )); (( on_gpu > 26 )) && on_gpu=26; echo $(( 27 - on_gpu )); }
CPU_MOE=$(cpu_moe)
THREADS=$CORES
mkdir -p "$(dirname "$CONF")"
"$VENV/bin/python" - "$CONF" "$MODEL_DIR" "$MODEL_FILE" "$NGL" "$CPU_MOE" "$THREADS" "$BIN" "$GPU_OK" <<'PY'
import json, sys, os
conf, mdir, mfile, ngl, cpu_moe, thr, binp, gpu_ok = sys.argv[1:]
c = json.load(open(conf)) if os.path.exists(conf) else {}
c["model_dir"] = mdir
lc = c.setdefault("llamacpp", {})
lc.pop("model_file", None)  # pre-picker configs kept the file here; it now lives per model
lc.update(server_bin=binp, threads=int(thr))
lc.setdefault("ctx_size", 4096)
models = c.setdefault("models", {})
q = models.setdefault("qwen3.8-27b", {})
q["model_file"] = mfile
if not q.get("gpu_layers"):  # keep a user-tuned value; replace a missing or 0 value
    q["gpu_layers"] = lc.pop("gpu_layers", None) or int(ngl)
d = models.setdefault("deepseek-coder-v2-lite", {})
if "cpu_moe" not in d:  # first run, or a config from before MoE offload: replace the old whole-layer split
    d["gpu_layers"], d["cpu_moe"] = (99, int(cpu_moe)) if gpu_ok == "1" else (0, 0)
json.dump(c, open(conf + ".tmp", "w"), indent=2); os.replace(conf + ".tmp", conf)
PY
ok "Config: $CONF"
ok "Qwen3.8-27B: $NGL of 64 layers on GPU (ctx 4096). DeepSeek-Coder-V2-Lite: all layers on GPU, routed experts of $CPU_MOE of 27 layers in RAM (ctx 8192). Threads $THREADS"
# RAM check for the CPU-side part of the model (mmap'd weights + KV + desktop)
cpu_part=$(( MSIZE - MSIZE * (NGL>64?64:NGL) / 64 ))
if (( cpu_part + 3*1024**3 > RAM_T )); then warn "The CPU part of the model (~$((cpu_part/1073741824)) GiB) leaves little RAM. Consider --quant Q3_K_M."; fi
rpt "- GPU layers: Qwen $NGL/64 (~$((cpu_part/1073741824)) GiB of weights from RAM); DeepSeek-Coder-V2-Lite all layers, experts of $CPU_MOE/27 in RAM"

# ---------------------------------------------------------------- 8. Model download
step "8/11 Models"
fetch() { local repo=$1 file=$2 size=$3
  if [[ $SKIP_MODEL -eq 1 ]]; then warn "$file: skipped (--skip-model)"
  elif [[ -f "$MODEL_DIR/$file" && $(stat -c%s "$MODEL_DIR/$file") -gt $((size*95/100)) ]]; then ok "$file: already downloaded"
  elif ask "Download $file ($((size/1000000000)) GB) to $MODEL_DIR now? (resumable)"; then
    "$VENV/bin/python" -c "from huggingface_hub import hf_hub_download as d; print(d('$repo', '$file', local_dir='$MODEL_DIR'))"
    ok "$file: downloaded"
  else warn "$file: not downloaded. It shows as unavailable in the model picker until you re-run the installer."; fi; }
fetch "$HF_REPO" "$MODEL_FILE" "$MSIZE"
(( WITH_DS )) && fetch "$DS_REPO" "$DS_FILE" "$DS_SIZE"

# ---------------------------------------------------------------- 9. Database + desktop entry
step "9/11 Database and KDE integration"
ZEUS_DATA="$DATA" "$VENV/bin/python" -c "import sys;sys.path.insert(0,'$ZEUS_HOME/backend');from pathlib import Path;from zeus.db import DB;DB(Path('$DATA/zeus.db'))"
ok "Database: $DATA/zeus.db"
ICON_DIR="$HOME/.local/share/icons/hicolor/scalable/apps"; mkdir -p "$ICON_DIR" "$HOME/.local/share/applications"
cp "$ZEUS_HOME/frontend/zeus.svg" "$ICON_DIR/zeus.svg"
cat > "$HOME/.local/share/applications/zeus.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=ZEUS
GenericName=Local AI Coding Agent
Comment=Local coding assistant powered by Qwen3.8-27B
Exec=$ZEUS_HOME/launch-zeus.sh
Icon=zeus
Terminal=false
Categories=Development;IDE;
Keywords=AI;LLM;Qwen;coding;
Actions=Stop;

[Desktop Action Stop]
Name=Stop ZEUS
Exec=$ZEUS_HOME/launch-zeus.sh --stop
EOF
chmod +x "$ZEUS_HOME/launch-zeus.sh"
command -v update-desktop-database >/dev/null && update-desktop-database -q "$HOME/.local/share/applications" || true
command -v kbuildsycoca6 >/dev/null && kbuildsycoca6 --noincremental &>/dev/null || true
ok "KDE launcher entry: ZEUS"

# ---------------------------------------------------------------- 10. Tests
step "10/11 Automated test suite"
"$VENV/bin/pip" install -q pytest reportlab
if (cd "$ZEUS_HOME" && "$VENV/bin/python" -m pytest -q tests 2>&1 | tail -3); then ok "Application tests passed"; rpt "- App tests: passed"; else warn "Some tests failed (see log)"; rpt "- App tests: FAILED"; fi

# ---------------------------------------------------------------- 11. Real inference
step "11/11 Real inference tests"
bench() { local id=$1 file=$2
  if [[ ! -f "$MODEL_DIR/$file" ]]; then warn "$id: no model file, test skipped"; rpt "- Inference $id: not tested (no model)"; return; fi
  if ZEUS_CONFIG="$CONF" ZEUS_DATA="$DATA" "$VENV/bin/python" "$ZEUS_HOME/scripts/bench.py" --model "$id" --report "$REPORT"; then
    ok "$id: inference works"
  else warn "$id: inference test failed — see $REPORT and $DATA/logs/llama-server.log"; fi; }
bench qwen3.8-27b "$MODEL_FILE"
(( WITH_DS )) && bench deepseek-coder-v2-lite "$DS_FILE"

echo; echo "${c_h}ZEUS installed.${c_0} Launch it from the KDE menu (ZEUS) or run: $ZEUS_HOME/launch-zeus.sh"
echo "Report: $REPORT   Log: $LOG"
