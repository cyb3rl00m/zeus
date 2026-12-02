"""Workspace access. Every path goes through resolve(), which refuses anything outside the workspace."""
import os
import re
import shutil
import subprocess
from collections import Counter
from pathlib import Path

LANG = {".py": "Python", ".js": "JavaScript", ".mjs": "JavaScript", ".ts": "TypeScript", ".tsx": "TypeScript",
        ".jsx": "JavaScript", ".kt": "Kotlin", ".kts": "Kotlin", ".java": "Java", ".sh": "Bash", ".bash": "Bash",
        ".rs": "Rust", ".go": "Go", ".c": "C", ".h": "C", ".cpp": "C++", ".hpp": "C++", ".cs": "C#",
        ".rb": "Ruby", ".php": "PHP", ".html": "HTML", ".css": "CSS", ".md": "Markdown", ".json": "JSON",
        ".toml": "TOML", ".yaml": "YAML", ".yml": "YAML", ".sql": "SQL", ".swift": "Swift", ".lua": "Lua"}
CONFIG_NAMES = {"package.json", "pyproject.toml", "setup.py", "requirements.txt", "Cargo.toml", "go.mod",
                "build.gradle", "build.gradle.kts", "settings.gradle.kts", "pom.xml", "Makefile", "CMakeLists.txt",
                "tsconfig.json", "Dockerfile", "docker-compose.yml", ".gitignore", "README.md", "PKGBUILD"}


class WorkspaceError(Exception):
    pass


class Workspace:
    def __init__(self, root: str, exclude: list[str]):
        self.root = Path(root).expanduser().resolve()
        if not self.root.is_dir():
            raise WorkspaceError(f"Workspace does not exist: {self.root}")
        self.exclude = set(exclude)

    def resolve(self, rel: str) -> Path:
        p = (self.root / rel).resolve()  # resolve() follows symlinks, so links pointing outside are caught too
        if p != self.root and self.root not in p.parents:
            raise WorkspaceError(f"Path is outside the workspace: {rel}")
        return p

    def rel(self, p: Path) -> str:
        return str(p.relative_to(self.root))

    def walk(self):
        for dirpath, dirnames, filenames in os.walk(self.root):
            dirnames[:] = sorted(d for d in dirnames if d not in self.exclude and not d.endswith(".egg-info"))
            for f in sorted(filenames):
                yield Path(dirpath) / f

    def files(self, limit=5000):
        out = []
        for p in self.walk():
            out.append(self.rel(p))
            if len(out) >= limit:
                break
        return out

    def index(self):
        """Project overview the model gets as context: language stats, config files, file list."""
        files, langs, configs, total = [], Counter(), [], 0
        for p in self.walk():
            r = self.rel(p)
            files.append(r)
            langs[LANG.get(p.suffix.lower(), "other")] += 1
            if p.name in CONFIG_NAMES:
                configs.append(r)
            try:
                total += p.stat().st_size
            except OSError:
                pass
        return {"root": str(self.root), "file_count": len(files), "bytes": total,
                "languages": dict(langs.most_common(10)), "config_files": configs[:50],
                "is_git": (self.root / ".git").exists(), "files": files[:3000]}

    def tree_text(self, max_lines=200):
        idx = self.index()
        lines = idx["files"][:max_lines]
        more = idx["file_count"] - len(lines)
        return "\n".join(lines) + (f"\n... ({more} more files)" if more > 0 else "")

    def read(self, rel: str, max_bytes=200_000, start_line=1, end_line=None) -> str:
        p = self.resolve(rel)
        if not p.is_file():
            raise WorkspaceError(f"Not a file: {rel}")
        data = p.read_bytes()[:max_bytes]
        if b"\0" in data[:4096]:
            raise WorkspaceError(f"Binary file, not shown: {rel}")
        lines = data.decode("utf-8", errors="replace").splitlines()
        end = end_line or len(lines)
        body = "\n".join(f"{i}: {l}" for i, l in enumerate(lines[start_line - 1:end], start_line))
        return body + ("\n[truncated]" if p.stat().st_size > max_bytes else "")

    def search(self, pattern: str, glob: str | None = None, max_hits=100):
        """Regex search. Uses ripgrep when installed, Python otherwise."""
        if shutil.which("rg"):
            cmd = ["rg", "-n", "--no-heading", "--max-columns", "300", "-m", "20"]
            for d in self.exclude:
                cmd += ["-g", f"!{d}/"]
            if glob:
                cmd += ["-g", glob]
            cmd += ["-e", pattern, "."]
            r = subprocess.run(cmd, cwd=self.root, capture_output=True, text=True, timeout=30)
            return r.stdout.splitlines()[:max_hits]
        rx, hits = re.compile(pattern), []
        for p in self.walk():
            if glob and not p.match(glob):
                continue
            try:
                for n, line in enumerate(p.read_text(errors="strict").splitlines(), 1):
                    if rx.search(line):
                        hits.append(f"{self.rel(p)}:{n}:{line[:300]}")
                        if len(hits) >= max_hits:
                            return hits
            except (UnicodeDecodeError, OSError):
                continue
        return hits

    def git(self, *args) -> str:
        if not (self.root / ".git").exists():
            return "Not a git repository."
        r = subprocess.run(["git", "-c", "core.pager=cat", *args], cwd=self.root,
                           capture_output=True, text=True, timeout=30)
        return (r.stdout + r.stderr)[:100_000] or "(no output)"

    def git_status(self):
        return self.git("status", "--short", "--branch")

    def git_diff(self, path: str | None = None, staged=False):
        args = ["diff"] + (["--staged"] if staged else [])
        if path:
            self.resolve(path)
            args += ["--", path]
        return self.git(*args)
