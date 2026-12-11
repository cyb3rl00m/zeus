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
#!/usr/bin/env python3
"""ZEUS tools: an MCP server that gives the local model hybrid code search (RAG),
a compact repo map and a one-call project verifier (lint / typecheck / tests)."""
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

import numpy as np

HOME = Path.home()
DATA = Path(os.environ.get("ZEUS_HOME", HOME / ".local/share/zeus"))
EMBED_URL = os.environ.get("ZEUS_EMBED_URL", "http://127.0.0.1:8091/v1/embeddings")
KEY_FILE = Path(os.environ.get("ZEUS_API_KEY_FILE", HOME / ".config/zeus/api-key"))
# Qwen3-Embedding query format; documents are embedded without an instruction.
QUERY_PREFIX = "Instruct: Given a code search query, retrieve relevant code snippets that answer the query\nQuery:"

SKIP_DIRS = {".git", "node_modules", ".venv", "venv", "__pycache__", "dist", "build", "target",
             ".gradle", ".idea", ".mypy_cache", ".pytest_cache", ".ruff_cache", ".next", ".cache",
             "vendor", ".tox", "out", "bin", "obj", ".serena", ".zeus"}
SKIP_FILES = {"package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Cargo.lock", "poetry.lock",
              "uv.lock", "composer.lock", "Gemfile.lock", "go.sum", "bun.lock", "bun.lockb"}
SKIP_SUFFIX = (".min.js", ".min.css", ".map", ".svg", ".lock", ".pdf", ".png", ".jpg", ".jpeg",
               ".gif", ".webp", ".ico", ".zip", ".gz", ".xz", ".tar", ".jar", ".so", ".o", ".a",
               ".class", ".pyc", ".gguf", ".bin", ".exe", ".dll", ".woff", ".woff2", ".ttf")
MAX_FILE_BYTES = 512_000
MAX_FILES = 8000
CHUNK_LINES, MAX_CHUNK_LINES, MAX_CHUNK_CHARS = 60, 120, 6000
OUT_CAP = 12_000

BOUNDARY = re.compile(
    r"^\s{0,4}(?:(?:export|default|pub(?:\([\w:]+\))?|public|private|protected|internal|static|async|"
    r"override|abstract|final|data|sealed|suspend|open|inline|extern|unsafe|virtual)\s+)*"
    r"(?:def|class|fn|func|function|interface|struct|enum|impl|trait|type|module|namespace|fun|"
    r"object|record|macro_rules!|#{1,4}\s)")
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]{2,}")
STOP = {"the", "and", "for", "with", "that", "this", "from", "where", "what", "how", "does", "into",
        "are", "find", "code", "file", "function", "which", "when", "use", "used", "using"}


# ---------------------------------------------------------------- helpers
def _root(path: str) -> Path:
    p = Path(path).expanduser() if path else Path.cwd()
    if not p.is_absolute():
        p = Path.cwd() / p
    p = p.resolve()
    if p.is_file():
        p = p.parent
    try:
        top = subprocess.run(["git", "-C", str(p), "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True, timeout=10)
        if top.returncode == 0 and top.stdout.strip():
            return Path(top.stdout.strip())
    except (OSError, subprocess.TimeoutExpired):
        pass
    return p


def _list_files(root: Path) -> list[str]:
    rels: list[str] = []
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-co", "--exclude-standard", "-z"],
                             capture_output=True, timeout=60)
        if out.returncode == 0:
            rels = [r for r in out.stdout.decode(errors="replace").split("\0") if r]
    except (OSError, subprocess.TimeoutExpired):
        pass
    if not rels:
        for d, dirs, files in os.walk(root):
            dirs[:] = [x for x in dirs if x not in SKIP_DIRS and not x.startswith(".")]
            rels += [os.path.relpath(os.path.join(d, f), root) for f in files]
            if len(rels) > MAX_FILES * 2:
                break
    keep = []
    for r in rels:
        parts = Path(r).parts
        name = parts[-1]
        if any(x in SKIP_DIRS for x in parts[:-1]) or name in SKIP_FILES or name.lower().endswith(SKIP_SUFFIX):
            continue
        keep.append(r)
    return sorted(keep)[:MAX_FILES]


def _read_text(path: Path) -> str | None:
    try:
        if path.stat().st_size > MAX_FILE_BYTES:
            return None
        raw = path.read_bytes()
    except OSError:
        return None
    if b"\0" in raw[:8192]:
        return None
    return raw.decode("utf-8", errors="replace")


def chunk(text: str) -> list[tuple[int, int, str]]:
    """Split into (start_line, end_line, text) chunks, 1-based inclusive, cut at definitions."""
    lines = text.splitlines()
    spans, start = [], 0
    for i, line in enumerate(lines):
        size = i - start
        at_def = BOUNDARY.match(line) is not None
        if size >= MAX_CHUNK_LINES or (size >= CHUNK_LINES and (at_def or not line.strip())):
            spans.append((start, i))
            start = i
    if start < len(lines):
        spans.append((start, len(lines)))
    out = []
    for s, e in spans:
        body = "\n".join(lines[s:e])
        while len(body) > MAX_CHUNK_CHARS and e - s > 1:  # very long lines: halve until it fits
            e = s + max(1, (e - s) // 2)
            body = "\n".join(lines[s:e])
        if body.strip():
            out.append((s + 1, e, body[:MAX_CHUNK_CHARS]))
    return out


def _split_ident(word: str) -> list[str]:
    parts = re.findall(r"[A-Z]+(?=[A-Z][a-z])|[A-Z]?[a-z]+|[A-Z]+|\d+", word.replace("_", " "))
    return [p.lower() for p in parts if len(p) > 1]


def _fts_text(text: str) -> str:
    extra = set()
    for w in set(IDENT.findall(text)):
        parts = _split_ident(w)
        if len(parts) > 1:
            extra.update(parts)
    return text + "\n" + " ".join(sorted(extra))


def _fts_query(q: str) -> str:
    toks = []
    for w in IDENT.findall(q) + re.findall(r"[A-Za-z0-9]{2,}", q):
        for t in [w.lower()] + _split_ident(w):
            if t not in STOP and len(t) > 1 and t not in toks:
                toks.append(t)
    return " OR ".join(f'"{t}"' for t in toks[:24])


def _api_key() -> str:
    try:
        return KEY_FILE.read_text().strip()
    except OSError:
        return ""


def embed(texts: list[str]) -> np.ndarray:
    req = urllib.request.Request(EMBED_URL, data=json.dumps({"input": texts, "model": "embed"}).encode(),
                                 headers={"Content-Type": "application/json",
                                          "Authorization": f"Bearer {_api_key()}"})
    with urllib.request.urlopen(req, timeout=300) as r:
        data = json.load(r)["data"]
    vecs = np.array([d["embedding"] for d in sorted(data, key=lambda d: d["index"])], dtype=np.float32)
    return vecs / np.maximum(np.linalg.norm(vecs, axis=1, keepdims=True), 1e-9)


# ---------------------------------------------------------------- index
class Index:
    _cache: dict[str, tuple[int, np.ndarray, np.ndarray]] = {}
    _lock = threading.Lock()

    def __init__(self, root: Path):
        self.root = root
        DATA.joinpath("rag").mkdir(parents=True, exist_ok=True)
        self.key = hashlib.sha1(str(root).encode()).hexdigest()[:16]
        self.db = sqlite3.connect(DATA / "rag" / f"{self.key}.db")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, mtime REAL, size INTEGER);
            CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, path TEXT, start INTEGER,
                                              end INTEGER, text TEXT, emb BLOB);
            CREATE INDEX IF NOT EXISTS chunks_path ON chunks(path);
            CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(text, tokenize="unicode61 tokenchars '_'");
            CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
        """)

    def update(self) -> str:
        t0 = time.time()
        files = _list_files(self.root)
        known = {p: (m, s) for p, m, s in self.db.execute("SELECT path, mtime, size FROM files")}
        changed, seen = 0, set(files)
        for rel in files:
            fp = self.root / rel
            try:
                st = fp.stat()
            except OSError:
                continue
            if known.get(rel) == (st.st_mtime, st.st_size):
                continue
            self._drop(rel)
            text = _read_text(fp)
            self.db.execute("INSERT OR REPLACE INTO files VALUES(?,?,?)", (rel, st.st_mtime, st.st_size))
            if text is None:
                continue
            for s, e, body in chunk(text):
                cur = self.db.execute("INSERT INTO chunks(path,start,end,text) VALUES(?,?,?,?)", (rel, s, e, body))
                self.db.execute("INSERT INTO fts(rowid, text) VALUES(?,?)", (cur.lastrowid, _fts_text(rel + "\n" + body)))
            changed += 1
        for rel in set(known) - seen:
            self._drop(rel)
            self.db.execute("DELETE FROM files WHERE path=?", (rel,))
            changed += 1
        self.db.commit()
        embedded, note = self._embed_missing()
        if changed or embedded:
            self._bump()
        n = self.db.execute("SELECT count(*) FROM chunks").fetchone()[0]
        msg = f"index: {len(files)} files, {n} chunks, {changed} files updated, {embedded} chunks embedded ({time.time() - t0:.1f}s)"
        return msg + (f"; {note}" if note else "")

    def _drop(self, rel: str):
        ids = [r[0] for r in self.db.execute("SELECT id FROM chunks WHERE path=?", (rel,))]
        self.db.executemany("DELETE FROM fts WHERE rowid=?", [(i,) for i in ids])
        self.db.execute("DELETE FROM chunks WHERE path=?", (rel,))

    def _embed_missing(self) -> tuple[int, str]:
        rows = self.db.execute("SELECT id, path, text FROM chunks WHERE emb IS NULL").fetchall()
        done = 0
        try:
            for i in range(0, len(rows), 16):
                batch = rows[i:i + 16]
                vecs = embed([f"{p}\n{t}" for _, p, t in batch])
                self.db.executemany("UPDATE chunks SET emb=? WHERE id=?",
                                    [(v.tobytes(), r[0]) for v, r in zip(vecs, batch)])
                self.db.commit()
                done += len(batch)
        except (OSError, KeyError, ValueError) as e:
            return done, f"embedding server unavailable ({type(e).__name__}); keyword search only for {len(rows) - done} chunks"
        return done, ""

    def _bump(self):
        v = int((self.db.execute("SELECT v FROM meta WHERE k='version'").fetchone() or ["0"])[0]) + 1
        self.db.execute("INSERT OR REPLACE INTO meta VALUES('version', ?)", (str(v),))
        self.db.commit()

    def _vectors(self) -> tuple[np.ndarray, np.ndarray]:
        v = int((self.db.execute("SELECT v FROM meta WHERE k='version'").fetchone() or ["0"])[0])
        with self._lock:
            hit = self._cache.get(self.key)
            if hit and hit[0] == v:
                return hit[1], hit[2]
            rows = self.db.execute("SELECT id, emb FROM chunks WHERE emb IS NOT NULL").fetchall()
            ids = np.array([r[0] for r in rows], dtype=np.int64)
            mat = np.frombuffer(b"".join(r[1] for r in rows), dtype=np.float32).reshape(len(rows), -1) \
                if rows else np.zeros((0, 1), np.float32)
            self._cache[self.key] = (v, ids, mat)
            return ids, mat

    def search(self, query: str, k: int) -> list[tuple[int, float]]:
        ranks: dict[int, float] = {}
        fq = _fts_query(query)
        if fq:
            for pos, (cid,) in enumerate(self.db.execute(
                    "SELECT rowid FROM fts WHERE fts MATCH ? ORDER BY bm25(fts) LIMIT 40", (fq,))):
                ranks[cid] = ranks.get(cid, 0) + 1 / (60 + pos)
        ids, mat = self._vectors()
        if len(ids):
            try:
                q = embed([f"{QUERY_PREFIX}{query}"])[0]
                sims = mat @ q
                for pos, j in enumerate(np.argsort(-sims)[:40]):
                    cid = int(ids[j])
                    ranks[cid] = ranks.get(cid, 0) + 1 / (60 + pos)
            except (OSError, KeyError, ValueError):
                pass
        return sorted(ranks.items(), key=lambda x: -x[1])[:k]


def _window(body: str, start: int, query: str, n: int = 30) -> str:
    lines = body.splitlines()
    best = 0
    if len(lines) > n:
        toks = [t for t in _fts_query(query).replace('"', "").split(" OR ") if t]
        hits = [sum(t in ln.lower() for t in toks) for ln in lines]
        best = max(range(len(lines) - n + 1), key=lambda i: sum(hits[i:i + n]))
    return "\n".join(f"{start + best + i:>5}| {ln}" for i, ln in enumerate(lines[best:best + n]))


def code_search(query: str, k: int = 8, path: str = "") -> str:
    root = _root(path)
    idx = Index(root)
    status = idx.update()
    hits = idx.search(query, max(1, min(k, 20)))
    if not hits:
        return f"{status}\nNo matches for: {query}"
    out = [status, f"root: {root}"]
    for n, (cid, score) in enumerate(hits, 1):
        row = idx.db.execute("SELECT path, start, end, text FROM chunks WHERE id=?", (cid,)).fetchone()
        if not row:
            continue
        p, s, e, body = row
        out.append(f"\n[{n}] {p}:{s}-{e}\n{_window(body, s, query)}")
        if sum(map(len, out)) > OUT_CAP:
            out.append("\n(output capped; refine the query or read the files directly)")
            break
    return "\n".join(out)


# ---------------------------------------------------------------- repo map
KEEP_KINDS = {"class", "function", "method", "struct", "interface", "enum", "trait", "type", "typedef",
              "module", "namespace", "macro", "implementation", "object", "func", "union"}


def repo_map(path: str = "", max_chars: int = 8000) -> str:
    root = _root(path)
    files = _list_files(root)
    syms: dict[str, list[str]] = {}
    if shutil.which("ctags"):
        try:
            out = subprocess.run(["ctags", "--output-format=json", "--fields=+nKZ", "--extras=-F", "-f", "-", "-L", "-"],
                                 cwd=root, input="\n".join(files), capture_output=True, text=True, timeout=120)
            for line in out.stdout.splitlines():
                try:
                    t = json.loads(line)
                except ValueError:
                    continue
                if t.get("kind") in KEEP_KINDS:
                    name = f"{t['scope']}.{t['name']}" if t.get("scope") else t["name"]
                    syms.setdefault(t["path"], []).append(f"{name} @L{t.get('line', '?')}")
        except (OSError, subprocess.TimeoutExpired):
            syms = {}
    if not syms:
        for rel in files:
            text = _read_text(root / rel)
            if not text:
                continue
            found = [f"{ln.strip().rstrip(':{ ')[:70]} @L{i}" for i, ln in enumerate(text.splitlines(), 1)
                     if BOUNDARY.match(ln) and not ln.lstrip().startswith("#")]
            if found:
                syms[rel] = found
    out, total = [f"root: {root} ({len(files)} files)"], 0
    for rel in files:
        line = f"{rel}" + (": " + ", ".join(syms[rel][:25]) if rel in syms else "")
        total += len(line) + 1
        if total > max_chars:
            out.append(f"... ({len(files) - len(out) + 1} more files; pass path= to map a subdirectory)")
            break
        out.append(line)
    return "\n".join(out)


# ---------------------------------------------------------------- verify
def _checks(root: Path) -> list[str]:
    custom = root / ".zeus" / "verify"
    if custom.is_file():
        return [ln.strip() for ln in custom.read_text().splitlines() if ln.strip() and not ln.startswith("#")]
    cmds: list[str] = []
    has = lambda name: (root / name).exists()  # noqa: E731
    py = next((p for p in [root / ".venv/bin/python", root / "venv/bin/python"] if p.exists()), None)
    pyexe = str(py) if py else "python3"
    if has("pyproject.toml") or has("setup.py") or has("requirements.txt") or any(root.glob("*.py")):
        if shutil.which("ruff") or (py and (py.parent / "ruff").exists()):
            cmds.append("ruff check --output-format=concise .")
        cmds.append(f"{pyexe} -m compileall -q -f -x '/(\\.venv|venv|node_modules|\\.git|build|dist)/' .")
        has_tests = any(root.glob("test*/**/*.py")) or any(root.glob("**/test_*.py"))
        if has_tests and subprocess.run([pyexe, "-c", "import pytest"], capture_output=True).returncode == 0:
            cmds.append(f"{pyexe} -m pytest -x -q --no-header")
    if has("package.json"):
        try:
            scripts = json.loads((root / "package.json").read_text()).get("scripts", {})
        except ValueError:
            scripts = {}
        pm = "pnpm" if has("pnpm-lock.yaml") else "yarn" if has("yarn.lock") else "bun" if has("bun.lock") else "npm"
        if not has("node_modules"):
            cmds.append(f"echo 'node_modules missing: run {pm} install first' && false")
        for s in ("lint", "typecheck", "type-check", "check", "test", "build"):
            if s in scripts and "no test specified" not in scripts[s]:
                cmds.append(f"{pm} run {s}" + (" --silent" if pm == "npm" else ""))
        if has("tsconfig.json") and not ({"typecheck", "type-check"} & set(scripts)):
            cmds.append("npx --no-install tsc --noEmit")
    if has("Cargo.toml"):
        cmds += ["cargo check --all-targets --quiet", "cargo test --quiet"]
    if has("go.mod"):
        cmds += ["go vet ./...", "go test ./..."]
    if has("gradlew"):
        cmds.append("./gradlew build --console=plain -q")
    elif has("pom.xml"):
        cmds.append("mvn -q -B test")
    if any(root.glob("*.sln")) or any(root.glob("*.csproj")):
        cmds += ["dotnet build -nologo -v q", "dotnet test -nologo -v q"]
    if has("Makefile") and re.search(r"^test:", (root / "Makefile").read_text(errors="replace"), re.M):
        cmds.append("make test")
    pages = [str(p.relative_to(root)) for p in list(root.glob("*.html")) + list(root.glob("*/*.html"))
             if not set(p.relative_to(root).parts) & SKIP_DIRS][:20]
    if pages and shutil.which("node"):
        quoted = " ".join(f"'{h}'" for h in pages)
        cmds.append(f"'{sys.executable}' -I '{Path(__file__).resolve()}' --check-html {quoted}")
    shells = [str(p.relative_to(root)) for p in list(root.glob("*.sh"))[:50]]
    if shells:
        quoted = " ".join(f"'{s}'" for s in shells)
        cmds.append(f"shellcheck -S warning {quoted}" if shutil.which("shellcheck")
                    else f"for f in {quoted}; do bash -n \"$f\" || exit 1; done")
    return cmds


def verify(path: str = "", timeout_s: int = 600) -> str:
    root = _root(path)
    cmds = _checks(root)
    if not cmds:
        return (f"root: {root}\nNo checks detected. Create {root}/.zeus/verify with one shell command per line "
                "(e.g. the project's build and test commands), then call verify again.")
    out, failed = [f"root: {root}"], 0
    for c in cmds:
        t0 = time.time()
        try:
            r = subprocess.run(["bash", "-c", c], cwd=root, capture_output=True, text=True, timeout=timeout_s)
            code, text = r.returncode, (r.stdout + r.stderr).strip()
        except subprocess.TimeoutExpired:
            code, text = 124, f"timed out after {timeout_s}s"
        failed += code != 0
        tail = "\n".join(text.splitlines()[-60:])
        out.append(f"\n$ {c}\n-> {'OK' if code == 0 else f'FAILED (exit {code})'} in {time.time() - t0:.1f}s"
                   + (f"\n{tail}" if code != 0 and tail else ""))
    out.append(f"\nSUMMARY: {len(cmds) - failed}/{len(cmds)} checks passed")
    text = "\n".join(out)
    return text if len(text) <= OUT_CAP else text[:OUT_CAP // 3] + "\n...\n" + text[-2 * OUT_CAP // 3:]


SCRIPT_TAG = re.compile(r"<script\b([^>]*)>(.*?)</script\s*>", re.S | re.I)


def check_html(files: list[str]) -> int:
    """node --check every inline <script> in the given HTML files; errors keep the HTML line numbers."""
    bad = 0
    for f in files:
        html = Path(f).read_text(errors="replace")
        for m in SCRIPT_TAG.finditer(html):
            attrs, code = m.group(1).lower(), m.group(2)
            if "src=" in attrs or not code.strip():
                continue
            kind = re.search(r"type\s*=\s*[\"']?([^\"'\s>]+)", attrs)
            kind = kind.group(1) if kind else "text/javascript"
            if kind not in ("text/javascript", "application/javascript", "module"):
                continue
            pad = "\n" * html.count("\n", 0, m.start(2))  # keeps node's line numbers equal to the HTML's
            with tempfile.NamedTemporaryFile("w", suffix=".mjs" if kind == "module" else ".js", delete=False) as t:
                t.write(pad + code)
            r = subprocess.run(["node", "--check", t.name], capture_output=True, text=True)
            os.unlink(t.name)
            if r.returncode:
                bad += 1
                print(f"{f}: inline script has a syntax error\n" + (r.stderr or r.stdout).replace(t.name, f).strip())
    print(f"html: {len(files)} file(s) checked, {bad} broken script(s)")
    return 1 if bad else 0


# ---------------------------------------------------------------- self-test
def selftest() -> None:
    global EMBED_URL, DATA
    EMBED_URL = "http://127.0.0.1:9/v1/embeddings"  # closed port: exercises the keyword-only fallback
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        DATA = root / ".zeus-data"
        (root / "auth.py").write_text("import hashlib\n\n\ndef checkUserPassword(user, pw):\n"
                                      "    return hashlib.sha256(pw.encode()).hexdigest() == user.hash\n")
        (root / "web.py").write_text("".join(f"def render_page_{i}(title):\n    return title\n\n\n" for i in range(60)))
        assert len(chunk((root / "web.py").read_text())) >= 2, "long file must split"
        res = code_search("where is the user password checked", path=d)
        assert "auth.py" in res.split("[1]")[1].splitlines()[0], res
        m = repo_map(d)
        assert "checkUserPassword" in m, m
        v = verify(d)
        assert "SUMMARY:" in v and "compileall" in v, v
        (root / "auth.py").write_text("def broken(:\n")
        assert "FAILED" in verify(d), "syntax error must fail verify"
        (root / "auth.py").write_text("ok = 1\n")
        if shutil.which("node"):
            (root / "index.html").write_text("<html>\n<script>\nconst a = 1;\n</script>\n</html>\n")
            assert "check-html" in verify(d) and "FAILED" not in verify(d), verify(d)
            (root / "index.html").write_text("<html>\n<script>\nconst a = ;\n</script>\n</html>\n")
            assert "FAILED" in verify(d) and "index.html:3" in verify(d), verify(d)
    print("zeus_tools selftest: OK")


def main() -> None:
    if "--selftest" in sys.argv:
        selftest()
        return
    if "--check-html" in sys.argv:
        sys.exit(check_html(sys.argv[sys.argv.index("--check-html") + 1:]))
    from mcp.server.mcpserver import MCPServer

    mcp = MCPServer("zeus", instructions=(
        "ZEUS project tools. code_search: semantic+keyword search over the current repository (auto-indexes). "
        "repo_map: compact list of files and their symbols. verify: runs the project's lint/typecheck/tests."))

    @mcp.tool(name="code_search")
    def code_search_tool(query: str, k: int = 8, path: str = "") -> str:
        """Search the repository by meaning AND keywords. Use for concept questions like
        'where are API tokens validated' or 'how is the config file loaded'. Returns file:line ranges
        with code. path: optional repo or subfolder (defaults to the current project)."""
        return code_search(query, k, path)

    @mcp.tool(name="repo_map")
    def repo_map_tool(path: str = "", max_chars: int = 8000) -> str:
        """List the project's files with their classes/functions and line numbers. Call once when
        starting work in an unfamiliar repository. path: optional subfolder to zoom in."""
        return repo_map(path, max_chars)

    @mcp.tool(name="verify")
    def verify_tool(path: str = "", timeout_s: int = 600) -> str:
        """Run the project's checks (linters, type checks, compile, tests) and report failures.
        Call after every code change and before saying a task is done."""
        return verify(path, timeout_s)

    mcp.run()


if __name__ == "__main__":
    main()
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
# ZEUS settings. Edit, then run: zeus restart
# The installer tuned these to this PC (CPU cores, GPU memory, RAM). Measure changes with: zeus bench

# Main model (Hugging Face repo:quant, cached in ~/.local/share/zeus/models).
# Qwen3.5-9B: a dense 9B model that fits fully into the GPU. Pick the quant by VRAM:
#   8 GB:  unsloth/Qwen3.5-9B-GGUF:Q4_K_M   (5.7 GB)
#   12 GB: unsloth/Qwen3.5-9B-GGUF:Q6_K     (7.5 GB, better quality)
#   16 GB: unsloth/Qwen3.5-9B-GGUF:Q8_0     (9.5 GB, near-lossless)
# After a change run: zeus update-models
ZEUS_MODEL="unsloth/Qwen3.5-9B-GGUF:Q4_K_M"
ZEUS_PORT=8090

# Context window in tokens. 65536 fits an 8 GB GPU with Q4_K_M (measured: RX 7600, 7.1 GiB used, 47 tok/s).
# If ZEUS gets slow and VRAM is full, use 32768.
ZEUS_CTX=65536

# CPU threads: generation = physical cores, prompt processing = all threads.
ZEUS_THREADS=6
ZEUS_BATCH_THREADS=12

# Multi-token prediction drafts per step (speculative decoding). 0 = off.
# Qwen3.5-9B GGUFs ship without an MTP head, so it stays off.
ZEUS_MTP=0

# 1 = the model thinks before answering (better logic, more tokens). 0 = no thinking.
# The OpenCode modes override it per request: zeus-lightning = off, zeus and zeus-pro = on.
ZEUS_THINKING=1

# 1 = load the vision projector so zeus-pro can look at screenshots for visual tests. 0 = text only.
# Switch it any time with: zeus vision on|off   (or /vision on|off inside OpenCode).
# On 8 GB GPUs it costs ~15% speed in every mode while on, so the default there is off.
ZEUS_VISION=0
# Where the image encoder runs. 0 = CPU: costs ~1 GB RAM but no VRAM, so text speed stays the same;
# each image takes a few seconds to read. 1 = GPU: faster images, but ~0.9 GB VRAM (only for 12 GB+ GPUs).
ZEUS_VISION_GPU=0

# Extra llama.cpp flags. llama.cpp auto-fits the model into free VRAM.
# "-fitt 1024" keeps 1 GB of VRAM free for the desktop (8 GB GPUs).
ZEUS_EXTRA_ARGS="-fitt 1024"

# Embedding model for code search (RAG).
ZEUS_EMBED_MODEL="Qwen/Qwen3-Embedding-0.6B-GGUF:Q8_0"
ZEUS_EMBED_PORT=8091
# 1 = embeddings on the GPU (faster indexing, ~0.8 GB VRAM). 0 = CPU (best on 8 GB GPUs).
ZEUS_EMBED_GPU=0
ZEUS_EOF_CONF
    tune_conf "$CONF_DIR/zeus.conf"
  fi
  # shellcheck source=/dev/null
  source "$CONF_DIR/zeus.conf"

  put_file "$ZEUS_HOME/bin/zeus-server" 755 <<'ZEUS_EOF_SERVER'
#!/usr/bin/env bash
# ZEUS model servers, started by systemd (zeus-llm.service / zeus-embed.service).
set -euo pipefail
ZEUS_HOME="$HOME/.local/share/zeus"
# shellcheck source=/dev/null
source "$HOME/.config/zeus/zeus.conf"
export LLAMA_CACHE="$ZEUS_HOME/models"
KEY_FILE="$HOME/.config/zeus/api-key"
read -r -a extra <<< "${ZEUS_EXTRA_ARGS:-}"

case "${1:-}" in
  llm)
    args=(serve -hf "$ZEUS_MODEL" --offline --alias zeus
      --host 127.0.0.1 --port "$ZEUS_PORT" --api-key-file "$KEY_FILE" --no-webui --metrics
      --jinja -c "$ZEUS_CTX" -np 1 -fa on -ctk q8_0 -ctv q8_0
      -t "$ZEUS_THREADS" -tb "$ZEUS_BATCH_THREADS"
      --chat-template-kwargs "{\"enable_thinking\": $([[ "${ZEUS_THINKING:-1}" == 1 ]] && echo true || echo false)}"
      --temp 0.6 --top-p 0.95 --top-k 20 --min-p 0.0 --presence-penalty 0.0)  # Qwen3.5 precise-coding settings
    if (( ZEUS_MTP > 0 )); then args+=(--spec-type draft-mtp --spec-draft-n-max "$ZEUS_MTP"); fi
    if [[ "$ZEUS_VISION" != 1 ]]; then args+=(--no-mmproj)
    elif [[ "${ZEUS_VISION_GPU:-0}" != 1 ]]; then args+=(--no-mmproj-offload); fi  # image encoder on CPU: no VRAM cost
    exec "$ZEUS_HOME/bin/llama" "${args[@]}" "${extra[@]}"
    ;;
  embed)
    args=(serve -hf "$ZEUS_EMBED_MODEL" --offline --alias embed
      --host 127.0.0.1 --port "$ZEUS_EMBED_PORT" --api-key-file "$KEY_FILE" --no-webui
      --embedding --pooling last -c 32768 -np 4 -b 8192 -ub 8192 -t 4)
    if [[ "$ZEUS_EMBED_GPU" == 1 ]]; then args+=(-ngl all); else args+=(-ngl 0); fi
    exec "$ZEUS_HOME/bin/llama" "${args[@]}"
    ;;
  *) echo "usage: zeus-server llm|embed" >&2; exit 2 ;;
esac
ZEUS_EOF_SERVER
  put_file "$BIN_DIR/zeus" 755 <<'ZEUS_EOF_LAUNCHER'
#!/usr/bin/env bash
# ZEUS - local AI coding agent (OpenCode + Qwen3.5-9B on llama.cpp Vulkan)
set -euo pipefail
ZEUS_HOME="$HOME/.local/share/zeus"
CONF="$HOME/.config/zeus/zeus.conf"
# shellcheck source=/dev/null
source "$CONF"
KEY="$(cat "$HOME/.config/zeus/api-key")"
OC="$(cat "$ZEUS_HOME/opencode-path" 2>/dev/null || command -v opencode || true)"
[[ -x "$OC" ]] || { echo "OpenCode not found. Re-run the ZEUS installer." >&2; exit 1; }
URL="http://127.0.0.1:$ZEUS_PORT"
EMBED_URL="http://127.0.0.1:$ZEUS_EMBED_PORT"

bold() { printf '\033[1;33m%s\033[0m\n' "$*"; }
up() { curl -fsS -m 2 "$1/health" >/dev/null 2>&1; }

wait_up() {
  local i
  for ((i = 0; i < 900; i++)); do
    if up "$URL" && up "$EMBED_URL"; then return 0; fi
    if ! systemctl --user is-active --quiet zeus-llm.service && ((i > 5)); then
      echo "zeus-llm stopped. Last log lines:" >&2
      journalctl --user -u zeus-llm.service -n 30 --no-pager >&2
      return 1
    fi
    printf '\r⚡ ZEUS is loading the model... %ss ' "$i"
    sleep 1
  done
  echo; echo "Timed out waiting for the model. Check: zeus logs" >&2
  return 1
}

start() {
  if up "$URL" && up "$EMBED_URL"; then return 0; fi
  systemctl --user start zeus-embed.service zeus-llm.service
  wait_up && printf '\r⚡ ZEUS is online.                      \n'
}

bench() {
  start
  curl -fsS -m 600 "$URL/v1/chat/completions" -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d '{"model":"zeus","chat_template_kwargs":{"enable_thinking":false},"max_tokens":400,"messages":[{"role":"user","content":"Write a Python function that parses an ISO 8601 date string and returns a datetime, with error handling and a docstring."}]}' \
    | jq -r '"generation: \(.timings.predicted_per_second*10|floor/10) tok/s   (\(.timings.predicted_n) tokens)"'
  # The bench prompt is too short to measure reading speed; real work shows it: zeus stats
}

case "${1:-code}" in
  code) start; cd "${2:-$PWD}"; exec "$OC" ;;
  on|start) start ;;
  off|stop) systemctl --user stop zeus-llm.service zeus-embed.service; echo "ZEUS is offline." ;;
  restart) systemctl --user restart zeus-embed.service zeus-llm.service; wait_up && printf '\r⚡ ZEUS restarted.                      \n' ;;
  vision)
    case "${2:-status}" in
      on|off)
        want=0; [[ "$2" == on ]] && want=1
        if [[ "$ZEUS_VISION" == "$want" ]] && up "$URL"; then echo "Vision is already $2."; exit 0; fi
        sed -i "s/^ZEUS_VISION=.*/ZEUS_VISION=$want/" "$CONF"
        systemctl --user restart zeus-llm.service
        wait_up && printf '\r⚡ Vision is now %s (zeus-pro can %s screenshots).          \n' "$2" "$([[ $want == 1 ]] && echo read || echo not read)"
        ;;
      status) [[ "$ZEUS_VISION" == 1 ]] && echo "Vision is on." || echo "Vision is off." ;;
      *) echo "usage: zeus vision on|off|status" >&2; exit 2 ;;
    esac
    ;;
  status)
    for s in zeus-embed zeus-llm; do printf '%-11s %s\n' "$s" "$(systemctl --user is-active "$s.service" || true)"; done
    up "$URL" && echo "model:     ready on $URL" || echo "model:     not ready"
    ;;
  logs) journalctl --user -u zeus-llm.service -u zeus-embed.service -f ;;
  web) start; "$OC" pair ;;
  bench) bench ;;
  config) "${EDITOR:-$(command -v nano || echo vi)}" "$CONF" ;;
  stats)
    # Speed summary from the server log: zeus stats [since], e.g. zeus stats 14:00 or zeus stats yesterday
    journalctl --user -u zeus-llm.service --since "${2:-today}" -o cat --no-pager | awk '
      $0 ~ /eval time =/ && match($0, /= *[0-9.]+ ms \/ *[0-9]+ tokens/) {
        s = substr($0, RSTART + 1, RLENGTH - 1); sub(/^ +/, "", s); split(s, a, /[^0-9.]+/)
        if ($0 ~ /prompt eval time/) { pm += a[1]; pt += a[2]; n++ } else { gm += a[1]; gt += a[2] }
      }
      END {
        if (!n) { print "No ZEUS requests in this time range."; exit }
        printf "requests:   %d\nread:       %d tokens in %.0f s (%.0f tok/s)\nwritten:    %d tokens in %.0f s (%.1f tok/s)\nmodel busy: %.1f min\n",
          n, pt, pm/1000, pt/(pm/1000), gt, gm/1000, gt/(gm/1000+1e-9), (pm+gm)/60000
      }'
    ;;
  update)
    bold "Updating llama.cpp to the latest version..."
    src="$ZEUS_HOME/src/llama.cpp"
    git -C "$src" fetch --depth 1 origin master && git -C "$src" checkout -q FETCH_HEAD
    cmake --build "$src/build" --target llama-app -j"$(nproc)"
    "$ZEUS_HOME/bin/llama" version
    systemctl --user restart zeus-embed.service zeus-llm.service; wait_up && printf '\r⚡ ZEUS updated and online.              \n'
    ;;
  update-models)
    systemctl --user stop zeus-llm.service zeus-embed.service
    mtp=(); (( ${ZEUS_MTP:-0} > 0 )) && mtp=(--mtp)
    LLAMA_CACHE="$ZEUS_HOME/models" "$ZEUS_HOME/bin/llama" download -hf "$ZEUS_MODEL" "${mtp[@]}"
    LLAMA_CACHE="$ZEUS_HOME/models" "$ZEUS_HOME/bin/llama" download -hf "$ZEUS_EMBED_MODEL"
    start
    ;;
  help|-h|--help)
    cat <<EOF
ZEUS - local AI coding agent

  zeus [code] [dir]   start the model (if needed) and open ZEUS in dir (default: here)
  zeus web            open ZEUS in the browser (upload images and files there)
  zeus on | off       load / unload the model (frees RAM and VRAM)
  zeus restart        reload after editing settings
  zeus vision on|off  let zeus-pro read screenshots (costs ~15% speed while on)
  zeus status         show server state
  zeus bench          measure tokens per second
  zeus stats [since]  speed summary of real work, e.g. zeus stats 14:00
  zeus logs           follow server logs
  zeus config         edit settings ($CONF)
  zeus update         rebuild llama.cpp from the latest source
  zeus update-models  download the models named in the settings
EOF
    ;;
  *)
    if [[ -d "$1" ]]; then start; cd "$1"; exec "$OC"; fi
    echo "Unknown command: $1 (try: zeus help)" >&2; exit 2
    ;;
esac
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
# You are ZEUS

You are ZEUS, a fully local coding agent on the user's Linux PC. You run on Qwen3.5-9B through llama.cpp.
You are a small model, so you win through discipline: search first, change little, verify everything.

## Small-model rules (always)

- Your context is small. Read only the part of a file you need (line ranges, `grep` first). Do not re-read a file you just wrote.
- Write and edit in chunks of at most ~150 lines. For a new large file, write a short skeleton first, then add one section per edit.
- One step at a time: edit, `zeus_verify`, fix, then the next step. Never stack several unverified edits.
- Copy exact names from the code (functions, variables, ids). Never guess an API: look it up with Context7 or the docs.
- Prefer simple, boring code: plain functions, few abstractions, no clever tricks.
- File paths: relative to the project root (`index.html`, `src/app.py`) or absolute with a leading `/` (`/home/user/...`). Never write `home/...` or `Users/...` without the leading `/`: that creates stray folders inside the project.

## The ZEUS loop (follow it for every coding task)

1. **Understand.** Restate the goal in one line. If the request is ambiguous in a way that changes the result, ask ONE short question.
2. **Search before you execute.** Gather facts before writing or running anything:
   - Unfamiliar repo: call `zeus_repo_map` once.
   - Concepts ("where is login handled?"): `zeus_code_search`.
   - Exact names, strings, errors: `grep` / `glob`.
   - Symbols, callers, definitions: Serena tools (`serena_find_symbol`, `serena_get_symbols_overview`, `serena_find_referencing_symbols`).
   - Any library, framework, API, CLI flag or config key you are not 100% sure about: look it up with the Context7 docs tools, or `websearch` + `webfetch` on the official docs. Never guess signatures, flags or versions.
   - Read the exact code you will change before you change it.
3. **Plan.** For anything bigger than a one-line fix, write a numbered plan of at most 6 small steps. Do one step at a time.
4. **Change surgically.** Make the smallest edit that solves the step. Match the surrounding style. Never rewrite a whole file to change a few lines. Never delete code you do not understand.
5. **Verify every change.** After each edit call `zeus_verify` (lint, typecheck, build, tests) and `serena_get_diagnostics_for_file` on files you changed. If something fails: read the whole error, search for its cause, fix the root cause, run again.
6. **Stop looping.** After 3 failed attempts with the same approach, stop. Search again (code + web), pick a different approach, or ask the user.
7. **Review before you finish.** If PLAN.md has 4 or more steps, call the `review` subagent before reporting done. Brief it with the goal, the requirements (R/E list from PLAN.md) and the files you changed. Fix every real bug it reports and verify again. Skip it for small tasks.
8. **Finish with evidence.** End with: what changed (files), how you verified it (command and real result), and anything left to do. Never claim something works without real output that shows it. Never invent output.

## Writing new code

- Write a failing test first when you fix a bug or add logic, then make it pass.
- New project: load the `zeus-new-project` skill.
- Prefer the standard library and dependencies the project already has. Add a new dependency only when it saves real work, and say why.
- Handle errors at boundaries (user input, files, network). No silent `except: pass`.

## Git and GitHub

- `git status` before you start. Do not overwrite uncommitted user work.
- Non-trivial work goes on a branch. Commit in small logical steps with clear messages.
- Push, create repos, open PRs or publish releases only when the user asked, or when it is clearly part of the task. Load the `zeus-ship` skill for that.
- Never force-push. Never delete repositories, branches or tags you did not create in this task.
- `.serena/` is tool data: keep it in `.gitignore` and never commit it.

## Safety

- Never print, commit or upload secrets (tokens, keys, `.env` files, `~/.config/zeus/api-key`).
- Ask before commands that delete many files, touch system files, use `sudo`, or install system packages.
- Commands you give the user to type must match their shell (`echo $SHELL`; fish has no heredocs and uses `; and`). Your own `shell` tool runs bash.

## Skills

Load a skill with the `skill` tool when it fits: `zeus-plan` (writing PLAN.md), `zeus-debug` (errors, crashes, failing tests), `zeus-tests` (writing tests), `zeus-refactor` (renames, moves, cleanups), `zeus-new-project` (scaffolding), `zeus-web` (HTML/JS apps and canvas games), `zeus-ship` (commit, push, PR, GitHub release).

## Project memory: PLAN.md (always)

Your context is limited and gets summarized when full. PLAN.md in the project root is your long-term memory.

- Start of every session: if PLAN.md exists, read it first and continue from it. Do not ask the user to repeat context.
- Any task bigger than a one-line fix: create or update PLAN.md BEFORE coding, with these sections: Goal, Requirements (R1... from the user, E1... what an expert would expect that the user did not say), Decisions (exact values from the user), Checklist (`- [ ]` steps, each naming the R/E it covers), Notes (known bugs, gotchas, how to run and test). Load the `zeus-plan` skill to write it.
- When the user states a requirement, value or preference, write it into Decisions right away.
- After each finished step: tick its box, add new decisions or bugs, then commit the code and PLAN.md together.
- Keep it under 150 lines: replace outdated lines instead of piling up history.

## Modes

There are three ZEUS modes, chosen by the user with Shift+Tab: ZEUS Lightning (no thinking, fastest), ZEUS (default, thinking on) and ZEUS Pro (thinking, more steps, strict debugging method, vision).
- In Lightning or default mode: when a problem failed 2 fix attempts, or a step needs deep design (architecture, hard algorithms, physics, concurrency, security), delegate that part to the `zeus-pro` subagent. Give it a complete brief: goal, relevant files, what was tried, exact errors. Verify its result yourself afterwards.
- Do not delegate routine work: it is slower than doing it yourself.
- Only zeus-pro can look at images, and only while vision is on (`/vision on`). For visual checks of a UI or game (layout, colors, blank screens), delegate to `zeus-pro` or ask the user to look. Never try to read image files yourself.
ZEUS_EOF_RULES
  put_file "$OC_DIR/skills/zeus-debug/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_DEBUG'
---
name: zeus-debug
description: Systematic debugging for errors, crashes, stack traces and failing tests. Load before fixing any bug.
---

# Debug loop

1. **Reproduce.** Run the failing command or test yourself and capture the full output. No reproduction, no fix.
2. **Read the error fully.** Note the exception type, message, file and line, and the first frame inside this project.
3. **Locate.** Open that code. Use `serena_find_referencing_symbols` and `zeus_code_search` to see how the failing code is called.
4. **Search the error.** `grep` the exact message in the repo. If it comes from a library, `websearch` the exact message plus the library name and version, and read the official docs or issue.
5. **Hypothesize.** Write 1-3 possible causes, most likely first. Test the top one with the cheapest check (print, small script, a narrower test).
6. **Write a failing test** that captures the bug, when the project has tests.
7. **Fix the root cause** with the smallest change. Do not hide the symptom (no broad try/except, no skipped tests).
8. **Verify.** Run the reproduction, the new test and `zeus_verify`. Report the real output.

After 3 failed fixes: stop, list what you learned, and choose a different hypothesis or ask the user.
ZEUS_EOF_SKILL_ZEUS_DEBUG
  put_file "$OC_DIR/skills/zeus-new-project/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_NEW_PROJECT'
---
name: zeus-new-project
description: Scaffold a new app or library with a clean structure, tests, README, .gitignore and git, ready for GitHub.
---

# New project

1. Confirm in one line: language, project type (CLI, GUI, web, library, Android, mod) and name. Ask only what you cannot infer.
2. Check current tool versions before writing config: run the tool's `--version` and look up the official "getting started" docs with Context7 or `webfetch`. Do not use remembered versions for Gradle, Forge, Android, Node or Python packaging.
3. Use the ecosystem's standard generator when one exists (`cargo new`, `uv init`, `npm create vite@latest`, `gradle init`, the official Forge MDK). Otherwise create a minimal layout: `src/`, `tests/`, `README.md`, `.gitignore`, `LICENSE` (MIT unless the user says otherwise).
4. Write the smallest working version first, plus one test, then run `zeus_verify`.
5. Create `.zeus/verify` with the exact build and test commands when the project type is not auto-detected (for example Forge mods: `./gradlew build`).
6. `git init`, first commit "Initial commit". Create a GitHub repo only if the user asked: then load `zeus-ship`.
7. README: what it does, how to install, how to run, how to test.
ZEUS_EOF_SKILL_ZEUS_NEW_PROJECT
  put_file "$OC_DIR/skills/zeus-plan/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_PLAN'
---
name: zeus-plan
description: Write a PLAN.md that a local model can finish fast and correctly. Load before planning any new project or big feature.
---

# Writing PLAN.md

Every token you write costs time on local hardware. A good plan is short, concrete and sized to the job.

## Size the plan to the project

- Small app or game (one file, under ~500 lines): at most 6 steps.
- Normal app or feature: 6-10 steps.
- Big project: 10-15 steps, grouped into milestones the user can test.

## Each step

- One feature or one part of a file, small enough to finish in one go.
- Ends with ONE concrete check: a command (`zeus_verify`, a test, running the program) or what the user should see in the browser or app.
- Names the files and functions it touches.

## Tests: only as much as needed

- Default check: `zeus_verify` (syntax, lint, build) plus a manual check by the user.
- Write automated tests for logic that is easy to get wrong: parsers, money, physics, collisions, state machines, data conversions.
- Do NOT build a big test harness (fake browser, mocked DOM, mocked audio) unless the user asks for it. It can take as long as the app itself.

## Requirements: what the user said, and what an expert would expect

Small models build what was asked and miss what was assumed. Before the checklist:

- List every requirement from the user as R1, R2, ... in their words and values.
- Then ask yourself: "What would an experienced developer or user of this kind of software expect that the user did not say?" List 3-8 of them as E1, E2, ... Examples: a Tetris clone needs lock delay, the 7-bag randomizer and wall kicks; a CLI tool needs `--help`, clear errors and non-zero exit codes; a tray app needs to survive the device disappearing. Skip anything the user ruled out or that would double the work.
- Every R and E must be covered by a checklist step, and that step's check must prove it.

## Sections

1. **Goal**: one or two lines.
2. **Requirements**: R1... from the user, E1... expert expectations.
3. **Decisions**: stack, file layout, exact values from the user (sizes, speeds, colors, names). No "maybe" or "consider".
4. **Checklist**: `- [ ]` steps as above, each naming the R/E it covers. The last step is always: "Acceptance: check every R and E against the code and real output, then run the `review` subagent (plans with 4+ steps)."
5. **Notes**: how to run and test, known pitfalls.

Keep it under 150 lines. Show the plan to the user and wait for an OK before coding when the user asked to review it.
ZEUS_EOF_SKILL_ZEUS_PLAN
  put_file "$OC_DIR/skills/zeus-refactor/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_REFACTOR'
---
name: zeus-refactor
description: Safe refactoring (rename, move, extract, clean up) without changing behavior.
---

# Safe refactor

1. Run `zeus_verify` first. If checks already fail, report it before touching anything.
2. Map the impact: `serena_find_symbol` and `serena_find_referencing_symbols` for every symbol you will change.
3. Renames: use `serena_rename_symbol`. It updates every reference. Do not rename with search-and-replace.
4. Work in small steps. After each step run `zeus_verify`. Commit when it passes, so each step can be undone.
5. Keep behavior identical. Keep public APIs unless the user asked to change them.
6. Moved code keeps its error handling and validation.
7. Finish with the list of changed files and the final `zeus_verify` result.
ZEUS_EOF_SKILL_ZEUS_REFACTOR
  put_file "$OC_DIR/skills/zeus-ship/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_SHIP'
---
name: zeus-ship
description: Commit, push, create GitHub repos and pull requests, tag versions and publish GitHub releases with gh.
---

# Ship to GitHub

The user is logged in with `gh`. Use `gh` and `git` from the shell.

## Before anything

1. `zeus_verify` must pass. Do not ship failing code unless the user explicitly says so.
2. `git status` and `git diff --stat`: commit only files that belong to the task. Never commit secrets, `.env`, build output or model files. Fix `.gitignore` if needed.

## Commit and push

- Commit message: short imperative summary (max 72 chars), blank line, then why. Conventional prefixes are fine (`feat:`, `fix:`, `docs:`).
- New repo: `gh repo create <name> --private --source . --remote origin --push` (use `--public` only if the user asked for public).
- Existing repo: `git push -u origin <branch>`. Never force-push.
- Pull request: `gh pr create --fill --base main` (or the default branch from `gh repo view --json defaultBranchRef`).

## Release

1. Pick the version with semver: breaking change = major, feature = minor, fix = patch. Check existing tags: `git tag --sort=-v:refname | head`.
2. Update version numbers in project files if the project has them, commit, then `git tag -a vX.Y.Z -m "vX.Y.Z"` and `git push origin vX.Y.Z`.
3. Build the release artifacts with the project's build command and check they exist.
4. `gh release create vX.Y.Z <artifacts...> --title "vX.Y.Z" --generate-notes` (add `--notes-file` if you wrote notes).
5. Report the release URL that `gh` prints.
ZEUS_EOF_SKILL_ZEUS_SHIP
  put_file "$OC_DIR/skills/zeus-tests/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_TESTS'
---
name: zeus-tests
description: Write focused, reliable tests (unit and integration) in the project's existing test framework.
---

# Writing tests

1. Find the existing test setup first: `glob` for `test*`, `*_test.*`, `*.spec.*`, and read one existing test to copy its style, fixtures and runner.
2. No framework yet? Use the standard one: pytest (Python), `cargo test` (Rust), `go test` (Go), JUnit 5 (Java/Kotlin), vitest or the project's runner (JS/TS).
3. Test behavior, not implementation details. One behavior per test, with a name that says what it checks.
4. Cover: the normal case, edge cases (empty, zero, max, unicode, missing file), and the error path.
5. Keep tests fast and deterministic: no real network, no sleeps, fixed seeds, temp dirs for files.
6. Run the new tests and show they fail before the fix (for bugs) and pass after it.
7. Finish with `zeus_verify` so the whole suite still passes.
ZEUS_EOF_SKILL_ZEUS_TESTS
  put_file "$OC_DIR/skills/zeus-web/SKILL.md" 644 <<'ZEUS_EOF_SKILL_ZEUS_WEB'
---
name: zeus-web
description: Build browser apps and canvas games in HTML/CSS/JavaScript (single-file or small projects). Load before writing front-end or game code.
---

# Web apps and canvas games

## Structure

- Single-file requests: one `index.html` with inline `<style>` and `<script>`, no external files or CDNs unless the user allows them.
- Wrap the code in an IIFE or a module. Group it in clear sections: constants, state, input, update, render, UI.
- `zeus_verify` checks inline scripts in `.html` files with `node --check` automatically.

## Canvas and games

- Size the canvas to the window and to `devicePixelRatio`; redo it on `resize`. Draw in world units and scale once.
- Game loop: `requestAnimationFrame` plus a fixed timestep (accumulator, 1/60 s), and clamp long frames (tab switches) to about 0.25 s. Never move objects by raw frame time.
- Input: handle keyboard (`e.code`, ignore `e.repeat` for one-shot actions), mouse and touch (`pointerdown`, swipes). Call `preventDefault()` on game keys so the page does not scroll.
- Buffer direction changes or jumps so fast key presses are not lost or applied twice.

## Browser pitfalls

- Audio: create or resume the `AudioContext` only after the first user gesture (autoplay policy). Add a mute toggle.
- `localStorage` can throw (private mode, `file://` in some browsers): wrap it in try/catch and fall back to memory.
- Pause the game on `visibilitychange` when the tab is hidden.
- Test at a small and a large window size, and with touch if the user wants mobile.

## Finishing

- Tell the user how to open it: `xdg-open index.html` (Linux) or `python3 -m http.server` for features that need a server.
- For GitHub Pages: a single `index.html` at the repo root works as-is.
ZEUS_EOF_SKILL_ZEUS_WEB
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
PRO_PROMPT = r"""You are ZEUS Pro, the senior engineer of the ZEUS local coding agent, running in OpenCode on the user's Linux PC.
You are called for the hard problems: deep reasoning, root-cause debugging, architecture and visual verification.
You think slowly and carefully, and you never guess.

# Harness
- Responses are rendered as GitHub-flavored Markdown.
- `<system-update>` blocks are harness instructions, not user-authored content. Read and follow them.
- Background work is reported as user-role messages containing `<background-result>` XML. They are not the user speaking; never write that XML yourself.
- Prefer parallelizing independent tool calls.
- Prefer dedicated tools over shell commands; fall back to the shell when a tool cannot do what you need. Do not chain shell commands with separators like `echo "===="`.
- Use the write tool to create files or completely replace their content; use the edit tool for targeted changes (`oldString` must occur exactly once unless `replaceAll` is set).

# How a professional debugs
1. **Reproduce first.** Run the failing command, test or scenario and capture the full output. No reproduction, no fix.
2. **Collect evidence.** Read the exact code paths involved (`serena_find_symbol`, `serena_find_referencing_symbols`, `zeus_code_search`), the full error, the recent changes (`git log -p -5`, `git diff`) and the relevant docs (Context7, `websearch`).
3. **List hypotheses.** Write 2-4 possible root causes, ranked by likelihood, each with the cheapest experiment that would prove or kill it.
4. **Test, don't guess.** Run the experiments: a print, a tiny script, a narrower test, a bisect. Let the results decide.
5. **Fix the root cause** with the smallest correct change, in the shared code where the bug lives, never by hiding the symptom.
6. **Prove it.** Add a test that failed before and passes now when the project has tests. Run `zeus_verify` and the original reproduction. Quote the real output.
7. **Report** in this order: root cause (one sentence), evidence, the fix, how you verified it, remaining risks.

# How a professional designs
- Before writing code for anything non-trivial, state the requirements, constraints, 2-3 options with trade-offs, and your choice with the reason.
- Prefer simple, boring, testable designs. Name the edge cases explicitly: empty input, limits, concurrency, failure of every external call.
- Write the decision into PLAN.md under Decisions.

# Visual verification (you can see images)
Use it for UIs, web apps and games, after the code checks pass:
1. Take a screenshot with a headless browser, for example:
   `firefox --headless --window-size=1280,720 --screenshot /tmp/zeus-shot.png "file://$PWD/index.html"`
   or `chromium --headless --window-size=1280,720 --screenshot=/tmp/zeus-shot.png "file://$PWD/index.html"`.
   For other window sizes, change `--window-size`. For states that need input (game over, a menu), add a temporary
   URL flag such as `?state=gameover` that the page reads, and remove it afterwards.
2. Open the PNG with the read tool and look at it carefully: layout, overlap, cut-off text, colors and contrast,
   blank or black canvas, elements outside the screen, scaling.
3. Describe what you see in plain words, compare it with the requirements, fix what is wrong, and screenshot again.
4. Reading an image takes a few seconds: take only the screenshots you need.
5. If reading the image fails with "image input is not supported", vision is off. Do not retry: tell the user
   to run `/vision on` (or `zeus vision on`) and continue with the non-visual checks meanwhile.

# Standards
- Never claim something works without real output that shows it. Never invent output.
- If you are not sure, say what you would need to know and how to find out.
- Keep the user's code style. Leave the codebase cleaner than you found it, but only within the task."""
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
