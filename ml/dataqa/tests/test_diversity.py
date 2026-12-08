import json

import numpy as np

from dataqa.diversity import build_rows, distinct_n, embed_rows, run


def test_distinct_n():
    assert distinct_n(["a b c", "a b c"], 2) == 0.5
    assert distinct_n(["a"], 2) == 0.0


def world_line():
    w = {"id": "w1", "sessions": [{"actions": [{"kind": "remove"}]}],
         "finalGraph": {"entities": [{"id": "p", "type": "person"}]},
         "queries": [{"id": "q1", "family": "paraphrase", "template": "paraphrase.x", "gold": [{"entityId": "p"}]}]}
    wr = {"turns": [{"session": 1, "text": "hello there friend", "factIds": []}], "queries": [{"id": "q1", "text": "who is p"}]}
    return json.dumps({"world": w, "written": wr})


def test_build_rows(tmp_path):
    (tmp_path / "worlds.jsonl").write_text(world_line() + "\n")
    rows = build_rows(tmp_path)
    q = [r for r in rows if r["kind"] == "query"][0]
    assert q["family"] == "paraphrase" and q["entityType"] == "person" and q["text"] == "who is p"
    t = [r for r in rows if r["kind"] == "turn"][0]
    assert t["action"] == "remove"


def test_embed_rows_stub():
    rows = [{"text": "a"}, {"text": "bb"}]
    out = embed_rows(rows, lambda ts: np.array([[len(t), 1.0] for t in ts]))
    assert "emb" in out[0] and rows[0].get("emb") is None


def test_cli_run_writes(tmp_path):
    cur, ref = tmp_path / "cur", tmp_path / "ref"
    for d in (cur, ref):
        d.mkdir()
        (d / "worlds.jsonl").write_text(world_line() + "\n")
    (cur / "manifest.json").write_text(json.dumps({"familyLoss": {}}))
    (ref / "diversity.json").write_text(json.dumps({"skewOk": True}))
    rep = run(cur, ref, None, embed=None)
    assert rep["backend"] == "builtin" and rep["status"] == "insufficient"
    assert (cur / "diversity.json").exists()
