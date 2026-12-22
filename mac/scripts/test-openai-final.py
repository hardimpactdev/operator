"""Verify the speech worker's text-only final pass with synthetic results, no model or network."""
import json
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
cases = [
    ("auto", "Morgen gaan we met de trein naar Amsterdam.", "nl", True),
    ("auto", "Tomorrow we will go to the station by train.", "en", False),
    ("en", "Hello from Amsterdam.", "en", True),
    ("auto", "We spreken morgen over the new project.", None, False),
]

trials = [(model, *case) for model in ("gpt-transcribe", "gpt-live-transcribe") for case in cases]
requests = [
    dict(action="transcribe", requestId=f"fixture-{i}", model=model,
         language=language, samples=32000, pauseTranscription=False, cleanupEnabled=cleanup,
         openAITranscript=text, dictionary=["Amsterdam"], postProcessing="qwen35-4b" if cleanup else None)
    for i, (model, language, text, _, cleanup) in enumerate(trials)
]
with tempfile.TemporaryDirectory() as temporary:
    result = subprocess.run(
        [root / "src-tauri/binaries/operator-stt", temporary],
        input="".join(json.dumps(request) + "\n" for request in requests),
        cwd=root, text=True, capture_output=True, timeout=30, check=True,
    )
events = [json.loads(line) for line in result.stdout.splitlines()]
assert not any(event["type"] in ("progress", "error", "serverStatus") for event in events), events
finals = [event for event in events if event["type"] == "result"]
assert len(finals) == len(trials), events
for i, (event, (_, _, text, expected, cleanup)) in enumerate(zip(finals, trials)):
    assert event["requestId"] == f"fixture-{i}" and event["duration"] == 2, event
    assert event["recognition"] == text and event["text"] == text, event
    assert event["recognitionSource"] == "OpenAI GPT Transcribe" and "server" not in event, event
    assert expected is None or event["language"] == expected, event
    if cleanup:
        assert event["cleanup"]["status"] == "unavailable", event
print("Standard and Live worker finals, local language and unavailable optional cleanup passed.")
