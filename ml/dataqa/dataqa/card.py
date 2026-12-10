"""Data card for a built split: lineage, label-error gate, uncertainty floor.

    uv run python -m dataqa.card <split_dir>   # writes card.json, exit 1 on violations
"""
import hashlib
import json
import sys
from pathlib import Path

from dataqa.label_error import label_error

GATED_SPLITS = ("test", "val")
# Only a split known to be ungated escapes the gate: a missing or unknown split name is gated (fail closed).
UNGATED_SPLITS = ("train",)
REPO_ROOT = Path(__file__).resolve().parents[3]
ANCHOR_PATH = REPO_ROOT / "eval/anchor/anchor.jsonl"
CALIBRATION_PATH = REPO_ROOT / "eval/results/calibration.json"


def _sha256(path: Path) -> str | None:
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else None


def anchor_section(path: Path) -> dict | None:
    """Counts of the human anchor set (eval/anchor/anchor.jsonl); None when the file is missing."""
    path = Path(path)
    if not path.exists():
        return None
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    by_kind: dict = {}
    for r in rows:
        k = by_kind.setdefault(r.get("kind"), {"n": 0, "classes": {}, "secondLabelled": 0})
        k["n"] += 1
        cls = r.get("verdictClass")
        k["classes"][cls] = k["classes"].get(cls, 0) + 1
        if any(label.get("by") == "second" for label in r.get("labels") or []):
            k["secondLabelled"] += 1
    return {"path": "eval/anchor/anchor.jsonl", "sha256": _sha256(path), "rows": len(rows), "byKind": by_kind}


def calibration_section(path: Path) -> dict | None:
    """The latest calibration entry per (backend, model, kind) from eval/results/calibration.json; None when missing.
    A model never inherits another model's calibration, even under the same backend."""
    path = Path(path)
    if not path.exists():
        return None
    latest: dict = {}
    for e in json.loads(path.read_text()):
        key = (e.get("backend"), e.get("model"), e.get("kind"))
        if key not in latest or str(e.get("at")) > str(latest[key].get("at")):
            latest[key] = e
    entries = [latest[k] for k in sorted(latest, key=lambda k: tuple(str(x) for x in k))]
    return {"path": "eval/results/calibration.json", "entries": entries,
            "calibrated": [f"{e.get('backend')}/{e.get('model')}/{e['kind']}" for e in entries if e.get("calibrated") is True]}


def fidelity_section(path: Path) -> dict | None:
    """The style-only fidelity result the owner produced with dataqa.fidelity; None when not run."""
    path = Path(path)
    return json.loads(path.read_text()) if path.exists() else None


def build_card(split_dir: Path, anchor_path: Path = ANCHOR_PATH, calibration_path: Path = CALIBRATION_PATH) -> dict:
    split_dir = Path(split_dir)
    m = json.loads((split_dir / "manifest.json").read_text())
    # A benchmark split hashes worlds.jsonl; an alias split (eval/alias) hashes cases.jsonl.
    alias = (split_dir / "cases.jsonl").exists() and not (split_dir / "worlds.jsonl").exists()
    main = "cases.jsonl" if alias else "worlds.jsonl"
    upstream = m.get("upstream") or []
    floor = round(sum(u["upper95"] for u in upstream if isinstance(u.get("upper95"), (int, float))), 6)
    card = {
        "summary": {"split": m.get("split"), "smoke": m.get("smoke", False), "synthetic": m.get("synthetic", True),
                    "purpose": m.get("purpose", "eval"), "generatorCommit": m.get("generatorCommit")},
        "version": m.get("version"),
        "writers": m.get("writers"),
        "judges": m.get("judges"),
        "lineage": {"labelDepth": m.get("labelDepth"), "inputDepth": m.get("inputDepth"),
                    "inputFromProductionPipeline": m.get("inputFromProductionPipeline"),
                    "labelSources": m.get("labelSources"), "evaluatedOn": m.get("evaluatedOn"),
                    "promptSha256": m.get("promptSha256")},
        "counts": m.get("counts"),
        "filters": {"familyLoss": m.get("familyLoss"), "removedDuplicateQueries": len(m.get("removedDuplicateQueries") or []),
                    "droppedWorlds": len(m.get("droppedWorlds") or []), "leakage": m.get("leakage")},
        "labelError": label_error(m),
        "upstream": upstream,
        "uncertaintyFloor": floor,  # sum of upstream upper95 bounds; the label-error bound is reported separately
        "splitHashes": {main: _sha256(split_dir / main)},
        "fidelity": fidelity_section(split_dir / "fidelity.json"),
        "anchor": anchor_section(anchor_path),
        "calibration": calibration_section(calibration_path),
    }
    if alias:
        card["qa"] = m.get("qa")
    card["warnings"] = evaluate(card)[1]
    return card


def evaluate(card: dict) -> tuple[list[str], list[str]]:
    """Returns (violations, warnings)."""
    violations: list[str] = []
    warnings: list[str] = []
    s, lin = card["summary"], card["lineage"]
    if not card.get("writers"):
        violations.append("unknown lineage: writers missing")
    if "qa" in card and not card.get("judges"):
        violations.append("unknown lineage: judges missing")
    gated = s["split"] not in UNGATED_SPLITS
    le = card["labelError"]
    if le["status"] == "unreviewed":
        (violations if gated else warnings).append("unreviewed")
    elif le["status"] != "pass":
        msg = f"label error {le['status']}: {le['point']:.3f} of {le['reviewed']} reviewed (upper95 {le['upper95']:.3f})"
        (violations if gated else warnings).append(msg)
    gold_mix = "gold" in (lin.get("labelSources") or []) and lin.get("evaluatedOn") == "gold"
    if s["purpose"] == "training" and (lin.get("labelDepth") or 0) >= 1 and not gold_mix:
        violations.append("training labels must be depth 0")
    # A split whose only model hop is its writer (depth 1, no pipeline) is covered by its label-error estimate.
    deep = (lin.get("inputDepth") or 0) >= 2 or bool(lin.get("inputFromProductionPipeline"))
    if deep:
        if not card["upstream"]:
            violations.append("inputs from a model stage need upstream error rates")
        for u in card["upstream"]:
            for key in ("measuredErrorRate", "upper95"):
                if not isinstance(u.get(key), (int, float)):
                    violations.append(f"inputs from a model stage need upstream error rates: stage {u.get('stage', '?')} is missing {key}")
    fid = card.get("fidelity")
    if fid is not None and fid.get("status") != "ok":
        warnings.append(f"fidelity {fid.get('status')}: not a pass")
    elif fid is not None and fid.get("gap"):
        warnings.append("fidelity gap: synthetic turn style falls outside the reference interval")
    return violations, warnings


def check_card(card: dict) -> list[str]:
    return evaluate(card)[0]


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print("usage: python -m dataqa.card <split_dir>", file=sys.stderr)
        return 2
    split_dir = Path(argv[0])
    card = build_card(split_dir)
    (split_dir / "card.json").write_text(json.dumps(card, indent=2) + "\n")
    violations = check_card(card)
    for w in card["warnings"]:
        print(f"warning: {w}")
    for v in violations:
        print(f"violation: {v}")
    print(f"card: {split_dir / 'card.json'} ({len(violations)} violations)")
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
