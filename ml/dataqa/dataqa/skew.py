"""Filter skew, train/test mix tests and size-matched drift with multiplicity control."""
import random

import numpy as np
from scipy.stats import chi2_contingency

from dataqa.diversity import distinct_n

ALPHA = 0.05
MIN_ROWS = 20
MIX_FIELDS = ("family", "template", "hops", "entityType", "action", "aliasKind")


def family_skew(family_loss: dict) -> list[dict]:
    """Loss rate per family vs overall; alarm when a family loses over twice the overall rate."""
    gen = sum(v["generated"] for v in family_loss.values())
    kept = sum(v["kept"] for v in family_loss.values())
    overall = (gen - kept) / gen if gen else 0.0
    out = []
    for fam, v in family_loss.items():
        rate = (v["generated"] - v["kept"]) / v["generated"] if v["generated"] else 0.0
        out.append({"family": fam, "lossRate": rate, "overall": overall, "alarm": rate > 2 * overall})
    return out


def mix_test(counts_a: dict, counts_b: dict, min_expected: int = 5) -> dict:
    """Chi-square on the 2xk contingency table; categories with any expected cell < min_expected are skipped."""
    cats = sorted(set(counts_a) | set(counts_b), key=str)
    na, nb = sum(counts_a.values()), sum(counts_b.values())
    total = na + nb
    keep, skipped = [], []
    for c in cats:
        col = counts_a.get(c, 0) + counts_b.get(c, 0)
        if col * min(na, nb) / total < min_expected:
            skipped.append(c)
        else:
            keep.append(c)
    if len(keep) < 2:
        return {"p": 1.0, "skipped": skipped}
    table = [[counts_a.get(c, 0) for c in keep], [counts_b.get(c, 0) for c in keep]]
    p = float(chi2_contingency(table, correction=False)[1])
    return {"p": p, "skipped": skipped}


def matched(metric, a_rows, b_rows, repeats: int = 200, seed: int = 1) -> dict:
    """Metric on both sides subsampled (without replacement) to max(10, min(len)//2), repeated. p is the two-sided probability of
    superiority over all repeat pairs (ties half), R20: min(1, 2*min(P(a>b), P(a<b)))."""
    n = max(10, min(len(a_rows), len(b_rows)) // 2)  # R22: both sides vary; size-matched
    n = min(n, len(a_rows), len(b_rows))
    rnd = random.Random(seed)
    a = [float(metric(rnd.sample(list(a_rows), n))) for _ in range(repeats)]
    b = [float(metric(rnd.sample(list(b_rows), n))) for _ in range(repeats)]
    av, bv = np.array(a)[:, None], np.array(b)[None, :]
    gt = (av > bv).mean() + 0.5 * (av == bv).mean()
    lt = (av < bv).mean() + 0.5 * (av == bv).mean()
    return {"a": a, "b": b, "p": float(min(1.0, 2 * min(gt, lt)))}


def _coverage(rows) -> float:
    """Mean nearest-neighbour cosine of each row to the others (embedding spread; lower = more diverse)."""
    m = np.stack([r["emb"] for r in rows])
    s = m @ m.T
    np.fill_diagonal(s, -1)
    return float(s.max(axis=1).mean())


def _metrics(rows) -> dict:
    out = {"distinct2": lambda rs: distinct_n([r["text"] for r in rs], 2),
           "meanLength": lambda rs: float(np.mean([len(r["text"].split()) for r in rs]))}
    if rows and all("emb" in r for r in rows):
        out["embeddingSpread"] = _coverage
    return out


def _counts(rows, field) -> dict:
    c: dict = {}
    for r in rows:
        if r.get(field) is not None:
            c[str(r[field])] = c.get(str(r[field]), 0) + 1
    return c


def _statistical(cur_rows, ref_rows, prefix="") -> list[dict]:
    checks = []
    for name, fn in _metrics(cur_rows + ref_rows).items():
        checks.append({"name": f"{prefix}matched:{name}", "p": matched(fn, cur_rows, ref_rows)["p"]})
    for f in MIX_FIELDS:
        ca, cb = _counts(cur_rows, f), _counts(ref_rows, f)
        if ca and cb:
            checks.append({"name": f"{prefix}mix:{f}", "p": mix_test(ca, cb)["p"]})
    return checks


def _holm(ps: list[float]) -> list[float]:
    m = len(ps)
    order = sorted(range(m), key=lambda i: ps[i])
    adj, run = [0.0] * m, 0.0
    for rank, i in enumerate(order):
        run = max(run, min(1.0, (m - rank) * ps[i]))
        adj[i] = run
    return adj


def drift_report(current: dict, reference: dict, previous: dict | None, previous_report: dict | None,
                 extra_checks: list | None = None) -> dict:
    """Drift of current vs the reference (and vs the previous build when given).

    Family-skew alarms fail at once (R21). Statistical checks are Holm-corrected at alpha 0.05 together;
    a flagged check only fails when it was also flagged in previous_report."""
    if not reference.get("skewOk"):
        raise ValueError("reference must have skewOk: true")
    cur = current["rows"]
    skew_checks = [{"name": f"family_skew:{s['family']}", "p": 0.0, "flagged": True, "failed": True}
                   for s in family_skew(current.get("familyLoss") or {}) if s["alarm"]]
    if len(cur) < MIN_ROWS or len(reference["rows"]) < MIN_ROWS:
        return {"checks": skew_checks, "status": "fail" if skew_checks else "insufficient"}
    prev_flagged = {c["name"] for c in (previous_report or {}).get("checks", []) if c.get("flagged")}
    checks = _statistical(cur, reference["rows"]) + [dict(c) for c in (extra_checks or [])]
    if previous and len(previous["rows"]) >= MIN_ROWS:
        checks += _statistical(cur, previous["rows"], prefix="prev:")
    for c, adj in zip(checks, _holm([c["p"] for c in checks])):
        c["flagged"] = adj < ALPHA
        c["failed"] = c["flagged"] and c["name"] in prev_flagged
    checks += skew_checks
    status = "fail" if any(c["failed"] for c in checks) else "warn" if any(c["flagged"] for c in checks) else "ok"
    return {"checks": checks, "status": status}
