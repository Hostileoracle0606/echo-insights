"""Style-only fidelity of synthetic turns against the owner's consented dogfood transcripts.

    uv run python -m dataqa.fidelity <split_dir>    # writes <split_dir>/fidelity.json

This is the OWNER'S command. The reference folder (default ~/.lumen/fidelity-reference,
override with LUMEN_FIDELITY_REFERENCE) holds transcript text the owner consented to
use, with a CONSENT.md note. Only style aggregates leave this module: turn length,
filler rate, restart rate and punctuation rate. No vocabulary, topic or embedding
statistics, and no reference text, ever.

Claude Code's deny rules (.claude/settings.json) stop agents reading and editing the
folder through Read, Grep, Glob and Edit. Bash cannot be path-scoped reliably, so an
agent shell could still `cat` it: do not run this command from an agent session.
"""
import json
import os
import re
import sys
from pathlib import Path

import numpy as np

DEFAULT_REFERENCE = Path.home() / ".lumen" / "fidelity-reference"
MIN_REFERENCE_TURNS = 30
BOOTSTRAP = 1000
FILLER = re.compile(r"\b(um+|uh+|erm|hmm+|you know|i mean|like)\b", re.I)
# A repeated word ("so so", "I, I") or a dash break ("I-- I", "I— I") is a restart.
RESTART = re.compile(r"\b(\w+)\b[\s,]*(?:--|—|-)?\s+\1\b|\w(?:--|—)\s", re.I)
PUNCT = re.compile(r"[.,;:!?]")


def _words(t: str) -> int:
    return len(t.split())


def turn_stats(turn: str) -> dict:
    n = max(_words(turn), 1)
    return {"length": _words(turn), "filler": 1.0 if FILLER.search(turn) else 0.0,
            "restart": 1.0 if RESTART.search(turn) else 0.0, "punct": len(PUNCT.findall(turn)) / n}


def _read_reference(ref: Path) -> list[str]:
    turns: list[str] = []
    for f in sorted(ref.rglob("*")):
        if not f.is_file() or f.name.upper() == "CONSENT.MD" or f.suffix not in (".txt", ".md", ".jsonl"):
            continue
        for line in f.read_text(errors="ignore").splitlines():
            line = line.strip()
            if f.suffix == ".jsonl":
                try:
                    line = str(json.loads(line).get("text", "")).strip()
                except (ValueError, AttributeError):
                    continue
            if _words(line) >= 2:
                turns.append(line)
    return turns


def _agg(stats: list[dict]) -> dict:
    lens = np.array([s["length"] for s in stats], dtype=float)
    return {"mean": float(lens.mean()), "p90": float(np.percentile(lens, 90)),
            "filler": float(np.mean([s["filler"] for s in stats])), "restart": float(np.mean([s["restart"] for s in stats])),
            "punct": float(np.mean([s["punct"] for s in stats]))}


def _interval(ref_stats: list[dict]) -> dict:
    rng = np.random.default_rng(0)
    n = len(ref_stats)
    boots = [_agg([ref_stats[i] for i in rng.integers(0, n, n)]) for _ in range(BOOTSTRAP)]
    return {k: [round(float(np.percentile([b[k] for b in boots], 2.5)), 4), round(float(np.percentile([b[k] for b in boots], 97.5)), 4)]
            for k in boots[0]}


def fidelity(synthetic_turns: list[str], reference_dir) -> dict:
    ref = Path(reference_dir) if reference_dir else None
    if ref is None or not ref.is_dir():
        return {"status": "skipped", "reason": "no reference directory"}
    if not (ref / "CONSENT.md").is_file():
        return {"status": "skipped", "reason": "reference has no CONSENT.md"}
    ref_turns = _read_reference(ref)
    if len(ref_turns) < MIN_REFERENCE_TURNS:
        return {"status": "skipped", "reason": f"reference has fewer than {MIN_REFERENCE_TURNS} turns"}
    synth = [t for t in synthetic_turns if _words(t) >= 1]
    if not synth:
        return {"status": "skipped", "reason": "no synthetic turns"}
    iv = _interval([turn_stats(t) for t in ref_turns])
    s = _agg([turn_stats(t) for t in synth])

    def cell(key: str) -> dict:
        return {"value": round(s[key], 4), "referenceInterval": iv[key]}

    def outside(key: str) -> bool:
        lo, hi = iv[key]
        return not (lo <= round(s[key], 4) <= hi)

    return {
        "status": "ok",
        "referenceTurns": len(ref_turns),
        "syntheticTurns": len(synth),
        "turnLength": {"mean": cell("mean"), "p90": cell("p90")},
        "fillerRate": cell("filler"),
        "restartRate": cell("restart"),
        "punctuationRate": cell("punct"),
        "gap": any(outside(k) for k in ("mean", "p90", "filler", "restart", "punct")),
    }


def synthetic_turns(split_dir: Path) -> list[str]:
    out: list[str] = []
    for line in (Path(split_dir) / "worlds.jsonl").read_text().splitlines():
        if line.strip():
            out.extend(t["text"] for t in json.loads(line).get("written", {}).get("turns", []))
    return out


def main(argv: list[str]) -> int:
    if len(argv) != 1 or argv[0] in ("-h", "--help"):
        print(__doc__ + "\nusage: python -m dataqa.fidelity <split_dir>", file=sys.stderr)
        return 2
    split_dir = Path(argv[0])
    ref = Path(os.environ.get("LUMEN_FIDELITY_REFERENCE", DEFAULT_REFERENCE)).expanduser()
    out = fidelity(synthetic_turns(split_dir), ref)
    (split_dir / "fidelity.json").write_text(json.dumps(out, indent=2) + "\n")
    print(f"fidelity: {out['status']}" + (f" ({out['reason']})" if out["status"] == "skipped" else f", gap={out['gap']}"))
    print(f"fidelity: wrote {split_dir / 'fidelity.json'} (style aggregates only)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
