#!/usr/bin/env python3
"""
Curate the Dutch frequency dictionary (Operator test, 2026-10-03).

Sources:
- HermitDave's FrequencyWords, OpenSubtitles 2018, Dutch top 50K (CC BY-SA 4.0): how often
  each word is used, in conversational register.
- OpenTaal's word list (BSD / CC BY 3.0): the official Dutch spelling, about 400K words,
  including many compounds.

Rules:
- A frequency word is kept only when OpenTaal knows it (any case), which drops subtitle
  noise, English leakage that is not also Dutch, and misspellings. Short forms that OpenTaal
  lists with an apostrophe (`m'n`, `z'n`, `'s`) survive the same way.
- Every other OpenTaal word (lowercase, letters only, at most 24 characters) gets a floor
  count of 1, so it is a known word: the keyboard then never "corrects" a valid compound
  such as `fietsenstalling`, and can still complete it. Words with capitals in OpenTaal
  (names, abbreviations) are skipped for the floor.

Output: DictusKeyboard/Resources/nl_frequency.json  {word: count}
"""

import json
import os
import re
import urllib.request

HERMITDAVE_URL = "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018/nl/nl_50k.txt"
OPENTAAL_URL = "https://raw.githubusercontent.com/OpenTaal/opentaal-wordlist/master/wordlist.txt"
OUTPUT = os.path.join(os.path.dirname(__file__), "..", "DictusKeyboard", "Resources", "nl_frequency.json")
CACHE = os.path.join(os.path.dirname(__file__), "..", ".cache-nl")

WORD = re.compile(r"^[a-zà-ÿ]+(?:['-][a-zà-ÿ]+)*$|^'[a-z]+$|^[a-z]+'[a-z]+$")
# Chat words OpenTaal does not list (or lists only in another spelling) but Dutch speakers type
# all the time; kept from the frequency list regardless.
CHAT_WORDS = {"hey", "hoi", "okay", "ok", "oke", "oké", "yes", "sorry", "thanks", "haha", "jep", "nope", "lol", "btw", "wtf", "jij", "jullie"}

FLOOR_WORD = re.compile(r"^[a-zà-ÿ]{2,24}$")


def fetch(url: str, name: str) -> str:
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, name)
    if not os.path.exists(path):
        print(f"Downloading {url}")
        req = urllib.request.Request(url, headers={"User-Agent": "Operator/0.1"})
        with urllib.request.urlopen(req, timeout=120) as resp, open(path, "wb") as f:
            f.write(resp.read())
    with open(path, encoding="utf-8") as f:
        return f.read()


def main() -> None:
    opentaal = [w.strip() for w in fetch(OPENTAAL_URL, "opentaal.txt").splitlines() if w.strip()]
    known = {w.lower().replace("’", "'") for w in opentaal}
    print(f"OpenTaal: {len(opentaal)} entries")

    freq: dict[str, int] = {}
    dropped = []
    for line in fetch(HERMITDAVE_URL, "nl_50k.txt").splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        word, count = parts[0].lower().replace("’", "'"), int(parts[1])
        if not WORD.match(word) or (word not in known and word not in CHAT_WORDS and len(word) > 1):
            dropped.append(word)
            continue
        if len(word) == 1 and word not in {"a", "u", "o", "e", "'s"}:
            continue
        freq[word] = max(freq.get(word, 0), count)
    print(f"Frequency words kept: {len(freq)}, dropped: {len(dropped)} (e.g. {', '.join(dropped[:15])})")

    floor = 0
    for w in opentaal:
        if FLOOR_WORD.match(w) and w not in freq:
            freq[w] = 1
            floor += 1
    print(f"OpenTaal words added at the floor: {floor}; total {len(freq)}")

    os.makedirs(os.path.dirname(OUTPUT), exist_ok=True)
    with open(OUTPUT, "w", encoding="utf-8") as f:
        json.dump(freq, f, ensure_ascii=False)
    print(f"Wrote {OUTPUT}")


if __name__ == "__main__":
    main()
