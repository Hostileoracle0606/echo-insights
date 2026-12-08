import random

import pytest

from dataqa.diversity import distinct_n
from dataqa.skew import drift_report, family_skew, matched, mix_test

LOSS = {"paraphrase": {"generated": 119, "kept": 39}, "unanswerable": {"generated": 99, "kept": 88},
        "other": {"generated": 639, "kept": 514}}


def corpus(n, seed=0):
    rnd = random.Random(seed)
    words = [f"w{i}" for i in range(40)]
    return [{"text": " ".join(rnd.choice(words) for _ in range(8)), "family": "a"} for _ in range(n)]


def test_family_skew_flags_paraphrase():
    loss = {"paraphrase": {"generated": 119, "kept": 39}, "unanswerable": {"generated": 99, "kept": 88},
            "rest": {"generated": 639, "kept": 514}}
    assert sum(v["generated"] for v in loss.values()) == 857 and sum(v["kept"] for v in loss.values()) == 641
    out = {r["family"]: r for r in family_skew(loss)}
    assert out["paraphrase"]["alarm"] is True
    assert out["unanswerable"]["alarm"] is False
    assert abs(out["overall"] if False else out["paraphrase"]["overall"] - 216 / 857) < 1e-9


def test_matched_removes_size_effect():
    big = corpus(1000)
    small = big[:100]
    m = lambda rows: distinct_n([r["text"] for r in rows], 2)
    assert abs(m(small) - m(big)) > 0.02  # unmatched values differ
    res = matched(m, small, big)
    assert res["p"] > 0.05 and len(res["a"]) == 200 == len(res["b"])


def test_mix_test_detects_train_test_gap():
    r = mix_test({"paraphrase": 39, "other": 602}, {"paraphrase": 41, "other": 240})
    assert r["p"] < 0.01 and r["skipped"] == []


def test_small_categories_skipped():
    r = mix_test({"a": 100, "b": 100, "tiny": 1}, {"a": 100, "b": 100, "tiny": 2})
    assert r["skipped"] == ["tiny"]
    assert r["p"] > 0.5


def mk(n, shift=False):
    rows = corpus(n, seed=5)
    if shift:
        rows = [{"text": "x y x y x y x y", "family": "a"} for _ in range(n)]
    return {"rows": rows}


def test_single_flag_warns_repeat_fails():
    ref = {**mk(60), "skewOk": True}
    cur = mk(60, shift=True)
    r1 = drift_report(cur, ref, None, None)
    assert r1["status"] == "warn" and any(c["flagged"] and not c["failed"] for c in r1["checks"])
    r2 = drift_report(cur, ref, None, r1)
    assert r2["status"] == "fail"
    ok = drift_report(mk(60), ref, None, None)
    assert ok["status"] == "ok"


def test_skewed_reference_rejected():
    with pytest.raises(ValueError):
        drift_report(mk(60), {**mk(60), "skewOk": False}, None, None)


def test_small_split_insufficient():
    ref = {**mk(60), "skewOk": True}
    assert drift_report(mk(19), ref, None, None)["status"] == "insufficient"


def test_family_skew_alarm_fails_immediately():
    ref = {**mk(60), "skewOk": True}
    cur = {**mk(60), "familyLoss": LOSS}
    r = drift_report(cur, ref, None, None)
    assert r["status"] == "fail"


def test_alarm_fails_even_when_insufficient():
    ref = {**mk(60), "skewOk": True}
    r = drift_report({**mk(5), "familyLoss": LOSS}, ref, None, None)
    assert r["status"] == "fail"


def test_matched_null_rarely_flags():
    m = lambda rows: distinct_n([r["text"] for r in rows], 2)
    flagged = 0
    for seed in range(10):
        a, b = corpus(300, seed=100 + seed), corpus(300, seed=200 + seed)
        if matched(m, a, b)["p"] < 0.05:
            flagged += 1
    assert flagged <= 2
