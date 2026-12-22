#!/usr/bin/env python3
"""Capture the real NSPanel with isolated public fixtures (optimized Debug build).

Requires Screen Recording. No permissions are requested or preferences changed.
Example: scripts/capture-panel.py build/panel-demo-dd/Build/Products/Debug/Operator.app /tmp/panel
Use --frames build/panel-tools/panel-frames to record 24 timed switches per appearance.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import time


def run(app, output, appearance, tab, scrolled, frames, measure=False, copy_probe=None):
    name = f"{appearance}-{tab}-{'scrolled' if scrolled else 'rest'}"
    if frames:
        name = f"{appearance}-switches"
    env = {k: v for k, v in os.environ.items() if not k.startswith("OPERATOR_UI_")}
    env.update(OPERATOR_UI_PANELS="panel-commands" if tab == "commands" else "panel",
               OPERATOR_UI_APPEARANCE=appearance, OPERATOR_UI_BACKDROP="0",
               OPERATOR_UI_FIXTURE_COPIES="100" if frames else "5")
    if scrolled:
        env["OPERATOR_UI_PANEL_SCROLL"] = "180"
    if frames:
        env["OPERATOR_UI_PANEL_SWITCHES"] = "24"
    if measure:
        env["OPERATOR_UI_PANEL_MEASURE"] = "1"
    if copy_probe and tab == "transcriptions" and not scrolled:
        env["OPERATOR_UI_PANEL_MEASURE"] = "1"
        env["OPERATOR_UI_PANEL_COPY_PROBE"] = "1"
    log_path = output / f"{name}.log"
    with log_path.open("w") as log:
        process = subprocess.Popen([str(app / "Contents/MacOS/operator")], env=env,
                                   stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 45
            rect = None
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError(f"Panel exited: {log_path.read_text()}")
                match = re.search(r"PANELS_DEMO_RECT ([\d,-]+)", log_path.read_text())
                if match:
                    rect = match[1]
                    break
                time.sleep(0.1)
            if rect is None:
                raise RuntimeError(f"Panel did not become ready: {log_path}")
            if frames:
                subprocess.run([str(frames), str(process.pid), str(output / f"{name}.json"), "21"], check=True)
                switches = re.findall(r"PANEL_PROFILE_SWITCH ", log_path.read_text())
                if len(switches) != 24 or "PANEL_PROFILE_END" not in log_path.read_text():
                    raise RuntimeError(f"Incomplete switch run: {log_path}")
            else:
                time.sleep(2)
                subprocess.run(["screencapture", "-x", f"-R{rect}", str(output / f"{name}.png")], check=True)
                if copy_probe and tab == "transcriptions" and not scrolled:
                    deadline = time.monotonic() + 12
                    while "PANEL_COPY_CLICK 1" not in log_path.read_text():
                        if time.monotonic() > deadline or process.poll() is not None:
                            raise RuntimeError(f"Copy probe did not click: {log_path}")
                        time.sleep(0.02)
                    time.sleep(0.35)
                    subprocess.run(["screencapture", "-x", f"-R{rect}", str(output / f"{appearance}-copy-checkmark.png")], check=True)
                    while "PANEL_COPY_PROBE_PASS" not in log_path.read_text():
                        if time.monotonic() > deadline or process.poll() is not None:
                            raise RuntimeError(f"Copy probe failed: {log_path}")
                        time.sleep(0.02)
                    subprocess.run(["screencapture", "-x", f"-R{rect}", str(output / f"{appearance}-copy-reset.png")], check=True)
            bounds = {}
            for match in re.finditer(r"PANEL_BOUNDS (\S+) ([\d.-]+) ([\d.-]+) ([\d.-]+) ([\d.-]+)", log_path.read_text()):
                bounds[match[1]] = [float(match[i]) for i in range(2, 6)]
            return {"name": name, "rect": rect, "pid": process.pid, "bounds": bounds}
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--frames", type=Path)
    parser.add_argument("--measure", action="store_true", help="Log panel geometry in points")
    parser.add_argument("--copy-probe", action="store_true", help="Click the first row in the isolated Debug panel")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    captures = []
    for appearance in ("light", "dark"):
        for tab in (("transcriptions",) if args.frames else ("transcriptions", "commands")):
            for scrolled in ((True,) if args.frames else (False, True)):
                captures.append(run(args.app.resolve(), args.output.resolve(), appearance, tab, scrolled,
                                    args.frames.resolve() if args.frames else None, args.measure,
                                    args.copy_probe))
                print(captures[-1]["name"], flush=True)
    (args.output / ("frame-runs.json" if args.frames else "captures.json")).write_text(json.dumps(captures, indent=2) + "\n")


if __name__ == "__main__":
    main()
