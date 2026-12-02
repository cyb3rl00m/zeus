"""End-to-end API tests: real FastAPI app, real SQLite, real subprocess management, stub llama-server."""
import io
import json
import threading
import time

import pytest


def sse(client, cid, text):
    events = []
    with client.stream("POST", f"/api/conversations/{cid}/chat", json={"content": text}) as r:
        assert r.status_code == 200
        for line in r.iter_lines():
            if line.startswith("data: "):
                events.append(json.loads(line[6:]))
    return events


def test_engine_reaches_ready_via_health(client):
    s = client.get("/api/status").json()
    assert s["state"] == "ready" and s["engine"] == "llamacpp" and s["pid"]
    assert s["memory"]["ram_total"] > 0


def test_conversation_crud_search_and_persistence(client, env):
    c = client.post("/api/conversations", json={}).json()
    client.patch(f"/api/conversations/{c['id']}", json={"title": "Kotlin refactor"})
    assert any(x["id"] == c["id"] for x in client.get("/api/conversations", params={"search": "kotlin"}).json())
    from zeus.db import DB
    fresh = DB(env["dir"] / "data/zeus.db")  # simulates a restart: new connection, same file
    assert fresh.conv(c["id"])["title"] == "Kotlin refactor"
    client.delete(f"/api/conversations/{c['id']}")
    assert client.get(f"/api/conversations/{c['id']}").status_code == 404


def test_streaming_chat_saves_messages_and_stats(client):
    cid = client.post("/api/conversations", json={}).json()["id"]
    ev = sse(client, cid, "hello zeus")
    text = "".join(e["text"] for e in ev if e["type"] == "token")
    assert text == "Echo: hello zeus"
    assert any(e["type"] == "stats" and e["stats"]["tok_per_s"] == 2.5 for e in ev)
    conv = client.get(f"/api/conversations/{cid}").json()
    assert [m["role"] for m in conv["messages"]] == ["user", "assistant"]
    assert conv["title"] == "hello zeus"


def test_uploads_txt_pdf_docx_and_reject_binary(client):
    cid = client.post("/api/conversations", json={}).json()["id"]
    r = client.post(f"/api/conversations/{cid}/upload", files={"file": ("notes.md", b"# Notes\nsecret word: OWL")})
    assert r.status_code == 200
    from reportlab.pdfgen import canvas
    buf = io.BytesIO()
    cv = canvas.Canvas(buf)
    cv.drawString(100, 750, "PDF content BANANA")
    cv.save()
    assert client.post(f"/api/conversations/{cid}/upload", files={"file": ("a.pdf", buf.getvalue())}).status_code == 200
    import docx
    d = docx.Document()
    d.add_paragraph("DOCX content CHERRY")
    b2 = io.BytesIO()
    d.save(b2)
    assert client.post(f"/api/conversations/{cid}/upload", files={"file": ("b.docx", b2.getvalue())}).status_code == 200
    assert client.post(f"/api/conversations/{cid}/upload", files={"file": ("x.bin", b"\0\1\2" * 100)}).status_code == 400
    conv = client.get(f"/api/conversations/{cid}").json()
    assert [a["name"] for a in conv["attachments"]] == ["notes.md", "a.pdf", "b.docx"]
    from zeus.db import DB
    from zeus import config as C
    texts = " ".join(a["text"] for a in DB(C.DATA_DIR / "zeus.db").atts(cid))
    assert "OWL" in texts and "BANANA" in texts and "CHERRY" in texts


def test_workspace_rules(client, env):
    assert client.post("/api/workspaces", json={"path": "/"}).status_code == 400
    ws = str(env["ws"])
    idx = client.get("/api/workspace/index", params={"root": ws}).json()
    assert "app.py" in idx["files"] and not any("node_modules" in f for f in idx["files"])
    assert client.get("/api/workspace/file", params={"root": ws, "path": "../../etc/passwd"}).status_code == 400
    assert client.get("/api/workspace/index", params={"root": "/etc"}).status_code == 403
    hits = client.get("/api/workspace/search", params={"root": ws, "q": "return a"}).json()["hits"]
    assert any("app.py" in h for h in hits)
    assert client.get("/api/workspace/git", params={"root": ws}).json()["status"].startswith("##")


def ws_conv(client, env):
    return client.post("/api/conversations", json={"workspace": str(env["ws"])}).json()["id"]


def test_agent_reads_file_via_validated_tool(client, env):
    cid = ws_conv(client, env)
    ev = sse(client, cid, 'TOOL:read_file {"path": "app.py"}')
    end = next(e for e in ev if e["type"] == "tool_end")
    assert end["tool"] == "read_file" and end["result"].startswith("1:")
    assert "Tool said:" in "".join(e["text"] for e in ev if e["type"] == "token")
    assert any(e["type"] == "reasoning" for e in ev)


def test_agent_rejects_bad_tool_calls(client, env):
    cid = ws_conv(client, env)
    for bad, msg in [('TOOL:rm_rf {"path": "/"}', "Unknown tool"),
                     ('TOOL:read_file {"start_line": 1}', "Missing required"),
                     ('TOOL:read_file {"path": "../../etc/passwd"}', "outside the workspace")]:
        ev = sse(client, cid, bad)
        assert msg in next(e for e in ev if e["type"] == "tool_end")["result"]


def test_change_review_apply_reject_and_stale(client, env):
    cid = ws_conv(client, env)
    args = json.dumps({"path": "app.py", "old_text": "a - b", "new_text": "a + b", "explanation": "fix add"})
    ev = sse(client, cid, f"TOOL:propose_edit {args}")
    ch = next(e for e in ev if e["type"] == "change")["change"]
    assert ch["status"] == "pending" and "-    return a - b" in ch["diff"] and "+    return a + b" in ch["diff"]
    assert "return a - b" in (env["ws"] / "app.py").read_text()  # nothing written before approval
    r = client.post(f"/api/changes/{ch['id']}/apply")
    assert r.status_code == 200 and r.json()["status"] == "applied"
    assert "return a + b" in (env["ws"] / "app.py").read_text()
    assert any((env["dir"] / "data/backups").iterdir())
    # reject path
    args2 = json.dumps({"path": "new.txt", "content": "hi", "explanation": "new"})
    ch2 = next(e for e in sse(client, cid, f"TOOL:propose_file {args2}") if e["type"] == "change")["change"]
    assert client.post(f"/api/changes/{ch2['id']}/reject").json()["status"] == "rejected"
    assert not (env["ws"] / "new.txt").exists()
    # stale path: file edited after proposal
    args3 = json.dumps({"path": "app.py", "old_text": "a + b", "new_text": "b + a", "explanation": "swap"})
    ch3 = next(e for e in sse(client, cid, f"TOOL:propose_edit {args3}") if e["type"] == "change")["change"]
    (env["ws"] / "app.py").write_text("changed by user\n")
    assert client.post(f"/api/changes/{ch3['id']}/apply").status_code == 400
    assert client.get("/api/changes").json()[0]["status"] == "stale"


@pytest.mark.parametrize("approve", [True, False])
def test_command_needs_approval(client, env, approve):
    cid = ws_conv(client, env)
    events = []
    cmd = json.dumps({"command": "echo ZEUS_RAN > ran.txt; echo done", "reason": "test"})

    def go():
        events.extend(sse(client, cid, f"TOOL:run_command {cmd}"))

    t = threading.Thread(target=go)
    t.start()
    for _ in range(100):
        from zeus import agent
        if agent.APPROVALS:
            break
        time.sleep(0.05)
    assert not (env["ws"] / "ran.txt").exists()  # blocked until the user decides
    aid = next(iter(agent.APPROVALS))
    assert client.post(f"/api/approvals/{aid}", json={"approve": approve}).status_code == 200
    t.join(10)
    result = next(e for e in events if e["type"] == "tool_end")["result"]
    assert (env["ws"] / "ran.txt").exists() == approve
    assert ("exit code 0" in result) if approve else ("rejected" in result)
    (env["ws"] / "ran.txt").unlink(missing_ok=True)


def test_settings_roundtrip(client):
    assert client.put("/api/settings", json={"models": {"qwen3.8-27b": {"engine": "airllm"}}}).status_code == 400
    r = client.put("/api/settings", json={"generation": {"max_tokens": 512}})
    assert r.json()["saved"] and client.get("/api/settings").json()["generation"]["max_tokens"] == 512
    assert client.put("/api/settings", json={"workspaces": ["/"]}).status_code == 400


def test_think_splitter():
    from zeus.engines.llamacpp import ThinkSplitter
    s, out = ThinkSplitter(), []
    for piece in ["<thi", "nk>plan", " it</th", "ink>Answer"]:
        out += s.feed(piece)
    joined = {}
    for k, t in out:
        joined[k] = joined.get(k, "") + t
    assert joined == {"reasoning": "plan it", "content": "Answer"}


def test_file_selection_budget():
    from zeus import files
    text = ("filler " * 1000) + "the NEEDLE is here " + ("filler " * 1000)
    sel = files.select(text, "where is the needle", 3500)
    assert "NEEDLE" in sel and len(sel) < 4000



def test_stop_generation_over_real_http(env, tmp_path):
    """Real uvicorn + httpx: aborting the request (the UI's Stop button) must stop generation upstream."""
    import os, subprocess, sys, httpx
    from conftest import ROOT, free_port
    cfg = json.loads((env["dir"] / "config.json").read_text())
    cfg["llamacpp"]["port"] = free_port()
    (tmp_path / "c.json").write_text(json.dumps(cfg))
    port = free_port()
    e = dict(os.environ, ZEUS_CONFIG=str(tmp_path / "c.json"), ZEUS_DATA=str(tmp_path / "data"))
    srv = subprocess.Popen([sys.executable, "-m", "uvicorn", "zeus.main:app", "--port", str(port)],
                           cwd=ROOT / "backend", env=e, stderr=open(tmp_path / "err.log", "w"))
    base = f"http://127.0.0.1:{port}"
    try:
        for _ in range(100):
            try:
                if httpx.get(base + "/api/status").json()["state"] == "ready":
                    break
            except httpx.HTTPError:
                pass
            time.sleep(0.1)
        cid = httpx.post(base + "/api/conversations", json={}).json()["id"]
        got = 0
        with httpx.stream("POST", f"{base}/api/conversations/{cid}/chat", json={"content": "SLOW"}, timeout=30) as r:
            for line in r.iter_lines():
                if '"token"' in line:
                    got += 1
                    if got == 5:
                        break
        for _ in range(50):
            msgs = httpx.get(f"{base}/api/conversations/{cid}").json()["messages"]
            if len(msgs) == 2:
                break
            time.sleep(0.1)
        assert len(msgs) == 2, (msgs, (tmp_path / "err.log").read_text()[-3000:])
        assert msgs[1]["role"] == "assistant" and 0 < msgs[1]["content"].count("word") < 150
    finally:
        srv.terminate()
        srv.wait(10)


def wait_state(client, want=("ready",)):
    for _ in range(75):
        s = client.get("/api/status").json()
        if s["state"] in want:
            return s
        time.sleep(0.2)
    return s


def test_model_picker_and_deepseek_text_tools(client, env):
    models = {m["id"]: m for m in client.get("/api/models").json()}
    assert models["qwen3.8-27b"]["active"] and models["qwen3.8-27b"]["tools"] == "native"
    assert models["deepseek-coder-v2-lite"]["available"] and models["deepseek-coder-v2-lite"]["tools"] == "prompt"
    assert client.post("/api/models/select", json={"id": "nope"}).status_code == 404
    client.post("/api/models/select", json={"id": "deepseek-coder-v2-lite"})
    s = wait_state(client)
    assert s["model"]["id"] == "deepseek-coder-v2-lite" and s["model"]["file"].endswith("tiny-ds.gguf")
    assert s["tool_mode"] == "prompt"
    cid = ws_conv(client, env)
    ev = sse(client, cid, 'TOOL:read_file {"path": "app.py"}')
    end = next(e for e in ev if e["type"] == "tool_end")
    assert end["tool"] == "read_file" and end["result"].startswith("1:")
    shown = "".join(e["text"] for e in ev if e["type"] == "token")
    assert "<tool_call>" not in shown and "Reading it." in shown and "Tool said: <tool_result" in shown
    from zeus import config as C
    assert C.load()["active_model"] == "deepseek-coder-v2-lite"  # survives restart
    client.post("/api/models/select", json={"id": "qwen3.8-27b"})
    wait_state(client)


def test_parse_tool_calls():
    from zeus.agent import parse_tool_calls
    c = parse_tool_calls('x<tool_call>```json\n{"name": "git_status", "arguments": {}}\n```</tool_call>'
                         '<tool_call>{"name": "read_file", "arguments": {"path": "a"}}')  # 2nd block unclosed
    assert [x["name"] for x in c] == ["git_status", "read_file"] and json.loads(c[1]["arguments"]) == {"path": "a"}
    bad = parse_tool_calls("<tool_call>{name: read_file}</tool_call>")
    assert bad[0]["error"] and parse_tool_calls("no calls here") == []


def test_config_migration_drops_airllm():
    from zeus import config as C
    v11 = {"active_model": "qwen3.8-27b-airllm", "airllm": {"repo_id": "Qwen/Qwen3.8-27B"},
           "models": {"qwen3.8-27b": {"engine": "llamacpp", "gpu_layers": 25},
                      "deepseek-coder-v2-lite": {"engine": "llamacpp", "tools": False},
                      "qwen3.8-27b-airllm": {"engine": "airllm"}}}
    cfg = C._merge(C.DEFAULTS, C._migrate(v11))
    assert "airllm" not in cfg and "engine" not in cfg and cfg["active_model"] == "qwen3.8-27b"
    assert set(cfg["models"]) == {"qwen3.8-27b", "deepseek-coder-v2-lite"}
    assert cfg["models"]["qwen3.8-27b"]["gpu_layers"] == 25
    assert C.profile(cfg, "deepseek-coder-v2-lite")["tool_mode"] == "prompt"
    assert C.profile(cfg, "qwen3.8-27b")["tool_mode"] == "native"
    v12 = {"engine": "airllm", "airllm": {}, "models": {"deepseek-coder-v2-lite": {"tools": False, "repo_id": "x"}}}
    cfg = C._merge(C.DEFAULTS, C._migrate(v12))  # 1.2: tools off was a user choice, keep it
    assert "engine" not in cfg and C.profile(cfg, "deepseek-coder-v2-lite")["tool_mode"] is None
    assert "repo_id" not in cfg["models"]["deepseek-coder-v2-lite"]


def test_truncated_answer_stops_with_notice(client, env):
    cid = ws_conv(client, env)
    ev = sse(client, cid, "write a big file CUT")
    notes = [e["text"] for e in ev if e["type"] == "notice"]
    assert len(notes) == 1 and "length limit" in notes[0] and "not proposed" in notes[0]
    assert not any(e["type"] in ("tool_start", "tool_end") for e in ev)  # no retry loop on a cut-off call


def test_answer_length_is_per_model():
    from zeus import config as C
    cfg = json.loads(json.dumps(C.DEFAULTS))
    assert C.gen_params(cfg, "qwen3.8-27b")["max_tokens"] == 1024
    assert C.gen_params(cfg, "deepseek-coder-v2-lite")["max_tokens"] == 3072
    cfg["models"]["qwen3.8-27b"]["max_tokens"] = 2048
    assert C.gen_params(cfg, "qwen3.8-27b")["max_tokens"] == 2048


def test_deepseek_tuning():
    from zeus import config as C, agent
    from zeus.engines.llamacpp import LlamaCppEngine
    cfg = json.loads(json.dumps(C.DEFAULTS))
    g = C.gen_params(cfg, "deepseek-coder-v2-lite")
    assert g["temperature"] == 0.2 and g["thinking"] is True and g["repeat_penalty"] == 1.05
    assert C.gen_params(cfg, "qwen3.8-27b")["thinking"] is False  # Qwen keeps the global (slow native thinking)
    cfg["active_model"] = "deepseek-coder-v2-lite"
    cfg["models"]["deepseek-coder-v2-lite"]["cpu_moe"] = 19
    a = LlamaCppEngine(cfg).args()
    assert a[a.index("--n-cpu-moe") + 1] == "19" and a[a.index("-ngl") + 1] == "99"
    sys_prompt = agent.build_messages(cfg, None, [], [], "hi")[0]["content"]
    assert "<think></think>" in sys_prompt
    cfg["models"]["deepseek-coder-v2-lite"]["thinking"] = False
    assert "<think>" not in agent.build_messages(cfg, None, [], [], "hi")[0]["content"]
    cfg["active_model"] = "qwen3.8-27b"
    assert "--n-cpu-moe" not in LlamaCppEngine(cfg).args()
