"""Scores the mobile layout pass on layout_eval.json against the real model of a running server.

Runs mobile_layout.lay as the server does, with the model calls sent to a server's worker
protocol (`prefix` and `rewrite`, server/README.md "Protocol"), so a prompt can be measured before
it is deployed. Needs the Qwen tokenizer (transformers; the server image has it in HF_HOME) and an
`operator` client token:

    python layout_eval.py --url ws://127.0.0.1:12330/v1 --token-file /tmp/token --style note

Scores (texts are compared line by line, without the punctuation at a line's end and without
"and"/"or"/"en"/"of" opening a list's last item, which the layout may drop):
- exact: the layout is the expected one;
- items: a list case has exactly the expected items;
- false lists: a plain case got a list;
- plain kept: a plain case is as expected (unchanged, or only the expected paragraph break).
"""
from __future__ import annotations

import argparse
import json
import re
import statistics
import time
from pathlib import Path

from operator_server import mobile_layout

HERE = Path(__file__).resolve().parent
CASES = json.loads((HERE / "layout_eval.json").read_text())["cases"]


def normal(text: str) -> list[str]:
    lines, out = [line.rstrip() for line in text.strip().split("\n")], []
    for line in lines:
        if not line:
            if out and out[-1]:
                out.append("")
            continue
        line = re.sub(r"[.,;]+$", "", line)
        line = re.sub(r"^- (?:and|or|en|of) ", "- ", line, flags=re.I)
        out.append(line)
    return out


def items(text: str) -> list[str]:
    return [line for line in normal(text) if line.startswith("- ")]


class Remote:
    """The decider of a running server, over its worker protocol."""

    def __init__(self, url: str, token: str):
        from transformers import AutoTokenizer
        from websockets.sync.client import connect
        from operator_server.models import QWEN
        self.tokenizer = AutoTokenizer.from_pretrained(QWEN.repo, revision=QWEN.revision)
        self.socket = connect(url, additional_headers={"Authorization": f"Bearer {token}"}, max_size=None)
        json.loads(self.socket.recv())  # ready
        self.next = 0
        self.prefix_ids: dict[str, list[int]] = {}
        self.calls: list[tuple[float, float]] = []  # (server seconds, wall seconds) per rewrite

    def decider(self, key):
        return self

    def tokens(self) -> dict[str, int]:
        names = ["<|im_start|>", "<|im_end|>", "<think>", "</think>"] + [str(d) for d in range(10)]
        return {name: self.tokenizer.convert_tokens_to_ids(name) for name in names}

    def ask(self, request: dict) -> dict:
        self.next += 1
        request["id"] = str(self.next)
        self.socket.send(json.dumps(request))
        while True:
            answer = json.loads(self.socket.recv())
            if answer.get("id") == request["id"]:
                return answer

    def add_prefix(self, ids: list[int]) -> str:
        answer = self.ask({"type": "prefix", "ids": ids, "tokens": self.tokens()})
        if answer.get("type") != "result":
            raise RuntimeError(answer)
        self.prefix_ids[answer["prefix"]] = ids
        return answer["prefix"]

    def rewrite(self, digest, ids, limit, stop, drafts=None, width=None) -> list[int]:
        started = time.monotonic()
        for _ in range(2):
            answer = self.ask({"type": "rewrite", "prefix": digest, "input": ids, "limit": limit, "stop": stop, "drafts": drafts})
            if answer.get("code") == "unknown-prefix":
                self.add_prefix(self.prefix_ids[digest])
                continue
            break
        if answer.get("type") != "result":
            raise RuntimeError(answer)
        self.calls.append((answer["seconds"], time.monotonic() - started))
        return answer["tokens"]


def run(remote: Remote, style: str) -> dict:
    results = []
    for case in CASES:
        before = len(remote.calls)
        started = time.monotonic()
        out = mobile_layout.lay(remote, case["text"], case["language"], style=style)
        seconds = time.monotonic() - started
        got, want = normal(out), normal(case["expected"])
        result = {"id": case["id"], "kind": case["kind"], "exact": got == want, "calls": len(remote.calls) - before,
                  "seconds": round(seconds, 3), "output": out}
        if case["kind"] == "list":
            result["items"] = items(out) == items(case["expected"])
        else:
            result["false_list"] = bool(items(out))
        results.append(result)
    lists = [r for r in results if r["kind"] == "list"]
    plain = [r for r in results if r["kind"] == "plain"]
    server = [c[0] for c in remote.calls]
    return {
        "style": style,
        "exact": f'{sum(r["exact"] for r in results)}/{len(results)}',
        "list_exact": f'{sum(r["exact"] for r in lists)}/{len(lists)}',
        "list_items": f'{sum(r["items"] for r in lists)}/{len(lists)}',
        "plain_kept": f'{sum(r["exact"] for r in plain)}/{len(plain)}',
        "false_lists": f'{sum(r["false_list"] for r in plain)}/{len(plain)}',
        "calls": len(server),
        "call_ms_median": round(statistics.median(server) * 1000) if server else None,
        "call_ms_p95": round(sorted(server)[int(0.95 * (len(server) - 1))] * 1000) if server else None,
        "text_ms_median": round(statistics.median(r["seconds"] for r in results) * 1000),
        "results": results,
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="ws://127.0.0.1:12330/v1")
    parser.add_argument("--token-file", required=True)
    parser.add_argument("--style", action="append", choices=mobile_layout.STYLES)
    parser.add_argument("--json")
    args = parser.parse_args()
    remote = Remote(args.url, Path(args.token_file).read_text().strip())
    reports = []
    for style in args.style or ["message", "note"]:
        remote.calls.clear()
        report = run(remote, style)
        reports.append(report)
        print(json.dumps({k: v for k, v in report.items() if k != "results"}))
        for r in report["results"]:
            if not r["exact"]:
                print(f'  {r["id"]} ({r["kind"]}): {r["output"]!r}')
    if args.json:
        Path(args.json).write_text(json.dumps(reports, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
