#!/usr/bin/env python3
"""Time a debug app's quit with real helpers and isolated data. No Accessibility access needed.
Usage: test-quit.py /absolute/Operator.app --models /absolute/models [--limit 2]
AppKit dispatches key equivalents; panel-quit invokes the panel button's exact action.
"""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import time


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def wait_for(predicate, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = predicate()
        if value:
            return value
        time.sleep(.02)
    raise TimeoutError(f"Condition did not complete in {timeout}s")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--models", type=Path, required=True)
    parser.add_argument("--case", choices=("apple-event", "command-q", "panel-command-q", "panel-quit"))
    parser.add_argument("--record-seconds", type=float, default=0)
    parser.add_argument("--audio", type=Path)
    parser.add_argument("--stop-helpers", action="store_true")
    parser.add_argument("--stall", action="store_true")
    parser.add_argument("--limit", type=float, default=2)
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[1] / "build/quit-check")
    args = parser.parse_args()
    if not (args.app / "Contents/MacOS/operator.debug.dylib").is_file():
        parser.error("Use the Xcode Debug build; Release does not isolate test storage")
    if not args.models.is_dir():
        parser.error("--models must name an existing model cache")
    if args.record_seconds and not args.audio:
        parser.error("--record-seconds requires --audio")
    args.output.mkdir(parents=True, exist_ok=True)
    cases = [("apple-event", "visible"), ("apple-event", "hidden"), ("apple-event", "panel"),
             ("command-q", "visible"), ("panel-command-q", "panel"), ("panel-quit", "panel")]
    if args.stall or args.stop_helpers or args.record_seconds >= 20:
        cases = [("apple-event", "visible")]
    if args.case:
        cases = [(action, window) for action, window in cases if action == args.case]
    results = []
    for index, (action, window) in enumerate(cases):
        folder = args.output.resolve() / f"{index}-{action}-{window}"
        folder.mkdir(parents=True, exist_ok=True)
        for name in ("ready.json", "request", "open-panel"):
            (folder / name).unlink(missing_ok=True)
        data = folder / "data"
        data.mkdir(exist_ok=True)
        if not (data / "models").exists():
            (data / "models").symlink_to(args.models.resolve(), target_is_directory=True)
        # Release builds ignore these switches and therefore never create ready.json.
        launch = ["open", "-n", str(args.app.resolve()),
            "--env", f"OPERATOR_DATA_FOLDER={data}", "--env", "OPERATOR_NO_KEYBOARD=1",
            "--env", f"OPERATOR_QUIT_STALL={int(args.stall)}",
            "--env", f"OPERATOR_QUIT_RECORD_SECONDS={args.record_seconds}",
            "--env", f"OPERATOR_QUIT_CHECK={folder}", "--env", f"OPERATOR_QUIT_WINDOW={window}"]
        if args.audio:
            launch += ["--env", f"OPERATOR_TEST_AUDIO={args.audio.resolve()}"]
        subprocess.run(launch, check=True)
        if window == "panel":
            print(f"Open the native menu-bar flyout when {folder / 'open-panel'} appears.", flush=True)
        ready = wait_for(lambda: json.loads((folder / "ready.json").read_text()) if (folder / "ready.json").exists() else None, 120)
        identity = json.loads(subprocess.check_output(["osascript", "-l", "JavaScript",
            str(Path(__file__).with_name("test-helper-identity.js")), "com.nckrtl.operator",
            str(args.app.resolve() / "Contents/MacOS/operator")], text=True))
        (folder / "identity.json").write_text(json.dumps(identity, indent=2) + "\n")
        pid = ready["pid"]
        assert all(alive(ready[key]) for key in ("native", "speech")), ready
        if args.stop_helpers:
            for key in ("native", "speech"):
                os.kill(ready[key], signal.SIGSTOP)
        previous_runs = json.loads((data / "state/runs.json").read_text())
        start = time.monotonic()
        event = None
        if action == "apple-event":
            event = subprocess.Popen(["osascript", "-e", 'tell application id "com.nckrtl.operator" to quit'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        else:
            (folder / "request").write_text(action)
        try:
            wait_for(lambda: not alive(pid), max(args.limit, 5))
            elapsed = time.monotonic() - start
            helpers_gone = all(not alive(ready[key]) for key in ("native", "speech"))
            result = dict(action=action, window=window, seconds=round(elapsed, 3), helpers_gone=helpers_gone,
                          passed=elapsed < args.limit and helpers_gone)
            if args.record_seconds >= 20:
                runs = json.loads((data / "state/runs.json").read_text())
                result["transcript_saved"] = any(run["id"] not in {old["id"] for old in previous_runs} and run.get("text") for run in runs)
                result["passed"] = result["passed"] and result["transcript_saved"]
        except TimeoutError:
            subprocess.run(["sample", str(pid), "2", "-file", str(folder / "hang.sample.txt")], capture_output=True)
            result = dict(action=action, window=window, seconds=None, passed=False)
        finally:
            for key in ("pid", "native", "speech"):
                if alive(ready[key]):
                    os.kill(ready[key], signal.SIGKILL)
            if event:
                event.communicate(timeout=5)
        results.append(result)
        print(json.dumps(result), flush=True)
        (args.output / "results.json").write_text(json.dumps(results, indent=2) + "\n")
    return 0 if all(r["passed"] for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
