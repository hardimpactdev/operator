"""The Mac's deterministic dictation text steps, ported to Python for the iPhone's server cleanup.

Each function names its Swift source (mac/whisper/Sources/OperatorWhisper/Text/ unless noted).
Given the same Qwen replies, the server must produce the Mac's text, so keep
these ports exact: change both sides together and run server/engine/parity/ (see its README).
"""
from __future__ import annotations

import json
import re
import unicodedata
from pathlib import Path

DATA = Path(__file__).with_name("cleanup_data")
RULES = json.loads((DATA / "cleanup_rules.json").read_text())
PROMPT = json.loads((DATA / "prompt.json").read_text())


# MARK: Filler rules (Cleanup.swift, the former Python worker's cleanup.py)

def remove_fillers(text: str, fillers: list[str]) -> str:
    """SpeakoFlow's `_remove_filler_words` (vendored, MIT)."""
    for word in fillers:
        if word:
            text = re.compile(r"\b" + re.escape(word) + r"\b[,.]?", re.IGNORECASE).sub("", text)
    return text


PROTECTED_WORD = re.compile(r"(?<![\w@/'’\"“‘.\-])\w+(?![\w@/'’\"”’\-]|\.[\w])")
ELLIPSIS = re.compile(r"(?<=[\w!?])(?:\.{3,}|…)(?=\s|$)([ \t]*)([a-z]?)")


def clean_transcript(text: str, language: str, rules: dict | None = None) -> str:
    """`Cleanup.cleanTranscript`: filler words out, the punctuation around them repaired."""
    rules = RULES if rules is None else rules
    if not rules.get("enabled", True):
        return text
    fillers = rules.get("fillers", {}).get(language, [])
    punctuation = rules.get("punctuation", {})
    if fillers:
        matches = [m for m in PROTECTED_WORD.finditer(text) if remove_fillers(m[0], fillers) == ""]
        for match in reversed(matches):
            left, right = text[:match.start()], text[match.end():]
            if punctuation.get("repair_filler_punctuation", True):
                if re.match(r"^[ \t]*,", right):
                    left = re.sub(r",[ \t]*$", " ", left)
                right = re.sub(r"^[ \t]*[,;:][ \t]*", " ", right, count=1)
                if not left.strip():
                    right = re.sub(r"^[ \t]*[.!?…]+[ \t]*", "", right)
                elif re.match(r"^[ \t]*[.!?]", right):
                    left = re.sub(r"[,;:][ \t]*$", "", left)
            text = left + right
        if matches:
            text = re.sub(r"[ \t]+", " ", text).strip()
            text = re.sub(r" +([,.;:!?])", r"\1", text)
            if not re.search(r"\w", text):
                return ""
            if matches[0].start() == 0 and text:
                text = text[0].upper() + text[1:]
    if punctuation.get("normalize_ellipses", True):
        text = ELLIPSIS.sub(lambda m: "." + m[1] + m[2].upper(), text)
    return text.strip()


# MARK: Loop backstop (WhisperOutput.swift `collapseLoops`)

LOOP_COPIES, LOOP_WORDS, LOOP_PHRASE = 4, 8, 20


def collapse_loops(text: str) -> str:
    words = text.split()
    keys = [re.sub(r"\W+", "", w.lower()) for w in words]
    out, i, changed = [], 0, False
    while i < len(words):
        for n in range(1, min(LOOP_PHRASE, (len(words) - i) // LOOP_COPIES) + 1):
            phrase = keys[i:i + n]
            end = i + n
            while keys[end:end + n] == phrase:
                end += n
            if (end - i) // n < LOOP_COPIES or end - i < LOOP_WORDS:
                continue
            while end < len(words) and keys[end] == phrase[(end - i) % n]:
                end += 1
            out.extend(words[i:i + n])
            i, changed = end, True
            break
        else:
            out.append(words[i])
            i += 1
    if not changed:
        return text
    return (" " if text[:1].isspace() else "") + " ".join(out).rstrip(",;")


# MARK: Sentences (SentenceWindow.swift `Sentences`)

def split_sentences(text: str) -> list[str]:
    """`Sentences.split`: after . ? ! … (closing quotes and brackets stay) followed by space and an
    uppercase letter, a digit or an opening quote; after the full-width 。！？."""
    out: list[str] = []
    begin, i, n = 0, 0, len(text)

    def flush(end: int) -> None:
        nonlocal begin
        piece = text[begin:end].strip()
        if piece:
            out.append(piece)
        begin = end

    while i < n:
        c = text[i]
        if c in "。！？":
            j = i + 1
            while j < n and text[j] in "」』）\"”’":
                j += 1
            flush(j)
            i = j
            continue
        if c in ".?!…":
            j = i + 1
            while j < n and text[j] in ".?!…\"”’)]":
                j += 1
            k = j
            while k < n and text[k].isspace():
                k += 1
            if k > j and k < n and (text[k].isupper() or text[k].isdigit() or text[k] in "\"“‘(¿¡"):
                flush(j)
                i = k
                continue
            i = j
            continue
        i += 1
    flush(n)
    return out


def join_sentences(sentences: list[str]) -> str:
    """`Sentences.join`: one space, none after a full-width stop."""
    text = ""
    for sentence in sentences:
        if not sentence:
            continue
        if text and text[-1] not in "。！？」』":
            text += " "
        text += sentence
    return text


# MARK: Guard (CleanupGuard.swift)

MAX_EDIT_RATIO = 0.2
EXTRA_FILLERS = {"en": {"er", "ah", "hmm", "mm", "mhm"}, "nl": {"ehh", "hmm", "mm"}}
FILLER_PHRASES = {"en": [["you", "know"], ["i", "mean"]], "nl": [["weet", "je"]]}
PERSON = {
    "en": [{"i", "me", "my", "mine", "myself", "i'm", "i've", "i'll", "i'd"},
           {"you", "your", "yours", "yourself", "you're", "you've", "you'll", "you'd"},
           {"we", "us", "our", "ours", "ourselves", "we're", "we've", "we'll", "we'd", "let's"}],
    "nl": [{"ik", "mij", "me", "mijn", "mezelf"},
           {"jij", "je", "jou", "jouw", "u", "uw", "jezelf", "jullie"},
           {"wij", "we", "ons", "onze"}],
}
FUNCTION_WORDS = {"a", "an", "the", "to", "of", "and", "is", "are", "was", "were", "has", "have", "it", "in", "on", "for",
                  "that", "this", "these", "those", "be", "do", "does", "did",
                  "de", "het", "een", "en", "te", "van", "dat", "die", "er"}
ALIASES = {"ok": "okay"}
NUMBERS: dict[str, str] = {}
for _n, _w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen "
                        "sixteen seventeen eighteen nineteen twenty".split()):
    NUMBERS[_w] = str(_n)
for _n, _w in enumerate(["nul", "", "twee", "drie", "vier", "vijf", "zes", "zeven", "acht", "negen", "tien", "elf", "twaalf"]):
    if _w:
        NUMBERS[_w] = str(_n)
for _n, _w in [(30, "thirty"), (40, "forty"), (50, "fifty"), (60, "sixty"), (70, "seventy"), (80, "eighty"), (90, "ninety")]:
    NUMBERS[_w] = str(_n)


def alphabetic(c: str) -> bool:
    """Swift's `isAlphabetic`: letters, letter numbers and the combining vowel signs of scripts."""
    return c.isalpha() or unicodedata.category(c) in ("Nl", "Mc")


def numeric(c: str) -> bool:
    return c.isnumeric()


def guard_word_char(c: str) -> bool:
    return alphabetic(c) or numeric(c) or unicodedata.category(c) == "Mn" or c in "_'’"


def guard_words(text: str) -> list[str]:
    """`CleanupGuard.words`: letters, digits and apostrophes, joined across an inner "." or "-"."""
    out, i, n = [], 0, len(text)
    while i < n:
        if not guard_word_char(text[i]):
            i += 1
            continue
        j = i
        while j < n:
            if guard_word_char(text[j]):
                j += 1
                continue
            if text[j] in ".-" and j + 1 < n and guard_word_char(text[j + 1]):
                j += 1
                continue
            break
        a, b = i, j
        while a < b and text[a] in "'’":
            a += 1
        while b > a and text[b - 1] in "'’":
            b -= 1
        if a < b:
            out.append(text[a:b])
        i = j
    return out


def guard_key(word: str) -> str:
    k = word.lower().replace("’", "'")
    return ALIASES.get(k, k)


def guard_letters(words: list[str]) -> str:
    out = []
    for word in words:
        k = guard_key(word)
        out.append("".join(c for c in NUMBERS.get(k, k) if alphabetic(c) or numeric(c)))
    return "".join(out)


def edit_distance(a, b) -> int:
    if a == b:
        return 0
    if not a or not b:
        return max(len(a), len(b))
    previous = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        current = [i] + [0] * len(b)
        for j in range(1, len(b) + 1):
            current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (0 if a[i - 1] == b[j - 1] else 1))
        previous = current
    return previous[len(b)]


def similarity(a, b) -> float:
    if not a and not b:
        return 1.0
    return 1 - edit_distance(a, b) / max(len(a), len(b))


def blocks(a: list[str], b: list[str]) -> list[tuple[range, range]]:
    n, m = len(a), len(b)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1):
        d[i][0] = i
    for j in range(m + 1):
        d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (0 if a[i - 1] == b[j - 1] else 1))
    ops = []
    i, j = n, m
    while i > 0 or j > 0:
        if i > 0 and j > 0 and a[i - 1] == b[j - 1] and d[i][j] == d[i - 1][j - 1]:
            ops.append((i - 1, j - 1)); i -= 1; j -= 1
        elif i > 0 and j > 0 and d[i][j] == d[i - 1][j - 1] + 1:
            ops.append((i - 1, j - 1)); i -= 1; j -= 1
        elif i > 0 and d[i][j] == d[i - 1][j] + 1:
            ops.append((i - 1, None)); i -= 1
        else:
            ops.append((None, j - 1)); j -= 1
    ops.reverse()
    result = []
    ai = bj = 0
    open_ = None
    for x, y in ops:
        if x is not None and y is not None and a[x] == b[y]:
            if open_ is not None:
                result.append((range(open_[0], open_[1]), range(open_[2], open_[3])))
                open_ = None
            ai, bj = x + 1, y + 1
            continue
        if open_ is None:
            open_ = [ai, ai, bj, bj]
        if x is not None:
            open_[1] = x + 1; ai = x + 1
        if y is not None:
            open_[3] = y + 1; bj = y + 1
    if open_ is not None:
        result.append((range(open_[0], open_[1]), range(open_[2], open_[3])))
    return result


class Verdict:
    def __init__(self, accepted: bool, reason: str, edits: int, applied=None):
        self.accepted, self.reason, self.edits, self.applied = accepted, reason, edits, applied or []


def guard_check(original: str, cleaned: str, language: str, terms: list[str], fillers: list[str],
                alternatives: list[dict] | None = None) -> Verdict:
    """`CleanupGuard.check`. `alternatives`: [{"heard", "options"}], choosing one is free."""
    lang = "nl" if language == "nl" else "en"
    trimmed = cleaned.strip()
    if not trimmed or not any(c.isalpha() or c.isnumeric() for c in trimmed):
        return Verdict(False, "empty", 0)
    o = [guard_key(w) for w in guard_words(original)]
    c = [guard_key(w) for w in guard_words(cleaned)]
    hard = {f.lower() for f in fillers} | EXTRA_FILLERS.get(lang, set())
    phrases = FILLER_PHRASES.get(lang, [])
    term_letters = set()
    for term in terms:
        parts = guard_words(term)
        letters = guard_letters(parts)
        if letters:
            term_letters.add(letters)
        if len(parts) > 1:
            for part in parts:
                term_letters.add(guard_letters([part]))
    offered = [(guard_letters(guard_words(a["heard"])), [(guard_letters(guard_words(x)), x) for x in a["options"]], a["heard"])
               for a in alternatives or []]
    applied = []
    content = len([w for w in o if w not in hard])
    edits = 0
    for ro, rc in blocks(o, c):
        added = c[rc.start:rc.stop]
        kept = []
        k = ro.start
        while k < ro.stop:
            phrase = next((p for p in phrases if k + len(p) <= ro.stop and o[k:k + len(p)] == p), None)
            if phrase is not None:
                k += len(phrase)
                continue
            w = o[k]
            if w in hard or (k + 1 < len(o) and o[k + 1] == w) or (k > 0 and o[k - 1] == w):
                k += 1
                continue
            kept.append(w)
            k += 1
        if not added and kept and ro.stop + len(kept) <= len(o) and o[ro.stop:ro.stop + len(kept)] == kept:
            kept = []
        if not kept and not added:
            continue
        lo, lc = guard_letters(kept), guard_letters(added)
        if lo == lc:
            continue
        if lc in term_letters:
            s = similarity(lo, lc)
            if s >= 0.5 or (lo[:1] == lc[:1] and s >= 0.3):
                continue
        for group in PERSON.get(lang, []):
            if len([w for w in kept if w in group]) != len([w for w in added if w in group]):
                return Verdict(False, "person", edits)
        alt = next((x for x in offered if x[0] == lo), None)
        option = next((x for x in alt[1] if x[0] == lc), None) if alt else None
        if option is not None:
            applied.append((alt[2], option[1]))
            continue
        if not kept:
            if not (len(added) == 1 and added[0] in FUNCTION_WORDS):
                return Verdict(False, "insertion", edits)
            edits += 1
            continue
        if not added:
            if len(kept) > 2:
                return Verdict(False, "deletion", edits)
            edits += len(kept)
            continue
        if len(kept) == len(added):
            for a, b in zip(kept, added):
                if a == b:
                    continue
                similar = similarity(a, b) >= 0.7 and abs(len(a) - len(b)) <= 2
                if not (similar or (a in FUNCTION_WORDS and b in FUNCTION_WORDS)):
                    return Verdict(False, "rewrite", edits)
                edits += 1
            continue
        if not (similarity(lo, lc) >= 0.7 and abs(len(lo) - len(lc)) <= 2):
            return Verdict(False, "rewrite", edits)
        edits += max(len(kept), len(added))
    allowed = max(1, swift_round(MAX_EDIT_RATIO * content))
    if edits > allowed:
        return Verdict(False, "edits", edits)
    return Verdict(True, "ok", edits, applied)


def swift_round(x: float) -> int:
    """Swift's `.rounded()`: half away from zero (Python's round() rounds half to even)."""
    return int(x + 0.5) if x >= 0 else -int(-x + 0.5)


# MARK: Rewrite prompt (CleanupPrompt.swift)

LANGUAGES = {"en", "nl"}
MAX_DICTIONARY_TERMS = 60
MAX_BEFORE_WORDS = 60


def reference_terms(terms: list[str], limit: int | None = None) -> list[str]:
    if limit is not None and limit <= 0:
        return []
    seen, kept = set(), []
    for term in terms:
        t = term.strip().replace("\n", " ")
        if not t or len(t) > 80 or t.lower() in seen:
            continue
        seen.add(t.lower())
        kept.append(t)
        if len(kept) == limit:
            break
    return kept


def reference_line(terms: list[str]) -> str:
    kept = reference_terms(terms)
    return "Reference: " + ", ".join(kept) + "\n" if kept else ""


def quoted(s: str) -> str:
    return '"' + s.replace("\n", " ") + '"'


def unsure_line(alternatives: list[dict]) -> str:
    spots = [quoted(a["heard"]) + " (or " + " or ".join(quoted(o) for o in a["options"]) + ")"
             for a in alternatives if a["options"]]
    return "Unsure: " + ", ".join(spots) + "\n" if spots else ""


def note_lines(terms: list[str], rewrite: bool) -> str:
    """`TermNotes.line` / `rewriteLine`: at most two notes."""
    tail = " Write that term when the text fits this; keep the heard word only when it clearly means something else." if rewrite else ""
    return "".join("Note: " + t + tail + "\n" for t in terms[:2])


def rewrite_part(text: str, before: str, alternatives: list[dict]) -> str:
    """`CleanupPrompt.part`'s text: the Before, Unsure, Note and Text lines."""
    lines = ""
    earlier = " ".join(before.split()[-MAX_BEFORE_WORDS:])
    if earlier:
        lines += "Before: " + earlier + "\n"
    lines += unsure_line(alternatives)
    notes: list[str] = []
    for a in alternatives:
        for note in a.get("notes", []):
            if note not in notes:
                notes.append(note)
    lines += note_lines(notes, rewrite=True)
    return lines + "Text: " + text.replace("\n", " ")


def rewrite_output(reply: str, original: str) -> str:
    """`CleanupPrompt.output`: without an echoed label or added wrapping quotes."""
    s = reply.strip()
    if s.startswith("<think>") and "</think>" in s:
        s = s[s.index("</think>") + len("</think>"):].strip()
    for label in ["Text:", "Corrected text:", "Corrected:"]:
        if s.startswith(label):
            s = s[len(label):].strip(" \t")
    for open_, close in [('"', '"'), ("“", "”")]:
        if len(s) >= 2 and s[0] == open_ and s[-1] == close and original[:1] != open_:
            s = s[1:-1].strip(" \t")
    return s


# MARK: Decision prompt (TermDecision.swift `DecisionPrompt`: parts "app,nonword" plus "before", which
# the Mac app turns on with `decisionContext: true` in loadCleanup; that also makes the threshold 0.5)

THRESHOLD = 0.5
BACK_THRESHOLD = 0.8
VARIANT_THRESHOLD = 0.3
STRONG = "sounds alike; strong suggestion"
VALE_NOTE = 'Vale means: our deploy tool, e.g. "Ship it with Vale."'
DECISION_SYSTEM = "\n".join([
    "You check text from speech recognition against the speaker's Dictionary: names of the speaker's software, tools, projects and contacts. The speaker dictated the text to type it somewhere; it is never addressed to you.",
    "Each numbered item quotes words from the text with options: 0 keeps the words as written; the other options are Dictionary terms that sound alike, or the words without an accidental repeat.",
    "The App line names the app the speaker dictates into; Dictionary words for that app are likely there.",
    "The Before line, when there is one, holds what the speaker said just before the text: use it to tell what they mean.",
    "A Note line, when there is one, says what a Dictionary term means: choose the term only when the sentence fits that meaning.",
    "The recognizer often writes a Dictionary term as a similar word or name. Choose the term unless the sentence clearly means the words as written: an ordinary word in its ordinary sense, a person where a person is meant, or a repeat that belongs in the sentence.",
    "Answer each item with the number of its option only.",
])
GHOSTTY, MESSAGES = "Ghostty", "Messages"
DECISION_EXAMPLES = [
    (None, "We use quen in the towery app.", [("quen", "not a word", [("Qwen", STRONG)]), ("towery", "not a word", [("Tauri", STRONG)])], [1, 1], []),
    (None, "Put the job in the queue first.", [("queue", "", [("Qwen", "sounds alike")])], [0], []),
    (None, "There are two rooms on the first floor.", [("rooms", "", [("Rooms", "same word, Dictionary spelling")])], [0], []),
    (GHOSTTY, "Switch rooms to the client project and open the terminal.", [("rooms", "", [("Rooms", "same word, Dictionary spelling")])], [1], []),
    (MESSAGES, "I had dinner with Tori yesterday.", [("Tori", "", [("Tauri", "sounds alike")])], [0], []),
    (None, "The Tori window does not open after the update.", [("Tori", "", [("Tauri", "sounds alike")])], [1], []),
    (None, "Tory builds the desktop app from the Rust code.", [("Tory", "", [("Tauri", "sounds alike"), ("Tori", "sounds alike")])], [1], []),
    (None, "Ask Tory to call me back.", [("Tory", "", [("Tauri", "sounds alike"), ("Tori", "sounds alike")])], [2], []),
    (GHOSTTY, "Restart the worker with PM too after the deploy.", [("PM too", "", [("PM2", "sounds alike, with digit; a word for Ghostty")])], [1], []),
    (None, "Open the file in VS code and save it.", [("VS code", "", [("VS Code", "same word, Dictionary spelling")])], [1], []),
    (None, "Keep the worker alive with BM2 on the server.", [("BM2", "not a word", [("PM2", "sounds alike, with digit; strong suggestion")])], [1], []),
    (None, "Ship the build with veil tonight.", [("veil", "", [("Vale", "a known mishearing of it")])], [1], [VALE_NOTE]),
    (None, "She wore a veil at the wedding.", [("veil", "", [("Vale", "a known mishearing of it")])], [0], [VALE_NOTE]),
    (None, "Check if the the old build still runs.", [("the the", "", [("the", "repeated word")])], [1], []),
    (None, "She had had enough of it.", [("had had", "", [("had", "repeated word")])], [0], []),
    (None, "Ask Gwen to check the totals.", [("Gwen", "also in the Dictionary", [("Qwen", "sounds alike")])], [0], [],
     "My colleague Gwen does the bookkeeping."),
    (None, "Then Gwen picks the right spelling.", [("Gwen", "also in the Dictionary", [("Qwen", "sounds alike")])], [1], [],
     "The language model reads every sentence after the speech recognizer."),
    (None, "Ask Kloud to summarize the logs.", [("Kloud", "not a word", [("Claude", STRONG)])], [1], []),
    (None, "The Lara Vel queue is stuck again.", [("Lara Vel", "", [("Laravel", STRONG)])], [1], []),
    (MESSAGES, "Gwen sent the photos from the trip.", [("Gwen", "also in the Dictionary", [("Qwen", "sounds alike")])], [0], []),
]


def decision_items(items: list[tuple]) -> str:
    """Without hints (the default parts): `1. "Quen": 0 Quen, 1 Qwen`."""
    lines = []
    for i, (heard, _note, options) in enumerate(items):
        listed = ["0 " + heard] + [f"{j + 1} {o[0]}" for j, o in enumerate(options)]
        lines.append(f"{i + 1}. " + quoted(heard) + ": " + ", ".join(listed))
    return "\n".join(lines)


def decision_user(text: str, items: list[tuple], app: str | None = None, notes: list[str] | None = None,
                  before: str = "") -> str:
    app_line = "App: " + app + "\n" if app else ""
    earlier = " ".join(before.split()[-MAX_BEFORE_WORDS:])
    before_line = "Before: " + earlier + "\n" if earlier else ""
    return app_line + before_line + note_lines(notes or [], rewrite=False) + "Text: " + text.replace("\n", " ") + "\n" + decision_items(items)


def answer_prefix(index: int) -> str:
    return ("" if index == 0 else "\n") + f"{index + 1}: "


# MARK: Units (mac/app/Core/Sources/OperatorCore/Dictation/UnitSymbols.swift)

def _symbols() -> dict[str, str]:
    result: dict[str, str] = {}

    def add(word: str, symbol: str) -> None:
        result[word] = symbol
        result[word + "s"] = symbol
    for prefix, symbol in [("", ""), ("kilo", "k"), ("mega", "M"), ("giga", "G"), ("tera", "T"), ("peta", "P"),
                           ("kibi", "Ki"), ("mebi", "Mi"), ("gibi", "Gi"), ("tebi", "Ti")]:
        add(prefix + "byte", symbol + "B")
        if prefix:
            add(prefix + "bit", symbol + "bit")
    for word, symbol in [("nanosecond", "ns"), ("microsecond", "µs"), ("millisecond", "ms"),
                         ("millimeter", "mm"), ("centimeter", "cm"), ("meter", "m"), ("kilometer", "km"),
                         ("millimetre", "mm"), ("centimetre", "cm"), ("metre", "m"), ("kilometre", "km"),
                         ("milligram", "mg"), ("gram", "g"), ("kilogram", "kg"),
                         ("milliliter", "mL"), ("liter", "L"), ("millilitre", "mL"), ("litre", "L"),
                         ("watt", "W"), ("kilowatt", "kW"), ("megawatt", "MW"), ("volt", "V"), ("millivolt", "mV")]:
        add(word, symbol)
    for word, symbol in [("hertz", "Hz"), ("kilohertz", "kHz"), ("megahertz", "MHz"), ("gigahertz", "GHz")]:
        result[word] = symbol
    return result


SYMBOLS = _symbols()
# ICU's \p{L}\p{N}_ is Python's \w; \p{L}\p{N} is [^\W_]; \p{L} is [^\W\d_].
_UNIT_WORDS = "|".join(re.escape(w) for w in sorted(SYMBOLS))
_UNIT_END = r"(?![\w'’/\\^−-]|\.[^\W_]|[ \t]+(?:per|squared|cubed|square|cubic|hours?|seconds?|minutes?)\b)"
_PERCENT_END = r"(?![\w'’/\\^−-]|\.[^\W_])"
_NUMBER = r"[+−-]?(?:[0-9]+(?:[.,][0-9]+)*|[.,][0-9]+)(?:[eE][+−-]?[0-9]+)?"
UNITS = re.compile(r"(?<![\w./\\,+−-])(" + _NUMBER + r")[ \t ]+(" + _UNIT_WORDS + ")" + _UNIT_END, re.I)
PERCENT = re.compile(r"(?<![\w./\\,+−-])(" + _NUMBER + r")[ \t ]+per[ \t]?cent" + _PERCENT_END, re.I)
ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = {"twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90}
SCALES = {"thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000}
_NUMBER_WORD = "(?:" + "|".join(ONES + sorted(TENS) + sorted(SCALES) + ["hundred", "a", "and", "point"]) + ")"
NUMBER_WORDS = re.compile(r"(?<![\w'’./\\-])(" + _NUMBER_WORD + r"(?:(?:[ \t]+|-)" + _NUMBER_WORD + r")*)(?=[ \t ]+(?:"
                          + _UNIT_WORDS + ")" + _UNIT_END + r"|[ \t ]+per[ \t]?cent" + _PERCENT_END + ")", re.I)
UNIT_PROTECTED = re.compile(r"`[^`]*(?:`|$)|\"[^\"]*(?:\"|$)|“[^”]*(?:”|$)|‘(?:[^’]|(?<=[^\W\d_])’(?=[^\W\d_]))*(?:’|$)"
                            r"|(?<![^\W_])'(?:[^']|(?<=[^\W\d_])'(?=[^\W\d_]))*(?:'|$)|(?:https?://|www\.)\S+|(?m:^[ \t]{4,}[^\n]*)", re.S)


def number_value(words: list[str]) -> str | None:
    """`UnitSymbols.value`: the digits of number words, or None when they are not one number."""
    total = group = 0
    last, last_scale, decimals = "", float("inf"), None
    for index, word in enumerate(words):
        nxt = words[index + 1] if index + 1 < len(words) else None
        if decimals is not None:
            if word not in ONES or ONES.index(word) >= 10:
                return None
            decimals += str(ONES.index(word))
        elif word == "a":
            if not (index == 0 and nxt is not None and (nxt == "hundred" or nxt in SCALES)):
                return None
            group = 1
        elif word == "and":
            if not ((last == "hundred" or last in SCALES) and nxt is not None and (nxt in ONES or nxt in TENS)):
                return None
        elif word == "point":
            if not (last and last != "and" and nxt is not None):
                return None
            decimals = ""
        elif word in ONES:
            small = ONES.index(word)
            if not (not last or last in ("a", "and", "hundred") or last in SCALES or (last in TENS and 0 < small < 10)):
                return None
            group += small
        elif word in TENS:
            if group % 100 != 0:
                return None
            group += TENS[word]
        elif word == "hundred":
            if not (0 < group < 100):
                return None
            group *= 100
        elif word in SCALES:
            scale = SCALES[word]
            if not (group > 0 and scale < last_scale):
                return None
            total += group * scale
            group = 0
            last_scale = scale
        else:
            return None
        last = word
    if not last or last in ("and", "a") or decimals == "":
        return None
    return str(total + group) + ("." + decimals if decimals is not None else "")


def _keep_index(run: str, count: int) -> int:
    seen, in_word = 0, False
    for index, c in enumerate(run):
        separator = c in " \t-"
        if not separator and not in_word:
            if seen == count:
                return index
            seen += 1
        in_word = not separator
    return len(run)


def _replace(pattern: re.Pattern, text: str, with_) -> str:
    excluded = [m.span() for m in UNIT_PROTECTED.finditer(text)]
    out = text
    for m in reversed(list(pattern.finditer(text))):
        if any(a < m.end() and b > m.start() for a, b in excluded):
            continue
        replacement = with_(m)
        if replacement is not None:
            out = out[:m.start()] + replacement + out[m.end():]
    return out


# Standalone cardinals and exact thousands (UnitSymbols.swift, the maintainer's installed build 5ceb17f).
_CARDINAL_WORD = "(?:" + "|".join(ONES + sorted(TENS) + sorted(SCALES) + ["hundred", "a", "point"]) + ")"
_CARDINAL_SEP = r"(?:[ \t]+|-|(?:(?<=hundred)|(?<=thousand)|(?<=million)|(?<=billion))[ \t]+and[ \t]+)"
CARDINALS = re.compile(r"(?<![\w'’./\\,@#+−-])" + _CARDINAL_WORD + "(?:" + _CARDINAL_SEP + _CARDINAL_WORD + ")*"
                       + r"(?![\w'’@/\\−-]|\.[^\W_])", re.I)
QUANTITIES = re.compile(r"(?<![\w'’./\\,:@#+−-])" + _NUMBER + r"(?![\w'’@/\\−-]|[.:][^\W_]|,[0-9])")
INTEGER = re.compile(r"^(?:[1-9][0-9]*|[1-9][0-9]{0,2}(?:,[0-9]{3})+)$")
_MONTHS = "january|february|march|april|may|june|july|august|september|october|november|december"
IDENTIFIER_BEFORE = re.compile(
    r"\b(?:version|model|build|serial|account|phone|telephone|call|pin|id|identifier|code|zip|postal|port|invoice|order|"
    r"reference|ticket|issue|room|flight|route|chapter|page|section|year|since|during|catch|" + _MONTHS
    + r")(?:[ \t]+(?:number|no\.?|id|code))?[ \t:#=]*$", re.I)
_TECHNICAL_WORDS = "|".join(re.escape(w) for w in sorted(list(SYMBOLS) + list(SYMBOLS.values()) + [
    "percent", "per", "cent", "seconds", "second", "minutes", "minute", "hours", "hour", "days", "day", "rpm", "dpi",
    "fps", "degrees"]))
TECHNICAL_AFTER = re.compile(r"^[ \t ]*(?:[%‰°]|(?:" + _TECHNICAL_WORDS + r")(?![^\W\d_]))", re.I)
_BEFORE_FIELD = re.compile(r"[0-9][ \t()]+$|[=<>][ \t]*$")
_AFTER_FIELD = re.compile(r"^[ \t()]+[0-9]|^[ \t]*(?:(?:of[ \t]+)?(?:" + _MONTHS + r")|AD|BC|BCE|CE)\b", re.I)


def _is_quantity(m: re.Match) -> bool:
    """`UnitSymbols.isQuantity`: context labels and adjoining numeric fields make it ambiguous."""
    before, after = m.string[:m.start()], m.string[m.end():]
    return not IDENTIFIER_BEFORE.search(before) and not _BEFORE_FIELD.search(before) and not _AFTER_FIELD.search(after)


def _standalone(m: re.Match, spoken_punctuation: bool = False) -> str | None:
    words = [w for w in re.split(r"[ \t-]", m[0].lower()) if w]
    # Bare single-digit words often serve as pronouns/idioms; articles remain prose.
    if words[0] == "a" or (len(words) == 1 and words[0] in ONES[:10]) or "point" in words:
        return None
    digits = number_value(words)
    if digits is None or not digits.isdigit() or 1000 <= int(digits) <= 2999 or not _is_quantity(m):
        return None
    # A number word beside a spoken mark stays a word, so the mark never joins it ("five dash six").
    if spoken_punctuation and (MARK_WORD_BEFORE.search(m.string[:m.start()]) or MARK_WORD_AFTER.match(m.string, m.end())):
        return None
    return digits


def _thousands(m: re.Match, spoken_punctuation: bool = False) -> str | None:
    digits = m[0]
    if not INTEGER.match(digits):
        return None
    amount = int(digits.replace(",", ""))
    if amount < 3000 or amount % 1000 or not _is_quantity(m) or TECHNICAL_AFTER.match(m.string[m.end():]):
        return None
    if spoken_punctuation and (MARK_WORD_BEFORE.search(m.string[:m.start()]) or MARK_WORD_AFTER.match(m.string, m.end())):
        return None
    return f"{amount // 1000}K"


def format_units(text: str, units: bool = True, spoken_punctuation: bool = True) -> str:
    """`UnitSymbols.format`. `units`: Settings → Abbreviate units (on by default). `spoken_punctuation`: Settings →
    Spoken punctuation (on by default): "dot" versions, slash, dash, colon, comma, backslash, underscore."""
    if not units:
        return slashes(marks(versions(text))) if spoken_punctuation else text
    def digits(m):
        run = m[1]
        words = [w for w in re.split(r"[ \t-]", run.lower()) if w]
        start = next((i for i in range(len(words)) if number_value(words[i:]) is not None), None)
        if start is None or (start > 0 and words[start - 1] == "point"):
            return None
        return run[:_keep_index(run, start)] + number_value(words[start:])
    text = _replace(NUMBER_WORDS, text, digits)
    text = _replace(PERCENT, text, lambda m: m[1] + "%")
    text = _replace(UNITS, text, lambda m: m[1] + " " + SYMBOLS[m[2].lower()] if m[2].lower() in SYMBOLS else None)
    text = _replace(CARDINALS, text, lambda m: _standalone(m, spoken_punctuation))
    # Versions before the quantity pass, so "1 dot 0 dot 3000" never becomes "1.0 dot 3K". Marks after the digit runs
    # ("8 0 0 dash 5 5 5" → "800-555"); a number beside a spoken mark never becomes K ("3000 dash 4000").
    if spoken_punctuation:
        text = versions(text)
    text = _replace(QUANTITIES, text, lambda m: _thousands(m, spoken_punctuation))
    text = digit_runs(text)
    return slashes(marks(text)) if spoken_punctuation else text


# Versions (before the quantity pass), digit runs and slashes (after it, so their digits never become K); UnitSymbols.swift

_COMPONENT = (r"(?:[0-9]+(?:\.[0-9]+)*|(?:" + "|".join(sorted(TENS)) + ")(?:[ -](?:" + "|".join(ONES[1:10]) + r"))?\b|(?:"
              + "|".join(ONES) + r")\b)")
VERSION = re.compile(r"(?<![\w'’./\\@#+−-])(?>(v(?=[0-9]))?" + _COMPONENT + r"(?:[ \t]+dot[ \t]+" + _COMPONENT + ")+)"
                     + r"(?![\w'’@/\\−-]|\.[^\W_])", re.I)
_VERSION_DOT = re.compile(r"[ \t]+dot[ \t]+", re.I)
_DOTTED_DIGITS = re.compile(r"[0-9]+(?:\.[0-9]+)*")
# A version whose start the lookbehind refused ("Qwen3 dot 5 dot 4") must not format its tail ("5 dot 4").
_DOT_BEFORE = re.compile(r"\bdot[ \t]+$", re.I)


def versions(text: str) -> str:
    """"zero dot five dot six" / "0 dot 5 dot 6" / "v0 dot 5 dot 6" → "0.5.6" / "v0.5.6". Atomic, so a version that
    runs into a suffix ("0 dot 5 dot 6-rc1") stays whole instead of half formatted."""
    def join(m):
        if _DOT_BEFORE.search(m.string[:m.start()]):
            return None
        prefix = m[1] or ""
        digits = []
        for part in _VERSION_DOT.split(m[0][len(prefix):]):
            if _DOTTED_DIGITS.fullmatch(part):
                digits.append(part)
                continue
            value = number_value([w for w in re.split(r"[ -]", part.lower()) if w])
            if value is None:
                return None
            digits.append(value)
        return prefix + ".".join(digits)
    return _replace(VERSION, text, join)


# Digits (also grouped "1,000") or number words; atomic, so a run that ends in a number it cannot join stays whole.
_RUN_TOKEN = r"(?:[0-9]+(?:[.,][0-9]+)*|(?:" + "|".join(ONES + sorted(TENS) + ["hundred"] + sorted(SCALES)) + r")\b)"
NUMBER_RUN = re.compile(r"(?<![\w'’./\\@#+−-])(?>" + _RUN_TOKEN + r"(?:,?[ \t]+" + _RUN_TOKEN + ")+)"
                        + r"(?![\w'’@/\\−-]|\.[^\W_]|,[0-9])", re.I)
# After a comma-separated run: more list items ("1, 2, 4, 8, and 16") or a unit ("1, 2, 4, 8 GB") make it a list,
# but not a second digit run ("6, 7, 5, 6 and 6, 7, 7, 1").
_LIST_DIGIT = r"(?:[0-9](?![0-9]|[.,][0-9])|(?:" + "|".join(ONES[:10]) + r")\b)"
_LIST_AFTER = re.compile(r"^,?[ \t]+(?:and|or)[ \t]+(?!" + _LIST_DIGIT + r"(?:,?[ \t]+" + _LIST_DIGIT + r"){2,})(?:[0-9]|(?:"
                         + "|".join(ONES + sorted(TENS)) + r")\b)", re.I)
# Between the tokens of a run: "1,5, 2,5" splits into "1,5" and "2,5", never at a decimal comma.
_RUN_SEPARATOR = re.compile(r",?[ \t]+")


def digit_runs(text: str) -> str:
    """Digits spoken one by one ("seven five three two", "six, seven, five, six") → "7532". Only runs of single
    digits: at least three without commas or four with them, and never a counting run ("one, two, three, four",
    "three two one"). "five, five, two" stays a list."""
    def join(m):
        digits = []
        for token in _RUN_SEPARATOR.split(m[0].lower()):
            if token in ONES[:10]:
                digits.append(ONES.index(token))
            elif len(token) == 1 and token.isascii() and token.isdigit():
                digits.append(int(token))
            else:
                return None
        if len(digits) < (4 if "," in m[0] else 3):
            return None
        after = m.string[m.end():]
        if "," in m[0] and (_LIST_AFTER.match(after) or TECHNICAL_AFTER.match(after)):
            return None
        steps = {b - a for a, b in zip(digits, digits[1:])}
        if steps in ({1}, {-1}):
            return None
        return "".join(map(str, digits))
    return _replace(NUMBER_RUN, text, join)


SLASH = re.compile(r"(?<![\w'’])([^\W_]+(?:[_-][^\W_]+)*)(?:,?[ \t]+slash,?|(slash)|/[ \t]*slash)[ \t]+(?!slash\b)(?=([^\W_]+))",
                   re.I)
_SENTENCE_START = re.compile(r"(?:^|[.!?:;\n][ \t]*)$")
SLASH_KEEPS = set("""a an the this that these those my your our their his her its no any each every one type typed typing
press pressed hit use used using with without forward back double single trailing leading of to in on at for by from as
is are was were be i you we they he she it who will would can could should must might may did do does not just via
slash or and but if when so then""".split())
# Words after "slash" that make it a noun or verb: "slash command", "slash the budget".
SLASH_KEEPS_AFTER = set("command commands character characters key keys the a an my our your their its".split())


def slashes(text: str) -> str:
    """"feature slash login" → "feature/login", "sign-in slash sign-up" → "sign-in/sign-up"; also the recognizer's
    "endpointslash operations", "operations/slash families" and cleanup's "virtualization, slash container". Words
    around "slash" that make it a noun or verb keep it ("add slash commands", "or slash the", "don't slash prices"),
    and so does a comma after a sentence's first word ("Yes, slash commands", "VMs, slash containers")."""
    def join(m):
        if "," in m[0] and _SENTENCE_START.search(m.string[:m.start()]):
            return None
        # "backslash" is its own mark (`marks`); prose "a backslash here" is not "a back/here".
        if m[2] and m[1].lower().endswith("back"):
            return None
        word, right = m[1].lower(), m[3].lower()
        if right in SLASH_KEEPS_AFTER:
            return None
        # "and slash or" is the one conjunction pair that means "and/or".
        if word in SLASH_KEEPS and not (word == "and" and right == "or"):
            return None
        return m[1] + "/"
    return _replace(SLASH, text, join)


_MARK_TOKEN = r"[^\W_]+(?:[_\-/.:\\][^\W_]+)*"
MARK = re.compile(r"(?<![\w'’./:\\-])(" + _MARK_TOKEN + r")[ \t]+(dash|colon|comma|backslash|underscore)[ \t]+"
                  r"(?!(?:dash|colon|comma|backslash|underscore|slash)\b)(?=(" + _MARK_TOKEN + "))", re.I)
MARK_SYMBOLS = {"dash": "-", "colon": ":", "comma": ",", "backslash": "\\", "underscore": "_"}
# Words before a mark that keep it prose even beside a number: "Now colon 5", "one dash 2", "to underscore 3".
MARK_KEEPS = SLASH_KEEPS | set("""dash colon comma backslash underscore now em en m n semi mad add added adding insert put remove removed delete need
needs want missing extra like also here there me him us them""".split())
MARK_WORD_BEFORE = re.compile(r"\b(?:dash|colon|comma|backslash|underscore)[ \t]+$", re.I)
MARK_WORD_AFTER = re.compile(r"[ \t]+(?:dash|colon|comma|backslash|underscore)\b", re.I)
_BARE_NUMBER = re.compile(r"[0-9]+")
_CODE_SHAPE = re.compile(r"[_/.:\\]")
_MARK_NUMBER_WORDS = set(ONES) | set(TENS) | set(SCALES) | {"hundred", "point", "and"}


def _is_number_word(token: str) -> bool:
    """"five", "twenty-one", "thousand", "point": a spoken number word (hyphenated compounds too)."""
    return all(part in _MARK_NUMBER_WORDS for part in token.lower().split("-"))


def marks(text: str) -> str:
    """`UnitSymbols.marks`: dash, colon, comma, backslash, underscore, joined without spaces between two tokens. One
    rule for every mark: it joins only when the right side is a number or a code token, or the left side is a code
    token ("5 dash 6" → "5-6", "base colon 5" → "base:5", "127.0.0.1 colon 3000" → "127.0.0.1:3000"). A code token
    has `_ / . : \\`; a hyphen, a digit+letter mix or a number alone on the left is not one ("40-yard dash time",
    "python3 dash m", "stage 4 colon cancer"). comma joins only two numbers ("3 comma 5"). Two plain words never join
    ("foo backslash bar", "my underscore var"), and commas around a mark keep it prose. Chains join step by step:
    "user underscore id colon 5" → "user underscore id:5" → "user_id:5".
    A spoken number word on either side never joins ("nine colon thirty", "page twenty-one dash twenty-two"); the
    number passes leave a word beside a mark as a word, so no word+digit hybrid appears."""

    def join(m):
        left, name, right = m[1], m[2].lower(), m[3]
        left_number, right_number = bool(_BARE_NUMBER.fullmatch(left)), bool(_BARE_NUMBER.fullmatch(right))
        if _is_number_word(left) or _is_number_word(right):
            return None
        if name == "comma":
            if not (left_number and right_number):
                return None
        else:
            if not (right_number or _CODE_SHAPE.search(right) or _CODE_SHAPE.search(left)):
                return None
            if left.lower() in MARK_KEEPS:
                return None
        return left + MARK_SYMBOLS[name]
    # Each pass may make a neighbor a code token ("id:5"); a chain settles in a few passes.
    for _ in range(8):
        joined = _replace(MARK, text, join)
        if joined == text:
            break
        text = joined
    return text


# MARK: Profanity filter (ProfanityFilter.swift; Settings → Profanity filter, off by default)

PROFANITY = {
    "en": [("for fuck's sake", ""), ("for fuck’s sake", ""), ("the fuck", ""),
           ("fucked up", "messed up"), ("fuck up", "mess up"), ("bullshit", "nonsense"),
           ("fucking", ""), ("motherfucking", ""), ("goddamn", ""), ("goddamned", ""),
           ("damn it", ""), ("dammit", ""), ("damned", ""), ("damn", ""),
           ("fuck", ""), ("shit", "mess"), ("shitty", "poor")],
    "nl": [("godverdomme", ""), ("godverdomst", ""), ("verdomme", ""), ("verdorie", ""),
           ("verdomde", ""), ("fucking", ""), ("fuck", ""), ("bullshit", "onzin"),
           ("kutmelding", "melding"), ("klotefout", "fout"), ("kut", ""), ("klote", ""), ("shit", "rotzooi")],
    "fr": [("putain de", ""), ("putains de", ""), ("putain", ""), ("bordel de merde", ""),
           ("bordel", ""), ("merde", "désordre")],
    "de": [("diesen Scheiß", "das"), ("den Scheiß", "das"), ("verdammter", ""),
           ("verdammte", ""), ("verdammtes", ""), ("verdammt", ""), ("Scheiße", "Mist"), ("Scheiß", "Mist")],
    "es": [("esta mierda de", "este"), ("una mierda", "un desastre"), ("puto", ""),
           ("puta", ""), ("putos", ""), ("putas", ""), ("joder", ""), ("coño", ""), ("mierda", "desastre")],
    "pt": [("porra", ""), ("caralho", ""), ("maldito", ""), ("maldita", ""), ("merda", "confusão")],
    "it": [("cazzo di", ""), ("cazzo", ""), ("porca miseria", ""), ("fottuto", ""),
           ("fottuta", ""), ("merda", "pasticcio")],
    "ar": [("اللعين", ""), ("اللعينة", ""), ("الملعون", ""), ("الملعونة", "")],
    "ja": [("クソ", ""), ("くそったれ", ""), ("くそ", "")],
    "zh": [("他妈的", ""), ("他媽的", ""), ("他娘的", "")],
    "ko": [("씨발", ""), ("씨팔", "")],
    "el": [("γαμημένος", ""), ("γαμημένη", ""), ("γαμημένο", ""), ("γαμώτο", "")],
    "pl": [("kurwa", ""), ("kurwa mać", ""), ("pierdolony", ""), ("pierdolona", ""), ("pierdolone", "")],
    "vi": [("đụ má", ""), ("địt mẹ", ""), ("đéo", "không")],
    "hi": [("साला", ""), ("साली", "")],
    "ru": [("блядь", ""), ("блять", ""), ("сука", ""), ("ёбаный", ""), ("ебаный", "")],
    "uk": [("блядь", ""), ("блять", ""), ("сука", ""), ("їбаний", "")],
    "tr": [("amına koyayım", ""), ("siktir", ""), ("siktiğimin", "")],
    "sv": [("för fan", ""), ("jävla", ""), ("jävlar", ""), ("helvete", "")],
    "da": [("for fanden", ""), ("fandens", ""), ("for helvede", "")],
    "no": [("for faen", ""), ("faen", ""), ("jævla", "")],
    "fi": [("vittu", ""), ("perkele", ""), ("saatana", "")],
    "cs": [("kurva", ""), ("zasraný", ""), ("zasraná", ""), ("zasrané", "")],
    "hu": [("baszd meg", ""), ("bazdmeg", ""), ("kibaszott", "")],
    "ro": [("futu-i", ""), ("futuți", "")],
    "id": [("bangsat", ""), ("bajingan", "")],
}
_PROFANITY_RULES = {lang: [(re.compile(re.escape(a), re.I), b, any(0x3040 <= ord(c) <= 0x30FF or 0x4E00 <= ord(c) <= 0x9FFF for c in a))
                           for a, b in sorted(entries, key=lambda e: -len(e[0]))] for lang, entries in PROFANITY.items()}
PROFANITY_PROTECTED = re.compile(
    r"`[^`]*(?:`|$)|\"[^\"]*(?:\"|$)|„[^“]*(?:“|$)|“[^”]*(?:”|$)|«[^»]*(?:»|$)|「[^」]*(?:」|$)|『[^』]*(?:』|$)"
    r"|‘(?:[^’]|(?<=[^\W\d_])’(?=[^\W\d_]))*(?:’|$)|(?<![^\W_])'(?:[^']|(?<=[^\W\d_])'(?=[^\W\d_]))*(?:'|$)"
    r"|(?:https?://|www\.)\S+|[\w./-]*[/@_][\w./@-]+", re.S)


def _boundary(c: str) -> bool:
    return c.isalnum() or c == "_" or unicodedata.category(c).startswith("M")


def profanity_clean(source: str, language: str, terms: list[str] | None = None) -> str:
    """`ProfanityFilter.clean`: known swear words out mechanically, outside quotes, code and Dictionary words."""
    from .cleanup_terms import matches
    language = (language.lower().split("-") or [language])[0]
    rules = _PROFANITY_RULES.get(language)
    if rules is None:
        return source
    literals = [m.span() for m in PROFANITY_PROTECTED.finditer(source)]
    for term in terms or []:
        literals += matches(term, source, True)
    edits: list[tuple[tuple[int, int], str]] = []
    for expression, replacement, unspaced in rules:
        pos = 0
        while pos <= len(source):
            m = expression.match(source, pos) if pos < len(source) else None
            if m is None or (not unspaced and ((m.start() > 0 and _boundary(source[m.start() - 1]))
                                               or (m.end() < len(source) and _boundary(source[m.end()])))):
                pos += 1
                continue
            span = m.span()
            pos = m.end()
            if any(a < span[1] and span[0] < b for a, b in literals + [e[0] for e in edits]):
                continue
            text = replacement
            if source[span[0]].isupper() and text:
                text = text[:1].upper() + text[1:]
            edits.append((span, text))
    if not edits:
        return source
    result = source
    for (start, end), replacement in sorted(edits, key=lambda e: -e[0][0]):
        current = result
        a, b = start, end
        if not replacement:
            left, right = start, end
            while left > 0 and current[left - 1] == " ":
                left -= 1
            while right < len(current) and current[right] == " ":
                right += 1
            if left > 0 and current[left - 1] in ",;:" and (right == len(current) or current[right] in ".!?。！？"):
                a, b = left - 1, right
            elif start == 0:
                while right < len(current) and current[right] in ",.!?;: ":
                    right += 1
                a, b = 0, right
            elif right == len(current) or current[right] in ".!?。！？":
                a, b = left, right
            elif current[start - 1] == " ":
                a, b = start, right
        result = current[:a] + replacement + current[b:]
    text = result.strip()
    if any(span[0] == 0 and not r for span, r in edits) and source[:1].isupper():
        text = text[:1].upper() + text[1:]
    return text if any(c.isalpha() or c.isnumeric() for c in text) else ""


def profanity_reference(reference: str, language: str) -> str:
    return reference + "Language: " + "".join(c for c in language[:32] if c.isalpha() or c == "-") + "\n"


def rewrite_system(profanity: bool = False) -> str:
    """`CleanupPrompt.fixedPrefix`'s instructions, with the profanity filter's additions."""
    if not profanity:
        return PROMPT["system"]
    return (PROMPT["system"].replace("(English or Dutch)", "(use Language)")
            + "\nKnown profanity has already been removed mechanically. Repair any resulting grammar with the smallest possible"
              " changes. Preserve criticism and frustration; do not add politeness or swear words. Keep Reference spellings"
              " already present in Text.")
