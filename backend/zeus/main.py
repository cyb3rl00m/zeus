"""ZEUS backend: FastAPI app on localhost. Serves the UI, the REST API and an SSE chat stream."""
import asyncio
import json
import os
import signal
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import FastAPI, File, HTTPException, UploadFile
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from . import agent, changes, config as C, files, sysinfo
from .db import DB
from .engines import make_engine
from .workspace import Workspace, WorkspaceError

FRONTEND = Path(__file__).resolve().parents[2] / "frontend"


class App:
    cfg = C.load()
    db = DB(C.DATA_DIR / "zeus.db")
    engine = None
    phase = "initializing"
    busy = 0


S = App


@asynccontextmanager
async def lifespan(_):
    S.engine = make_engine(S.cfg)
    S.phase = "running"
    if os.environ.get("ZEUS_NO_ENGINE") != "1":
        await S.engine.start()
    yield
    await S.engine.stop()


app = FastAPI(title="ZEUS", lifespan=lifespan)


def ws_for(root: str | None) -> Workspace | None:
    if not root:
        return None
    if root not in S.cfg["workspaces"]:
        raise HTTPException(403, "Not a registered workspace.")
    try:
        return Workspace(root, S.cfg["exclude_dirs"])
    except WorkspaceError as e:
        raise HTTPException(404, str(e))


def guard(fn, *a, **kw):
    try:
        return fn(*a, **kw)
    except WorkspaceError as e:
        raise HTTPException(400, str(e))


# ---------- status / engine / settings ----------
@app.get("/api/status")
def status():
    e = S.engine
    info = e.info() if e else {"state": "initializing"}
    return {"phase": S.phase, **info, "busy": S.busy > 0, "model": model_info(S.cfg["active_model"]),
            "memory": sysinfo.snapshot(e.pid if e else None)}


def model_info(mid):
    p = C.profile(S.cfg, mid)
    mp = C.model_path(S.cfg, mid)
    ok = mp.exists()
    return {"id": mid, "label": p["label"], "engine": "llamacpp", "note": p.get("note"), "tools": p["tool_mode"],
            "file": str(mp), "available": ok, "size": mp.stat().st_size if ok else None,
            "ctx_size": p["ctx_size"], "gpu_layers": p["gpu_layers"],
            "missing": None if ok else f"Not downloaded. Run ./install-zeus.sh to get {p['model_file']}"}


@app.get("/api/models")
def list_models():
    return [{**model_info(m), "active": m == S.cfg["active_model"]} for m in S.cfg["models"]]


class SelectIn(BaseModel):
    id: str


@app.post("/api/models/select")
async def select_model(body: SelectIn):
    if body.id not in S.cfg["models"]:
        raise HTTPException(404, "Unknown model.")
    if S.busy:
        raise HTTPException(409, "Wait for the current answer to finish, or stop it, before switching models.")
    S.cfg["active_model"] = body.id
    return await switch()


async def switch():
    C.save(S.cfg)
    await S.engine.stop()
    S.engine = make_engine(S.cfg)
    await S.engine.start()
    return S.engine.info()


@app.post("/api/engine/{action}")
async def engine_action(action: str):
    if action == "start":
        await S.engine.start()
    elif action == "stop":
        await S.engine.stop()
    elif action == "restart":
        await S.engine.stop()
        S.engine = make_engine(S.cfg)
        await S.engine.start()
    else:
        raise HTTPException(404)
    return S.engine.info()


@app.get("/api/settings")
def get_settings():
    return S.cfg


@app.put("/api/settings")
def put_settings(new: dict):
    allowed = {"model_dir", "models", "llamacpp", "generation", "agent", "exclude_dirs"}
    bad = set(new) - allowed
    if bad:
        raise HTTPException(400, f"Not editable here: {', '.join(bad)}")
    for mid, m in new.get("models", {}).items():
        if mid not in S.cfg["models"] or "engine" in m:
            raise HTTPException(400, "Models can be tuned here, not added.")
        if m.get("tools", True) not in (True, False, "prompt"):
            raise HTTPException(400, 'tools must be true, false or "prompt".')
    S.cfg = C._merge(S.cfg, new)
    C.save(S.cfg)
    return {"saved": True, "restart_needed": bool({"models", "model_dir", "llamacpp"} & set(new))}


# ---------- conversations ----------
class ConvIn(BaseModel):
    title: str | None = None
    workspace: str | None = None


@app.get("/api/conversations")
def list_convs(search: str = ""):
    return S.db.list_convs(search)


@app.post("/api/conversations")
def new_conv(body: ConvIn):
    if body.workspace:
        ws_for(body.workspace)
    return S.db.new_conv(body.title or "New chat", body.workspace)


@app.patch("/api/conversations/{cid}")
def patch_conv(cid: int, body: ConvIn):
    if not S.db.conv(cid):
        raise HTTPException(404)
    upd = body.model_dump(exclude_unset=True)
    if upd.get("workspace"):
        ws_for(upd["workspace"])
    S.db.update_conv(cid, **upd)
    return S.db.conv(cid)


@app.delete("/api/conversations/{cid}")
def del_conv(cid: int):
    S.db.delete_conv(cid)
    return {"deleted": cid}


@app.get("/api/conversations/{cid}")
def get_conv(cid: int):
    c = S.db.conv(cid)
    if not c:
        raise HTTPException(404)
    atts = [{k: a[k] for k in ("id", "name", "size")} for a in S.db.atts(cid)]
    return {**c, "messages": S.db.msgs(cid), "attachments": atts}


@app.post("/api/conversations/{cid}/upload")
async def upload(cid: int, file: UploadFile = File(...)):
    if not S.db.conv(cid):
        raise HTTPException(404)
    data = await file.read()
    try:
        text = files.extract(file.filename, data)
    except files.UploadError as e:
        raise HTTPException(400, str(e))
    except Exception as e:  # corrupt PDF/DOCX etc.
        raise HTTPException(400, f"Could not read {file.filename}: {e}")
    aid = S.db.add_att(cid, file.filename, text, len(data))
    return {"id": aid, "name": file.filename, "size": len(data), "chars": len(text)}


class ChatIn(BaseModel):
    content: str


@app.post("/api/conversations/{cid}/chat")
async def chat(cid: int, body: ChatIn):
    conv = S.db.conv(cid)
    if not conv:
        raise HTTPException(404)
    ws = ws_for(conv["workspace"]) if conv["workspace"] else None
    if conv["title"] == "New chat":
        S.db.update_conv(cid, title=body.content.strip().splitlines()[0][:60] or "New chat")

    async def stream():
        S.busy += 1
        run = agent.run(S.engine, S.db, S.cfg, cid, ws, body.content)
        try:
            async for ev in run:
                yield f"data: {json.dumps(ev)}\n\n"
            yield 'data: {"type":"end"}\n\n'
        finally:
            # client gone (Stop button) -> close the agent now so it stops the engine and saves the partial answer
            await run.aclose()
            S.busy -= 1

    return StreamingResponse(stream(), media_type="text/event-stream")


class ApprovalIn(BaseModel):
    approve: bool


@app.post("/api/approvals/{aid}")
def approve(aid: int, body: ApprovalIn):
    if not agent.resolve_approval(aid, body.approve):
        raise HTTPException(404, "No such pending approval.")
    return {"ok": True}


# ---------- workspaces ----------
class WsIn(BaseModel):
    path: str


@app.get("/api/workspaces")
def list_ws():
    return S.cfg["workspaces"]


@app.post("/api/workspaces")
def add_ws(body: WsIn):
    p = Path(body.path).expanduser().resolve()
    if not p.is_dir():
        raise HTTPException(400, f"Not a directory: {p}")
    if p in (Path("/"), Path.home()) or len(p.parts) < 3:
        raise HTTPException(400, "Too broad. Pick a project folder, not / or your home directory.")
    if str(p) not in S.cfg["workspaces"]:
        S.cfg["workspaces"].append(str(p))
        C.save(S.cfg)
    return S.cfg["workspaces"]


@app.delete("/api/workspaces")
def remove_ws(path: str):
    S.cfg["workspaces"] = [w for w in S.cfg["workspaces"] if w != path]  # only unregisters; deletes nothing
    C.save(S.cfg)
    return S.cfg["workspaces"]


@app.get("/api/workspace/index")
def ws_index(root: str):
    return ws_for(root).index()


@app.get("/api/workspace/file")
def ws_file(root: str, path: str):
    return {"path": path, "content": guard(ws_for(root).read, path)}


@app.get("/api/workspace/search")
def ws_search(root: str, q: str, glob: str | None = None):
    return {"hits": guard(ws_for(root).search, q, glob)}


@app.get("/api/workspace/git")
def ws_git(root: str):
    w = ws_for(root)
    return {"status": w.git_status(), "diff": w.git_diff()}


# ---------- change review ----------
@app.get("/api/changes")
def list_changes(status: str | None = None):
    return S.db.list_changes(status)


@app.post("/api/changes/{chid}/apply")
def apply_change(chid: int):
    ch = S.db.change(chid)
    if not ch:
        raise HTTPException(404)
    return guard(changes.apply, S.db, ws_for(ch["workspace"]), chid, C.DATA_DIR / "backups")


@app.post("/api/changes/{chid}/reject")
def reject_change(chid: int):
    ch = S.db.change(chid)
    if not ch or ch["status"] != "pending":
        raise HTTPException(400, "Change is not pending.")
    S.db.set_change_status(chid, "rejected")
    return S.db.change(chid)


@app.post("/api/shutdown")
async def shutdown():
    asyncio.get_running_loop().call_later(0.3, os.kill, os.getpid(), signal.SIGTERM)
    return {"ok": True}


@app.get("/")
def index():
    return FileResponse(FRONTEND / "index.html")


app.mount("/static", StaticFiles(directory=FRONTEND), name="static")
