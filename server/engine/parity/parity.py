"""The server's cleanup on the parity corpus, with Qwen's replies replayed as CleanupParity.swift does.

    python parity/parity.py < parity/corpus.jsonl     # one JSON line per case: {id, text, calls}

run.sh compares this with the Mac's Swift pipeline; test_cleanup_parity.py with the Swift output
recorded in corpus.expected.jsonl (no Swift needed).
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from operator_server import cleanup_terms, mobile_cleanup  # noqa: E402
from operator_server.cleanup_text import THRESHOLD, decision_user, rewrite_part  # noqa: E402

MISSING = object()


class Replay:
    """`complete` and `decide` from recorded replies; the prompts' user text is kept per call."""

    def __init__(self, rewrites: dict | None = None, decisions: dict | None = None):
        self.rewrites = rewrites or {}
        self.decisions = decisions or {}
        self.calls: list[dict] = []

    def complete(self, text: str, reference: str, before: str, offered: list[dict]) -> str | None:
        self.calls.append({"kind": "rewrite", "reference": reference, "user": rewrite_part(text, before, offered)})
        reply = self.rewrites.get(text, MISSING)
        return text if reply is MISSING else reply

    def decide(self, text: str, props: list, before: str) -> list[int] | None:
        items = [(p.heard + p.suffix, p.note, [(o, "") for o in p.options]) for p in props]
        notes: list[str] = []
        for p in props:
            for m in p.meanings:
                if m not in notes:
                    notes.append(m)
        self.calls.append({"kind": "decide", "user": decision_user(text, items, None, notes, before)})
        recorded = self.decisions.get(text) or []
        probabilities = [recorded[i] if i < len(recorded) else [1.0] + [0.0] * len(p.options) for i, p in enumerate(props)]
        choices = [cleanup_terms.choose(p, THRESHOLD) for p in probabilities]
        return cleanup_terms.server_choices(props, choices, probabilities)


def process(case: dict) -> dict:
    model = Replay(case.get("rewrites"), case.get("decisions"))
    settings = mobile_cleanup.Settings(case.get("dictionary") or [], case.get("dictionaryDetails"), bool(case.get("profanityFilter")),
                                       spoken_punctuation=case.get("spokenPunctuation", True) is not False)
    language = case.get("language") or "en"
    text = mobile_cleanup.run(model, settings, case.get("text") or "", language, case.get("before") or "")
    text = mobile_cleanup.finish(text, case.get("abbreviateUnits", True), language, settings)
    return {"id": case.get("id"), "text": text, "calls": model.calls}


def main() -> None:
    for line in sys.stdin:
        if line.strip():
            print(json.dumps(process(json.loads(line)), ensure_ascii=False, sort_keys=True))


if __name__ == "__main__":
    main()
