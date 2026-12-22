# Cleanup parity: the iPhone's server cleanup against the Mac's

The server's cleanup (`operator_server/mobile_cleanup.py`, `cleanup_text.py`,
`cleanup_terms.py`) must give the Mac's text. These checks fail on any difference.

- `run.sh`: compiles `CleanupParity.swift` with the Mac's `Text/` sources and `UnitSymbols.swift`
  (swiftc only: no model, MLX or app build), runs it and `parity.py` on `corpus.jsonl` with the same
  replayed Qwen replies, and compares the text and every prompt (`compare.py`). `--record` also
  writes the Swift output to `corpus.expected.jsonl`.
- `../test_cleanup_parity.py` (server tests, no Swift): the Python pipeline against
  `corpus.expected.jsonl`. After a change on either side, run `run.sh --record`.
- `archive_replay.py`: a local check on the Mac's review archive (read-only; prints counts and
  masked examples only). Per sentence it runs `post_process` with the Mac's recorded Qwen output and
  compares the text and the prompt token ids; per dictation it runs the whole pipeline on the Mac's
  recognition. The Mac's live window cuts sentences by audio, so some dictations split differently.

The corpus is synthetic. Never add private dictations to it.

## Number formatting (5ceb17f)

`format_units` follows `UnitSymbols.swift` at commit 5ceb17f (standalone cardinals become digits,
exact thousands from 3,000 become K), which the maintainer's Mac builds carry but `main` does not yet.
`units-5ceb17f.json` holds every string literal of that commit's `UnitSymbolsTests.swift` with the
Swift output; `test_mobile_cleanup.py` checks the Python output against it. `run.sh` still compiles
`main`'s `UnitSymbols.swift`; once 5ceb17f is merged, rerun `run.sh --record`.
