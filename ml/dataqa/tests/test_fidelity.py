import json

from dataqa.card import build_card
from dataqa.fidelity import fidelity

SPOKEN = [
    "um so I was thinking about, like, the thing with Marta and uh the rent thing",
    "yeah so so I went to the clinic and uh they said wednesday",
    "i mean it is fine you know i just wanted to say it out loud",
    "okay so like the garden stuff is going well i guess",
    "uh the meeting moved again and i dunno what to do about it honestly",
    "so I I called him and then we talked for ages and then it was late",
    "hmm the plan is kinda vague but um yeah we will see how it goes",
    "and then she said she is gonna move in march or something like that",
]
WRITTEN = [
    "I met Marta at the clinic on Tuesday. She mentioned that the rent will increase next month.",
    "The quarterly review is scheduled for Friday at ten, and I will present the budget.",
    "My sister Elena confirmed that she is moving to Lisbon in the spring.",
    "Please remember that my dentist appointment has been moved to the fourteenth.",
]


def make_ref(tmp_path, turns=None):
    ref = tmp_path / "ref"
    ref.mkdir()
    (ref / "CONSENT.md").write_text("Consent given by the owner.\n")
    rows = turns or [f"{SPOKEN[i % len(SPOKEN)]} number{i}" for i in range(80)]
    (ref / "export.txt").write_text("\n".join(rows) + "\n")
    return ref, rows


def test_no_reference_text_in_output(tmp_path):
    ref, rows = make_ref(tmp_path)
    out = fidelity(WRITTEN * 20, ref)
    blob = json.dumps(out)
    for r in rows:
        assert r not in blob
    for fragment in ["Marta and uh", "clinic and uh", "garden stuff"]:
        assert fragment not in blob


def test_identical_sets_have_no_gap(tmp_path):
    ref, rows = make_ref(tmp_path)
    out = fidelity(rows, ref)
    assert out["status"] == "ok"
    assert out["gap"] is False


def test_clean_written_against_noisy_spoken_has_gap(tmp_path):
    ref, _ = make_ref(tmp_path)
    out = fidelity(WRITTEN * 20, ref)
    assert out["status"] == "ok"
    assert out["gap"] is True


def test_missing_reference_is_skipped_never_pass(tmp_path):
    assert fidelity(WRITTEN, tmp_path / "nope") == {"status": "skipped", "reason": "no reference directory"}


def test_reference_without_consent_note_is_skipped(tmp_path):
    ref, _ = make_ref(tmp_path)
    (ref / "CONSENT.md").unlink()
    out = fidelity(WRITTEN, ref)
    assert out["status"] == "skipped" and "gap" not in out


def test_output_is_style_only(tmp_path):
    ref, _ = make_ref(tmp_path)
    out = fidelity(WRITTEN * 20, ref)
    blob = json.dumps(out).lower()
    assert "vocab" not in blob and "mmd" not in blob
    assert set(out) == {"status", "referenceTurns", "syntheticTurns", "turnLength", "fillerRate", "restartRate", "punctuationRate", "gap"}
    assert set(out["turnLength"]) == {"mean", "p90"}
    assert set(out["fillerRate"]) == {"value", "referenceInterval"}


def test_card_fills_fidelity_from_split_dir(tmp_path):
    (tmp_path / "manifest.json").write_text(json.dumps({"split": "train", "writers": [{"family": "anthropic", "model": "opus", "share": 1}],
                                                        "counts": {}, "familyLoss": {}}))
    (tmp_path / "worlds.jsonl").write_text('{"world":{"id":"w1"}}\n')
    (tmp_path / "fidelity.json").write_text(json.dumps({"status": "ok", "gap": True}))
    c = build_card(tmp_path, anchor_path=tmp_path / "a", calibration_path=tmp_path / "c")
    assert c["fidelity"] == {"status": "ok", "gap": True}
    assert any("fidelity" in w for w in c["warnings"])
