"""llama.cpp engine: ZEUS starts and owns a llama-server process (Vulkan build) and streams from its
OpenAI-compatible endpoint. Status comes from llama-server's /health, so 'ready' is never faked."""
import asyncio
import ctypes
import json
import signal
from pathlib import Path

import httpx

from .. import config as C
from ..sysinfo import GB, meminfo, vram
from .base import Engine, EngineError


class ThinkSplitter:
    """Splits streamed text on open/close tags. Default: <think> blocks left inside content by some builds.
    The agent also uses it to hide <tool_call> blocks of the text tool protocol."""

    def __init__(self, open_tag="<think>", close_tag="</think>", inner="reasoning"):
        self.buf, self.thinking = "", False
        self.tags, self.inner = (open_tag, close_tag), inner

    def feed(self, text):
        self.buf += text
        out = []
        while self.buf:
            tag = self.tags[self.thinking]
            i = self.buf.find(tag)
            if i >= 0:
                if i:
                    out.append((self.inner if self.thinking else "content", self.buf[:i]))
                self.buf, self.thinking = self.buf[i + len(tag):], not self.thinking
                continue
            keep = next((k for k in range(len(tag) - 1, 0, -1) if self.buf.endswith(tag[:k])), 0)
            emit = self.buf[:len(self.buf) - keep]
            if emit:
                out.append((self.inner if self.thinking else "content", emit))
            self.buf = self.buf[len(emit):]
            break
        return out


def preflight(cfg) -> str | None:
    """Refuse to start when weights + overhead can't fit in free RAM + free VRAM (avoids freezing the PC)."""
    mp = C.model_path(cfg)
    if not mp.exists():
        return f"Model file not found: {mp}. Run ./install-zeus.sh to download it, or fix the model folder in Settings."
    need = mp.stat().st_size + 1.5 * GB  # KV cache at 4k ctx + compute buffers + headroom
    m, v = meminfo(), vram()
    have = m["ram_available"] + max(0, v["vram_total"] - v["vram_used"])
    if need > have:
        return (f"Not enough free memory: model needs ~{need / GB:.1f} GB, free RAM+VRAM is {have / GB:.1f} GB. "
                f"Close Firefox tabs/other apps, or choose a smaller quant in settings.")
    return None


def _die_with_parent():
    """Linux PR_SET_PDEATHSIG: llama-server gets SIGTERM if the backend dies, so no orphan holds 8 GB of RAM."""
    ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGTERM)


class LlamaCppEngine(Engine):
    name = "llamacpp"

    def __init__(self, cfg):
        super().__init__(cfg)
        lc = self.p = C.profile(cfg)
        self.url = f"http://127.0.0.1:{lc['port']}"
        self.proc = None
        self.log_path = C.DATA_DIR / "logs/llama-server.log"
        self._watch = None

    def args(self):
        lc = self.p
        return [lc["server_bin"], "-m", str(C.model_path(self.cfg)), "--host", "127.0.0.1",
                "--port", str(lc["port"]), "-c", str(lc["ctx_size"]), "-ngl", str(lc["gpu_layers"]),
                "-t", str(lc["threads"]), "--jinja",
                *(["--n-cpu-moe", str(lc["cpu_moe"])] if lc.get("cpu_moe") else []), *lc.get("extra_args", [])]

    async def start(self):
        if self.state in ("loading", "ready"):
            return
        self.error = None
        if not Path(self.p["server_bin"]).exists():
            return self._fail(f"llama-server not found at {self.p['server_bin']}. Run install-zeus.sh.")
        if err := preflight(self.cfg):
            return self._fail(err)
        self.log_path.parent.mkdir(parents=True, exist_ok=True)
        log = open(self.log_path, "ab")
        self.state = "loading"
        self.proc = await asyncio.create_subprocess_exec(*self.args(), stdout=log, stderr=log,
                                                         stdin=asyncio.subprocess.DEVNULL, preexec_fn=_die_with_parent)
        self.pid = self.proc.pid
        self._watch = asyncio.create_task(self._wait_ready())

    def _fail(self, msg):
        self.state, self.error = "error", msg

    def _log_tail(self, n=15):
        try:
            return "\n".join(self.log_path.read_text(errors="replace").splitlines()[-n:])
        except OSError:
            return ""

    async def _wait_ready(self):
        async with httpx.AsyncClient(timeout=3) as c:
            while self.proc and self.proc.returncode is None:
                try:
                    r = await c.get(self.url + "/health")
                    if r.status_code == 200:
                        self.state = "ready"
                        break
                except httpx.HTTPError:
                    pass  # still loading: llama-server answers 503 or isn't listening yet
                await asyncio.sleep(1)
        if self.proc and self.proc.returncode is not None:
            self._fail(f"llama-server exited (code {self.proc.returncode}). Log tail:\n{self._log_tail()}")
            return
        # watchdog: notice crashes (e.g. out-of-memory kill) after the model was ready
        await self.proc.wait()
        if self.state == "ready":
            self._fail(f"llama-server stopped unexpectedly (code {self.proc.returncode}). "
                       f"Log tail:\n{self._log_tail()}")

    async def stop(self):
        if self._watch:
            self._watch.cancel()
        if self.proc and self.proc.returncode is None:
            self.proc.terminate()
            try:
                await asyncio.wait_for(self.proc.wait(), 15)
            except asyncio.TimeoutError:
                self.proc.kill()
                await self.proc.wait()
        self.proc, self.pid, self.state = None, None, "stopped"

    async def chat(self, messages, tools=None, params=None):
        if self.state != "ready":
            raise EngineError(f"Model is not ready (state: {self.state}).")
        p = params or {}
        body = {"messages": messages, "stream": True, "cache_prompt": True,  # reuse the KV of the shared prefix
                "max_tokens": p.get("max_tokens", 1024), "temperature": p.get("temperature", 0.6),
                "top_p": p.get("top_p", 0.95),
                "chat_template_kwargs": {"enable_thinking": bool(p.get("thinking", False))}}
        if p.get("repeat_penalty"):
            body["repeat_penalty"] = p["repeat_penalty"]
        if tools:
            body["tools"] = tools
        calls, split, stats, finish = {}, ThinkSplitter(), {}, None
        async with httpx.AsyncClient(timeout=httpx.Timeout(None, connect=10)) as c:
            async with c.stream("POST", self.url + "/v1/chat/completions", json=body) as r:
                if r.status_code != 200:
                    raise EngineError(f"llama-server HTTP {r.status_code}: {(await r.aread()).decode()[:500]}")
                async for line in r.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        break
                    ev = json.loads(data)
                    if "timings" in ev:
                        stats = ev["timings"]
                    for ch in ev.get("choices", []):
                        finish = ch.get("finish_reason") or finish
                        d = ch.get("delta", {})
                        if d.get("reasoning_content"):
                            yield {"type": "reasoning", "text": d["reasoning_content"]}
                        if d.get("content"):
                            for kind, text in split.feed(d["content"]):
                                yield {"type": kind, "text": text}
                        for tc in d.get("tool_calls") or []:
                            slot = calls.setdefault(tc.get("index", 0), {"id": "", "name": "", "arguments": ""})
                            slot["id"] = tc.get("id") or slot["id"]
                            fn = tc.get("function", {})
                            slot["name"] += fn.get("name") or ""
                            slot["arguments"] += fn.get("arguments") or ""
        if calls:
            yield {"type": "tool_calls", "calls": [calls[k] for k in sorted(calls)]}
        self.last_stats = {"tokens": stats.get("predicted_n"), "tok_per_s": stats.get("predicted_per_second"),
                           "prompt_tokens": stats.get("prompt_n"), "prompt_tok_per_s": stats.get("prompt_per_second"),
                           "truncated": finish == "length"}  # hit max_tokens: any file or tool call in it is incomplete
        yield {"type": "done", "stats": self.last_stats}
