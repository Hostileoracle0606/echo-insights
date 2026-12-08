"""Sequential label-error gate over the owner's review tally (pooled Wilson upper bound)."""
import math

Z = 1.96
TARGET = 0.05
BUDGET = 200


def wilson_upper(errors: int, n: int, z: float = Z) -> float:
    p = errors / n
    z2 = z * z
    centre = p + z2 / (2 * n)
    half = z * math.sqrt(p * (1 - p) / n + z2 / (4 * n * n))
    return (centre + half) / (1 + z2 / n)


def label_error(manifest: dict) -> dict:
    """pass: upper95 < 5%; fail: point > 5% or 200 reviewed without passing; else continue."""
    families = (manifest.get("review") or {}).get("perFamily") or {}
    reviewed = sum(f.get("ok", 0) + f.get("wrong", 0) for f in families.values())
    if reviewed == 0:
        return {"status": "unreviewed"}
    errors = sum(f.get("wrong", 0) for f in families.values())
    point = errors / reviewed
    upper = wilson_upper(errors, reviewed)
    if upper < TARGET:
        status = "pass"
    elif point > TARGET or reviewed >= BUDGET:
        status = "fail"
    else:
        status = "continue"
    return {"status": status, "point": point, "upper95": upper, "reviewed": reviewed}
