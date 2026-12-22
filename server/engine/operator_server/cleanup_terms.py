"""The Mac's Dictionary proposals, ported to Python: TermFix.swift, TermShortlist.swift,
TermNotes.swift, TermDecision.swift (proposals, settle, replaceStrong, choose),
Alternatives.present and Vocabulary's common-word checks. Exact ports: see cleanup_text.py.

Text positions are code point offsets; the Swift code uses String indexes and Character counts,
which agree for the NFC text the speech model writes.
"""
from __future__ import annotations

import functools
import json
import unicodedata
from dataclasses import dataclass, field

from .cleanup_text import DATA, guard_key, guard_letters, guard_words

# MARK: Common words (Vocabulary.swift; English and Dutch, as the Mac's isCommon/isVeryCommon)

_COMMON = json.loads((DATA / "common-words.json").read_text())
_STOP = json.loads((DATA / "stopwords.json").read_text())
STOP_WORDS = set(_STOP["en"]) | set(_STOP["nl"])
COMMON_WORDS = set(_COMMON["en"]) | set(_COMMON["nl"])
RANKS: dict[str, int] = {}
for _lang in ("en", "nl"):
    for _i, _w in enumerate(_COMMON[_lang]):
        if _i < 5000 and _w not in RANKS:
            RANKS[_w] = _i
SUFFIXES = [("ies", ["y"]), ("es", ["", "e"]), ("s", [""]), ("ing", ["", "e"]), ("ed", ["", "e"]), ("en", [""])]


@functools.lru_cache(maxsize=65536)
def is_common(word: str) -> bool:
    key = word.casefold()
    if key in STOP_WORDS or key in COMMON_WORDS:
        return True
    for suffix, replacements in SUFFIXES:
        if len(key) > len(suffix) + 2 and key.endswith(suffix):
            stem = key[:-len(suffix)]
            if any(stem + r in COMMON_WORDS for r in replacements):
                return True
    return False


@functools.lru_cache(maxsize=65536)
def is_very_common(word: str) -> bool:
    key = word.casefold()
    return key in STOP_WORDS or key in RANKS


# MARK: TermFix.swift

SOFT = set("eiy")
VOWELISH = set("aeiouywh")
ALIKE_FIRST = {"d": "t", "t": "d", "b": "p", "p": "b", "g": "k", "k": "g", "v": "f", "f": "v", "z": "s", "s": "z"}


def letter_or_number(c: str) -> bool:
    return c.isalpha() or c.isnumeric()


@functools.lru_cache(maxsize=65536)
def letters(s: str) -> str:
    """Lowercase letters and digits without accents ("Fork-smith" → "forksmith")."""
    s = "".join(unicodedata.normalize("NFKC", c) if 0xFF01 <= ord(c) <= 0xFF5E else c for c in s)
    s = "".join(c for c in unicodedata.normalize("NFD", s) if unicodedata.category(c) != "Mn")
    s = unicodedata.normalize("NFC", s).casefold().lower()
    return "".join(c for c in s if letter_or_number(c))


@functools.lru_cache(maxsize=65536)
def skeleton(w: str) -> str:
    out: list[str] = []
    i, n = 0, len(w)
    while i < n:
        c = w[i]
        nxt = w[i + 1] if i + 1 < n else None
        step = 1
        if c == "p" and nxt == "h":
            add, step = ["f"], 2
        elif c == "c" and nxt == "k":
            add, step = ["k"], 2
        elif (c == "c" or c == "s") and nxt == "h":
            add, step = ["x"], 2
        elif c == "t" and nxt == "h":
            add, step = ["0"], 2
        elif c == "q":
            add, step = ["k"], 2 if nxt == "u" else 1
        elif c == "c":
            add = ["s" if nxt is not None and nxt in SOFT else "k"]
        elif c == "g":
            add = ["j" if nxt is not None and nxt in SOFT else "k"]
        elif c == "k":
            add = ["k"]
        elif c == "x":
            add = ["k", "s"]
        elif c in "zs":
            add = ["s"]
        elif c in "dt":
            add = ["t"]
        elif c in "bp":
            add = ["p"]
        elif c in "vf":
            add = ["f"]
        elif c in VOWELISH:
            add = ["a"] if i == 0 and c not in "hw" else []
        else:
            add = [c]
        for a in add:
            if not out or out[-1] != a:
                out.append(a)
        i += step
    return "".join(out)


def sound_similarity(a: str, b: str) -> float:
    if not a or not b:
        return 0.0
    cost = lambda c: 0.5 if c in VOWELISH else 1.0
    previous = [0.0]
    for c in b:
        previous.append(previous[-1] + cost(c))
    for x in a:
        row = [previous[0] + cost(x)]
        for j, y in enumerate(b):
            substitute = 0.0 if x == y else (0.5 if x in VOWELISH and y in VOWELISH else 1.0)
            row.append(min(previous[j] + substitute, previous[j + 1] + cost(x), row[j] + cost(y)))
        previous = row
    return 1 - previous[len(b)] / max(len(a), len(b))


def distance(a: str, b: str) -> int:
    previous = list(range(len(b) + 1))
    for i, x in enumerate(a):
        row = [i + 1]
        for j, y in enumerate(b):
            row.append(min(previous[j] + (0 if x == y else 1), previous[j + 1] + 1, row[j] + 1))
        previous = row
    return previous[len(b)]


@dataclass
class FixTerm:
    text: str
    letters: str
    key: str
    words: int
    digits: bool


def fix_terms(words: list[str]) -> list[FixTerm]:
    seen, out = set(), []
    for raw in words:
        text = " ".join(raw.split())
        l = letters(text)
        count = len(text.split(" ")) if text else 0
        if len([c for c in l if c.isalpha()]) < 3 or count > 3 or l in seen:
            continue
        seen.add(l)
        out.append(FixTerm(text, l, skeleton(l), count, any(c.isnumeric() for c in l)))
    return out


def short_terms(words: list[str]) -> list[tuple[str, str]]:
    out = []
    for raw in words:
        text = raw.strip(" \t")
        l = letters(text)
        if (" " not in text and 2 <= len(l) <= 6 and l[:1].isalpha() and any(c.isnumeric() for c in l)
                and len([c for c in l if c.isalpha()]) < 3 and all(letter_or_number(c) for c in text)):
            out.append((text, l))
    return out


def short_match(word: str, shorts: list[tuple[str, str]]) -> str | None:
    if not shorts or not all(letter_or_number(c) for c in word):
        return None
    l = letters(word)
    if not any(c.isnumeric() for c in l) or not l or any(s[1] == l for s in shorts):
        return None
    first = l[0]
    return next((t for t, sl in shorts if len(sl) == len(l) and sl[1:] == l[1:] and ALIKE_FIRST.get(first) == sl[:1]), None)


@dataclass
class Word:
    start: int
    end: int
    text: str


def word_char(c: str) -> bool:
    return letter_or_number(c)


def fix_words(text: str) -> list[Word]:
    """`TermFix.words`: letters and digits with inner apostrophes or hyphens (marks stay in the word)."""
    out: list[Word] = []
    i, n = 0, len(text)
    while i < n:
        if not word_char(text[i]):
            i += 1
            continue
        j = i + 1
        while j < n:
            c = text[j]
            if word_char(c) or unicodedata.category(c) in ("Mn", "Mc", "Me"):
                j += 1
                continue
            if c in "'’-" and j + 1 < n and word_char(text[j + 1]):
                j += 1
                continue
            break
        out.append(Word(i, j, text[i:j]))
        i = j
    return out


def inside_sentence(text: str, start: int) -> bool:
    for c in reversed(text[:start]):
        if not c.isspace() and c not in "\"'“‘(":
            return c not in ".!?:\n"
    return False


@dataclass
class FixMatch:
    start: int
    end: int
    replacement: str
    heard: str
    term: str


def fix_matches(text: str, dictionary: list[str], very_common=is_very_common) -> list[FixMatch]:
    """`TermFix.matches`: spans that match a Dictionary word (proposals only)."""
    terms = fix_terms(dictionary)
    shorts = short_terms(dictionary)
    if not terms and not shorts:
        return []
    exact = {t.letters for t in terms}
    words = fix_words(text)
    out: list[FixMatch] = []
    i = 0
    while i < len(words):
        term = short_match(words[i].text, shorts)
        if term is not None:
            out.append(FixMatch(words[i].start, words[i].end, term, words[i].text, term))
            i += 1
            continue
        matched = False
        for k in range(min(3, len(words) - i), 0, -1):
            span = words[i:i + k]
            if k > 1 and not all(all(c == " " for c in text[a.end:b.start]) for a, b in zip(span, span[1:])):
                continue
            inside = inside_sentence(text, span[0].start)
            name = k == 1 and inside and span[0].text[:1].isupper() and very_common is not None and not very_common(span[0].text)
            found = _fix_match(span, terms, exact, name)
            if found is None:
                continue
            term_, suffix = found
            start, end = span[0].start, span[-1].end
            heard = text[start:end]
            replacement = term_.text + suffix
            if replacement != heard:
                out.append(FixMatch(start, end, replacement, heard, term_.text))
            i += k
            matched = True
            break
        if not matched:
            i += 1
    return out


def _fix_match(span: list[Word], terms: list[FixTerm], exact: set[str], name: bool):
    texts = [w.text for w in span]
    suffix = ""
    last = texts[-1]
    if len(last) > 3 and (last.endswith("'s") or last.endswith("’s")):
        suffix = last[-2:]
        texts[-1] = last[:-2]
    candidate = letters("".join(texts))
    k = len(span)
    if len([c for c in candidate if c.isalpha()]) < 3:
        return None
    same = next((t for t in terms if t.letters == candidate), None)
    if same is not None:
        if k == 1:
            return None if is_common(texts[0]) else (same, suffix)
        return (same, suffix) if len(candidate) >= 6 and k <= same.words + 2 else None
    if candidate in exact or any(c.isnumeric() for c in candidate):
        return None
    common = k == 1 and is_common(texts[0])
    if common and not name:
        return None
    if any(len(w) >= 2 and all(not c.isalpha() or c.isupper() for c in w) for w in texts):
        return None
    for w in texts:
        parts = [p for p in _split_any(w, "-'’") if p]
        if any(letters(p) in exact for p in parts):
            return None
    if k > 1 and (len(candidate) < 6 or all(is_common(t) for t in texts) or any(letters(t) in exact for t in texts)):
        return None
    key = skeleton(candidate)
    best = None
    for term in terms:
        if term.digits or k > term.words + 2:
            continue
        if len(term.key) < 2 or key[:1] != term.key[:1]:
            continue
        ratio = len(candidate) / len(term.letters)
        if not (2 / 3 - 1e-9 <= ratio <= 1.5):
            continue
        d = distance(key, term.key)
        if d > (1 if k == 1 and not common and len(term.key) >= 4 else 0):
            continue
        if common and candidate[:1] != term.letters[:1]:
            continue
        s = sound_similarity(candidate, term.letters)
        if s < 0.6:
            continue
        if best is None or d < best[1] or (d == best[1] and s > best[2]):
            best = (term, d, s)
    return (best[0], suffix) if best else None


def _split_any(text: str, separators: str) -> list[str]:
    parts, current = [], ""
    for c in text:
        if c in separators:
            parts.append(current)
            current = ""
        else:
            current += c
    parts.append(current)
    return parts


# MARK: TermShortlist.swift

@dataclass
class Candidate:
    heard: str
    term: str
    distance: int
    similarity: float
    same: bool = False
    term_fix: bool = False


@dataclass
class Entry:
    text: str
    letters: str
    key: str
    digits: str
    words: int


@dataclass
class Index:
    entries: list[Entry]
    by_first: dict[str, list[int]]
    exact: dict[str, int]


def build_index(terms: list[str]) -> Index:
    entries: list[Entry] = []
    by_first: dict[str, list[int]] = {}
    exact: dict[str, int] = {}
    for raw in terms:
        text = " ".join(raw.split())
        l = letters(text)
        words = len(text.split(" ")) if text else 0
        if len(l) < 2 or words > 3 or l in exact:
            continue
        key = skeleton(l)
        if not key:
            continue
        exact[l] = len(entries)
        by_first.setdefault(key[0], []).append(len(entries))
        entries.append(Entry(text, l, key, "".join(c for c in l if c.isnumeric()), words))
    return Index(entries, by_first, exact)


def _single(l: str) -> str:
    out = ""
    for c in l:
        if not out or out[-1] != c:
            out += c
    return out


@dataclass
class SpanMatch:
    start: int  # word indexes
    end: int
    range: tuple[int, int]  # text offsets, including a kept possessive
    heard: str
    suffix: str
    candidates: list[Candidate]


def spans(text: str, index: Index, relaxed: bool = False) -> list[SpanMatch]:
    """`TermShortlist.spans` with Vocabulary's isCommon/isVeryCommon."""
    if not index.entries:
        return []
    words = fix_words(text)
    found: list[SpanMatch] = []
    for i in range(len(words)):
        for k in range(1, 4):
            if i + k > len(words):
                continue
            span = words[i:i + k]
            rng = (span[0].start, span[-1].end)
            heard = text[rng[0]:rng[1]]
            if k > 1 and any(not letter_or_number(c) and c not in " '’-" for c in heard):
                continue
            suffix = ""
            texts = [w.text for w in span]
            if relaxed:
                last = texts[-1]
                if len(last) > 3 and (last.endswith("'s") or last.endswith("’s")):
                    suffix = last[-2:]
                    texts[-1] = last[:-2]
                    heard = heard[:-2]
            l = letters(heard)
            if len(l) < 2:
                continue
            options: list[Candidate] = []
            written = None
            e = index.exact.get(l)
            if e is not None:
                entry = index.entries[e]
                if k > 1 and len(l) < 6:
                    continue
                if heard == entry.text:
                    continue
                if k <= entry.words + 2:
                    options.append(Candidate(heard, entry.text, 0, 1.0, same=True))
                written = e
                if not relaxed:
                    if options:
                        found.append(SpanMatch(i, i + k, rng, heard, suffix, options))
                    continue
            inside = relaxed or inside_sentence(text, span[0].start)
            name = k == 1 and inside and (relaxed or texts[0][:1].isupper()) and not is_very_common(texts[0])
            if written is None and all(is_common(t) for t in texts) and not name:
                continue
            key = skeleton(l)
            bucket = index.by_first.get(key[:1]) if key else None
            if bucket:
                digits = "".join(c for c in l if c.isnumeric())
                sound: list[Candidate] = []
                for e in bucket:
                    if e == written:
                        continue
                    entry = index.entries[e]
                    if k > entry.words + 1 or entry.digits != digits:
                        continue
                    if all(is_common(t) for t in texts) and _single(l) == _single(entry.letters):
                        continue
                    if len(l) == len(entry.letters) + 1 and l.endswith("s") and l[:-1] == entry.letters:
                        continue
                    ratio = len(l) / len(entry.letters)
                    if not (2 / 3 - 1e-9 <= ratio <= 1.5):
                        continue
                    d = distance(key, entry.key)
                    if d > (1 if k == 1 and max(len(key), len(entry.key)) >= 3 else 0):
                        continue
                    if k > 1 and len(l) < 5:
                        continue
                    s = sound_similarity(l, entry.letters)
                    if not (s >= 0.55 or (digits and d == 0)):
                        continue
                    sound.append(Candidate(heard, entry.text, d, s))
                sound.sort(key=lambda c: (c.distance, -c.similarity))
                options += sound if relaxed else sound[:1]
            if options:
                found.append(SpanMatch(i, i + k, rng, heard, suffix, options))
    return found


def select(found: list[SpanMatch], limit: int, distinct: bool = True) -> list[SpanMatch]:
    ordered = sorted(found, key=lambda f: (f.candidates[0].distance, -f.candidates[0].similarity, -(f.end - f.start)))
    taken: set[int] = set()
    out: list[SpanMatch] = []
    for f in ordered:
        if len(out) >= limit:
            break
        words = set(range(f.start, f.end))
        if taken & words:
            continue
        if distinct and any(o.heard == f.heard and o.candidates[0].term == f.candidates[0].term for o in out):
            continue
        taken |= words
        out.append(f)
    return out


# MARK: TermNotes.swift

@dataclass
class NoteEntry:
    term: str
    note: str
    variants: list[str]


def parse_notes(details: dict | None, dictionary: list[str]) -> list[NoteEntry]:
    """`TermNotes.parse`: {"Conn": {"note": "…", "soundsLike": ["con"]}} for Dictionary words only."""
    if not isinstance(details, dict) or not details:
        return []
    by_key = {" ".join(w.split()).lower(): d for w, d in details.items() if isinstance(d, dict)}
    out = []
    for term in dictionary:
        detail = by_key.get(" ".join(term.split()).lower())
        if detail is None:
            continue
        note = " ".join(str(detail.get("note") or "").split())[:120] if isinstance(detail.get("note"), str) else ""
        seen = {" ".join(term.split()).lower()}
        variants = []
        raw = detail.get("soundsLike")
        for s in raw if isinstance(raw, list) else []:
            if not isinstance(s, str):
                continue
            v = " ".join(s.split()).lower()
            if not v or len(v) > 60 or len(v.split(" ")) > 3 or not any(c.isalpha() for c in v) or v in seen:
                continue
            seen.add(v)
            variants.append(v)
            if len(variants) == 8:
                break
        if note or variants:
            out.append(NoteEntry(term, note, variants))
    return out


@dataclass
class NoteMatch:
    start: int
    end: int
    range: tuple[int, int]
    heard: str
    suffix: str
    term: str


def note_matches(text: str, entries: list[NoteEntry]) -> list[NoteMatch]:
    if not any(e.variants for e in entries):
        return []
    words = fix_words(text)
    out: list[NoteMatch] = []
    for entry in entries:
        for variant in entry.variants:
            parts = variant.split(" ")
            if len(words) < len(parts):
                continue
            for i in range(len(words) - len(parts) + 1):
                span = words[i:i + len(parts)]
                if len(parts) > 1 and not all(all(c == " " for c in text[a.end:b.start]) for a, b in zip(span, span[1:])):
                    continue
                texts = [w.text.lower() for w in span]
                suffix = ""
                last = texts[-1]
                if (last.endswith("'s") or last.endswith("’s")) and len(last) > 2 and texts[-1] != parts[-1]:
                    suffix = span[-1].text[-2:]
                    texts[-1] = last[:-2]
                if texts != parts:
                    continue
                upper = span[-1].end - len(suffix)
                heard = text[span[0].start:upper]
                if heard == entry.term:
                    continue
                out.append(NoteMatch(i, i + len(parts), (span[0].start, upper), heard, suffix, entry.term))
    return sorted(out, key=lambda m: (m.start, -m.end))


def meaning(term: str, entries: list[NoteEntry]) -> str | None:
    e = next((x for x in entries if x.term == term), None)
    return e.term + " means: " + e.note if e and e.note else None


def matches(needle: str, text: str, any_case: bool = False) -> list[tuple[int, int]]:
    """`EditMap.matches`: whole-word occurrences (a word may not continue past them, nor a "-word")."""
    if not needle:
        return []
    is_word = lambda c: c.isalnum() or c == "_"
    out = []
    hay, pat = (text.lower(), needle.lower()) if any_case else (text, needle)
    start = 0
    while start < len(text):
        at = hay.find(pat, start)
        if at < 0:
            break
        end = at + len(needle)
        start_ok = not is_word(needle[0]) or at == 0 or not (is_word(text[at - 1]) or text[at - 1] == "-")
        end_ok = not is_word(needle[-1]) or end == len(text) or not (
            is_word(text[end]) or (text[end] == "-" and end + 1 < len(text) and is_word(text[end + 1])))
        if start_ok and end_ok:
            out.append((at, end))
        start = at + 1
    return out


def keep_heard(cleaned: str, input_: str, kept: list[tuple[str, str]]) -> str:
    """`TermNotes.keep`: the heard words back where the rewrite wrote a term the decision kept out."""
    out = cleaned
    for heard, term in kept:
        if matches(term, input_, True):
            continue
        for a, b in reversed(matches(term, out, True)):
            before = next((c for c in reversed(out[:a]) if not c.isspace()), None)
            start = before is None or before in ".!?"
            out = out[:a] + ((heard[:1].upper() + heard[1:]) if start else heard) + out[b:]
    return out


# MARK: TermDecision.swift

MAX_ITEMS, MAX_OPTIONS = 5, 3


@dataclass
class Proposal:
    start: int  # text offsets of the heard words, without the suffix
    end: int
    heard: str
    suffix: str
    options: list[str]
    kind: str = "term"
    hints: list[str] = field(default_factory=list)
    note: str = ""
    strong: bool = False
    variant: bool = False
    meanings: list[str] = field(default_factory=list)
    replaced: str | None = None


def _repeat_key(word: str) -> str:
    return "".join(c for c in word.lower() if letter_or_number(c))


def proposals(text: str, index: Index, term_fix: list[str] | None, notes: list[NoteEntry]) -> list[Proposal]:
    """`TermDecision.proposals` (no app on the phone)."""
    found = spans(text, index, relaxed=True)
    if term_fix is not None:
        words = fix_words(text)
        for match in fix_matches(text, term_fix):
            start = next((i for i, w in enumerate(words) if w.start == match.start), None)
            last = next((i for i, w in enumerate(words) if w.end == match.end), None)
            if start is None or last is None:
                continue
            suffix = match.replacement[-2:] if match.replacement.endswith("'s") or match.replacement.endswith("’s") else ""
            heard = text[match.start:match.end]
            heard = heard[:len(heard) - len(suffix)] if suffix else heard
            term = match.term
            a, b = letters(heard), letters(term)
            candidate = Candidate(heard, term, distance(skeleton(a), skeleton(b)), sound_similarity(a, b), same=a == b, term_fix=True)
            at = next((i for i, s in enumerate(found) if s.start == start and s.end == last + 1), None)
            if at is not None:
                s = found[at]
                candidate.same = candidate.same or any(c.term == term and c.same for c in s.candidates)
                found[at] = SpanMatch(start, last + 1, s.range, s.heard, s.suffix, [candidate] + [c for c in s.candidates if c.term != term])
            else:
                found.append(SpanMatch(start, last + 1, (match.start, match.end), heard, suffix, [candidate]))
    variant_spans = set()
    for m in note_matches(text, notes):
        variant_spans.add((m.start, m.end))
        candidate = Candidate(m.heard, m.term, -1, 1.0)
        at = next((i for i, s in enumerate(found) if s.start == m.start and s.end == m.end), None)
        if at is not None:
            s = found[at]
            found[at] = SpanMatch(m.start, m.end, s.range, s.heard, s.suffix, [candidate] + [c for c in s.candidates if c.term != m.term])
        else:
            found.append(SpanMatch(m.start, m.end, (m.range[0], m.range[1] + len(m.suffix)), m.heard, m.suffix, [candidate]))
    dictionary = {e.text for e in index.entries} | set(term_fix or []) | {n.term for n in notes}
    kept_spans = []
    for s in found:
        if s.heard in dictionary:
            continue
        candidates = [c for c in s.candidates if c.term in dictionary]
        if candidates:
            kept_spans.append(SpanMatch(s.start, s.end, s.range, s.heard, s.suffix, candidates))
    chosen = select(kept_spans, MAX_ITEMS, distinct=False)
    out: list[Proposal] = []
    for s in chosen:
        picked: list[Candidate] = []
        for c in s.candidates:
            if not any(p.term == c.term for p in picked) and len(picked) < MAX_OPTIONS:
                picked.append(c)
        end = max(s.range[0], s.range[1] - len(s.suffix))
        p = Proposal(s.range[0], end, s.heard, s.suffix, [c.term + s.suffix for c in picked])
        e = index.exact.get(letters(s.heard))
        written = e is not None and index.entries[e].text == s.heard
        non_word = not written and not any(is_common(w) for w in s.heard.split(" ") if w) and not any(c.same for c in picked)
        p.note = "also in the Dictionary" if written else "not a word" if non_word else ""
        p.variant = (s.start, s.end) in variant_spans
        p.strong = not p.variant and non_word and len(picked) == 1 and not picked[0].same
        p.meanings = [m for m in (meaning(c.term, notes) for c in picked) if m]
        hints = []
        for c in picked:
            hint = ("a known mishearing of it" if c.distance < 0 else "same word, Dictionary spelling" if c.same
                    else "sounds alike, with digit" if any(x.isnumeric() for x in c.term) else "sounds alike")
            if non_word and len(picked) == 1 and not c.same and c.distance >= 0:
                hint += "; strong suggestion"
            hints.append(hint)
        p.hints = hints
        out.append(p)
    words = fix_words(text)
    for a, b in zip(words, words[1:]):
        if len(out) >= MAX_ITEMS:
            break
        if not _repeat_key(a.text) or _repeat_key(a.text) != _repeat_key(b.text):
            continue
        if not all(c in " ," for c in text[a.end:b.start]):
            continue
        if any(p.start < b.end and a.start < p.end for p in out):
            continue
        out.append(Proposal(a.start, b.end, text[a.start:b.end], "", [a.text], kind="repeat", hints=["repeated word"]))
    return sorted(out, key=lambda p: p.start)


def settle(text: str, props: list[Proposal], choices: list[int]) -> tuple[str, list[tuple[str, str]]]:
    out, cursor, applied = "", 0, []
    for p, choice in sorted(zip(props, choices), key=lambda x: x[0].start):
        if p.start < cursor or not (0 < choice <= len(p.options)):
            continue
        out += text[cursor:p.start] + p.options[choice - 1]
        applied.append((p.heard + p.suffix, p.options[choice - 1]))
        cursor = p.end + len(p.suffix)
    return out + text[cursor:], applied


def replace_strong(text: str, props: list[Proposal]) -> tuple[str, list[Proposal]]:
    if not any(p.strong for p in props):
        return text, props
    out, cursor = "", 0
    placed: list[tuple[int, int, Proposal]] = []
    for p in sorted(props, key=lambda p: p.start):
        if p.start < cursor:
            continue
        out += text[cursor:p.start]
        start = len(out)
        if p.strong:
            option = p.options[0]
            term = option[:len(option) - len(p.suffix)] if p.suffix else option
            out += term + p.suffix
            reversed_ = Proposal(p.start, p.end, term, p.suffix, [p.heard + p.suffix])
            reversed_.replaced = p.heard
            placed.append((start, len(term), reversed_))
        else:
            out += text[p.start:p.end] + p.suffix
            placed.append((start, len(p.heard), p))
        cursor = p.end + len(p.suffix)
    out += text[cursor:]
    moved = []
    for start, length, p in placed:
        q = Proposal(start, start + length, p.heard, p.suffix, p.options, p.kind, p.hints, p.note)
        q.replaced, q.variant, q.meanings = p.replaced, p.variant, p.meanings
        moved.append(q)
    return out, moved


def threshold(p: Proposal) -> float:
    from .cleanup_text import BACK_THRESHOLD, THRESHOLD, VARIANT_THRESHOLD
    return BACK_THRESHOLD if p.replaced is not None else VARIANT_THRESHOLD if p.variant else THRESHOLD


def choose(p: list[float], limit: float) -> int:
    if len(p) < 2:
        return 0
    term = max(range(1, len(p)), key=lambda i: (p[i], -i))
    return term if p[term] >= limit else 0


def server_choices(props: list[Proposal], choices: list[int], probabilities: list[list[float]]) -> list[int] | None:
    """`DecisionSelection.server`."""
    if len(choices) != len(props):
        return None
    out = []
    for i, p in enumerate(props):
        if p.replaced is None and not p.variant:
            out.append(choices[i])
        elif i < len(probabilities) and len(probabilities[i]) == len(p.options) + 1:
            out.append(choose(probabilities[i], threshold(p)))
        else:
            out.append(0)
    return out


# MARK: Alternatives.present (hints only on the server: no Whisper alternatives)

PER_CALL = 4


def present(alternatives: list[dict], text: str, terms: list[str]) -> list[dict]:
    words = [guard_key(w) for w in guard_words(text)]
    term_letters = set()
    for term in terms:
        parts = guard_words(term)
        term_letters.add(guard_letters(parts))
        for part in parts:
            term_letters.add(guard_letters([part]))
    seen, found = set(), []
    for alt in alternatives:
        if guard_letters(guard_words(alt["heard"])) in term_letters:
            continue
        w = [guard_key(x) for x in guard_words(alt["heard"])]
        if not w or len(words) < len(w) or not any(words[i:i + len(w)] == w for i in range(len(words) - len(w) + 1)):
            continue
        key = " ".join(w) + "\t" + "\t".join(alt["options"])
        if key in seen:
            continue
        seen.add(key)
        found.append(alt)
    kept = sorted(enumerate(found), key=lambda x: (x[1]["gap"], x[0]))[:PER_CALL]
    return [a for _, a in sorted(kept, key=lambda x: x[0])]
