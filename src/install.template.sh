#!/usr/bin/env bash
# =============================================================================
#  ZEUS installer - fully local AI coding agent for Linux
#  Distros: Arch / CachyOS / Manjaro, Debian / Ubuntu / Mint / Pop!_OS, Fedora
#
#  Engine : llama.cpp (Vulkan, built from source) + Qwen3.5-9B (fully on the GPU)
#  Agent  : OpenCode V2 with the ZEUS agent, skills and search-first rules
#  Boosts : hybrid RAG code search, repo map, one-call verifier (zeus-tools MCP),
#           Serena (LSP symbols + diagnostics), Context7 docs, free web search
#  GitHub : gh CLI login, push / PR / release
#
#  Run from fish or bash:   bash install.sh
#  Remove everything:       bash uninstall.sh
# =============================================================================
set -Eeuo pipefail

ZEUS_HOME="$HOME/.local/share/zeus"
CONF_DIR="$HOME/.config/zeus"
OC_DIR="$HOME/.config/opencode"
BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"
APP_DIR="$HOME/.local/share/applications"
MANIFEST="$ZEUS_HOME/manifest"
BACKUP_DIR="$ZEUS_HOME/backup"
LLAMA_TAG="b13046"
export PATH="$BIN_DIR:$PATH"

# Build tools, Vulkan SDK bits and helper programs, per distro family.
PKGS_ARCH=(base-devel git cmake ninja vulkan-headers vulkan-icd-loader vulkan-tools shaderc spirv-headers
           openssl curl jq python uv ctags github-cli ripgrep nodejs npm shellcheck pciutils iproute2)
PKGS_DEBIAN=(build-essential git cmake ninja-build libvulkan-dev glslc spirv-headers vulkan-tools libssl-dev
             ca-certificates curl jq python3 universal-ctags gh ripgrep nodejs npm shellcheck pciutils iproute2)
PKGS_FEDORA=(gcc-c++ make git cmake ninja-build vulkan-headers vulkan-loader-devel glslc spirv-headers-devel
             vulkan-tools openssl-devel curl jq python3 uv ctags gh ripgrep nodejs npm ShellCheck pciutils iproute)

c_y=$'\033[1;33m'; c_g=$'\033[1;32m'; c_r=$'\033[1;31m'; c_0=$'\033[0m'
step() { printf '\n%s⚡ %s%s\n' "$c_y" "$*" "$c_0"; }
ok()   { printf '%s✔ %s%s\n' "$c_g" "$*" "$c_0"; }
warn() { printf '%s! %s%s\n' "$c_y" "$*" "$c_0"; }
die()  { printf '%s✘ %s%s\n' "$c_r" "$*" "$c_0" >&2; exit 1; }
trap 'die "Install failed at line $LINENO. Fix the error above and run the installer again (it resumes)."' ERR
ask()  { local a; read -r -p "$1 [y/N] " a < /dev/tty; [[ "$a" =~ ^[Yy]$ ]]; }

# ---------------------------------------------------------------- manifest
# Every file ZEUS creates or replaces is recorded, so uninstall.sh can undo it exactly.
record() { grep -qxF "$1" "$MANIFEST" 2>/dev/null || printf '%s\n' "$1" >> "$MANIFEST"; }
owned()  { grep -qxF "created	$1" "$MANIFEST" 2>/dev/null; }

# put_file DEST MODE  (content on stdin). Backs up a foreign file before replacing it.
put_file() {
  local dest="$1" mode="$2"
  mkdir -p "$(dirname "$dest")"
  if [[ -e "$dest" || -L "$dest" ]] && ! owned "$dest"; then
    local bak="$BACKUP_DIR${dest#"$HOME"}"
    mkdir -p "$(dirname "$bak")"
    mv "$dest" "$bak"
    record "backup	$dest	$bak"
    warn "Backed up existing $dest"
  fi
  cat > "$dest"
  chmod "$mode" "$dest"
  record "created	$dest"
}

# ---------------------------------------------------------------- checks
distro_family() {
  local id=""
  # shellcheck source=/dev/null
  [[ -r /etc/os-release ]] && id="$(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}")"
  case " $id " in
    *" arch "*|*archlinux*|*cachyos*|*manjaro*|*endeavouros*) echo arch ;;
    *" debian "*|*" ubuntu "*) echo debian ;;
    *" fedora "*|*" rhel "*) echo fedora ;;
    *) echo unknown ;;
  esac
}

gpu_vendor() {
  local gpus; gpus="$(lspci 2>/dev/null | grep -Ei 'vga|3d|display' || true)"
  if grep -qi nvidia <<< "$gpus"; then echo nvidia
  elif grep -qiE 'amd|ati|radeon' <<< "$gpus"; then echo amd
  elif grep -qi intel <<< "$gpus"; then echo intel
  else echo unknown; fi
}

# Largest dedicated GPU memory in GB (0 if unknown, e.g. integrated graphics).
vram_gb() {
  local best=0 f b g
  for f in /sys/class/drm/card*/device/mem_info_vram_total; do
    [[ -r "$f" ]] || continue
    b=$(cat "$f"); g=$(( (b + 536870912) / 1073741824 )); (( g > best )) && best=$g
  done
  if command -v nvidia-smi >/dev/null; then
    for g in $(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null); do
      g=$(( (g + 512) / 1024 )); (( g > best )) && best=$g
    done
  fi
  echo "$best"
}

ram_gb() { awk '/MemTotal/ {printf "%d", $2/1048576 + 0.5}' /proc/meminfo; }

preflight() {
  step "Checking your system"
  [[ $EUID -ne 0 ]] || die "Run as your normal user, not root (sudo is used only to install packages)."
  FAMILY="$(distro_family)"
  [[ "$FAMILY" != unknown ]] || die "Unsupported distro. ZEUS supports Arch-, Debian/Ubuntu- and Fedora-based systems."
  command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1 \
    || die "ZEUS needs systemd user services (systemctl --user)."
  mkdir -p "$ZEUS_HOME" "$BACKUP_DIR"; touch "$MANIFEST"
  record "pkgmgr	$FAMILY"

  local ram disk
  ram=$(ram_gb)
  disk=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc 0-9)
  ok "Distro family: $FAMILY · RAM ${ram} GB · free disk ${disk} GB"
  (( ram >= 15 )) || die "ZEUS needs at least 16 GB RAM. This PC has ${ram} GB."
  if (( disk < 20 )) && [[ ! -d "$ZEUS_HOME/models" ]]; then die "Need about 20 GB free disk (models are ~8 GB)."; fi

  local p
  for p in 8090 8091; do
    if [[ -n "$(ss -ltnH "sport = :$p" 2>/dev/null)" ]] && ! systemctl --user is-active --quiet zeus-llm.service zeus-embed.service; then
      die "Port $p is in use by another program. Stop it (ss -ltnp 'sport = :$p') and run again."
    fi
  done
}

pkg_missing() {  # prints the packages from "$@" that are not installed
  local p
  case "$FAMILY" in
    arch)   pacman -T "$@" || true ;;
    debian) for p in "$@"; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || echo "$p"; done ;;
    fedora) for p in "$@"; do rpm -q --whatprovides "$p" >/dev/null 2>&1 || echo "$p"; done ;;
  esac
}

install_packages() {
  step "Installing system packages (sudo password needed)"
  local pkgs=() vendor missing
  vendor="$(gpu_vendor)"
  case "$FAMILY" in
    arch)   pkgs=("${PKGS_ARCH[@]}")
            [[ $vendor == amd ]] && pkgs+=(vulkan-radeon)
            [[ $vendor == intel ]] && pkgs+=(vulkan-intel) ;;
    debian) pkgs=("${PKGS_DEBIAN[@]}"); [[ $vendor == nvidia ]] || pkgs+=(mesa-vulkan-drivers) ;;
    fedora) pkgs=("${PKGS_FEDORA[@]}"); [[ $vendor == nvidia ]] || pkgs+=(mesa-vulkan-drivers) ;;
  esac
  missing=$(pkg_missing "${pkgs[@]}")
  if [[ -n "$missing" ]]; then
    # shellcheck disable=SC2086
    case "$FAMILY" in
      arch)   sudo pacman -S --needed --noconfirm $missing ;;
      debian) sudo apt-get update && sudo apt-get install -y $missing ;;
      fedora) sudo dnf install -y $missing ;;
    esac
    local p; for p in $missing; do record "pkg	$p"; done
  fi
  if ! command -v uv >/dev/null; then  # not packaged on Debian/Ubuntu: official installer into ~/.local/bin
    curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 UV_INSTALL_DIR="$BIN_DIR" sh
    record "created	$BIN_DIR/uv"; record "created	$BIN_DIR/uvx"
  fi
  ok "System packages ready"

  local vk="" dev=""
  command -v vulkaninfo >/dev/null && vk="$(vulkaninfo --summary 2>/dev/null || true)"
  dev="$(grep -i 'deviceName' <<< "$vk" | grep -vi llvmpipe | head -1 | sed 's/.*= *//' || true)"
  if [[ -n "$dev" ]]; then
    ok "Vulkan GPU: $dev"
  else
    warn "No GPU found through Vulkan: ZEUS would run on the CPU only and be very slow."
    [[ $vendor == nvidia ]] && warn "NVIDIA: install the proprietary NVIDIA driver (it includes Vulkan), reboot, then run this installer again."
    ask "Continue anyway?" || exit 0
  fi
}

build_llama() {
  step "Building llama.cpp $LLAMA_TAG with Vulkan (5-15 minutes)"
  local src="$ZEUS_HOME/src/llama.cpp"
  if [[ -d "$src/.git" ]]; then
    ok "Source already present (zeus update moves it to the newest version)"
  else
    git clone --depth 1 --branch "$LLAMA_TAG" https://github.com/ggml-org/llama.cpp.git "$src"
  fi
  # Static build: never picks up the system libllama from the llama-cpp package.
  cmake -S "$src" -B "$src/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DGGML_VULKAN=ON -DGGML_NATIVE=ON -DBUILD_SHARED_LIBS=OFF \
    -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_USE_PREBUILT_UI=OFF >/dev/null
  cmake --build "$src/build" --target llama-app -j"$(nproc)"
  mkdir -p "$ZEUS_HOME/bin"
  ln -sfn "$src/build/bin/llama" "$ZEUS_HOME/bin/llama"
  "$ZEUS_HOME/bin/llama" version | head -3
  ok "llama.cpp built"
}

download_models() {
  step "Downloading models (~8 GB, resumes if interrupted)"
  # shellcheck source=/dev/null
  source "$CONF_DIR/zeus.conf"
  export LLAMA_CACHE="$ZEUS_HOME/models"
  local mtp=(); (( ${ZEUS_MTP:-0} > 0 )) && mtp=(--mtp)
  "$ZEUS_HOME/bin/llama" download -hf "$ZEUS_MODEL" "${mtp[@]}"
  "$ZEUS_HOME/bin/llama" download -hf "$ZEUS_EMBED_MODEL"
  ok "Models downloaded to $LLAMA_CACHE"
}

install_opencode() {
  step "Installing OpenCode V2 (agent harness)"
  local oc="" major
  if command -v opencode >/dev/null; then
    major=$(opencode --version 2>/dev/null | grep -oE '[0-9]+' | head -1 || true)
    if [[ "${major:-0}" -ge 2 ]]; then oc="$(command -v opencode)"; fi
  fi
  if [[ -z "$oc" && -x "$HOME/.opencode/bin/opencode" ]]; then
    major=$("$HOME/.opencode/bin/opencode" --version 2>/dev/null | grep -oE '[0-9]+' | head -1 || true)
    if [[ "${major:-0}" -ge 2 ]]; then oc="$HOME/.opencode/bin/opencode"; fi
  fi
  if [[ -z "$oc" ]]; then
    [[ -e "$HOME/.opencode/bin/opencode" ]] || record "opencode	$HOME/.opencode/bin"
    curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
    oc="$HOME/.opencode/bin/opencode"
  fi
  [[ -x "$oc" ]] || die "OpenCode install failed."
  printf '%s\n' "$oc" > "$ZEUS_HOME/opencode-path"
  ok "OpenCode $("$oc" --version 2>/dev/null | head -1) at $oc"
}

install_tools() {
  step "Installing ZEUS tools (RAG code search, repo map, verifier) and Serena"
  uv venv --quiet --allow-existing --python 3.13 "$ZEUS_HOME/venv"
  uv pip install --quiet --python "$ZEUS_HOME/venv/bin/python" "mcp>=2.3,<3" "numpy>=2"
  mkdir -p "$ZEUS_HOME/mcp"
  cat > "$ZEUS_HOME/mcp/zeus_tools.py" <<'ZEUS_EOF_TOOLS'
@@ZEUS_TOOLS_PY@@
ZEUS_EOF_TOOLS
  "$ZEUS_HOME/venv/bin/python" "$ZEUS_HOME/mcp/zeus_tools.py" --selftest

  if ! command -v serena >/dev/null && [[ ! -x "$BIN_DIR/serena" ]]; then
    uv tool install --quiet -p 3.13 "serena-agent>=2.1,<3"
    record "uvtool	serena-agent"
  fi
  [[ -d "$HOME/.serena" ]] || record "dir	$HOME/.serena"
  ok "Tools ready"
}

github_login() {
  step "Connecting GitHub"
  if ! gh auth status >/dev/null 2>&1; then
    warn "A browser window opens: sign in to GitHub and paste the code shown here."
    gh auth login --hostname github.com --git-protocol https --web --scopes workflow
  fi
  gh auth setup-git
  if [[ -z "$(git config --global user.name || true)" ]]; then
    local n; read -r -p "Git author name: " n < /dev/tty; git config --global user.name "$n"
  fi
  if [[ -z "$(git config --global user.email || true)" ]]; then
    local e; read -r -p "Git author email (GitHub noreply address is fine): " e < /dev/tty; git config --global user.email "$e"
  fi
  ok "GitHub: $(gh api user --jq .login 2>/dev/null || echo 'logged in')"
}

# Fit the settings to this PC: CPU cores, GPU memory and RAM.
tune_conf() {
  local f="$1" cores threads vram ram
  threads=$(nproc)
  cores=$(lscpu -p=core,socket 2>/dev/null | grep -v '^#' | sort -u | wc -l)
  (( cores > 0 )) || cores=$(( threads / 2 > 0 ? threads / 2 : 1 ))
  vram=$(vram_gb); ram=$(ram_gb)
  sed -i -e "s/^ZEUS_THREADS=.*/ZEUS_THREADS=$cores/" -e "s/^ZEUS_BATCH_THREADS=.*/ZEUS_BATCH_THREADS=$threads/" "$f"
  if (( vram >= 12 )); then
    # Plenty of VRAM: image encoder and embeddings on the GPU, default safety margin.
    sed -i -e 's/^ZEUS_VISION=.*/ZEUS_VISION=1/' -e 's/^ZEUS_VISION_GPU=.*/ZEUS_VISION_GPU=1/' \
           -e 's/^ZEUS_EMBED_GPU=.*/ZEUS_EMBED_GPU=1/' \
           -e 's/^ZEUS_EXTRA_ARGS=.*/ZEUS_EXTRA_ARGS=""/' "$f"
  fi
  # Bigger GPUs: a higher-quality quant and a longer context, still fully on the GPU.
  if (( vram >= 16 )); then
    sed -i -e 's|^ZEUS_MODEL=.*|ZEUS_MODEL="unsloth/Qwen3.5-9B-GGUF:Q8_0"|' -e 's/^ZEUS_CTX=.*/ZEUS_CTX=65536/' "$f"
  elif (( vram >= 12 )); then
    sed -i -e 's|^ZEUS_MODEL=.*|ZEUS_MODEL="unsloth/Qwen3.5-9B-GGUF:Q6_K"|' -e 's/^ZEUS_CTX=.*/ZEUS_CTX=65536/' "$f"
  fi
  ok "Tuned for ${cores} cores / ${threads} threads, ${vram} GB VRAM, ${ram} GB RAM"
}

write_config() {
  step "Writing ZEUS configuration"
  mkdir -p "$CONF_DIR"
  if [[ ! -s "$CONF_DIR/api-key" ]]; then
    ( umask 077; head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40 > "$CONF_DIR/api-key" )
  fi
  record "created	$CONF_DIR"
  if [[ ! -f "$CONF_DIR/zeus.conf" ]]; then
    cat > "$CONF_DIR/zeus.conf" <<'ZEUS_EOF_CONF'
@@ZEUS_CONF@@
ZEUS_EOF_CONF
    tune_conf "$CONF_DIR/zeus.conf"
  fi
  # shellcheck source=/dev/null
  source "$CONF_DIR/zeus.conf"

  put_file "$ZEUS_HOME/bin/zeus-server" 755 <<'ZEUS_EOF_SERVER'
@@ZEUS_SERVER@@
ZEUS_EOF_SERVER
  put_file "$BIN_DIR/zeus" 755 <<'ZEUS_EOF_LAUNCHER'
@@ZEUS_LAUNCHER@@
ZEUS_EOF_LAUNCHER

  put_file "$UNIT_DIR/zeus-embed.service" 644 <<'ZEUS_EOF_UNIT_EMBED'
[Unit]
Description=ZEUS embedding server (code search)

[Service]
ExecStart=%h/.local/share/zeus/bin/zeus-server embed
Restart=on-failure
RestartSec=5
MemoryMax=4G
ZEUS_EOF_UNIT_EMBED
  local ram; ram=$(ram_gb)
  put_file "$UNIT_DIR/zeus-llm.service" 644 <<ZEUS_EOF_UNIT_LLM
[Unit]
Description=ZEUS model server (Qwen3.5-9B on llama.cpp Vulkan)
Wants=zeus-embed.service
After=zeus-embed.service

[Service]
ExecStart=%h/.local/share/zeus/bin/zeus-server llm
Restart=on-failure
RestartSec=10
# Protects the desktop: if a huge context fills RAM, the model server is stopped, not your PC.
MemoryHigh=$(( ram - 6 ))G
MemoryMax=$(( ram - 4 ))G
ZEUS_EOF_UNIT_LLM
  systemctl --user daemon-reload

  local projects="$HOME/Projects"; [[ -d "$projects" ]] || projects="$HOME"
  local term="x-terminal-emulator -e"
  if command -v kitty >/dev/null; then term="kitty --title ZEUS --directory $projects"
  elif command -v konsole >/dev/null; then term="konsole --workdir $projects -e"
  elif command -v gnome-terminal >/dev/null; then term="gnome-terminal --working-directory=$projects --"
  elif command -v ptyxis >/dev/null; then term="ptyxis --working-directory=$projects --"
  elif command -v xfce4-terminal >/dev/null; then term="xfce4-terminal --working-directory=$projects -x"
  elif command -v alacritty >/dev/null; then term="alacritty --working-directory $projects -e"
  elif command -v wezterm >/dev/null; then term="wezterm start --cwd $projects --"
  elif command -v foot >/dev/null; then term="foot -D $projects"
  fi
  put_file "$APP_DIR/zeus.desktop" 644 <<ZEUS_EOF_DESKTOP
[Desktop Entry]
Type=Application
Name=ZEUS
GenericName=Local AI coding agent
Comment=Local AI coding agent
Exec=$term $BIN_DIR/zeus code $projects
Icon=applications-development
Terminal=false
Categories=Development;
ZEUS_EOF_DESKTOP

  # /vision on|off|status in the OpenCode TUI: the shell block runs before the prompt is sent.
  put_file "$OC_DIR/commands/vision.md" 644 <<'ZEUS_EOF_CMD_VISION'
---
description: Turn ZEUS vision on or off (on | off | status). Switching reloads the model (1-3 minutes).
model: zeus/qwen#fast
---
!`"$HOME/.local/bin/zeus" vision $1 2>&1 | tail -2`

Tell the user the vision status shown above in one short line. Do not call any tools.
ZEUS_EOF_CMD_VISION
  put_file "$OC_DIR/zeus/ZEUS.md" 644 <<'ZEUS_EOF_RULES'
@@ZEUS_MD@@
ZEUS_EOF_RULES
@@SKILLS@@
  write_opencode_json
  "$(cat "$ZEUS_HOME/opencode-path")" service restart >/dev/null 2>&1 || true
  ok "Configuration written"
}

write_opencode_json() {
  local serena; serena="$(command -v serena || echo "$BIN_DIR/serena")"
  local json
  json=$(ZEUS_KEY="$(cat "$CONF_DIR/api-key")" ZEUS_SERENA="$serena" ZEUS_HOME="$ZEUS_HOME" OC_DIR="$OC_DIR" \
    ZEUS_PORT="$ZEUS_PORT" ZEUS_CTX="$ZEUS_CTX" python3 - <<'ZEUS_EOF_JSON'
import json, os
e = os.environ
home = e["ZEUS_HOME"]
fast = "zeus/qwen#fast"
PRO_PROMPT = r"""@@ZEUS_PRO@@"""
# Advertise less context than the server has, so compaction starts while the summary still fits.
ctx = int(e["ZEUS_CTX"])
reserve = ctx // 4
ctx_limit = ctx - reserve
out_limit = min(16384, reserve)
# Qwen3.5 has no thinking levels, only on/off: Lightning = off, ZEUS and Pro = on.
variants = [{"id": "max", "body": {"chat_template_kwargs": {"enable_thinking": True}}},
            {"id": "fast", "body": {"chat_template_kwargs": {"enable_thinking": False}}}]
cfg = {
    "$schema": "https://opencode.ai/config.json",
    "model": "zeus/qwen",
    "default_agent": "zeus",
    "update": "notify",
    "share": "disabled",
    "instructions": [f"{e['OC_DIR']}/zeus/ZEUS.md"],
    "websearch": {"provider": "tinyfish"},
    "compaction": {"auto": True, "background": False, "keep": {"tokens": ctx // 8}, "buffer": "15%"},
    "tool_output": {"max_bytes": ctx // 2},  # ~1/8 of the context per tool result
    "providers": {
        "zeus": {
            "name": "ZEUS (local llama.cpp)",
            "package": "@opencode/ai/providers/openai-compatible",
            "settings": {
                "baseURL": f"http://127.0.0.1:{e['ZEUS_PORT']}/v1",
                "apiKey": e["ZEUS_KEY"],
                "headerTimeout": False,
                "chunkTimeout": 1800000,
            },
            "compatibility": {"reasoningField": "reasoning_content", "maxTokensField": "max_tokens",
                              "supportsPromptCacheKey": False},
            "models": {
                "qwen": {
                    "modelID": "zeus",
                    "name": "ZEUS · Qwen3.5-9B (local)",
                    "capabilities": {"tools": True,
                                     "input": ["text"], "output": ["text"], "temperature": True},
                    "limit": {"context": ctx_limit, "output": out_limit},
                    "variants": variants,
                },
                # Same server, but OpenCode may send images. Only zeus-pro uses it, so the fast modes never
                # wait for image encoding. Images work while vision is on (zeus vision on, or /vision on).
                "qwen-vision": {
                    "modelID": "zeus",
                    "name": "ZEUS Vision · Qwen3.5-9B (local)",
                    "capabilities": {"tools": True, "input": ["text", "image"], "output": ["text"],
                                     "temperature": True},
                    "limit": {"context": ctx_limit, "output": out_limit},
                    "variants": variants,
                },
            },
        }
    },
    "agents": {
        "zeus-lightning": {
            "description": "ZEUS Lightning: no thinking, fastest. For quick answers, small edits, renames, docs and simple UI.",
            "mode": "primary",
            "model": "zeus/qwen#fast",
            "steps": 150,
            "color": "#4FC3F7",
        },
        "zeus": {
            "description": "ZEUS: the default. Searches before it acts, changes little, verifies everything.",
            "mode": "primary",
            "model": "zeus/qwen",
            "steps": 150,
            "color": "#F5C518",
        },
        "zeus-pro": {
            "description": "ZEUS Pro: senior engineer with thinking, more steps, a strict debugging method and vision. For architecture, hard algorithms, "
                           "physics, concurrency, security, visual checks of UIs and games, and bugs that resisted "
                           "2 fix attempts. Give it a full brief: goal, files, what was tried, exact errors.",
            "mode": "all",
            "model": "zeus/qwen-vision#max",
            "steps": 200,
            "color": "#E040FB",
            "system": PRO_PROMPT,
        },
        "review": {
            "description": "Reviews the current changes (git diff) for bugs, missed edge cases, security issues "
                           "and failing checks. Read-only. Use after finishing a feature or fix.",
            "mode": "subagent",
            "model": "zeus/qwen",
            "steps": 40,
            "system": (
                "You are ZEUS-Review, a strict senior code reviewer. Inspect the changes with `git diff` "
                "(and `git diff --staged`). If those are empty because the work is committed, review the files named "
                "in your brief. Read the surrounding code and run `zeus_verify`. If PLAN.md exists, check that every "
                "requirement (R1..., E1...) is really implemented and report the ones that are missing. Report only real "
                "problems: bugs, wrong logic, unhandled errors, security issues, missing tests, failing checks. "
                "For each: file:line, the problem, and a concrete fix. If everything is fine, say so in one line. "
                "Never edit files."
            ),
            "permissions": [{"action": "edit", "resource": "*", "effect": "deny"}],
        },
        "build": {"disabled": True},
        "plan": {"disabled": True},
        "explore": {"model": fast},
        "title": {"model": fast},
        "summary": {"model": fast},
    },
    "permissions": [
        {"action": "*", "resource": "*", "effect": "allow"},
        {"action": "external_directory", "resource": "*", "effect": "ask"},
        {"action": "read", "resource": "*.env", "effect": "ask"},
        {"action": "read", "resource": "*.env.*", "effect": "ask"},
        {"action": "read", "resource": "*/.config/zeus/*", "effect": "deny"},
        {"action": "shell", "resource": "sudo *", "effect": "ask"},
        {"action": "shell", "resource": "pacman *", "effect": "ask"},
        {"action": "shell", "resource": "paru *", "effect": "ask"},
        {"action": "shell", "resource": "yay *", "effect": "ask"},
        {"action": "shell", "resource": "systemctl *", "effect": "ask"},
        {"action": "shell", "resource": "rm -rf *", "effect": "ask"},
        {"action": "shell", "resource": "rm -fr *", "effect": "ask"},
        {"action": "shell", "resource": "git reset --hard*", "effect": "ask"},
        {"action": "shell", "resource": "git clean *", "effect": "ask"},
        {"action": "shell", "resource": "gh repo edit *", "effect": "ask"},
        {"action": "shell", "resource": "git push --force*", "effect": "deny"},
        {"action": "shell", "resource": "git push -f*", "effect": "deny"},
        {"action": "shell", "resource": "git push * --force*", "effect": "deny"},
        {"action": "shell", "resource": "git push * -f", "effect": "deny"},
        {"action": "shell", "resource": "git push * -f *", "effect": "deny"},
        {"action": "shell", "resource": "gh repo delete *", "effect": "deny"},
        {"action": "shell", "resource": "dd *", "effect": "deny"},
        {"action": "shell", "resource": "mkfs*", "effect": "deny"},
    ],
    "mcp": {
        "servers": {
            "zeus": {
                "type": "local",
                "command": [f"{home}/venv/bin/python", f"{home}/mcp/zeus_tools.py"],
                "codemode": False,
                "timeout": {"execution": 1800000},
            },
            "serena": {
                "type": "local",
                "command": [e["ZEUS_SERENA"], "start-mcp-server", "--project-from-cwd", "--context", "ide",
                            "--add-mode", "no-memories", "--agent-interface", "tools",
                            "--enable-web-dashboard", "false", "--open-web-dashboard", "false"],
                "environment": {"SERENA_USAGE_REPORTING": "false"},
                "codemode": False,
                "timeout": {"startup": 120000},
            },
            "context7": {
                "type": "remote",
                "url": "https://mcp.context7.com/mcp",
                "oauth": False,
                "codemode": False,
            },
        }
    },
}
print(json.dumps(cfg, indent=2, ensure_ascii=False))
ZEUS_EOF_JSON
  )
  # OpenCode reads opencode.json and opencode.jsonc: move an existing .jsonc aside too.
  if [[ -e "$OC_DIR/opencode.jsonc" ]]; then put_file "$OC_DIR/opencode.jsonc" 600 <<< '{}'; fi
  printf '%s\n' "$json" | put_file "$OC_DIR/opencode.json" 600
}

smoke_test() {
  step "Starting ZEUS for the first time (loading ~6 GB, under a minute)"
  if ! "$BIN_DIR/zeus" on; then
    warn "The model server did not start. Check: zeus logs  (then: zeus on)"
    return 0
  fi
  "$BIN_DIR/zeus" bench || warn "Benchmark failed. See: zeus logs"
  step "Testing the OpenCode connection"
  if (cd "$(mktemp -d)" && timeout 600 "$(cat "$ZEUS_HOME/opencode-path")" run --model zeus/qwen "Reply with exactly: ZEUS ONLINE" 2>&1 | tail -5); then
    ok "OpenCode talks to ZEUS"
  else
    warn "OpenCode test did not finish. Open ZEUS with: zeus"
  fi
}

main() {
  printf '%s\n' "${c_y}
   ███████╗███████╗██╗   ██╗███████╗
   ╚══███╔╝██╔════╝██║   ██║██╔════╝
     ███╔╝ █████╗  ██║   ██║███████╗
    ███╔╝  ██╔══╝  ██║   ██║╚════██║
   ███████╗███████╗╚██████╔╝███████║
   ╚══════╝╚══════╝ ╚═════╝ ╚══════╝   local coding agent${c_0}"
  preflight
  install_packages
  github_login
  install_opencode
  install_tools
  write_config
  build_llama
  download_models
  smoke_test
  step "Done"
  cat <<EOF
  Start ZEUS in a project:   cd ~/Projects/my-app; zeus
  Browser UI (images/files): zeus web
  Unload the model:          zeus off
  Speed test / settings:     zeus bench / zeus config
  ZEUS is also in your app menu. Make sure ~/.local/bin is in PATH
  (fish: fish_add_path ~/.local/bin).
EOF
}

[[ "${ZEUS_SOURCE_ONLY:-0}" == 1 ]] || main "$@"
