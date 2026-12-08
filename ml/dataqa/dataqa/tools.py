"""Guarded-import availability check for the optional QA tools."""
import importlib

_MODULES = {"data_designer": "data_designer", "synthtexteval": "synthtexteval"}


def available() -> dict[str, bool]:
    out = {}
    for key, mod in _MODULES.items():
        try:
            importlib.import_module(mod)
            out[key] = True
        except Exception:
            out[key] = False
    return out


def judge_model() -> str:
    """Ollama model used for judge columns (override with DATAQA_JUDGE_MODEL)."""
    import os

    return os.environ.get("DATAQA_JUDGE_MODEL", "qwen2.5:1.5b")
