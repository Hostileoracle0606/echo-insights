from dataqa.label_error import label_error


def manifest(ok, wrong):
    return {"review": {"perFamily": {"a": {"ok": ok, "wrong": wrong, "unreviewed": 0, "of": ok + wrong}}}}


def test_no_review_is_unreviewed():
    assert label_error({}) == {"status": "unreviewed"}
    assert label_error({"review": {"perFamily": {"a": {"ok": 0, "wrong": 0, "unreviewed": 5, "of": 5}}}}) == {"status": "unreviewed"}


def test_wilson_bounds():
    r = label_error(manifest(100, 0))
    assert 0.036 <= r["upper95"] <= 0.038 and r["status"] == "pass" and r["reviewed"] == 100
    assert label_error(manifest(70, 0))["status"] == "continue"
    assert label_error(manifest(99, 1))["status"] == "continue"
    assert label_error(manifest(198, 2))["status"] == "pass"
    r = label_error(manifest(46, 4))
    assert r["status"] == "fail" and abs(r["point"] - 0.08) < 1e-9


def test_pools_across_families_and_fails_at_200_without_passing():
    m = {"review": {"perFamily": {"a": {"ok": 95, "wrong": 5, "unreviewed": 0, "of": 100},
                                   "b": {"ok": 100, "wrong": 0, "unreviewed": 2, "of": 102}}}}
    r = label_error(m)
    assert r["reviewed"] == 200 and r["status"] == "fail"  # 5/200, upper ~0.057, out of budget
    m = {"review": {"perFamily": {"a": {"ok": 189, "wrong": 11, "unreviewed": 0, "of": 200}}}}
    assert label_error(m)["status"] == "fail"
    # 200 reviewed, point 0.04 (8 wrong), upper above 0.05: out of budget -> fail
    assert label_error(manifest(192, 8))["status"] == "fail"
