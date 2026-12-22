"""Account-scoped cleanup for the iPhone's dictation, on the existing serial model worker.

The server's cleanup must give the Mac's text. So this runs the Mac's pipeline
with Operator's defaults (Sentence rewrite on, Dictionary decisions and term fix on, profanity
filter off, Abbreviate units on), ported step by step:

1. `collapse_loops` (WhisperOutput.swift), then the text in sentences (`Sentences.split`).
2. Per sentence: the filler rules (Cleanup.swift), then `post_process` = `PostProcessor.run`:
   Dictionary proposals (TermDecision.swift), sounds-like variants decided first (one decision
   call, only when a Dictionary note matches), strong proposals replaced by default, one rewrite
   call with the Reference, Before, Unsure and Note lines, `CleanupGuard`; a rejected or missing
   reply keeps the default replacements (never the raw sentence).
3. The sentences joined as `PostProcessor.finish` does. Units (`UnitSymbols`) come after the
   layout pass, as on the Mac: callers use `finish`.

The model calls are the Mac's (Server/ServerCleaner.swift): the same token ids (prompts from
cleanup_text.py), greedy rewrite with speculative drafts and the exact-reference prefix cache,
constrained digits for decisions. `server/engine/parity/` checks the text against the Swift code.
Screen context does not exist on the phone: the Reference line holds Dictionary words only.
"""
from __future__ import annotations

from dataclasses import dataclass, field

from . import cleanup_terms as terms_
from .cleanup_text import (DECISION_EXAMPLES, DECISION_SYSTEM, LANGUAGES, THRESHOLD, MAX_DICTIONARY_TERMS, PROMPT, RULES,
                           answer_prefix, clean_transcript, collapse_loops, decision_user, format_units, guard_check,
                           join_sentences, profanity_clean, profanity_reference, reference_line, reference_terms,
                           rewrite_output, rewrite_part, rewrite_system, split_sentences)
from .common import Cancelled, log
from .environment import env

# The phone has no Profanity filter setting; the maintainer's Mac runs with it on (same
# cleanup as the Mac). OPERATOR_SERVER_PROFANITY=off turns it off for every phone dictation.
PROFANITY = env("OPERATOR_SERVER_PROFANITY", "on") != "off"

__all__ = ["clean", "finish", "format_units", "post_process", "PROMPT"]


@dataclass
class Part:
    """`PostOutcome`, as far as the text needs it."""
    source: str
    text: str
    status: str
    reason: str = ""
    applied: list = field(default_factory=list)
    input_differs: bool = False

    @property
    def changed(self) -> bool:
        return self.status == "cleaned" or bool(self.applied) or self.input_differs


class Settings:
    """One dictation's Dictionary: all words for proposals and the guard, the first 60 in the
    Reference line (CleanupPrompt.maxDictionaryTerms), notes and sounds-like variants."""

    def __init__(self, dictionary: list[str], notes: dict | None = None, profanity: bool = False,
                 screen: list[str] | None = None, spoken_punctuation: bool = True):
        """`screen`: the Mac's screen-context terms (archive replays only; the phone has none).
        `spoken_punctuation`: the iPhone's Settings → Spoken punctuation (on by default)."""
        self.profanity = profanity
        self.spoken_punctuation = spoken_punctuation
        screen = screen or []
        seen, words = set(), []
        for word in dictionary:
            cut = " ".join(word.split())[:80]
            if cut and cut.casefold() not in seen:
                seen.add(cut.casefold())
                words.append(cut)
            if len(words) == 300:
                break
        self.dictionary = words
        self.terms = reference_terms(words + reference_terms(words, MAX_DICTIONARY_TERMS) + screen)
        self.reference = reference_line(reference_terms(words, MAX_DICTIONARY_TERMS) + screen)
        self.index = terms_.build_index(words)
        self.notes = terms_.parse_notes(notes, words)

    def proposals(self, text: str) -> list[terms_.Proposal]:
        """`PostProcessor.termProposals` with the term fix on (the Mac's default)."""
        return [p for p in terms_.proposals(text, self.index, self.dictionary, self.notes) if p.kind == "term"]


def _alternative(p: terms_.Proposal) -> dict:
    return {"heard": p.heard + p.suffix, "options": p.options, "gap": 0.0, "notes": p.meanings}


def post_process(model, settings: Settings, text: str, language: str, before: str = "") -> Part:
    """`PostProcessor.run` for one rule-cleaned sentence (no profanity filter, no Whisper
    alternatives). `model`: `complete(input, reference, before, offered) -> str | None` and
    `decide(text, proposals, before) -> list[int] | None` (already thresholded)."""
    source = text
    profanity = settings.profanity
    if profanity:
        text = profanity_clean(source, language, settings.terms)
        if not any(c.isalpha() for c in text):
            return Part(source, text, "unchanged" if text == source else "cleaned")
    if not (profanity or language in LANGUAGES) or not any(c.isalpha() for c in text):
        return Part(source, text, "skipped", "language")
    proposed = settings.proposals(text) if language in LANGUAGES else []
    settled: list = []
    kept: list = []
    variants = [p for p in proposed if p.variant]
    if variants:
        choices = model.decide(text, variants, before)
        if choices is not None and len(choices) == len(variants):
            kept = [(v.heard, v.options[0]) for v, c in zip(variants, choices) if c == 0]
            text, settled = terms_.settle(text, variants, choices)
            proposed = [p for p in (settings.proposals(text) if language in LANGUAGES else []) if not p.variant]
    input_, props = terms_.replace_strong(text, proposed)
    back = [_alternative(p) for p in props if p.replaced is not None]
    hints = [_alternative(p) for p in props if p.replaced is None]
    offered = back + terms_.present(hints, input_, settings.terms)

    def outcome(result: str, status: str, reason: str = "", applied=None, differs=False) -> Part:
        if status == "unchanged" and result != source:
            status = "cleaned"
        return Part(source, result, status, reason, list(applied or []), differs)

    def fallback(status: str, reason: str = "") -> Part:
        if input_ == text:
            return outcome(text, status, reason, settled)
        defaults = settled + [(p.replaced + p.suffix, p.heard + p.suffix) for p in props if p.replaced is not None]
        return outcome(input_, "cleaned" if status == "unchanged" else status, reason, defaults, status == "timeout")

    reference = profanity_reference(settings.reference, language) if profanity else settings.reference
    reply = model.complete(input_, reference, before, offered)
    if reply is None:
        return fallback("timeout")
    answer = terms_.keep_heard(rewrite_output(reply, input_), input_, kept)
    if profanity:
        answer = profanity_clean(answer, language, settings.terms)
        if any(terms_.matches(t, input_, True) and not terms_.matches(t, answer, True) for t in settings.terms):
            return fallback("kept", "dictionary-reference")
    if answer == input_:
        return fallback("unchanged")
    verdict = guard_check(input_, answer, language, settings.terms, RULES["fillers"].get(language, []), offered)
    if not verdict.accepted:
        return fallback("kept", verdict.reason)
    if answer == text:
        return outcome(text, "unchanged", applied=settled)
    return outcome(answer, "cleaned", applied=settled + verdict.applied)


# A whole-recording pass may reuse the previous pause's sentences on this stream.
# Settings has identity equality. Other streams and new Dictionary snapshots never match.
SentenceCache = dict[tuple[Settings, str, str, str], Part]


def run(model, settings: Settings, text: str, language: str, before: str = "",
        cache: SentenceCache | None = None, cancelled=None) -> str:
    """The Mac's dictation flow on text: loops, sentences, filler rules, `post_process` per
    sentence (each reads the cleaned ones before it), joined as `PostProcessor.finish`. No units.
    `cancelled`: asked before each sentence that needs the model; True ends the run with
    `Cancelled` (the sentences done so far stay in `cache`)."""
    if not text.strip():
        return ""
    language = language.split("-")[0].lower()
    sentences = [s.strip() for s in split_sentences(collapse_loops(text))]
    parts: list[Part] = []
    context = before
    current: SentenceCache = {}
    for sentence in sentences:
        rule_cleaned = clean_transcript(sentence, language).strip()
        key = (settings, language, rule_cleaned, context)
        part = cache.get(key) if cache is not None else None
        if part is None:
            if cancelled is not None and cancelled():
                if cache is not None:
                    cache.update(current)
                raise Cancelled()
            part = post_process(model, settings, rule_cleaned, language, context)
        if cache is not None:
            current[key] = part
        parts.append(part)
        if part.text:
            context = (context + " " + part.text).strip()
    if cache is not None:
        cache.clear()
        cache.update(current)
    original = clean_transcript(clean_transcript(join_sentences(sentences), language).strip(), language).strip()
    if not any(p.changed for p in parts):
        return original
    combined = " ".join(p.text for p in parts if p.text)
    return join_sentences([p.text for p in parts]) if combined != original else original


def finish(text: str, units: bool = True, language: str = "en", settings: Settings | None = None) -> str:
    """The Mac's last steps, after the layout pass: the profanity filter over the whole text when
    `settings` has it (Worker.swift), then units and spoken punctuation (DictationCoordinator;
    Settings → Abbreviate units and Spoken punctuation, both on by default, gated by cleanup)."""
    if settings is not None and settings.profanity:
        text = profanity_clean(text, language.split("-")[0].lower(), settings.dictionary + reference_terms(settings.dictionary, MAX_DICTIONARY_TERMS))
    return format_units(text, units, settings is None or settings.spoken_punctuation)


# Encoded rewrite prefixes by tokenizer, profanity filter and Reference line (one per dictation).
# Each entry keeps its tokenizer: the key holds only its id, which Python gives to another object
# once the first is gone.
PREFIXES: dict[tuple, tuple[object, list[int]]] = {}


class Qwen:
    """The Mac's model calls (Server/ServerCleaner.swift) on the server's Decider."""

    def __init__(self, decider, profanity: bool = False):
        self.decider = decider
        self.profanity = profanity
        self.tokenizer = decider.tokenizer
        self.special = decider.tokens()
        self.bos = [self.tokenizer.bos_token_id] if self.is_gemma4 else []
        self.end_of_text = self.tokenizer.eos_token_id if self.is_gemma4 else self.tokenizer.convert_tokens_to_ids("<|endoftext|>")
        self._decision_prefix: list[int] | None = None
        self.calls = 0

    def encode(self, text: str) -> list[int]:
        """Text as ordinary tokens, never markup: QwenTokenizer.swift's NFC, split pattern and BPE,
        without matching added tokens (`split_special_tokens` still turns "<think>" into its id)."""
        if not text:
            return []
        backend = getattr(self.tokenizer, "backend_tokenizer", None)
        if backend is None:
            return list(self.tokenizer.encode(text, add_special_tokens=False))
        if backend.normalizer is not None:
            text = backend.normalizer.normalize_str(text)
        pieces = backend.pre_tokenizer.pre_tokenize_str(text) if backend.pre_tokenizer is not None else [(text, None)]
        return [token.id for piece, _ in pieces for token in backend.model.tokenize(piece)]

    @property
    def is_gemma4(self) -> bool:
        return "<|turn>" in self.special

    @property
    def tok_start(self) -> int:
        return self.special["<|turn>"] if self.is_gemma4 else self.special["<|im_start|>"]

    @property
    def tok_end(self) -> int:
        return self.special["<turn|>"] if self.is_gemma4 else self.special["<|im_end|>"]

    def turn(self, role: str, text: str) -> list[int]:
        r = "model" if (self.is_gemma4 and role == "assistant") else role
        return [self.tok_start] + self.encode(r + "\n" + text) + [self.tok_end] + self.encode("\n")

    def assistant(self) -> list[int]:
        s = self.special
        if self.is_gemma4:
            return [self.tok_end] + self.encode("\n") + [self.tok_start] + self.encode("model\n")
        return ([self.tok_end] + self.encode("\n") + [self.tok_start] + self.encode("assistant\n")
                + [s["<think>"]] + self.encode("\n\n") + [s["</think>"]] + self.encode("\n\n"))

    def rewrite_prefix(self, reference: str) -> list[int]:
        key = (id(self.tokenizer), self.profanity, reference)
        if key not in PREFIXES or PREFIXES[key][0] is not self.tokenizer:
            ids = self.bos + self.turn("system", rewrite_system(self.profanity))
            for user, assistant in PROMPT["examples"]:
                ids += self.turn("user", user) + self.turn("assistant", assistant)
            PREFIXES.pop(key, None)
            if len(PREFIXES) >= 32:
                PREFIXES.pop(next(iter(PREFIXES)))
            PREFIXES[key] = (self.tokenizer, ids + [self.tok_start] + self.encode("user\n") + self.encode(reference))
        return PREFIXES[key][1]

    def rewrite_input(self, text: str, before: str, offered: list[dict]) -> list[int]:
        return self.encode(rewrite_part(text, before, offered)) + self.assistant()

    def complete(self, text: str, reference: str, before: str, offered: list[dict]) -> str | None:
        prefix = self.rewrite_prefix(reference)
        ids = self.rewrite_input(text, before, offered)
        text_tokens = self.encode(text)
        limit = min(512, len(text_tokens) * 2 + 32)
        graph_limit = getattr(getattr(self.decider, "graph", None), "max_tokens", 2048)
        if len(prefix) + len(ids) + limit > graph_limit:
            log("mobile cleanup: skipped token limit")
            return None
        digest = self.decider.add_prefix(prefix)
        stop = [self.tok_end, self.end_of_text]
        drafts = [x for x in [text_tokens + stop[:1], self.encode(reference), self.encode(before)] if x]
        self.calls += 1
        return self.tokenizer.decode(self.decider.rewrite(digest, ids, limit, stop, drafts))

    def decision_prefix(self) -> list[int]:
        if self._decision_prefix is None:
            s = self.special
            ids = self.bos + self.turn("system", DECISION_SYSTEM)
            for app, text, items, answers, notes, *before in DECISION_EXAMPLES:
                answer = "".join(answer_prefix(i) + str(a) for i, a in enumerate(answers))
                ids += self.turn("user", decision_user(text, items, app, notes, before[0] if before else ""))
                if self.is_gemma4:
                    ids += [self.tok_start] + self.encode("model\n" + answer) + [self.tok_end] + self.encode("\n")
                else:
                    ids += ([self.tok_start] + self.encode("assistant\n") + [s["<think>"]] + self.encode("\n\n")
                            + [s["</think>"]] + self.encode("\n\n" + answer) + [self.tok_end] + self.encode("\n"))
            self._decision_prefix = ids + [self.tok_start] + self.encode("user\n")
        return self._decision_prefix

    def decide(self, text: str, props: list, before: str) -> list[int] | None:
        items = [(p.heard + p.suffix, p.note, [(o, "") for o in p.options]) for p in props]
        notes: list[str] = []
        for p in props:
            for m in p.meanings:
                if m not in notes:
                    notes.append(m)
        ids = self.encode(decision_user(text, items, None, notes, before)) + self.assistant()
        digits = [self.special[str(d)] for d in range(10)]
        forced = [{"forced": self.encode(answer_prefix(i)), "allowed": digits[:min(len(p.options), 9) + 1]}
                  for i, p in enumerate(props)]
        digest = self.decider.add_prefix(self.decision_prefix())
        self.calls += 1
        choices, probabilities = self.decider.decide(digest, ids, forced, THRESHOLD)
        return terms_.server_choices(props, choices, probabilities)


def clean(models, text: str, language: str, settings: Settings, before: str = "",
          cache: SentenceCache | None = None, cancelled=None) -> str:
    """Rewrite on the serial model worker with this dictation's cleanup settings."""
    if not text.strip():
        return text
    model = Qwen(models.decider(None), profanity=settings.profanity)
    return run(model, settings, text, language, before, cache, cancelled)
