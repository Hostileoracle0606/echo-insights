"""Second-family QA of the LM-130 alias set with NeMo Data Designer.

    uv run python -m dataqa.qa_run <split_dir>/cases.jsonl [--judge-url URL] [--judge-model MODEL]

Seeds Data Designer with cases.jsonl, re-runs the code checks as a validator column
(short name and fact present, surnames and the other namesake's facts absent) and asks a
Qwen judge on Ollama (alibaba family, never a writer family) whether the line supports
the code's label. Writes qa.jsonl (per row: validators, judge {verdict, reason}, pass) and
disagreements.json (judge verdict 'disagree' or 'unclear', for the owner's review queue)
beside cases.jsonl. An unreachable judge, a missing model, or a judge that returns no
verdict at all raises JudgeUnavailable and writes nothing: a QA run never passes rows it
did not judge.
"""
import argparse
import json
import re
import sys
import tempfile
import unicodedata
import urllib.request
from pathlib import Path

from dataqa.tools import judge_model as default_judge_model

DEFAULT_URL = "http://127.0.0.1:11434/v1"
VERDICTS = ("agree", "disagree", "unclear")
JUDGE_FAMILY = "alibaba"


class JudgeUnavailable(RuntimeError):
    pass


def _norm(s: str) -> str:
    s = unicodedata.normalize("NFKD", str(s).lower())
    s = "".join(ch for ch in s if not unicodedata.combining(ch))
    return " " + re.sub(r"[^a-z0-9]+", " ", s).strip() + " "


def check_row(text: str, require: list, forbid: list) -> list[str]:
    """The build's code checks (eval/alias/cases.mjs validateMention), same normalisation."""
    if not str(text or "").strip():
        return ["empty"]
    t = _norm(text)
    errors = [f'must say "{r}"' for r in require if _norm(r) not in t]
    errors += [f'must not say "{f}"' for f in forbid if _norm(f) in t]
    return errors


def _label_text(c: dict) -> str:
    short = c["short"]
    if c["expect"] == "new":
        return f'"{short}" is a new person the speaker has just met, not any of the people listed.'
    if c["expect"] == "ambiguous":
        return f'"{short}" could be any of the listed people called {short}; the line gives nothing that says which.'
    cand = next((x for x in c["candidates"] if x["id"] == c["expect"]), None)
    name = cand["name"] if cand else c["expect"]
    profile = f" ({cand['profile']})" if cand and cand.get("profile") else ""
    return f'"{short}" means {name}{profile}.'


PROMPT = """Someone keeps a voice journal. These are people they have told it about before:
{{ candidates_text }}

In a new conversation they say:
"{{ text }}"

Proposed reading: {{ label_text }}

Judge only from what the line says and the list above. Is the proposed reading what the line supports?
(When the proposed reading is that the line can't tell which person it is, and the line indeed gives nothing that tells them apart, that reading is supported: answer agree.)"""

SCORE_OPTIONS = {
    "agree": "the line supports the proposed reading",
    "disagree": "the line points to a different reading (another listed person, a new person, or it says enough to tell which person it is when the reading says it can't)",
    "unclear": "you cannot decide whether the proposed reading is right or wrong",
}

RESPONSE_SCHEMA = {
    "type": "object",
    "properties": {"Label": {"type": "object", "properties": {
        "reasoning": {"type": "string"}, "score": {"type": "string", "enum": list(SCORE_OPTIONS)}},
        "required": ["reasoning", "score"]}},
    "required": ["Label"],
}

RUBRIC_SHA256 = __import__("hashlib").sha256(json.dumps([PROMPT, SCORE_OPTIONS, RESPONSE_SCHEMA], sort_keys=True).encode()).hexdigest()


def _probe(judge_url: str, model: str) -> None:
    try:
        with urllib.request.urlopen(judge_url.rstrip("/") + "/models", timeout=5) as r:
            ids = {m.get("id") for m in json.loads(r.read()).get("data", [])}
    except Exception as e:  # connection refused, timeout, bad JSON
        raise JudgeUnavailable(f"judge at {judge_url} is unreachable: {e}") from e
    if model not in ids:
        raise JudgeUnavailable(f"judge model {model} is not served at {judge_url} (has: {sorted(i for i in ids if i)})")


def _run_data_designer(rows: list[dict], judge_url: str, model: str) -> dict:
    import pandas as pd
    import data_designer.config as dd
    from data_designer.interface import DataDesigner

    df = pd.DataFrame([{
        "id": c["id"], "text": c.get("text", ""),
        "require_json": json.dumps(c.get("require") or []), "forbid_json": json.dumps(c.get("forbid") or []),
        "candidates_text": "\n".join(f"- {x['name']}: {x.get('profile') or 'nothing else known'}" for x in c["candidates"]),
        "label_text": _label_text(c),
    } for c in rows])

    def validate(d):
        errs = [check_row(t, json.loads(r), json.loads(f)) for t, r, f in zip(d["text"], d["require_json"], d["forbid_json"])]
        return pd.DataFrame({"is_valid": [not e for e in errs], "errors": errs})

    provider = dd.ModelProvider(name="judge", endpoint=judge_url, provider_type="openai", api_key="ollama")
    # A small Qwen flattens Data Designer's $defs schema ({"Label": "agree"}); constraining decoding to the
    # same shape inline (OpenAI response_format, which Ollama enforces with a grammar) keeps it parseable.
    params = dd.ChatCompletionInferenceParams(temperature=0.0, max_parallel_requests=4,
                                              extra_body={"response_format": {"type": "json_schema", "json_schema": {"name": "judge", "schema": RESPONSE_SCHEMA}}})
    mc = dd.ModelConfig(alias="judge", model=model, provider="judge", skip_health_check=True, inference_parameters=params)
    b = dd.DataDesignerConfigBuilder(model_configs=[mc])
    b.with_seed_dataset(dd.DataFrameSeedSource(df=df))
    b.add_column(dd.ValidationColumnConfig(
        name="validators", target_columns=["text", "require_json", "forbid_json"], validator_type="local_callable",
        validator_params=dd.LocalCallableValidatorParams(validation_function=validate)))
    b.add_column(dd.LLMJudgeColumnConfig(
        name="judge", model_alias="judge", prompt=PROMPT,
        scores=[dd.Score(name="Label", description="Whether the line supports the proposed reading", options=SCORE_OPTIONS)]))
    designer = DataDesigner(artifact_path=tempfile.mkdtemp(prefix="dataqa-alias-"), model_providers=[provider])
    # Rows the judge fails on come back without a verdict (counted as disagreements), instead of stopping the run;
    # a run where every row fails still raises JudgeUnavailable below.
    designer.set_run_config(dd.RunConfig(disable_early_shutdown=True))
    try:
        out = designer.preview(b, num_records=len(df)).dataset
    except Exception as e:
        raise JudgeUnavailable(f"Data Designer judge run failed: {e}") from e
    return {r["id"]: r for r in out.to_dict(orient="records")}


def _verdict(judge_cell) -> tuple[str | None, str]:
    label = (judge_cell or {}).get("Label") if isinstance(judge_cell, dict) else None
    score = (label or {}).get("score")
    score = getattr(score, "value", score)
    return (score if score in VERDICTS else None), str((label or {}).get("reasoning") or "")


def qa_run(cases_path: Path, judge_url: str = DEFAULT_URL, judge_model: str | None = None) -> Path:
    cases_path = Path(cases_path)
    model = judge_model or default_judge_model()
    rows = [json.loads(line) for line in cases_path.read_text().splitlines() if line.strip()]
    _probe(judge_url, model)
    results = _run_data_designer(rows, judge_url, model) if rows else {}

    out_rows, judged = [], 0
    for c in rows:
        r = results.get(c["id"]) or {}
        verdict, reason = _verdict(r.get("judge"))
        if verdict is None:
            # A row the judge returned nothing usable for is never passed; it goes to people.
            verdict, reason = "no-verdict", "the judge returned no valid verdict for this row"
        else:
            judged += 1
        v = r.get("validators") or {}
        errors = list(v.get("errors") or []) if v else check_row(c.get("text"), c.get("require") or [], c.get("forbid") or [])
        validators = {"is_valid": not errors, "errors": errors}
        out_rows.append({"id": c["id"], "kind": c["kind"], "expect": c["expect"], "validators": validators,
                         "judge": {"verdict": verdict, "reason": reason, "model": model, "family": JUDGE_FAMILY},
                         "pass": validators["is_valid"] and verdict == "agree"})
    if rows and judged == 0:
        raise JudgeUnavailable(f"judge {model} at {judge_url} returned no verdict for any of {len(rows)} rows")

    by_id = {c["id"]: c for c in rows}
    disagreements = [{"id": o["id"], "kind": o["kind"], "expect": o["expect"], "short": by_id[o["id"]]["short"],
                      "text": by_id[o["id"]].get("text", ""), "verdict": o["judge"]["verdict"], "reason": o["judge"]["reason"]}
                     for o in out_rows if o["judge"]["verdict"] != "agree"]
    qa_path = cases_path.parent / "qa.jsonl"
    qa_path.write_text("".join(json.dumps(o) + "\n" for o in out_rows))
    (cases_path.parent / "disagreements.json").write_text(json.dumps(
        {"judge": {"model": model, "family": JUDGE_FAMILY}, "rubricSha256": RUBRIC_SHA256, "count": len(disagreements), "rows": disagreements}, indent=2) + "\n")
    return qa_path


def summary(qa_path: Path) -> dict:
    rows = [json.loads(line) for line in Path(qa_path).read_text().splitlines() if line.strip()]
    by_kind: dict = {}
    for r in rows:
        k = by_kind.setdefault(r["kind"], {"rows": 0, "passed": 0, "agree": 0, "disagree": 0, "unclear": 0, "no-verdict": 0, "validatorFailed": 0})
        k["rows"] += 1
        k["passed"] += r["pass"]
        k[r["judge"]["verdict"]] += 1
        k["validatorFailed"] += not r["validators"]["is_valid"]
    tot = lambda key: sum(k[key] for k in by_kind.values())  # noqa: E731
    return {"rubricSha256": RUBRIC_SHA256, "rows": len(rows), "passed": tot("passed"), "validatorFailed": tot("validatorFailed"),
            "disagreements": tot("disagree") + tot("unclear") + tot("no-verdict"),
            "disagree": tot("disagree"), "unclear": tot("unclear"), "noVerdict": tot("no-verdict"), "byKind": by_kind}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("cases")
    ap.add_argument("--judge-url", default=DEFAULT_URL)
    ap.add_argument("--judge-model", default=None)
    a = ap.parse_args(argv)
    try:
        path = qa_run(Path(a.cases), a.judge_url, a.judge_model)
    except JudgeUnavailable as e:
        print(f"qa_run: {e}", file=sys.stderr)
        return 2
    print(json.dumps(summary(path)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
