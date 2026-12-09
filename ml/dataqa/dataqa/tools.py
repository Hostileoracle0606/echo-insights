"""Availability check for the optional QA tools: a find_spec lookup, never an import (no side effects)."""
import importlib.util

# synthtexteval is no longer a dependency (R6 no-go; its import downloaded NLTK data). The key stays so
# callers see it reported, False unless someone installs it by hand.
_MODULES = {"data_designer": "data_designer", "synthtexteval": "synthtexteval"}


def available() -> dict[str, bool]:
    out = {}
    for key, mod in _MODULES.items():
        try:
            out[key] = importlib.util.find_spec(mod) is not None
        except (ImportError, ValueError):
            out[key] = False
    return out


def judge_model() -> str:
    """Ollama model used for judge columns (override with DATAQA_JUDGE_MODEL)."""
    import os

    return os.environ.get("DATAQA_JUDGE_MODEL", "qwen2.5:1.5b")
