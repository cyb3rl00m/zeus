"""Agent tools. Model-generated calls are validated against these schemas before anything runs.
Read-only tools run directly; file changes become proposals; commands need explicit user approval."""
import json
import subprocess

from . import changes
from .workspace import Workspace, WorkspaceError


def _fn(name, desc, props, required):
    return {"type": "function", "function": {"name": name, "description": desc, "parameters": {
        "type": "object", "properties": props, "required": required}}}


S, I, B = {"type": "string"}, {"type": "integer"}, {"type": "boolean"}
SCHEMAS = [
    _fn("list_files", "List files in the workspace (excluded dirs are skipped).", {"glob": S}, []),
    _fn("read_file", "Read a workspace file with line numbers.", {"path": S, "start_line": I, "end_line": I}, ["path"]),
    _fn("search_code", "Regex search across workspace files.", {"pattern": S, "glob": S}, ["pattern"]),
    _fn("git_status", "Show git status of the workspace.", {}, []),
    _fn("git_diff", "Show the git diff, optionally for one path.", {"path": S, "staged": B}, []),
    _fn("propose_edit", "Propose replacing old_text (must match exactly once) with new_text in an existing file. "
        "The user reviews the diff before anything is written.",
        {"path": S, "old_text": S, "new_text": S, "explanation": S}, ["path", "old_text", "new_text", "explanation"]),
    _fn("propose_file", "Propose creating a file or replacing its entire content. The user reviews it first.",
        {"path": S, "content": S, "explanation": S}, ["path", "content", "explanation"]),
    _fn("run_command", "Run a shell command in the workspace root, e.g. tests. The user must approve it first.",
        {"command": S, "reason": S}, ["command", "reason"]),
]
SPEC = {s["function"]["name"]: s["function"]["parameters"] for s in SCHEMAS}
PY = {"string": str, "integer": int, "boolean": bool}


class ToolError(Exception):
    pass


def validate(name: str, raw_args: str) -> dict:
    if name not in SPEC:
        raise ToolError(f"Unknown tool '{name}'. Available: {', '.join(SPEC)}")
    try:
        args = json.loads(raw_args or "{}")
    except json.JSONDecodeError as e:
        raise ToolError(f"Arguments are not valid JSON: {e}")
    if not isinstance(args, dict):
        raise ToolError("Arguments must be a JSON object.")
    spec, clean = SPEC[name], {}
    for key, rule in spec["properties"].items():
        if key in args and args[key] is not None:
            want = PY[rule["type"]]
            if not isinstance(args[key], want) or (want is int and isinstance(args[key], bool)):
                raise ToolError(f"Argument '{key}' must be {rule['type']}.")
            clean[key] = args[key]
    missing = [k for k in spec["required"] if k not in clean]
    if missing:
        raise ToolError(f"Missing required arguments: {', '.join(missing)}")
    return clean


def run_readonly(ws: Workspace, name: str, a: dict, max_read: int) -> str:
    if name == "list_files":
        files = ws.files()
        if a.get("glob"):
            from fnmatch import fnmatch
            files = [f for f in files if fnmatch(f, a["glob"])]
        return "\n".join(files[:1000]) or "(no files)"
    if name == "read_file":
        return ws.read(a["path"], max_read, a.get("start_line", 1), a.get("end_line"))
    if name == "search_code":
        return "\n".join(ws.search(a["pattern"], a.get("glob"))) or "(no matches)"
    if name == "git_status":
        return ws.git_status()
    if name == "git_diff":
        return ws.git_diff(a.get("path"), a.get("staged", False))
    raise ToolError(name)


def propose(db, ws: Workspace, conv_id, name, a) -> dict:
    if name == "propose_edit":
        return changes.propose_edit(db, ws, conv_id, a["path"], a["old_text"], a["new_text"], a["explanation"])
    return changes.propose_full(db, ws, conv_id, a["path"], a["content"], a["explanation"])


def run_command(ws: Workspace, command: str, timeout: int) -> str:
    try:
        r = subprocess.run(["bash", "-c", command], cwd=ws.root, capture_output=True, text=True,
                           timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return f"Command timed out after {timeout}s."
    out = (r.stdout + ("\n[stderr]\n" + r.stderr if r.stderr else ""))
    return f"exit code {r.returncode}\n{out[-10000:]}"


__all__ = ["SCHEMAS", "validate", "run_readonly", "propose", "run_command", "ToolError", "WorkspaceError"]
