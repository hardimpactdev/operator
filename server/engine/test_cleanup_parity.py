"""The server's cleanup gives the Mac's text and prompts on the parity corpus.

parity/corpus.expected.jsonl is the Mac's Swift pipeline's output (parity/run.sh --record); this test
needs no Swift. parity/run.sh compares against the live Swift code.
"""
import json
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "parity"))

import parity  # noqa: E402
from compare import differences  # noqa: E402


class Parity(unittest.TestCase):
    def test_corpus_matches_mac(self):
        cases = [json.loads(line) for line in (HERE / "parity/corpus.jsonl").read_text().splitlines() if line.strip()]
        mac = {row["id"]: row for row in (json.loads(line) for line in (HERE / "parity/corpus.expected.jsonl").read_text().splitlines() if line.strip())}
        server = {row["id"]: row for row in map(parity.process, cases)}
        self.assertEqual(differences(mac, server), [])
        self.assertGreaterEqual(len(mac), 50)


if __name__ == "__main__":
    unittest.main()
