#!/usr/bin/env bash
# Parity of the iPhone's server cleanup with the Mac's: runs the Mac's Swift text pipeline
# (CleanupParity.swift with mac/whisper/Sources/OperatorWhisper/Text and UnitSymbols.swift; no model,
# no MLX, no app build) and the server's Python pipeline on the same corpus with the same replayed
# Qwen replies, and fails on any difference in the text or the prompts.
#
#   server/engine/parity/run.sh [corpus.jsonl]     # default: parity/corpus.jsonl
#   server/engine/parity/run.sh --record           # also rewrite corpus.expected.jsonl from Swift
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
record=0
if [[ ${1:-} == --record ]]; then record=1; shift; fi
corpus=${1:-$here/corpus.jsonl}

work=$(mktemp -d "${TMPDIR:-/tmp}/cleanup-parity.XXXXXX")
trap 'rm -rf "$work"' EXIT
text="$root/mac/whisper/Sources/OperatorWhisper"
cp "$here/CleanupParity.swift" "$work/main.swift"
swiftc -O -swift-version 5 "$text"/Text/*.swift "$text/SessionAudio.swift" "$text/Server/ServerClient.swift" \
  "$text/Server/ServerTest.swift" "$root/mac/app/Core/Sources/OperatorCore/Dictation/UnitSymbols.swift" \
  "$work/main.swift" -o "$work/cleanup-parity"

"$work/cleanup-parity" "$root/mac/whisper/Resources" < "$corpus" > "$work/swift.jsonl"
uv run -q --no-project --with numpy python3 -I "$here/parity.py" < "$corpus" > "$work/python.jsonl"
if (( record )); then cp "$work/swift.jsonl" "$here/corpus.expected.jsonl"; fi
python3 -I "$here/compare.py" "$work/swift.jsonl" "$work/python.jsonl"
