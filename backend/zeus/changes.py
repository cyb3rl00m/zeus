"""Change review: the model only proposes; files change only when the user approves a proposal."""
import difflib
import hashlib
import shutil
import time
from pathlib import Path

from .workspace import Workspace, WorkspaceError


def sha(data: bytes | None) -> str | None:
    return hashlib.sha256(data).hexdigest() if data is not None else None


def current(ws: Workspace, rel: str) -> bytes | None:
    p = ws.resolve(rel)
    return p.read_bytes() if p.is_file() else None


def make_diff(rel: str, old: str, new: str) -> str:
    return "".join(difflib.unified_diff(old.splitlines(True), new.splitlines(True),
                                        f"a/{rel}", f"b/{rel}")) or "(no changes)"


def propose_full(db, ws: Workspace, conv_id, rel, content, explanation):
    old = current(ws, rel)
    old_text = old.decode("utf-8", errors="replace") if old is not None else ""
    return db.add_change(conv_id=conv_id, workspace=str(ws.root), path=rel, old_hash=sha(old),
                         new_content=content, diff=make_diff(rel, old_text, content), explanation=explanation)


def propose_edit(db, ws: Workspace, conv_id, rel, old_text, new_text, explanation):
    old = current(ws, rel)
    if old is None:
        raise WorkspaceError(f"File does not exist: {rel}. Use propose_file to create it.")
    text = old.decode("utf-8")
    n = text.count(old_text)
    if n != 1:
        raise WorkspaceError(f"old_text must match exactly once in {rel}; it matched {n} times.")
    new = text.replace(old_text, new_text, 1)
    return db.add_change(conv_id=conv_id, workspace=str(ws.root), path=rel, old_hash=sha(old),
                         new_content=new, diff=make_diff(rel, text, new), explanation=explanation)


def apply(db, ws: Workspace, chid, backup_dir: Path):
    ch = db.change(chid)
    if not ch or ch["status"] != "pending":
        raise WorkspaceError("Change is not pending.")
    if Path(ch["workspace"]).resolve() != ws.root:
        raise WorkspaceError("Change belongs to a different workspace.")
    p = ws.resolve(ch["path"])
    old = p.read_bytes() if p.is_file() else None
    if sha(old) != ch["old_hash"]:
        db.set_change_status(chid, "stale")
        raise WorkspaceError("File changed since the proposal was made. Ask ZEUS to propose again.")
    if old is not None:
        dest = backup_dir / f"{int(time.time())}-{chid}-{p.name}"
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(p, dest)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(p.name + ".zeus-tmp")
    tmp.write_text(ch["new_content"])
    if old is not None:
        shutil.copymode(p, tmp)
    tmp.replace(p)
    db.set_change_status(chid, "applied")
    return db.change(chid)
