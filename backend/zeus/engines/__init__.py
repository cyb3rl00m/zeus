from .base import Engine, EngineError


def make_engine(cfg) -> Engine:
    from .llamacpp import LlamaCppEngine
    return LlamaCppEngine(cfg)


__all__ = ["Engine", "EngineError", "make_engine"]
