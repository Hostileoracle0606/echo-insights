import json
import socket
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from dataqa.qa_run import JudgeUnavailable, qa_run


def case(i, kind, text, expect, require, forbid=()):
    cands = [{"id": "felix-navarro", "name": "Felix Navarro", "profile": "works as a carpenter", "facts": []},
             {"id": "felix-ortiz", "name": "Felix Ortiz", "profile": "works as a nurse", "facts": []}]
    return {"id": f"w-a{i}", "worldId": "w", "kind": kind, "short": "Felix", "candidates": cands, "expect": expect,
            "fact": None, "require": list(require), "forbid": list(forbid), "text": text}


CASES = [
    case(1, "pick", "Felix the carpenter called.", "felix-navarro", ["Felix", "carpenter"], ["Ortiz", "nurse"]),
    case(2, "ambiguous", "Felix lent me an umbrella. MARK-DISAGREE", "ambiguous", ["Felix"], ["carpenter", "nurse"]),
    case(3, "new", "I just met a Felix, a nurse. MARK-UNCLEAR", "new", ["Felix", "nurse"]),
    case(4, "pick", "Felix Ortiz, the nurse, called.", "felix-ortiz", ["Felix", "nurse"], ["Navarro", "Ortiz", "carpenter"]),
]


def stub_handler(mode):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _send(self, code, obj):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self._send(200, {"object": "list", "data": [{"id": "stub-qwen", "object": "model"}]})

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if mode == "error":
                return self._send(500, {"error": "boom"})
            text = json.dumps(req["messages"])
            verdict = "disagree" if "MARK-DISAGREE" in text else "unclear" if "MARK-UNCLEAR" in text else "agree"
            content = "```json\n" + json.dumps({"Label": {"reasoning": f"stub says {verdict}", "score": verdict}}) + "\n```"
            self._send(200, {"id": "x", "object": "chat.completion", "created": 0, "model": req.get("model"),
                             "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
                             "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})
    return H


@pytest.fixture
def stub():
    servers = []

    def start(mode="ok"):
        srv = ThreadingHTTPServer(("127.0.0.1", 0), stub_handler(mode))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        servers.append(srv)
        return f"http://127.0.0.1:{srv.server_port}/v1"

    yield start
    for s in servers:
        s.shutdown()


def write_cases(tmp_path):
    p = tmp_path / "cases.jsonl"
    p.write_text("".join(json.dumps(c) + "\n" for c in CASES))
    return p


def test_rows_get_validators_judge_and_pass(tmp_path, stub):
    out = qa_run(write_cases(tmp_path), stub(), "stub-qwen")
    assert out == tmp_path / "qa.jsonl"
    rows = {r["id"]: r for r in map(json.loads, out.read_text().splitlines())}
    assert set(rows) == {c["id"] for c in CASES}
    for r in rows.values():
        assert isinstance(r["validators"]["is_valid"], bool) and isinstance(r["validators"]["errors"], list)
        assert set(r["judge"]) >= {"verdict", "reason"}
        assert r["judge"]["model"] == "stub-qwen" and r["judge"]["family"] == "alibaba"
    assert rows["w-a1"]["pass"] is True and rows["w-a1"]["judge"]["verdict"] == "agree"
    assert rows["w-a2"]["judge"]["verdict"] == "disagree" and rows["w-a2"]["pass"] is False
    assert rows["w-a3"]["judge"]["verdict"] == "unclear" and rows["w-a3"]["pass"] is False
    # the code checks are re-run: a surname that must not be written fails the validator
    assert rows["w-a4"]["validators"]["is_valid"] is False and rows["w-a4"]["pass"] is False
    assert any("Ortiz" in e for e in rows["w-a4"]["validators"]["errors"])


def test_disagreements_and_unclear_go_beside_qa(tmp_path, stub):
    qa_run(write_cases(tmp_path), stub(), "stub-qwen")
    d = json.loads((tmp_path / "disagreements.json").read_text())
    assert sorted(r["id"] for r in d["rows"]) == ["w-a2", "w-a3"]
    assert d["judge"] == {"model": "stub-qwen", "family": "alibaba"}
    assert {r["verdict"] for r in d["rows"]} == {"disagree", "unclear"}


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def test_unreachable_judge_raises_and_writes_nothing(tmp_path):
    with pytest.raises(JudgeUnavailable):
        qa_run(write_cases(tmp_path), f"http://127.0.0.1:{free_port()}/v1", "stub-qwen")
    assert not (tmp_path / "qa.jsonl").exists() and not (tmp_path / "disagreements.json").exists()


def test_missing_model_raises(tmp_path, stub):
    with pytest.raises(JudgeUnavailable):
        qa_run(write_cases(tmp_path), stub(), "qwen-not-installed")
    assert not (tmp_path / "qa.jsonl").exists()


def test_judge_errors_on_every_row_raise_instead_of_passing(tmp_path, stub):
    with pytest.raises(JudgeUnavailable):
        qa_run(write_cases(tmp_path), stub("error"), "stub-qwen")
    assert not (tmp_path / "qa.jsonl").exists()
