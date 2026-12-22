"""Compares two parity outputs (Mac first, server second) by id: the text and every prompt.

    python compare.py mac.jsonl server.jsonl     # exit 1 on any difference
"""
from __future__ import annotations

import json
import sys


def load(path: str) -> dict:
    with open(path, encoding="utf-8") as f:
        return {row["id"]: row for row in (json.loads(line) for line in f if line.strip())}


def differences(mac: dict, server: dict) -> list[str]:
    out = []
    for key in mac.keys() | server.keys():
        a, b = mac.get(key), server.get(key)
        if a is None or b is None:
            out.append(f"{key}: only on the {'server' if a is None else 'Mac'}")
            continue
        if a["text"] != b["text"]:
            out.append(f"{key}: text\n  mac:    {a['text']!r}\n  server: {b['text']!r}")
        if a["calls"] != b["calls"]:
            out.append(f"{key}: prompts\n  mac:    {json.dumps(a['calls'], ensure_ascii=False)}\n"
                       f"  server: {json.dumps(b['calls'], ensure_ascii=False)}")
    return sorted(out)


def main() -> int:
    mac, server = load(sys.argv[1]), load(sys.argv[2])
    found = differences(mac, server)
    for line in found:
        print(line)
    print(f"cleanup parity: {len(mac) - len({d.split(':')[0] for d in found})}/{len(mac)} cases equal")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
