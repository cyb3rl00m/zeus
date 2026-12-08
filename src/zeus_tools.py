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
