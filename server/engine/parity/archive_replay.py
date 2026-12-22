"""Replays the Mac's review archive through the server's cleanup (read-only, local only).

    uv run --no-project --with numpy --with tokenizers python parity/archive_replay.py [archive.sqlite] [--examples N]

Default archive: ~/Library/Application Support/com.nckrtl.operator/state/transcription-archive/archive.sqlite.
It is opened read-only and nothing is written. Output is counts and mismatch classes; `--examples`
adds a few differences with every letter masked (case shape and punctuation stay), so no dictated
text leaves the archive.

Levels:
- sentences: each Mac post-processing call (fillerRules → [qwenDecisions] → qwenRewrite →
  postProcessing) on the server's `post_process` with that call's recorded Qwen output; also the
  filler rules, and the prompt token ids against the Mac's `promptTokens` when the Qwen tokenizer
  is cached (OPERATOR_DATA's models folder).
- dictations: the server's whole pipeline on the Mac's recognition (`recognitionAssembly`), with the
  dictation's recorded rewrites and decisions, against the Mac's final text (`unitSymbols`), and
  before units against that stage's input.
"""
from __future__ import annotations

import argparse
import collections
import json
import os
import re
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from operator_server import cleanup_terms, mobile_cleanup  # noqa: E402
from operator_server.cleanup_text import (MAX_DICTIONARY_TERMS, THRESHOLD, clean_transcript, decision_user,  # noqa: E402
                                          reference_terms)

HOME = Path.home() / "Library/Application Support/com.nckrtl.operator"
DEFAULT = HOME / "state/transcription-archive/archive.sqlite"


def mask(text: str) -> str:
    return re.sub(r"[a-z]", "x", re.sub(r"[A-Z]", "X", re.sub(r"\d", "9", text)))


def tokenizer():
    data = Path(os.environ.get("OPERATOR_DATA", HOME))
    found = sorted((data / "models/huggingface/hub/models--mlx-community--Qwen3.5-4B-MLX-4bit/snapshots").glob("*/tokenizer.json"))
    if not found:
        return None
    try:
        from tokenizers import Tokenizer
    except ImportError:
        return None
    backend = Tokenizer.from_file(str(found[0]))

    class Adapter:
        backend_tokenizer = backend

        def convert_tokens_to_ids(self, token):
            return backend.token_to_id(token)

        def decode(self, ids):
            return backend.decode(ids, skip_special_tokens=False)

    class Decider:
        tokenizer = Adapter()

        def tokens(self):
            names = ["<|im_start|>", "<|im_end|>", "<think>", "</think>"] + [str(d) for d in range(10)]
            return {n: backend.token_to_id(n) for n in names}

    return mobile_cleanup.Qwen(Decider())


class Replay:
    """Recorded Qwen outputs by model input; notes which inputs the server asked that the Mac never sent."""

    def __init__(self, rewrites: dict, decisions: dict):
        self.rewrites, self.decisions = rewrites, decisions
        self.missing: list[str] = []
        self.calls: list[tuple] = []

    def complete(self, text, reference, before, offered):
        self.calls.append(("rewrite", text, reference, before, offered))
        if text not in self.rewrites:
            self.missing.append("rewrite")
            return text
        options = self.rewrites[text]
        if before in options:
            return options[before]
        # The Mac sent this sentence with another Before line (a live draft, or its own sentence
        # boundaries): use one of its replies, and say so when they differ.
        if len(set(options.values())) > 1:
            self.missing.append("context")
        return next(iter(options.values()))

    def decide(self, text, props, before):
        self.calls.append(("decide", text, props, before))
        recorded = self.decisions.get(text)
        if recorded is None:
            self.missing.append("decide")
            return None
        probabilities = [recorded[i] if i < len(recorded) else [1.0] + [0.0] * len(p.options) for i, p in enumerate(props)]
        return cleanup_terms.server_choices(props, [cleanup_terms.choose(p, THRESHOLD) for p in probabilities], probabilities)


def screen_terms(reference: str, dictionary: list[str]) -> list[str]:
    """The screen-context terms in a recorded Reference line: what follows its Dictionary words."""
    line = reference.split("\n", 1)[0]
    if not line.startswith("Reference: "):
        return []
    listed = line[len("Reference: "):].split(", ")
    return listed[len(reference_terms(dictionary, MAX_DICTIONARY_TERMS)):]


def classify(mac: str, server: str) -> str:
    if mac.split() == server.split():
        return "whitespace"
    strip = lambda s: re.sub(r"[^\w\s]", "", s).lower().split()
    if strip(mac) == strip(server):
        return "punctuation or case"
    if re.sub(r"\d", "", mac) != mac or re.sub(r"\d", "", server) != server:
        return "words (with numbers)"
    return "words"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("archive", nargs="?", default=str(DEFAULT))
    parser.add_argument("--examples", type=int, default=0)
    args = parser.parse_args()
    db = sqlite3.connect(f"file:{args.archive}?mode=ro", uri=True)
    qwen = tokenizer()
    stats = collections.Counter()
    classes = {"sentence": collections.Counter(), "dictation": collections.Counter()}
    examples = {"sentence": [], "dictation": []}
    runs = {row[0]: json.loads(row[1]) for row in db.execute("select id, json from runs")}
    stages = collections.defaultdict(list)
    for run, raw in db.execute("select run, json from stages order by sequence"):
        stages[run].append(json.loads(raw)["fields"])

    for run_id, rows in stages.items():
        record = runs.get(run_id) or {}
        request: dict = {}
        language = record.get("language") or "en"
        group: dict = {}
        rewrites: dict = collections.defaultdict(dict)
        decisions: dict = {}
        usable = True
        for f in rows:
            stage = f.get("stage")
            if stage == "request":
                request = f
                if f.get("rewrite") is not True or f.get("cleanupEnabled") is False:
                    usable = False
            elif stage == "recognition" and f.get("language"):
                language = f["language"]
            elif stage == "fillerRules":
                group = {"filler": f}
            elif stage in ("qwenDecisions", "qwenRewrite", "cleanupCall", "cleanupValidation"):
                group[stage] = f
                if stage == "cleanupCall":
                    rewrites[f["input"]][f.get("before", "")] = f["output"]
                if stage == "qwenDecisions" and f.get("probabilities") is not None:
                    decisions[f["input"]] = f["probabilities"]
            elif stage == "qwenLayout":
                usable = False
            elif stage == "postProcessing" and group.get("filler") and usable:
                if language.split("-")[0] not in ("en", "nl"):
                    continue
                stats["sentences"] += 1
                filler = group["filler"]
                if clean_transcript(filler["input"].strip(), language).strip() != filler["output"]:
                    stats["filler rules differ"] += 1
                call = group.get("cleanupCall")
                decided = group.get("qwenDecisions")
                replay = Replay({call["input"]: {call.get("before", ""): call["output"]}} if call else {},
                                {decided["input"]: decided["probabilities"]} if decided else {})
                words = request.get("dictionary") or []
                screen = screen_terms(call.get("reference", "") if call else "", words)
                settings = mobile_cleanup.Settings(words, request.get("dictionaryDetails"), bool(request.get("profanityFilter")), screen)
                part = mobile_cleanup.post_process(replay, settings, f["input"], language, f.get("before", ""))
                if replay.missing:
                    classes["sentence"]["other model input: " + "+".join(replay.missing)] += 1
                elif part.text == f["output"]:
                    stats["sentences equal"] += 1
                else:
                    kind = classify(f["output"], part.text)
                    classes["sentence"][kind] += 1
                    if len(examples["sentence"]) < args.examples:
                        examples["sentence"].append((kind, mask(f["output"]), mask(part.text)))
                if qwen is not None:
                    for c in replay.calls:
                        if c[0] == "rewrite" and group.get("qwenRewrite", {}).get("promptTokens"):
                            stats["rewrite prompts checked"] += 1
                            qwen.profanity = settings.profanity
                            # The Mac's Reference line adds screen-context terms after the Dictionary (none on
                            # the phone): the ids use the recorded line; its Dictionary part is checked apart.
                            stats["reference lines checked"] += 1
                            stats["reference lines equal"] += c[2] == group["qwenRewrite"].get("reference", "")
                            ids = qwen.rewrite_prefix(c[2]) + qwen.rewrite_input(c[1], c[3], c[4])
                            recorded = group["qwenRewrite"]["promptTokens"]
                            stats["rewrite prompts equal"] += ids == recorded
                            if ids != recorded and os.environ.get("PARITY_DEBUG"):
                                k = next((i for i, (a, b) in enumerate(zip(ids, recorded)) if a != b), min(len(ids), len(recorded)))
                                print("rewrite prompt", mask(qwen.tokenizer.decode(ids[k - 12:k + 6])).replace("\n", "/"), "|",
                                      mask(qwen.tokenizer.decode(recorded[k - 12:k + 6])).replace("\n", "/"))
                        if c[0] == "decide" and decided and decided.get("promptTokens"):
                            stats["decision prompts checked"] += 1
                            app = (request.get("app") or {}).get("name") or None
                            items = [(p.heard + p.suffix, p.note, [(o, "") for o in p.options]) for p in c[2]]
                            notes = list(dict.fromkeys(m for p in c[2] for m in p.meanings))
                            ids = qwen.decision_prefix() + qwen.encode(decision_user(c[1], items, app, notes, c[3])) + qwen.assistant()
                            stats["decision prompts equal"] += ids == decided["promptTokens"]
                group = {}
        assembly = next((f for f in rows if f.get("stage") == "recognitionAssembly"), None)
        final = next((f for f in rows if f.get("stage") == "unitSymbols"), None)
        if not usable or assembly is None or final is None or record.get("mode") != "dictation" or record.get("cleanupEnabled") is False:
            continue
        if language.split("-")[0] not in ("en", "nl"):
            continue
        stats["dictations"] += 1
        replay = Replay(rewrites, decisions)
        words = request.get("dictionary") or []
        screen = screen_terms(next((f.get("reference", "") for f in rows if f.get("stage") == "cleanupCall"), ""), words)
        settings = mobile_cleanup.Settings(words, request.get("dictionaryDetails"), bool(request.get("profanityFilter")), screen)
        text = mobile_cleanup.run(replay, settings, assembly["output"], language)
        # Before units: the Mac's unitSymbols input (its worker's final text). The maintainer's installed build
        # may format numbers beyond main's UnitSymbols (unmerged branches), so both are counted.
        before_units = mobile_cleanup.finish(text, False, language, settings)
        stats["dictations equal before units"] += before_units == final["input"]
        text = mobile_cleanup.finish(text, record.get("abbreviateUnits", True) is not False, language, settings)
        if text == final["output"]:
            stats["dictations equal"] += 1
        else:
            kind = ("sentences split differently" if {"rewrite", "decide"} & set(replay.missing)
                    else "same sentence, other Before line" if replay.missing else classify(final["output"], text))
            classes["dictation"][kind] += 1
            if len(examples["dictation"]) < args.examples:
                examples["dictation"].append((kind, mask(final["output"]), mask(text)))

    print(json.dumps({"stats": stats, "sentence mismatches": classes["sentence"], "dictation mismatches": classes["dictation"]}, indent=1))
    for level, rows in examples.items():
        for kind, mac, server in rows:
            print(f"{level} [{kind}]\n  mac:    {mac}\n  server: {server}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
