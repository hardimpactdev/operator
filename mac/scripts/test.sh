#!/usr/bin/env bash
# Operator's tests (`bun run test`).
#
#   scripts/test.sh [all|helpers|tauri]
#
# helpers: the speech worker (operator-stt), operator-native's Swift sources, model publishing; both
#          shells use them. tauri: Rust, the React UI, the voice-motion parity with the UI and the
#          third-party notices (generated from Cargo.lock and node_modules). all (default): both.
# The native app's own tests are scripts/test-native.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
part=${1:-all}
case $part in all|helpers|tauri) ;; *) echo "usage: test.sh [all|helpers|tauri]" >&2; exit 2 ;; esac

tauri_tests() {
  # The retained Tauri shell, including voice commands.
  cargo test --target-dir "${OPERATOR_TAURI_TARGET:-$PWD/build/tauri-target}" --manifest-path src-tauri/Cargo.toml

  # The committed third-party notices match the dependencies (needs the Swift packages fetched).
  if [[ -d whisper/.deps/mlx-swift && -d build/helper-whisper/checkouts/swift-numerics ]]; then
    python3 scripts/notices.py --check
  else
    echo "Third-party notices check: skipped (run bun run native:build first)"
  fi

  bun test scripts/warmup.test.tsx scripts/routine-*.test.ts scripts/dictionary.test.ts scripts/dictionary-sync.test.ts scripts/languages.test.ts
  # One run per file: both mock lucide-react with different icons, and Bun's module mocks leak
  # into the next file of the same run, so the order Bun picks decided the result.
  bun test scripts/operator-product.test.tsx
  bun test scripts/api-websites.test.tsx
  bun test scripts/voice-motion.test.ts
  bash scripts/test-voice-parity.sh
}

helper_tests() {
  bash scripts/test-whisper.sh
  bash scripts/test-speech-presence.sh
  # Model publishing (scripts/publish-models.sh) against a local fake R2; nothing leaves this Mac.
  python3 -B scripts/test-publish-models.py

  mkdir -p build
  task_clipboard_test=$(mktemp "${OPERATOR_SCRATCH:-$PWD/build}/helper-check.XXXXXX")
  trap 'rm -f "$task_clipboard_test"' EXIT
  swiftc native/Sources/OperatorNative/PasteClipboard.swift scripts/test-clipboard.swift -o "$task_clipboard_test"
  "$task_clipboard_test"
  swiftc native/Sources/OperatorNative/PasteCheck.swift scripts/test-paste-check.swift -o "$task_clipboard_test"
  "$task_clipboard_test"
  swiftc native/Sources/OperatorNative/ProductIdentity.swift native/Sources/OperatorNative/PasteCheck.swift native/Sources/OperatorNative/CursorInsertion.swift native/Sources/OperatorNative/CursorContext.swift scripts/test-cursor-insertion.swift -o "$task_clipboard_test"
  "$task_clipboard_test"

  swiftc native/Sources/OperatorNative/ProductIdentity.swift native/Sources/OperatorNative/PasteCheck.swift native/Sources/OperatorNative/CursorInsertion.swift native/Sources/OperatorNative/CursorContext.swift native/Sources/OperatorNative/FrontmostPID.swift native/Sources/OperatorNative/CorrectionWatcher.swift scripts/test-correction-watcher.swift -o "$task_clipboard_test"
  "$task_clipboard_test"

  swiftc native/Sources/OperatorNative/PauseRule.swift scripts/test-pause-rule.swift -o "$task_clipboard_test"
  "$task_clipboard_test"
  if [[ -x src-tauri/binaries/operator-native && -d src-tauri/binaries/silero-vad ]]; then
    python3 -B scripts/test-pause-vad.py src-tauri/binaries/operator-native
  else
    echo "Silero pause checks: skipped (operator-native not built; run bun run native:build)"
  fi

  swiftc native/Sources/OperatorNative/ActionContext.swift scripts/test-action-context.swift -o "$task_clipboard_test"
  "$task_clipboard_test"
  swiftc native/Sources/OperatorNative/ScreenWindowMatch.swift scripts/test-screen-window-match.swift -o "$task_clipboard_test"
  "$task_clipboard_test"
  swiftc native/Sources/OperatorNative/WindowPlacement.swift native/Sources/OperatorNative/EmbeddedWindowMover.swift native/Sources/OperatorNative/ActionContext.swift scripts/test-window-placement.swift -o "$task_clipboard_test"
  "$task_clipboard_test"
  swiftc native/Sources/OperatorNative/AppControlLabels.swift scripts/test-app-control-labels.swift -o "$task_clipboard_test"
  "$task_clipboard_test"

  swiftc native/Sources/OperatorNative/AudioStream.swift native/Sources/OperatorNative/SpeechGate.swift native/Sources/OperatorNative/Microphone.swift shared/ScratchDirectory.swift scripts/test-audio-stream.swift -o "$task_clipboard_test"
  "$task_clipboard_test" 2>/dev/null
}

if [[ $part != helpers ]]; then tauri_tests; fi
if [[ $part != tauri ]]; then helper_tests; fi
