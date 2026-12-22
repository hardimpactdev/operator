#!/usr/bin/env python3
"""Builds the keyboard's next-word file (NGRM, Keyboard/Engine/AOSPTrie/include/dictus_ngram_format.h)
from count.sh's counts: per context (one word, or two words) the most likely next words, scored by
their probability after that context (so the engine's Stupid Backoff mixes trigram and bigram
fairly). Contexts are kept by how often they occur, up to a key budget per section.
   build.py <dir> <out.bin> [bigram_keys] [trigram_keys] [results_per_key]"""
import heapq, struct, sys

d, out = sys.argv[1], sys.argv[2]
BI_KEYS = int(sys.argv[3]) if len(sys.argv) > 3 else 150_000
TRI_KEYS = int(sys.argv[4]) if len(sys.argv) > 4 else 250_000
PER_KEY = int(sys.argv[5]) if len(sys.argv) > 5 else 6
MIN_TARGET = 20      # a predicted word must occur at least this often (drops typos and noise)
MIN_PAIR = 3

def fnv1a(b: bytes) -> int:
    h = 0x811C9DC5
    for x in b:
        h = ((h ^ x) * 0x01000193) & 0xFFFFFFFF
    return h

uni = {}
for line in open(f"{d}/uni.counts", encoding="utf-8"):
    c, w = line.split()
    uni[w] = int(c)
targets = {w for w, c in uni.items() if c >= MIN_TARGET and w != "<s>" and len(w) <= 24}
print(f"{len(uni)} words, {len(targets)} may be predicted", file=sys.stderr)

def groups(path, n):
    """(context tuple, total count of the context as counted here, [(word, count)]) per context."""
    cur, items = None, []
    for line in open(path, encoding="utf-8"):
        parts = line.split()
        if len(parts) != n + 1:
            continue
        c, ws = int(parts[0]), parts[1:]
        ctx, w = tuple(ws[:-1]), ws[-1]
        if ctx != cur:
            if cur is not None:
                yield cur, items
            cur, items = ctx, []
        items.append((w, c))
    if cur is not None:
        yield cur, items

def section(path, n, ctx_count, budget):
    keep = []  # (context frequency, key bytes, [(word, score)])
    for ctx, items in groups(path, n):
        total = ctx_count(ctx)
        if not total:
            continue
        best = heapq.nlargest(PER_KEY, ((c, w) for w, c in items if w in targets and c >= MIN_PAIR))
        if not best:
            continue
        results = [(w, max(1, min(65535, round(c / total * 65535)))) for c, w in best]
        key = "\0".join(ctx).encode()
        entry = (total, key, results)
        if len(keep) < budget:
            heapq.heappush(keep, entry)
        elif total > keep[0][0]:
            heapq.heapreplace(keep, entry)
    return keep

bi_count = {}
for line in open(f"{d}/bi.counts", encoding="utf-8"):
    parts = line.split()
    if len(parts) == 3:
        bi_count[(parts[1], parts[2])] = int(parts[0])

bigrams = section(f"{d}/bi.counts", 2, lambda ctx: uni.get(ctx[0], 0), BI_KEYS)
trigrams = section(f"{d}/tri.counts", 3, lambda ctx: bi_count.get(ctx, 0), TRI_KEYS)
del bi_count
print(f"{len(bigrams)} bigram keys, {len(trigrams)} trigram keys", file=sys.stderr)

strings, table = {}, bytearray()
def string(w):
    if w not in strings:
        strings[w] = len(table)
        table.extend(w.encode() + b"\0")
    return strings[w]

def serialize(entries):
    rows = sorted(((fnv1a(key), results) for _, key, results in entries), key=lambda r: r[0])
    data, last = bytearray(), None
    count = 0
    for h, results in rows:
        if h == last:
            continue  # a hash collision: keep the first (rare)
        last = h
        data.extend(struct.pack("<IB", h, len(results)))
        for w, s in results:
            data.extend(struct.pack("<IH", string(w), s))
        count += 1
    return count, bytes(data)

bi_n, bi_data = serialize(bigrams)
tri_n, tri_data = serialize(trigrams)
bi_off = 32
tri_off = bi_off + len(bi_data)
str_off = tri_off + len(tri_data)
header = struct.pack("<4sHHIIIIII", b"NGRM", 1, 0, bi_n, tri_n, bi_off, tri_off, str_off, len(table))
with open(out, "wb") as f:
    f.write(header + bi_data + tri_data + bytes(table))
print(f"{out}: {(str_off + len(table)) / 1e6:.1f} MB", file=sys.stderr)
