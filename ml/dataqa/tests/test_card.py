import json

from dataqa.card import build_card, check_card, evaluate

REVIEWED = {"perFamily": {"a": {"ok": 100, "wrong": 0, "unreviewed": 0, "of": 100}}}


def base(**over):
    m = {"synthetic": True, "split": "test", "smoke": False, "version": "test@abc", "purpose": "eval",
         "writers": [{"family": "anthropic", "model": "opus", "share": 1}],
         "labelDepth": 0, "inputDepth": 1, "inputFromProductionPipeline": False, "upstream": [],
         "counts": {"worlds": 3, "queries": 5, "byFamily": {"a": 5}}, "familyLoss": {"a": {"generated": 6, "kept": 5}},
         "review": REVIEWED}
    m.update(over)
    return m


def card(m, tmp_path):
    (tmp_path / "manifest.json").write_text(json.dumps(m))
    (tmp_path / "worlds.jsonl").write_text('{"world":{"id":"w1"}}\n')
    return build_card(tmp_path, anchor_path=tmp_path / "no-anchor.jsonl", calibration_path=tmp_path / "no-calibration.json")


def test_clean_card_passes_and_has_sections(tmp_path):
    c = card(base(), tmp_path)
    for k in ["summary", "version", "writers", "lineage", "counts", "filters", "labelError", "upstream",
              "uncertaintyFloor", "splitHashes", "fidelity", "anchor", "calibration"]:
        assert k in c
    assert c["filters"]["familyLoss"] == {"a": {"generated": 6, "kept": 5}}
    assert c["fidelity"] is None and c["anchor"] is None and c["calibration"] is None
    assert check_card(c) == []


def test_unreviewed_fails(tmp_path):
    for split in ("test", "val"):
        m = base(split=split)
        del m["review"]
        assert "unreviewed" in check_card(card(m, tmp_path))
    m = base(split="train")
    del m["review"]
    c = card(m, tmp_path)
    assert check_card(c) == []
    assert any("unreviewed" in w for w in c["warnings"])
    assert evaluate(c)[1] == c["warnings"]


def test_old_manifest_is_unknown_lineage(tmp_path):
    m = base()
    del m["writers"]
    assert "unknown lineage: writers missing" in check_card(card(m, tmp_path))


def test_model_made_training_labels_rejected(tmp_path):
    c = card(base(purpose="training", split="train", labelDepth=1), tmp_path)
    assert "training labels must be depth 0" in check_card(c)


def test_teacher_labels_with_gold_allowed(tmp_path):
    c = card(base(purpose="training", split="train", labelDepth=1, labelSources=["gold", "teacher"], evaluatedOn="gold"), tmp_path)
    assert check_card(c) == []


def test_pipeline_inputs_allowed_and_recorded(tmp_path):
    up = [{"stage": "extract", "measuredErrorRate": 0.02, "upper95": 0.03}]
    c = card(base(inputDepth=2, inputFromProductionPipeline=True, upstream=up), tmp_path)
    assert check_card(c) == []
    assert c["lineage"]["inputDepth"] == 2 and c["lineage"]["inputFromProductionPipeline"] is True


def test_deep_inputs_need_upstream_entries(tmp_path):
    for kw in ({"inputDepth": 2}, {"inputFromProductionPipeline": True}):
        assert "inputs from a model stage need upstream error rates" in check_card(card(base(upstream=[], **kw), tmp_path))
    assert check_card(card(base(inputDepth=1, inputFromProductionPipeline=False, upstream=[]), tmp_path)) == []


def test_deep_inputs_need_upstream_rate(tmp_path):
    c = card(base(inputDepth=2, upstream=[{"stage": "extract", "measuredErrorRate": 0.01, "upper95": 0.03}, {"stage": "summarize"}]), tmp_path)
    v = check_card(c)
    assert any("summarize" in x and "upper95" in x for x in v)
    assert not any("extract" in x for x in v)


def test_propagation_floor(tmp_path):
    c = card(base(inputDepth=2, upstream=[{"stage": "a", "measuredErrorRate": 0.01, "upper95": 0.03}, {"stage": "b", "measuredErrorRate": 0.01, "upper95": 0.02}]), tmp_path)
    assert c["uncertaintyFloor"] == 0.05


def test_failed_or_incomplete_review_blocks_gated_splits(tmp_path):
    bad = {"perFamily": {"a": {"ok": 46, "wrong": 4, "unreviewed": 0, "of": 50}}}
    assert any("label error" in x for x in check_card(card(base(review=bad), tmp_path)))
    short = {"perFamily": {"a": {"ok": 70, "wrong": 0, "unreviewed": 0, "of": 70}}}
    assert any("label error" in x for x in check_card(card(base(review=short), tmp_path)))


def anchor_row(i, kind, cls, second=False):
    labels = [{"by": "owner", "verdictClass": cls, "value": {}}]
    if second:
        labels.append({"by": "second", "verdictClass": cls, "value": {}})
    return {"id": f"r{i}", "kind": kind, "verdictClass": cls, "labels": labels, "resolved": {"verdictClass": cls, "value": {}}}


def test_card_fills_anchor_and_calibration(tmp_path):
    split = tmp_path / "split"
    split.mkdir()
    (split / "manifest.json").write_text(json.dumps(base()))
    (split / "worlds.jsonl").write_text('{"world":{"id":"w1"}}\n')
    anchor = tmp_path / "anchor.jsonl"
    rows = [anchor_row(1, "memory", "correct", True), anchor_row(2, "memory", "stale"), anchor_row(3, "alias", "new")]
    anchor.write_text("".join(json.dumps(r) + "\n" for r in rows))
    cal = tmp_path / "calibration.json"
    entry = {"backend": "codex", "model": "gpt-6-luna", "kind": "memory", "rubric": "abc", "kappa": 0.8, "lower": 0.6,
             "upper": 0.9, "rawAgreement": 0.9, "consistency": 0.97, "shareCorrect": 0.5, "n": 60, "calibrated": True}
    cal.write_text(json.dumps([
        {**entry, "n": 0, "calibrated": False, "at": "2026-12-01T00:00:00Z"},
        {**entry, "at": "2026-12-03T00:00:00Z"},
        {**entry, "kind": "stage", "n": 0, "calibrated": False, "at": "2026-12-02T00:00:00Z"},
    ]))
    c = build_card(split, anchor_path=anchor, calibration_path=cal)
    assert c["anchor"]["rows"] == 3
    assert c["anchor"]["byKind"]["memory"] == {"n": 2, "classes": {"correct": 1, "stale": 1}, "secondLabelled": 1}
    assert c["anchor"]["byKind"]["alias"]["n"] == 1
    assert len(c["anchor"]["sha256"]) == 64
    latest = {(e["backend"], e["kind"]): e for e in c["calibration"]["entries"]}
    assert latest[("codex", "memory")]["n"] == 60 and latest[("codex", "memory")]["calibrated"] is True
    assert latest[("codex", "stage")]["calibrated"] is False
    assert c["calibration"]["calibrated"] == ["codex/gpt-6-luna/memory"]
    assert check_card(c) == []


def test_calibration_is_per_model_never_inherited_by_a_model_swap(tmp_path):
    """B1: a newer uncalibrated entry for another model under the same backend must not hide (or borrow) the
    calibrated model's status; each (backend, model, kind) keeps its own latest entry."""
    split = tmp_path / "split"
    split.mkdir()
    (split / "manifest.json").write_text(json.dumps(base()))
    (split / "worlds.jsonl").write_text('{"world":{"id":"w1"}}\n')
    cal = tmp_path / "calibration.json"
    cal.write_text(json.dumps([
        {"backend": "codex", "model": "gpt-6-luna", "kind": "stage", "calibrated": True, "at": "2026-12-01T00:00:00Z"},
        {"backend": "codex", "model": "gpt-7", "kind": "stage", "calibrated": False, "at": "2026-12-02T00:00:00Z"},
    ]))
    c = build_card(split, anchor_path=tmp_path / "none.jsonl", calibration_path=cal)
    assert {(e["model"], e["calibrated"]) for e in c["calibration"]["entries"]} == {("gpt-6-luna", True), ("gpt-7", False)}
    assert c["calibration"]["calibrated"] == ["codex/gpt-6-luna/stage"]


def test_card_empty_anchor_counts_zero(tmp_path):
    split = tmp_path / "split"
    split.mkdir()
    (split / "manifest.json").write_text(json.dumps(base()))
    (split / "worlds.jsonl").write_text("")
    anchor = tmp_path / "anchor.jsonl"
    anchor.write_text("")
    c = build_card(split, anchor_path=anchor, calibration_path=tmp_path / "missing.json")
    assert c["anchor"]["rows"] == 0 and c["anchor"]["byKind"] == {}
    assert c["calibration"] is None


def test_alias_card_records_judges_qa_and_cases_hash(tmp_path):
    judges = [{"role": "qa", "family": "alibaba", "model": "qwen2.5:1.5b"}]
    qa = {"rows": 4, "passed": 3, "disagreements": 1}
    (tmp_path / "manifest.json").write_text(json.dumps(base(judges=judges, qa=qa)))
    (tmp_path / "cases.jsonl").write_text('{"id":"a1"}\n')
    c = build_card(tmp_path, anchor_path=tmp_path / "x", calibration_path=tmp_path / "y")
    assert c["judges"] == judges and c["qa"] == qa
    assert len(c["splitHashes"]["cases.jsonl"]) == 64
    assert "worlds.jsonl" not in c["splitHashes"]


def test_alias_card_without_judges_is_a_violation(tmp_path):
    (tmp_path / "manifest.json").write_text(json.dumps(base(qa={"rows": 1})))
    (tmp_path / "cases.jsonl").write_text('{"id":"a1"}\n')
    c = build_card(tmp_path, anchor_path=tmp_path / "x", calibration_path=tmp_path / "y")
    assert "unknown lineage: judges missing" in check_card(c)


def test_missing_or_unknown_split_is_gated(tmp_path):
    """D1: fail closed: a manifest with no split, or a split name the gate doesn't know, gets the test/val rules."""
    for over in ({"split": None}, {"split": "holdout"}):
        m = base(**over)
        if over["split"] is None:
            del m["split"]
        del m["review"]
        assert "unreviewed" in check_card(card(m, tmp_path)), over
