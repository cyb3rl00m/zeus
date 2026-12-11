#!/usr/bin/env bash
# =============================================================================
#  ZEUS uninstaller - removes everything install.sh added and restores what it replaced.
#  Run from fish or bash:   bash uninstall.sh        (add -y to skip questions)
#
#  Kept on purpose: your projects, git settings, the GitHub login (gh auth logout
#  removes it) and any .serena/ or .zeus/ folders inside your projects.
# =============================================================================
set -Euo pipefail

ZEUS_HOME="$HOME/.local/share/zeus"
CONF_DIR="$HOME/.config/zeus"
MANIFEST="$ZEUS_HOME/manifest"
YES=0; [[ "${1:-}" == "-y" ]] && YES=1

c_y=$'\033[1;33m'; c_g=$'\033[1;32m'; c_0=$'\033[0m'
ok()   { printf '%s✔ %s%s\n' "$c_g" "$*" "$c_0"; }
warn() { printf '%s! %s%s\n' "$c_y" "$*" "$c_0"; }
ask()  { (( YES )) && return 0; local a; read -r -p "$1 [y/N] " a < /dev/tty; [[ "$a" =~ ^[Yy]$ ]]; }

# Only ever delete inside the home directory, never the home directory itself.
safe_rm() {
  local p="$1"
  case "$p" in
    "$HOME"/?*) rm -rf -- "$p" ;;
    *) warn "Refusing to delete $p (outside your home folder)" ;;
  esac
}

[[ $EUID -ne 0 ]] || { echo "Run as your normal user, not root."; exit 1; }
echo "${c_y}This removes ZEUS: model servers, the downloaded models, llama.cpp build, tools, configs and the app entry.${c_0}"
ask "Uninstall ZEUS?" || exit 0

# 1. Stop servers
systemctl --user stop zeus-llm.service zeus-embed.service 2>/dev/null || true
ok "Model servers stopped"

# 2. Undo the manifest, newest entry first
pkgs=(); family=arch
if [[ -f "$MANIFEST" ]]; then
  mapfile -t lines < <(tac "$MANIFEST")
  for line in "${lines[@]}"; do
    IFS=$'\t' read -r kind path extra <<< "$line"
    case "$kind" in
      created)
        [[ "$path" == "$ZEUS_HOME"* ]] && continue
        safe_rm "$path"
        rmdir "$(dirname "$path")" 2>/dev/null || true ;;  # drop the folder too if it is now empty
      backup)
        if [[ -e "$extra" || -L "$extra" ]]; then
          mkdir -p "$(dirname "$path")"; rm -rf -- "$path"; mv "$extra" "$path"; ok "Restored $path"
        fi ;;
      dir) safe_rm "$path" ;;
      uvtool) uv tool uninstall "$path" >/dev/null 2>&1 && ok "Removed $path" ;;
      opencode)
        if [[ -x "$path/opencode" ]]; then
          "$path/opencode" service stop >/dev/null 2>&1 || true
          rm -f "$path/opencode" "$path/opencode2"
          rmdir "$path" "$(dirname "$path")" 2>/dev/null || true
          ok "Removed OpenCode (installed by ZEUS)"
        fi ;;
      pkg) pkgs+=("$path") ;;
      pkgmgr) family="$path" ;;
    esac
  done
else
  warn "No install manifest found: removing the default ZEUS paths only."
  for p in "$HOME/.local/bin/zeus" "$HOME/.config/systemd/user/zeus-llm.service" \
           "$HOME/.config/systemd/user/zeus-embed.service" "$HOME/.local/share/applications/zeus.desktop" \
           "$HOME/.config/opencode/zeus" "$HOME/.config/opencode/skills/zeus-debug" \
           "$HOME/.config/opencode/skills/zeus-tests" "$HOME/.config/opencode/skills/zeus-refactor" \
           "$HOME/.config/opencode/skills/zeus-new-project" "$HOME/.config/opencode/skills/zeus-ship" \
           "$HOME/.config/opencode/skills/zeus-plan" "$HOME/.config/opencode/skills/zeus-web" \
           "$HOME/.config/opencode/commands/vision.md"; do
    [[ -e "$p" ]] && safe_rm "$p"
  done
  warn "Check ~/.config/opencode/opencode.json yourself: it may still point to ZEUS."
fi
rmdir "$HOME/.config/opencode/skills" "$HOME/.config/opencode" 2>/dev/null || true
systemctl --user daemon-reload 2>/dev/null || true
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
ok "Config files removed and your previous files restored"

# 3. Models, build, tools, settings
safe_rm "$ZEUS_HOME"
safe_rm "$CONF_DIR"
ok "Models, llama.cpp and ZEUS data deleted"

# 4. System packages that ZEUS installed (only those that were missing before)
if (( ${#pkgs[@]} )); then
  echo "ZEUS installed these system packages: ${pkgs[*]}"
  if ask "Remove them too? (other programs may use them)"; then
    for p in "${pkgs[@]}"; do
      case "$family" in
        # apt and dnf would also remove packages that depend on it: only remove a package nothing else needs.
        debian) [[ "$(apt-get -s remove "$p" 2>/dev/null | grep -c '^Remv')" == 1 ]] && sudo apt-get remove -y "$p" >/dev/null 2>&1 ;;
        fedora) ! rpm -q --whatrequires "$p" >/dev/null 2>&1 && sudo dnf remove -y "$p" >/dev/null 2>&1 ;;
        *)      sudo pacman -Rns --noconfirm "$p" >/dev/null 2>&1 ;;
      esac && ok "Removed $p" || warn "Kept $p (needed by something else)"
    done
  fi
fi

ok "ZEUS is uninstalled."
