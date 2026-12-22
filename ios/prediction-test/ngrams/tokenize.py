#!/usr/bin/env python3
"""Tokenize OpenSubtitles text (OPUS, one subtitle line per line) as the keyboard does:
lowercase, words of letters and apostrophes (Keyboard/Suggestions.swift `words`). Each line
starts with <s> (sentence start). Every 100th distinct line (by hash) goes to the test set,
never to training.   zcat nl.txt.gz | tokenize.py train.tok test.tok [max_lines]"""
import re, sys, zlib

word = re.compile(r"[^\W\d_]+(?:'[^\W\d_]+)*|'[^\W\d_]+", re.UNICODE)
train, test = open(sys.argv[1], "w"), open(sys.argv[2], "w")
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 0
n = kept = 0
for line in sys.stdin:
    n += 1
    if limit and n > limit:
        break
    tokens = word.findall(line.lower().replace("’", "'"))
    if len(tokens) < 2:
        continue
    out = "<s> " + " ".join(tokens) + "\n"
    (test if zlib.crc32(out.encode()) % 100 == 0 else train).write(out)
    kept += 1
print(f"{n} lines, {kept} kept", file=sys.stderr)
