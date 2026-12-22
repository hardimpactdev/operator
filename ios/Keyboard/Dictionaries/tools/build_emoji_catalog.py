#!/usr/bin/env python3
"""Builds emoji_catalog.tsv: every emoji of the emoji view, in Unicode's order, with the words its
search matches (Unicode emoji-test.txt and CLDR's annotations; Unicode license).

One line per emoji: section, emoji, version, names, keywords (tab-separated).
- section: the emoji view's section (Apple's eight; Unicode's two people groups share one).
- emoji: the fully-qualified form. Skin tone variants are left out (the base emoji stands for
  them); so are the components.
- version: the emoji version when it is newer than BASE_VERSION, else empty. The keyboard hides
  those on an iOS that cannot draw them.
- names, keywords: the words of the Dutch and English names and keywords, lowercase, without
  accents, each once.

Run: python3 -I build_emoji_catalog.py   (writes ../emoji_catalog.tsv)
"""
import json, os, re, unicodedata, urllib.request

EMOJI_VERSION = "17.0"
# iOS 26.0, the app's minimum, draws every emoji up to this version.
BASE_VERSION = 16.0
TEST = f"https://unicode.org/Public/{EMOJI_VERSION}.0/emoji/emoji-test.txt"
CLDR = "https://raw.githubusercontent.com/unicode-org/cldr-json/main/cldr-json/{}/{}/{}/annotations.json"
SETS = (("cldr-annotations-full", "annotations"), ("cldr-annotations-derived-full", "annotationsDerived"))
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "emoji_catalog.tsv")
SECTIONS = {
    "Smileys & Emotion": "smileys", "People & Body": "smileys", "Animals & Nature": "nature",
    "Food & Drink": "food", "Activities": "activity", "Travel & Places": "travel",
    "Objects": "objects", "Symbols": "symbols", "Flags": "flags",
}


def fetch(url):
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read().decode("utf-8")


def words(text):
    plain = "".join(c for c in unicodedata.normalize("NFD", text.lower()) if not unicodedata.combining(c))
    return [w for w in re.split(r"[^\w]+", plain) if w]


def unique(items):
    return list(dict.fromkeys(items))


annotations = {}
for lang in ("en", "nl"):
    merged = {}
    for package, key in SETS:
        merged.update(json.loads(fetch(CLDR.format(package, key, lang)))[key]["annotations"])
    annotations[lang] = merged

lines, group, missing = [], None, []
for line in fetch(TEST).splitlines():
    if line.startswith("# group:"):
        group = line.split(":", 1)[1].strip()
        continue
    match = re.match(r"^([0-9A-F ]+?)\s*; fully-qualified\s*# \S+ E(\d+\.\d+) (.+)$", line)
    if not match or group not in SECTIONS:
        continue
    points = [int(p, 16) for p in match.group(1).split()]
    if any(0x1F3FB <= p <= 0x1F3FF for p in points):
        continue
    emoji = "".join(map(chr, points))
    version = float(match.group(2))
    key = emoji.replace("️", "")
    names, keywords = words(match.group(3)), []
    for lang in ("en", "nl"):
        data = annotations[lang].get(key)
        if data is None:
            missing.append((lang, emoji))
            continue
        for name in data.get("tts", []):
            names += words(name)
        for keyword in data.get("default", []):
            keywords += words(keyword)
    names = unique(names)
    keywords = [w for w in unique(keywords) if w not in names]
    since = match.group(2) if version > BASE_VERSION else ""
    lines.append("\t".join([SECTIONS[group], emoji, since, " ".join(names), " ".join(keywords)]))

with open(OUT, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "emoji,", os.path.getsize(OUT), "bytes;", len(missing), "without annotations:", missing[:12])
