"""Diversity and drift report for a built split.

    uv run python -m dataqa.diversity <split_dir> --reference <version_dir> [--previous <version_dir>]

Writes <split_dir>/diversity.json. Backend is always the built-in bigram distinct-n
(SynthTextEval is a NO-GO, ruling R6, and its import downloads NLTK data).
"""
import argparse
import json
import os
import sys
from pathlib import Path

import numpy as np

GTE_SMALL = "Supabase/gte-small"
GTE_SMALL_REV = "93b36ff09519291b77d6000d2e86bd8565378086"


def distinct_n(texts: list[str], n: int = 2) -> float:
    """Distinct n-grams over total n-grams across the texts (0.0 when there are none)."""
    total, seen = 0, set()
    for t in texts:
        toks = t.lower().split()
        for i in range(len(toks) - n + 1):
            seen.add(tuple(toks[i:i + n]))
            total += 1
    return len(seen) / total if total else 0.0


def gte_embedder():
    """Pinned gte-small from the local HF cache: mean pooling, L2 norm. Never downloads."""
    os.environ["HF_HUB_OFFLINE"] = "1"
    import torch
    from transformers import AutoModel, AutoTokenizer

    tok = AutoTokenizer.from_pretrained(GTE_SMALL, revision=GTE_SMALL_REV)
    model = AutoModel.from_pretrained(GTE_SMALL, revision=GTE_SMALL_REV).eval()

    def embed(texts: list[str]) -> np.ndarray:
        out = []
        for i in range(0, len(texts), 32):
            b = tok(texts[i:i + 32], padding=True, truncation=True, max_length=512, return_tensors="pt")
            with torch.no_grad():
                h = model(**b).last_hidden_state
            m = b["attention_mask"].unsqueeze(-1).to(h.dtype)
            v = (h * m).sum(1) / m.sum(1).clamp(min=1)
            out.append(torch.nn.functional.normalize(v, dim=1).numpy())
        return np.concatenate(out) if out else np.zeros((0, 384))

    return embed


def embed_rows(rows: list[dict], embed) -> list[dict]:
    """Copies of rows with an L2-normalised 'emb' vector from the injectable embedder."""
    vecs = np.asarray(embed([r["text"] for r in rows]), dtype=float)
    norms = np.linalg.norm(vecs, axis=1, keepdims=True)
    vecs = vecs / np.where(norms == 0, 1, norms)
    return [{**r, "emb": v} for r, v in zip(rows, vecs)]


def build_rows(split_dir: Path) -> list[dict]:
    """Turn and query rows from worlds.jsonl with family/template/hops/entityType/action where present.
    An alias split (cases.jsonl, no worlds.jsonl) gives one 'alias' row per case with its aliasKind."""
    rows = []
    cases = Path(split_dir) / "cases.jsonl"
    if cases.exists() and not (Path(split_dir) / "worlds.jsonl").exists():
        for line in cases.read_text().splitlines():
            if line.strip():
                c = json.loads(line)
                rows.append({"kind": "alias", "text": c.get("text", ""), "aliasKind": c.get("kind")})
        return rows
    for line in (Path(split_dir) / "worlds.jsonl").read_text().splitlines():
        if not line.strip():
            continue
        d = json.loads(line)
        world, written = d.get("world") or {}, d.get("written") or {}
        types = {e["id"]: e.get("type") for e in (world.get("finalGraph") or {}).get("entities", [])}
        sessions = world.get("sessions") or []
        for t in written.get("turns") or []:
            s = t.get("session")
            acts = sessions[s - 1].get("actions") if isinstance(s, int) and 0 < s <= len(sessions) else None
            rows.append({"kind": "turn", "text": t.get("text", ""), "action": (acts[0].get("kind") if acts else None)})
        qtext = {q["id"]: q.get("text", "") for q in written.get("queries") or []}
        for q in world.get("queries") or []:
            gold = q.get("gold") or []
            rows.append({"kind": "query", "text": qtext.get(q["id"], ""), "family": q.get("family"),
                         "template": q.get("template"), "hops": q.get("hops"),
                         "entityType": types.get(gold[0].get("entityId")) if gold else None,
                         "aliasKind": q.get("aliasKind")})
    return rows


def _load_side(d, embed):
    rows = build_rows(d)
    if embed is not None and rows:
        rows = embed_rows(rows, embed)
    return rows


def _family_counts(rows) -> dict:
    c: dict = {}
    for r in rows:
        key = r.get("family") if r.get("kind") == "query" else r.get("aliasKind") if r.get("kind") == "alias" else None
        if key:
            c[key] = c.get(key, 0) + 1
    return c


def _skew_ok(manifest_dir: Path) -> bool:
    """skewOk from the version's own manifest familyLoss; false when the skew check can't run."""
    from dataqa.skew import family_skew

    mp = Path(manifest_dir) / "manifest.json"
    loss = (json.loads(mp.read_text()).get("familyLoss") if mp.exists() else None) or {}
    return bool(loss) and not any(s["alarm"] for s in family_skew(loss))


def run(split_dir, reference_dir, previous_dir=None, embed=None) -> dict:
    from dataqa.skew import drift_report, family_skew, mix_test

    split_dir, reference_dir = Path(split_dir), Path(reference_dir)
    manifest = json.loads((split_dir / "manifest.json").read_text()) if (split_dir / "manifest.json").exists() else {}
    loss = manifest.get("familyLoss") or {}
    cur = {"rows": _load_side(split_dir, embed), "familyLoss": loss}
    ref = {"rows": _load_side(reference_dir, embed), "skewOk": _skew_ok(reference_dir)}
    prev = prev_report = None
    if previous_dir:
        previous_dir = Path(previous_dir)
        prev = {"rows": _load_side(previous_dir, embed)}
        pj = previous_dir / "diversity.json"
        prev_report = json.loads(pj.read_text()) if pj.exists() else None
    extra, sibling = [], None
    sib_name = "train" if split_dir.name == "test" else "test"
    sib_dir = split_dir.parent / sib_name
    if sib_dir.is_dir() and ((sib_dir / "worlds.jsonl").exists() or (sib_dir / "cases.jsonl").exists()) and sib_dir.resolve() != split_dir.resolve():
        mine, theirs = _family_counts(cur["rows"]), _family_counts(build_rows(sib_dir))
        if mine and theirs:
            mt = mix_test(mine, theirs)
            sibling = {"split": sib_name, "p": mt["p"], "skipped": mt["skipped"]}
            extra.append({"name": f"mix:family-vs-{sib_name}", "p": mt["p"]})
    skew = family_skew(loss) if loss else []
    report = drift_report(cur, ref, prev, prev_report, extra_checks=extra)
    out = {"backend": "builtin", "n": len(cur["rows"]), "familySkew": skew, "siblingMix": sibling,
           "skewOk": bool(loss) and not any(s["alarm"] for s in skew), **report}
    (split_dir / "diversity.json").write_text(json.dumps(out, indent=2))
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("split_dir")
    ap.add_argument("--reference", required=True)
    ap.add_argument("--previous")
    ap.add_argument("--no-embed", action="store_true")
    a = ap.parse_args(argv)
    out = run(a.split_dir, a.reference, a.previous, None if a.no_embed else gte_embedder())
    print(json.dumps({"status": out["status"], "backend": out["backend"]}))
    return 1 if out["status"] == "fail" else 0


if __name__ == "__main__":
    sys.exit(main())
