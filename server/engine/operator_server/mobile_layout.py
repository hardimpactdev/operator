"""Paragraphs and lists for mobile dictation: the Mac's layout pass (mac/whisper/.../Text/Layout.swift)
on the server's Qwen, through the same greedy `rewrite` call the cleanup uses.

Runs at the stop, after the cleanup, when the app asked for it (`layout`): the text goes through
the layout prompt a few sentences at a time with the text laid out so far as context (Done, the last
40 words; Open, the current paragraph or list). The model may only break lines, mark list items
with "- ", add colons and drop the language's "and"/"or" right before a list's last item:
`same_words` checks every reply, else the sentences are appended as they are. Paragraphs before the open one freeze and are never sent
again; an open block over 150 words freezes too. The Mac keeps its own pass; the prompt and the
examples are the same text (cleanup_data/layout.json, checked against Layout.swift by the tests).

Two styles: "message", the Mac's prompt, for text typed into other apps, which
lays out only announced lists; and "note", for the notes dictated in Operator, which makes a list
of every enumeration of three or more items (cleanup_data/layout_note.json; layout_eval.json and
layout_eval.py measure it on the real model). Both have the same guards.
"""
from __future__ import annotations

import json
import re
import unicodedata
from pathlib import Path

from .common import Cancelled, log, prefix_hash
from .mobile_cleanup import Qwen

DATA = Path(__file__).with_name("cleanup_data")
PROMPT = json.loads((DATA / "layout.json").read_text())
PROMPTS = {"message": PROMPT, "note": json.loads((DATA / "layout_note.json").read_text())}
STYLES = tuple(PROMPTS)
# The conjunctions a laid-out list may drop before its last item, by the dictation's language.
CONJUNCTIONS = {"en": {"and", "or"}, "nl": {"en", "of"}}
DONE_WORDS = 40
MAX_OPEN_WORDS = 150
# The note prompt is longer (more examples), so its open block freezes sooner: the prompt, a call's
# input and its longest reply must fit the server's 2,048-position cache.
MAX_OPEN = {"message": MAX_OPEN_WORDS, "note": 90}
# Drafted tokens per pass (models.Decider.rewrite `width`). A message mostly repeats its text, so
# a pass carries a long draft. A note is laid out more freely (every enumeration becomes a list),
# so its drafts fail sooner and a long one gains nothing: on layout_eval.json the note layout
# took 0.95 of its time before with 32 and 0.98 with 128 (the 25 real clips: 0.60 and 0.57).
DRAFT_WIDTH = {"message": 128, "note": 32}
# Fewer words cannot form paragraphs or lists worth a model call.
MIN_WORDS = 12
WINDOW_SENTENCES = 3


def normal(token: str) -> str:
    """`token` as the guard compares it: lowercased, without diacritics, with a straight
    apostrophe, and without the punctuation at its ends. Its inner punctuation stays, so "1.5"
    is not "15" and "re-sign" is not "resign"."""
    s = unicodedata.normalize("NFD", token.lower().replace("’", "'"))
    s = "".join(c for c in s if not unicodedata.combining(c))
    start, end = 0, len(s)
    while start < end and not s[start].isalnum():
        start += 1
    while end > start and not s[end - 1].isalnum():
        end -= 1
    return s[start:end]


def words(text: str) -> list[str]:
    """The words of `text` without layout and the punctuation around them (list markers
    dropped), as `normal` has them."""
    return [word for word in (normal(token) for token in text.split()) if word]


def conjunctions(language: str | None) -> set[str]:
    """The conjunctions of `language` ("en", "nl", or a tag such as "nl-NL"); every language's
    when it is unknown."""
    code = (language or "").split("-")[0].lower()
    return CONJUNCTIONS.get(code) or set().union(*CONJUNCTIONS.values())


def last_item_starts(output: str) -> set[int]:
    """The word indexes of `output` at which a list's last item starts: the only places a
    conjunction may have been dropped before."""
    lines = output.split("\n")
    starts: set[int] = set()
    index = 0
    for i, line in enumerate(lines):
        if line.startswith("- "):
            following = next((x for x in lines[i + 1:] if x.strip()), "")
            if not following.startswith("- "):
                starts.add(index)
        index += len(words(line))
    return starts


def same_words(source: str, output: str, language: str | None = None) -> bool:
    """Whether `output` has the words of `source` in order; a conjunction of `language` may be
    missing right before a list's last item, nowhere else."""
    a, b = words(source), words(output)
    allowed, starts = conjunctions(language), last_item_starts(output)
    j = 0
    for word in a:
        if j < len(b) and b[j] == word:
            j += 1
            continue
        if word in allowed and j in starts:
            continue
        return False
    return j == len(b)


def parse(reply: str):
    """The reply laid out: whether it starts a paragraph after Done (a leading empty line), and its
    text with line breaks as given (labels the model echoed removed, spaces trimmed); None when empty."""
    s = reply
    if s.startswith("<think>"):
        end = s.find("</think>")
        if end >= 0:
            s = s[end + len("</think>"):]
    new_paragraph = s.lstrip(" \t").startswith("\n")
    lines = [line.strip() for line in s.split("\n")]
    for label in ("Open:", "New:"):
        lines = [line[len(label):].strip() if line.startswith(label) else line for line in lines]
    # Empty lines only between paragraphs, one at a time, never between two list items (the list
    # goes on); text after a list item that is not an item starts a paragraph.
    kept: list[str] = []
    for line in lines:
        if not line:
            if kept and kept[-1]:
                kept.append("")
            continue
        if line.startswith("- ") and kept and kept[-1] == "" and len(kept) >= 2 and kept[-2].startswith("- "):
            kept.pop()
        if not line.startswith("- ") and kept and kept[-1].startswith("- "):
            kept.append("")
        kept.append(line)
    while kept and kept[-1] == "":
        kept.pop()
    text = "\n".join(kept)
    return (new_paragraph, text) if text else None


def join(frozen: str, ends_paragraph: bool, nxt: str) -> str:
    """`frozen` then `nxt`: a new paragraph, a list line, or the same paragraph."""
    if not frozen:
        return nxt
    if not nxt:
        return frozen
    if ends_paragraph:
        return frozen + "\n\n" + nxt
    if nxt.startswith("- "):
        return frozen + "\n" + nxt
    return frozen + " " + nxt


def last_words(text: str, count: int) -> str:
    """The last `count` words of `text`, with its line breaks."""
    lines: list[str] = []
    taken = 0
    for line in reversed(text.split("\n")):
        parts = line.split()
        if not parts:
            if lines and lines[-1] != "":
                lines.append("")
            continue
        kept: list[str] = []
        for word in reversed(parts):
            if word != "-":
                if taken >= count:
                    break
                taken += 1
            kept.insert(0, word)
        lines.append(" ".join(kept))
        if taken >= count:
            break
    return "\n".join(reversed(lines)).strip()


def part(done: str, open_block: str, new: str) -> str:
    """The user turn after the fixed prefix."""
    text = ""
    recent = last_words(done, DONE_WORDS)
    if recent:
        text += "Done: " + recent + "\n"
    text += "Open:\n" + (open_block + "\n" if open_block else "")
    text += "New: " + new.replace("\n", " ")
    return text


class State:
    """One dictation's layout so far: laid-out text that is never sent again (`frozen`, and whether
    it ends a paragraph), and the open block."""

    def __init__(self, frozen: str = "", frozen_ends_paragraph: bool = True, language: str | None = None,
                 max_open: int = MAX_OPEN_WORDS):
        self.frozen = frozen
        self.frozen_ends_paragraph = frozen_ends_paragraph
        self.language = language
        self.max_open = max_open
        self.open = ""
        self.calls = 0
        self.rejected = 0

    @property
    def text(self) -> str:
        return join(self.frozen, self.frozen_ends_paragraph, self.open)

    def apply(self, reply: str | None, new: str) -> None:
        """The layout model's reply for `new` (None without one): accepted when it keeps the words,
        else `new` is appended as it is."""
        source = new if not self.open else self.open + " " + new
        laid = parse(reply) if reply is not None else None
        if laid is None or not same_words(source, laid[1], self.language):
            if reply is not None:
                self.rejected += 1
            self.open = source
            self._freeze_long()
            return
        new_paragraph, text = laid
        if new_paragraph and not self.open:
            self.frozen_ends_paragraph = True
        paragraphs = text.split("\n\n")
        for paragraph in paragraphs[:-1]:
            self.frozen = join(self.frozen, self.frozen_ends_paragraph, paragraph)
            self.frozen_ends_paragraph = True
        self.open = paragraphs[-1]
        self._freeze_long()

    def _freeze_long(self) -> None:
        """An open block longer than MAX_OPEN_WORDS freezes: all of a paragraph, or a list but its
        last two lines, so a call never grows with the dictation."""
        if len(words(self.open)) <= self.max_open:
            return
        lines = self.open.split("\n")
        keep = min(2, len(lines) - 1) if any(line.startswith("- ") for line in lines) else 0
        self.frozen = join(self.frozen, self.frozen_ends_paragraph, "\n".join(lines[:len(lines) - keep]))
        self.frozen_ends_paragraph = False
        self.open = "\n".join(lines[len(lines) - keep:])


# A stream's layout calls by their exact input (the prompt's hash, the call's token ids and its
# limit) with the reply's tokens: a later pass over the same text, grown, asks the model only
# for the windows that changed. The same input always gives the same tokens.
LayoutCache = dict[tuple[str, tuple[int, ...], int], list[int]]


def lay(models, text: str, language: str, before: str = "", style: str = "message",
        cache: LayoutCache | None = None, cancelled=None) -> str:
    """`text` laid out in paragraphs and lists, with `before` (text already typed) as read-only
    context, by the prompt of `style` ("message" or "note"). Called only through server.run,
    never concurrently with another model call. `cache`: one stream's earlier calls (see
    `LayoutCache`). `cancelled`: asked before each model call; True ends the layout with
    `Cancelled` (the calls done so far stay in `cache`)."""
    prompt = PROMPTS[style]
    text = text.strip()
    if len(words(text)) < MIN_WORDS:
        return text
    decider = models.decider(None)
    tokenizer = decider.tokenizer
    model = Qwen(decider)
    encode = model.encode
    prefix = model.bos + model.turn("system", prompt["system"])
    for user, assistant in prompt["examples"]:
        prefix += model.turn("user", user) + model.turn("assistant", assistant)
    prefix += [model.tok_start] + encode("user\n")
    prefix_key = prefix_hash(prefix)
    stop = [model.tok_end, model.end_of_text]
    state = State(frozen=before.strip(), frozen_ends_paragraph=False, language=language, max_open=MAX_OPEN[style])
    sentences = [s for s in re.split(r"(?<=[.!?])\s+", text) if s]
    used: LayoutCache = {}
    for i in range(0, len(sentences), WINDOW_SENTENCES):
        new = " ".join(sentences[i:i + WINDOW_SENTENCES])
        copy = encode(new if not state.open else state.open + " " + new)
        limit = min(512, 2 * len(copy) + 16)
        ids = encode(part(state.frozen, state.open, new)) + model.assistant()
        if len(prefix) + len(ids) + limit > 2048:
            log("mobile layout: skipped token limit")
            state.apply(None, new)
            continue
        key = (prefix_key, tuple(ids), limit)
        tokens = cache.get(key) if cache is not None else None
        if tokens is None:
            if cancelled is not None and cancelled():
                if cache is not None:
                    cache.update(used)
                raise Cancelled()
            digest = decider.add_prefix(prefix)
            drafts = [x for x in [copy + stop[:1], encode(new)] if x]
            tokens = decider.rewrite(digest, ids, limit, stop, drafts, DRAFT_WIDTH[style])
        state.calls += 1
        used[key] = tokens
        reply = None if len(tokens) >= limit else tokenizer.decode(tokens)
        state.apply(reply, new)
    if cache is not None:
        cache.clear()
        cache.update(used)
    if state.rejected:
        log(f"mobile layout: {state.rejected} of {state.calls} replies rejected (words changed)")
    result = state.text
    if before.strip():
        # Only the new text goes back; a leading paragraph break or list line is kept.
        result = result[len(before.strip()):]
        if result.startswith(" "):
            result = result[1:]
    return result
