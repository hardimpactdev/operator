#!/usr/bin/env python3
"""Builds emoji_<lang>.tsv (word → up to 6 emojis) from Unicode CLDR's emoji annotations (Unicode
license), for the keyboard's emoji suggestions in messaging apps.

Rules: keywords and the emoji's name (tts) are split into words, lowercased; negated phrases
("niet goed", "not good") are skipped; a word linked to more than 25 emojis is too generic
("gezicht", "face") and dropped. Per word: the most-used emojis first (POPULAR, after Unicode's
emoji frequency ranking), then emojis whose name contains the word, then CLDR's order.
Run: python3 build_emoji.py   (writes ../emoji_nl.tsv and ../emoji_en.tsv)
"""
import json, os, re, urllib.request
from collections import defaultdict

BASE = "https://raw.githubusercontent.com/unicode-org/cldr-json/main/cldr-json/cldr-annotations-full/annotations/{}/annotations.json"
OUT = os.path.join(os.path.dirname(__file__), "..")
NEGATIONS = {"niet", "geen", "not", "no", "non", "un"}
# The most-used emojis, most used first (after Unicode's emoji frequency ranking).
POPULAR = [e.replace("\ufe0f", "") for e in (
    "😂 ❤️ 🤣 👍 😭 🙏 😘 🥰 😍 😊 🎉 😁 💕 🥺 😅 🔥 ☺️ 🤦 ♥️ 🤷 🙄 😆 🤗 😉 🎂 🤔 👏 🙂 😳 🥳 😎 👌 💜 😔 💪 ✨ "
    "💖 👀 😋 😏 😢 👉 💗 😩 💯 🌹 💞 🎈 💙 😃 😡 💐 😜 🙈 🤞 😄 🤤 🙌 🤪 ❣️ 😀 💋 💀 👇 💔 😌 💓 🤩 🙃 😬 😱 😴 🤭 😐 🌞 😒 😇 🌸 "
    "😈 🎶 ✌️ 🎊 🥵 😞 💚 ☀️ 🖤 💰 😚 👑 🎁 💥 🙋 ☹️ 😑 🥴 👈 💩 ✅ 👋 🤮 😤 🤢 🌟 ❗ 😥 🌈 💛 😝 😫 😲 ‼️ 🔴 🌻 🤯 💃 👊 🤬 🏃 😕 "
    "⚡ ☕ 🍀 💦 ⭐ 🦋 🤨 🌺 😹 🤘 🌷 💝 💤 🤝 🐰 😓 💘 🍻 😟 😣 🧐 😠 🤠 😻 🌙 😛 🤙 🙊 🍕 🍺 🥂 🍾 🎄 ☃️ 🏆 ⚽ 🚀").split()]
RANK = {e: i for i, e in enumerate(POPULAR)}

for lang in ("nl", "en"):
    with urllib.request.urlopen(BASE.format(lang), timeout=60) as r:
        ann = json.load(r)["annotations"]["annotations"]
    links = defaultdict(list)  # word -> [(rank, emoji)]
    for order, (emoji, data) in enumerate(ann.items()):
        if any(0x1F3FB <= ord(c) <= 0x1F3FF for c in emoji):  # skin tones: the base emoji is enough
            continue
        name = " ".join(data.get("tts", []))
        words = set()
        for phrase in data.get("default", []) + data.get("tts", []):
            tokens = re.findall(r"[\w'+]+", phrase.lower())
            if NEGATIONS & set(tokens):
                continue
            words.update(w for w in tokens if len(w) >= 2)
        for w in words:
            named = w in re.findall(r"[\w'+]+", name.lower())
            links[w].append((RANK.get(emoji, 999), 0 if named else 1, order, emoji))
    lines = []
    for w, items in sorted(links.items()):
        if len(items) > 25:
            continue
        items.sort()
        lines.append(w + "\t" + " ".join(item[-1] for item in items[:6]))
    path = os.path.join(OUT, f"emoji_{lang}.tsv")
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print(lang, len(lines), "words,", os.path.getsize(path), "bytes")
