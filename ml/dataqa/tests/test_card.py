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
    return build_card(tmp_path)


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
