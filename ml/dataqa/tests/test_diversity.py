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


OK_LOSS = {"a": {"generated": 10, "kept": 9}, "b": {"generated": 10, "kept": 9}}


def make_dir(d, loss=OK_LOSS, n=1, family="paraphrase"):
    d.mkdir(parents=True, exist_ok=True)
    lines = []
    for i in range(n):
        w = json.loads(world_line())
        w["world"]["queries"][0]["family"] = family
        lines.append(json.dumps(w))
    (d / "worlds.jsonl").write_text("\n".join(lines) + "\n")
    (d / "manifest.json").write_text(json.dumps({"familyLoss": loss}))
    return d


def test_cli_run_writes(tmp_path):
    cur, ref = make_dir(tmp_path / "cur"), make_dir(tmp_path / "ref")
    rep = run(cur, ref, None, embed=None)
    assert rep["backend"] == "builtin" and rep["status"] == "insufficient" and rep["skewOk"] is True
    assert (cur / "diversity.json").exists()


def test_skew_ok_false_without_family_loss(tmp_path):
    cur, ref = make_dir(tmp_path / "cur", loss={}), make_dir(tmp_path / "ref")
    assert run(cur, ref, None)["skewOk"] is False


def test_reference_skew_from_its_manifest_and_archived_layout(tmp_path):
    # archived version layout: worlds.jsonl, manifest.json, (diversity.json, card.json); no skewOk file
    bad = {"a": {"generated": 100, "kept": 20}, "b": {"generated": 100, "kept": 100}, "c": {"generated": 100, "kept": 100}}
    ref = make_dir(tmp_path / "versions" / "test@abc", loss=bad)
    cur = make_dir(tmp_path / "cur")
    import pytest
    with pytest.raises(ValueError):
        run(cur, ref, None)
    ref2 = make_dir(tmp_path / "versions" / "test@def")
    prev = make_dir(tmp_path / "versions" / "test@ghi")
    (prev / "diversity.json").write_text(json.dumps({"checks": [{"name": "mix:family", "flagged": True}]}))
    assert run(cur, ref2, prev)["status"] == "insufficient"


def test_sibling_family_mix_is_a_check(tmp_path):
    root = tmp_path / "data"
    train = make_dir(root / "train", n=60, family="paraphrase")
    test = make_dir(root / "test", n=60, family="paraphrase")
    ref = make_dir(tmp_path / "ref", n=60, family="paraphrase")
    rep = run(train, ref, None)
    assert rep["siblingMix"]["split"] == "test"
    assert any(c["name"] == "mix:family-vs-test" for c in rep["checks"])
    rep2 = run(test, ref, None)
    assert rep2["siblingMix"]["split"] == "train"


def alias_dir(d, n=30, kinds=("same", "pick", "new", "ambiguous")):
    d.mkdir(parents=True, exist_ok=True)
    rows = [{"id": f"a{i}", "kind": kinds[i % len(kinds)], "text": f"felix number {i} came by today {i % 7}"} for i in range(n)]
    (d / "cases.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
    loss = {k: {"generated": n // len(kinds), "kept": n // len(kinds)} for k in kinds}
    (d / "manifest.json").write_text(json.dumps({"familyLoss": loss}))
    return d


def test_build_rows_reads_alias_cases(tmp_path):
    rows = build_rows(alias_dir(tmp_path, n=4))
    assert [r["aliasKind"] for r in rows] == ["same", "pick", "new", "ambiguous"]
    assert all(r["kind"] == "alias" and r["text"] for r in rows)


def test_alias_split_runs_against_itself_and_its_sibling(tmp_path):
    val, test = alias_dir(tmp_path / "val"), alias_dir(tmp_path / "test")
    rep = run(val, val, None)
    assert rep["status"] == "ok" and rep["skewOk"] is True
    assert rep["siblingMix"]["split"] == "test"
    assert any(c["name"] == "mix:aliasKind" for c in rep["checks"])
    assert test.exists()
