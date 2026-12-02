import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "backend"))


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


@pytest.fixture(scope="session")
def env(tmp_path_factory):
    """Isolated config/data dirs, a fake model file, and the stub llama-server as server_bin."""
    d = tmp_path_factory.mktemp("zeus")
    models = d / "models"
    models.mkdir()
    (models / "tiny.gguf").write_bytes(b"GGUF" + b"\0" * 1024)
    (models / "tiny-ds.gguf").write_bytes(b"GGUF" + b"\0" * 512)
    stub = ROOT / "tests/stub_llama_server.py"
    stub.chmod(0o755)
    ws = d / "repo"
    ws.mkdir()
    (ws / "app.py").write_text("def add(a, b):\n    return a - b\n")
    (ws / "node_modules").mkdir()
    (ws / "node_modules/junk.js").write_text("x")
    subprocess.run(["git", "init", "-q"], cwd=ws)
    cfg = {"model_dir": str(models), "workspaces": [str(ws)],
           "models": {"qwen3.8-27b": {"model_file": "tiny.gguf"}, "deepseek-coder-v2-lite": {"model_file": "tiny-ds.gguf"}},
           "llamacpp": {"server_bin": str(stub), "port": free_port(), "ctx_size": 8192}}
    (d / "config.json").write_text(json.dumps(cfg))
    os.environ["ZEUS_CONFIG"] = str(d / "config.json")
    os.environ["ZEUS_DATA"] = str(d / "data")
    return {"dir": d, "ws": ws}


@pytest.fixture(scope="session")
def client(env):
    from fastapi.testclient import TestClient
    from zeus.main import app
    with TestClient(app) as c:
        for _ in range(50):
            if c.get("/api/status").json()["state"] == "ready":
                break
            time.sleep(0.2)
        yield c
