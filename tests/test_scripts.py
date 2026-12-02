"""Launcher and bench script tests, run against the stub engine."""
import json
import os
import subprocess
import sys
import time

import httpx

from conftest import ROOT, free_port


def _env(env, tmp_path):
    cfg = json.loads((env["dir"] / "config.json").read_text())
    cfg["llamacpp"]["port"] = free_port()
    cfg["port"] = free_port()
    (tmp_path / "c.json").write_text(json.dumps(cfg))
    e = dict(os.environ, ZEUS_CONFIG=str(tmp_path / "c.json"), ZEUS_DATA=str(tmp_path / "data"),
             ZEUS_PYTHON=sys.executable, ZEUS_NO_BROWSER="1")
    return e, cfg


def _running(pid):
    try:
        return "\tZ" not in open(f"/proc/{pid}/status").read().split("State:")[1][:4]
    except FileNotFoundError:
        return False


def test_launcher_start_reuse_stop(env, tmp_path):
    e, cfg = _env(env, tmp_path)
    sh = str(ROOT / "launch-zeus.sh")
    r = subprocess.run([sh], env=e, capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stdout + r.stderr
    pid = (tmp_path / "data/zeus.pid").read_text()
    base = f"http://127.0.0.1:{cfg['port']}"
    for _ in range(50):
        st = httpx.get(base + "/api/status").json()
        if st["state"] == "ready":
            break
        time.sleep(0.2)
    llama_pid = st["pid"]
    r2 = subprocess.run([sh], env=e, capture_output=True, text=True, timeout=30)
    assert "already running" in r2.stdout and (tmp_path / "data/zeus.pid").read_text() == pid  # no duplicate
    subprocess.run([sh, "--stop"], env=e, capture_output=True, timeout=30)
    time.sleep(1)
    for p in (int(pid), llama_pid):  # backend AND the model server are gone
        assert not _running(p)
    assert "not running" in subprocess.run([sh, "--status"], env=e, capture_output=True, text=True).stdout


def test_bench_script_runs(env, tmp_path):
    e, _ = _env(env, tmp_path)
    rep = tmp_path / "report.md"
    r = subprocess.run([sys.executable, str(ROOT / "scripts/bench.py"), "--report", str(rep), "--long", "32"],
                       env=e, capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, r.stdout + r.stderr
    text = rep.read_text()
    assert "Request 3: OK" in text and "Tool calling" in text and "Peak VRAM" in text


def test_bash_syntax():
    for s in ("install-zeus.sh", "launch-zeus.sh"):
        assert subprocess.run(["bash", "-n", str(ROOT / s)]).returncode == 0
