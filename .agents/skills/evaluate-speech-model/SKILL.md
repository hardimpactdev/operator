---
name: evaluate-speech-model
description: >-
  Structured workflow to research, benchmark, and validate a new speech-to-text
  (STT) model or runtime optimization for Operator (Mac MLX/Metal and server CUDA).
  Use when asked to evaluate a new transcription model, compare a candidate against
  Operator's current speech stack, or verify speed, memory footprint, accuracy,
  auto-language detection, and Dictionary term application.
---

# Evaluate a Speech Model for Operator

Use this workflow when a new transcription model, quantization, or runtime comes out
and we want to verify whether it improves Operator without regressing quality. Follow
repo build, VM, protocol-lockstep, and privacy rules in `AGENTS.md` (never commit
personal recordings or personal Dictionary entries).

## 1. Research & Triage

Verify the active baseline in code (docs can lag):
- Mac catalog & implementation: `mac/whisper/Resources/models.json`, `mac/whisper/Sources/OperatorWhisper/Model/Cohere.swift`
- Mac routing & residency: `mac/whisper/Sources/OperatorWhisper/Text/SpeechRoute.swift` (`model == cohere` at lines 134, 147), `SpeechResidency.swift:30`, `Worker.swift:604`
- Server catalog: `server/engine/operator_server/models.py` (`COHERE_LANGUAGES` must stay in step with `SpeechRouting.cohereLanguages`)

Check the candidate against baseline before writing code:
- Architecture, parameter count, quantization (8-bit / 4-bit / FP16), download size, and expected GPU RAM.
- Unquantized layer audit: inspect tensor dtypes in `model.safetensors` for heavy layers (e.g. `Conv1d` / `pointwise_conv`) left in `BF16`/`F32`.
- Languages & auto-detect: English, Dutch, and `SpeechRouting.cohereLanguages`; native `language="auto"` vs. external Whisper detector.
- Runtime fit: Mac (`mac/whisper` MLX Swift or custom Metal/C ABI), Server (`server/engine` Python/CUDA), and iOS (`ios/`).
- License & packaging: verify with `python3 mac/scripts/notices.py --check` (`mac/app/Resources/third-party-notices.txt` and `mac/public/third-party-notices.txt`). Adding a model to `models.json` uses `mac/scripts/model-manifest.py` and `mac/scripts/publish-models.sh`.

Stop early if the candidate fails a hard requirement (e.g. missing Dutch, incompatible license, or strictly worse size and speed).

## 2. Controlled Benchmark (Mac & Server)

Record the hardware (e.g. M4, M4 Max, GPU model) with every number.

### Setup & clips
Build `operator-stt` (produces `mac/src-tauri/binaries/operator-stt` with `mlx.metallib` beside it):
```bash
bash mac/scripts/build-whisper.sh
```
Model snapshots live at `<data>/models/huggingface/hub/models--<org>--<repo>/snapshots/<rev>` (default `<data>`: `~/Library/Application Support/com.nckrtl.operator`).

Generate reproducible 16 kHz mono WAV clips with macOS `say` (see `CLIPS` in `mac/whisper/scripts/model_exactness_check.py`) covering: short command (~1–2 s), medium EN (~8–15 s), medium NL (~5–10 s), proper nouns/Dictionary terms, and long (>35 s chunk split).

### Mac latency, memory, and warm load
Repeat the same WAV in one invocation (drop the first result as warm-up; report p50/min of the rest):
```bash
mac/src-tauri/binaries/operator-stt cohere <model-dir> en clip.wav clip.wav clip.wav clip.wav
```
- `loaded.activeMemory` and `result.peakMemory` are in **bytes** (convert to MB/GB).
- `peakMemory` is a running process maximum (never reset in `mac/whisper`). Measure per-clip peak by running one process per clip.
- Measure **warm load** by running the process twice and reporting `loaded.seconds` from the second run.
- Compute RTFx (`duration / seconds`) and diff text against ground truth (no built-in WER tool exists on `main`; compute ad hoc if needed).
- For bit-exact speed optimizations of an existing model (not quantization), copy `mac/whisper/scripts/model_exactness_check.py` as a template (requires `bash mac/scripts/build-whisper.sh --deps`).

### Server (CUDA)
- Latency: `python3 server/engine/check.py ws://host:12330 <token> <wav>...`
- CUDA graph path: `python3 server/engine/test_cohere_fast_path.py`
- GPU memory: read from the server web UI overview.

## 3. Accuracy, Auto-Language & Dictionary

### Auto-language detection
`operator-stt cohere` does not print a detected language. Verify `auto` with:
```bash
operator-headless --audio <wav> --language auto
```
(Check `language` and `route` in the run JSON, or use `mac/scripts/smoke.py --language auto` and `operator-stt detect` for the Whisper detector.)

### Dictionary terms (real audio)
Run `say` clips containing Dictionary terms through the candidate + cleanup pipeline:
```bash
operator-headless --audio <wav> --words "Conn,Mealou,Qwen" --cleanup
```
(Or `mac/scripts/smoke.py --dictionary ...`.)
Note: `operator-headless` accepts `--words` only; no tool on `main` exercises `soundsLike` and notes with real audio yet.

### Regression guards (no candidate audio)
- `bash mac/scripts/test-whisper.sh` — needs no model and does not exercise the candidate; protocol smoke and `download_check.py` run only when `mac/src-tauri/binaries/operator-stt` is built. With-model check: `python3 mac/whisper/scripts/protocol_golden.py`.
- `mac/whisper/scripts/dictionary_notes_regression.py` — cleanup-layer regression guard only (injects fixed transcript text, `UNUSED_WAV`, hardcodes `qwen35-4b`).

## 4. End-to-End Timing & Total Footprint

- Measure `stopToText` per run via `operator-headless` (`mac/app/Core/Sources/operator-headless/main.swift`). Stop-to-text-ready and stop-to-insert differ: insertion adds paste and focus time after the text is ready.
- Measure total app GPU RAM (`activeBytes` and `appliedBudget` in speech worker logs) with both the candidate and the active cleanup model (`role: cleanup` in `models.json`) loaded.
- For live dictations, `~/Library/Application Support/com.nckrtl.operator/state/transcription-archive/archive.sqlite` records `seconds`, `duration`, and `cleanup.seconds` (not overall `stopToText`).

## 5. Decision Scorecard

| Metric | Baseline | Candidate | Delta |
|---|---|---|---|
| EN latency (p50 / RTFx) | | | |
| NL latency (p50 / RTFx) | | | |
| Warm load (2nd run) | | | |
| Active GPU RAM | | | |
| Peak GPU RAM (per-clip process) | | | |
| Total app GPU RAM (+ cleanup) | | | |
| Disk / download size | | | |
| Raw accuracy (EN / NL / >35 s) | | | |
| Auto-language detection | | | |
| Dictionary accuracy (real audio) | | | |
| End-to-end `stopToText` | | | |
| Integration & license notes | | | |

Verdict: **Ship as default** | **Ship as optional Settings tier** | **Hold** (list blockers) | **Reject**.
