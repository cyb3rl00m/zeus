"""ZEUS configuration: one JSON file, defaults merged in. Paths are overridable by env for tests."""
import json
import os
from pathlib import Path

HOME = Path.home()
CONFIG_PATH = Path(os.environ.get("ZEUS_CONFIG", HOME / ".config/zeus/config.json"))
DATA_DIR = Path(os.environ.get("ZEUS_DATA", HOME / ".local/share/zeus"))

DEFAULTS = {
    "host": "127.0.0.1",
    "port": 7860,
    "active_model": "qwen3.8-27b",
    # tools: True = native tool calls parsed by llama.cpp, "prompt" = ZEUS text protocol, False = off
    "models": {
        "qwen3.8-27b": {"label": "Qwen3.8-27B", "hf_repo": "bartowski/Qwen3.8-27B-GGUF",
                        "model_file": "Qwen3.8-27B-IQ4_XS.gguf", "tools": True,
                        "note": "Best reasoning and agent tools. About 3 tokens/s on this PC."},
        "deepseek-coder-v2-lite": {"label": "DeepSeek-Coder-V2-Lite",
                                   "hf_repo": "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF",
                                   "model_file": "DeepSeek-Coder-V2-Lite-Instruct-Q4_K_M.gguf", "ctx_size": 8192,
                                   "max_tokens": 3072,  # fast model + 8k context: room for ~200-line files
                                   "tools": "prompt",  # its chat template has no native tool-call format
                                   "note": "Fast coding model (16B MoE, 2.4B active). Repo tools via text protocol."},
    },
    # Model storage: change this to move models to another drive (e.g. a future NVMe).
    "model_dir": str(DATA_DIR / "models"),
    "llamacpp": {
        "server_bin": str(DATA_DIR / "llama.cpp/build/bin/llama-server"),
        "port": 7861,
        "ctx_size": 4096,
        "gpu_layers": 24,      # installer computes this from measured free VRAM
        "threads": 6,          # Ryzen 5 3600X: 6 physical cores
        "extra_args": [],
    },
    "generation": {"max_tokens": 1024, "temperature": 0.6, "top_p": 0.95, "thinking": False},
    "agent": {"max_steps": 8, "command_timeout": 120, "max_read_bytes": 200_000},
    "exclude_dirs": [".git", "node_modules", "build", "dist", ".venv", "venv", "env",
                     "__pycache__", ".cache", ".mypy_cache", ".pytest_cache", ".gradle",
                     ".idea", "target", ".next", ".tox"],
    "workspaces": [],
}


def _merge(base, over):
    out = dict(base)
    for k, v in over.items():
        out[k] = _merge(base[k], v) if isinstance(v, dict) and isinstance(base.get(k), dict) else v
    return out


def _migrate(raw: dict) -> dict:
    """Drop AirLLM leftovers (removed in 1.3) from older configs. 1.1 configs also had DeepSeek tools off."""
    pre_1_2 = "engine" not in raw
    raw.pop("engine", None)
    raw.pop("airllm", None)
    ms = raw.get("models", {})
    ms.pop("qwen3.8-27b-airllm", None)
    for m in ms.values():
        m.pop("engine", None)
        m.pop("repo_id", None)
    if raw.get("active_model") == "qwen3.8-27b-airllm":
        raw["active_model"] = "qwen3.8-27b"
    if pre_1_2 and ms.get("deepseek-coder-v2-lite", {}).get("tools") is False:
        ms["deepseek-coder-v2-lite"]["tools"] = "prompt"
    return raw


def load() -> dict:
    if CONFIG_PATH.exists():
        return _merge(DEFAULTS, _migrate(json.loads(CONFIG_PATH.read_text())))
    return json.loads(json.dumps(DEFAULTS))


def save(cfg: dict) -> None:
    CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = CONFIG_PATH.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg, indent=2))
    tmp.replace(CONFIG_PATH)


def gen_params(cfg: dict, mid: str | None = None) -> dict:
    """Sampling settings; the model's own max_tokens (answer length) overrides the global one."""
    g = dict(cfg["generation"])
    g["max_tokens"] = profile(cfg, mid).get("max_tokens", g["max_tokens"])
    return g


def profile(cfg: dict, mid: str | None = None) -> dict:
    """Settings for one model: the llamacpp section, overridden by the model's own keys."""
    mid = mid or cfg["active_model"]
    if mid not in cfg["models"]:
        mid = DEFAULTS["active_model"]
    m = cfg["models"][mid]
    t = m.get("tools", True)
    return {**cfg["llamacpp"], **m, "id": mid, "tool_mode": None if not t else "native" if t is True else "prompt"}


def model_path(cfg: dict, mid: str | None = None) -> Path:
    return Path(cfg["model_dir"]).expanduser() / profile(cfg, mid).get("model_file", "")
