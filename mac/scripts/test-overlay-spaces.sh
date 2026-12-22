#!/usr/bin/env bash
# Run in a GUI session. Briefly opens a disposable full-screen window and restores focus.
set -euo pipefail
cd "$(dirname "$0")/.."
task_overlay_check=$(mktemp -d -t operator-overlay-spaces)
trap 'rm -rf "$task_overlay_check"' EXIT
swiftc -parse-as-library app/App/Panels/FloatingPanels.swift scripts/test-overlay-spaces.swift -o "$task_overlay_check/check"
python3 - "$task_overlay_check" <<'PY'
import pathlib, plistlib, shutil, sys
root = pathlib.Path(sys.argv[1])
for name in ("host", "overlay"):
    contents = root / (name + ".app") / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copyfile(root / "check", contents / "MacOS" / "check")
    (contents / "MacOS" / "check").chmod(0o755)
    with (contents / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleExecutable": "check", "CFBundleIdentifier": "com.nckrtl.operator.overlaytest." + name,
                      "CFBundleName": "Operator overlay test " + name, "CFBundlePackageType": "APPL"}, f)
PY
"$task_overlay_check/check" check "$task_overlay_check"
