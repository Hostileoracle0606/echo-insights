"""LongMemEval slice through Graphiti and Mem0, for comparison with Lumen's native memory.

Same 30 questions as eval/longmemeval (knowledge-update + abstention, shortest histories), same model
(gemini-2.5-flash for extraction, gemini-embedding-001 for vectors). Each system ingests the user's own
lines one session at a time, with the session's date, then answers the question's search; the retrieved
text is saved per question. The answer and the scoring happen in eval/longmemeval/answer-contexts.ts with
the exact answer step and code scorer Lumen's run used, so only the memory design differs.

    uv run python compare.py --data <longmemeval_oracle.json> --out contexts.json [--systems graphiti,mem0]
"""
import argparse
import asyncio
import json
import os
import shutil
import tempfile
from datetime import datetime, timezone


def user_turns(x):
    return sum(1 for s in x["haystack_sessions"] for t in s if t["role"] == "user")


def select_slice(data, update=20, abstain=10):
    key = lambda x: (user_turns(x), x["question_id"])
    is_abs = lambda x: x["question_id"].endswith("_abs")
    ku = sorted([x for x in data if x["question_type"] == "knowledge-update" and not is_abs(x)], key=key)[:update]
    ab = sorted([x for x in data if is_abs(x)], key=key)[:abstain]
    return ku + ab


def parse_date(s):
    return datetime.strptime(s[:10], "%Y/%m/%d").replace(tzinfo=timezone.utc)


def sessions(x):
    for i, s in enumerate(x["haystack_sessions"]):
        lines = [t["content"] for t in s if t["role"] == "user"]
        if lines:
            yield i, x["haystack_dates"][i], lines


async def run_graphiti(items, key):
    from graphiti_core import Graphiti
    from graphiti_core.cross_encoder.gemini_reranker_client import GeminiRerankerClient
    from graphiti_core.embedder.gemini import GeminiEmbedder, GeminiEmbedderConfig
    from graphiti_core.llm_client.config import LLMConfig
    from graphiti_core.llm_client.gemini_client import GeminiClient
    from graphiti_core.nodes import EpisodeType

    g = Graphiti(
        "bolt://127.0.0.1:17687", "neo4j", "lumen-compare-pw",
        llm_client=GeminiClient(config=LLMConfig(api_key=key, model="gemini-2.5-flash", small_model="gemini-2.5-flash")),
        embedder=GeminiEmbedder(config=GeminiEmbedderConfig(api_key=key, embedding_model="gemini-embedding-001")),
        cross_encoder=GeminiRerankerClient(config=LLMConfig(api_key=key, model="gemini-2.5-flash")),
    )
    await g.build_indices_and_constraints()
    out = {}
    try:
        for x in items:
            gid = f"lme_{x['question_id']}"
            for i, date, lines in sessions(x):
                # One episode per session: the user's lines of that conversation, at its date.
                await g.add_episode(name=f"{gid}_s{i + 1}", episode_body="\n".join(f"user: {l}" for l in lines),
                                    source=EpisodeType.message, source_description="journal conversation",
                                    reference_time=parse_date(date), group_id=gid)
            edges = await g.search(x["question"], group_ids=[gid], num_results=8)
            lines = []
            for e in edges:
                when = f" (true from {e.valid_at.date() if e.valid_at else '?'}" + (f" until {e.invalid_at.date()})" if e.invalid_at else ")")
                lines.append(f"- {e.fact}{when}")
            out[x["question_id"]] = "## Memory\n" + "\n".join(lines)
            print(f"graphiti {x['question_id']}: {len(edges)} facts", flush=True)
    finally:
        await g.close()
    return out


def run_mem0(items, key):
    from mem0 import Memory

    path = tempfile.mkdtemp(prefix="mem0-lme-")
    m = Memory.from_config({
        "llm": {"provider": "gemini", "config": {"model": "gemini-2.5-flash", "api_key": key, "temperature": 0}},
        "embedder": {"provider": "gemini", "config": {"model": "models/gemini-embedding-001", "api_key": key, "embedding_dims": 768}},
        "vector_store": {"provider": "qdrant", "config": {"path": path, "collection_name": "lme", "embedding_model_dims": 768, "on_disk": True}},
    })
    out = {}
    try:
        for x in items:
            uid = f"lme_{x['question_id']}"
            for i, date, lines in sessions(x):
                m.add([{"role": "user", "content": l} for l in lines], user_id=uid, metadata={"session": i + 1, "date": date})
            res = m.search(x["question"], filters={"user_id": uid}, limit=8)
            hits = res.get("results", res) if isinstance(res, dict) else res
            out[x["question_id"]] = "## Memory\n" + "\n".join(
                f"- {h.get('memory')} (session date {(h.get('metadata') or {}).get('date', '?')[:10]})" for h in hits)
            print(f"mem0 {x['question_id']}: {len(hits)} memories", flush=True)
    finally:
        shutil.rmtree(path, ignore_errors=True)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--systems", default="graphiti,mem0")
    ap.add_argument("--update", type=int, default=20)
    ap.add_argument("--abstain", type=int, default=10)
    a = ap.parse_args()
    key = os.environ["GEMINI_API_KEY"]
    items = select_slice(json.load(open(a.data)), a.update, a.abstain)
    result = json.load(open(a.out)) if os.path.exists(a.out) else {}
    for s in a.systems.split(","):
        result[s] = asyncio.run(run_graphiti(items, key)) if s == "graphiti" else run_mem0(items, key)
        json.dump(result, open(a.out, "w"), indent=2)
    print("wrote", a.out)


if __name__ == "__main__":
    main()
