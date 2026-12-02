"""Engine interface. The app only talks to this, so llama.cpp could be swapped for another engine.

chat() yields events:
  {"type": "content", "text": str}
  {"type": "reasoning", "text": str}
  {"type": "tool_calls", "calls": [{"id", "name", "arguments": str}]}
  {"type": "done", "stats": {...}}
"""


class EngineError(Exception):
    pass


class Engine:
    name = "base"
    supports_tools = False

    def __init__(self, cfg: dict):
        from .. import config as C
        self.cfg = cfg
        self.tool_mode = C.profile(cfg)["tool_mode"]  # "native" | "prompt" | None
        self.supports_tools = self.tool_mode is not None
        self.state = "stopped"   # stopped | loading | ready | error
        self.error = None
        self.pid = None
        self.last_stats = None

    async def start(self):
        raise NotImplementedError

    async def stop(self):
        raise NotImplementedError

    async def chat(self, messages, tools=None, params=None):
        raise NotImplementedError
        yield  # pragma: no cover

    def info(self) -> dict:
        return {"engine": self.name, "state": self.state, "error": self.error,
                "supports_tools": self.supports_tools, "tool_mode": self.tool_mode, "pid": self.pid, "last_stats": self.last_stats}
