import importlib.util
import sys
from pathlib import Path

from dataqa import tools
from dataqa.tools import available

REPO = Path(__file__).resolve().parents[3]


def test_available_reports_each_tool():
    result = available()
    assert set(result) == {"data_designer", "synthtexteval"}
    assert all(isinstance(v, bool) for v in result.values())


def test_available_never_imports_the_tools(monkeypatch):
    """D2: availability is a find_spec lookup with no import side effects (SynthTextEval fetched NLTK data on import)."""
    monkeypatch.delitem(sys.modules, "synthtexteval", raising=False)
    monkeypatch.delitem(sys.modules, "data_designer", raising=False)
    seen = []
    real = importlib.util.find_spec
    monkeypatch.setattr(importlib.util, "find_spec", lambda name, *a: seen.append(name) or real(name, *a))
    tools.available()
    assert "synthtexteval" not in sys.modules and "data_designer" not in sys.modules
    assert {"synthtexteval", "data_designer"} <= set(seen)


def test_synthtexteval_is_not_a_dependency():
    """D2: R6 made SynthTextEval a no-go; it is dropped from the project and the lock."""
    root = Path(__file__).resolve().parents[1]
    assert "synthtexteval" not in (root / "pyproject.toml").read_text()
    assert 'name = "synthtexteval"' not in (root / "uv.lock").read_text()
    assert available()["synthtexteval"] is False


def test_gitignore_lists_the_fidelity_reference_once():
    """E1: the consented-reference ignore block appears exactly once."""
    assert (REPO / ".gitignore").read_text().count("fidelity-reference/") == 1
