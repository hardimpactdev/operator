"""The checks behind scripts/task-check.sh. Python 3.9 or later, standard library only.

Linux checks the workflows, this selector and the web app; macOS checks Swift and the Xcode
projects. Neither builds an app or starts a simulator. Every check runs even when an earlier one
failed. A failed check or a missing tool that a selected check needs makes the exit code 1. Work
this system cannot do is listed as N/A with the place that does it.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import NamedTuple, Optional

from affected import ALL, GitError, Selection, changed_paths, everything, git, select, suites_for

ROOT = Path(__file__).resolve().parents[2]
WEB = "server/web"


class Check(NamedTuple):
    name: str
    command: tuple = ()
    cwd: str = "."
    # Programs on PATH, and files earlier setup must have made: (path from the root, how to make it).
    tools: tuple = ()
    files: tuple = ()
    # Set instead of a command when this system cannot run the check.
    not_here: str = ""


def branch_selection(root, base: str) -> Selection:
    """The paths changed between the merge base and HEAD, or everything when git cannot tell."""
    try:
        merge_base = git(root, "merge-base", f"{base}^{{commit}}", "HEAD").strip()
        return select(changed_paths(root, merge_base, "HEAD"))
    except GitError:
        return everything(f"no merge base with {base!r}")


def plan_checks(selection: Selection, tracked, system: str, scratch: str) -> list:
    """The checks for a selection. `tracked` are the files at HEAD; `scratch` is outside the checkout."""
    # A path that affects every suite (CI, generators, unknown files) checks everything, as in CI.
    broad = bool(selection.uncertain) or any(suites_for(path) == ALL for path in selection.paths)
    tracked = sorted(set(tracked))
    changed = set(tracked) if selection.uncertain else set(selection.paths) & set(tracked)

    def files(suffixes, prefixes, all_of_them=False) -> tuple:
        return tuple(path for path in tracked if path.startswith(prefixes) and path.endswith(suffixes)
                     and (all_of_them or path in changed))

    def touched(*prefixes) -> bool:
        return broad or any(path.startswith(prefixes) for path in selection.paths)

    linux, darwin = system == "Linux", system == "Darwin"
    checks = []

    shell = files((".sh",), ("",))
    if shell:
        script = 'status=0; for file; do bash -n "$file" || status=1; done; exit "$status"'
        checks.append(Check(f"Shell syntax ({len(shell)} files)", ("bash", "-c", script, "bash", *shell)))
    # The server's Python can be newer than the python3 that macOS ships.
    python = files((".py",), ("",) if linux else ("scripts/", "mac/", "ios/"))
    if python:
        script = 'import sys\nfor f in sys.argv[1:]: compile(open(f, "rb").read(), f, "exec")'
        checks.append(Check(f"Python syntax ({len(python)} files)", (sys.executable, "-c", script, *python)))

    if touched(".github/", "scripts/"):
        if linux:
            checks.append(Check("Workflows (actionlint)", ("actionlint", "-shellcheck=", "-pyflakes="), tools=("actionlint",)))
        else:
            checks.append(Check("Workflows (actionlint)", not_here="the Linux task check runs it"))
        checks.append(Check("CI planner and task check tests", (sys.executable, "scripts/ci/test_ci.py")))

    if "server" in selection.suites:
        if linux and touched(f"{WEB}/"):
            checks += web_checks(files(("Test.php",), (f"{WEB}/tests/Unit/", f"{WEB}/tests/Feature/")),
                                 files(("Test.php",), (f"{WEB}/tests/Browser/",)))
        elif not linux:
            checks.append(Check("Server checks", not_here='the Linux task check and CI\'s "Server: web checks" run them'))
        if touched("server/engine/", "server/docker/", "server/Dockerfile"):
            checks.append(Check("Engine and Docker tests", not_here="they need Python packages, a GPU or Docker; see server/README.md"))

    if "mac" in selection.suites:
        if darwin:
            checks += swift_checks("Mac", files((".swift",), ("mac/", "ios/Shared/"), broad), scratch)
            checks += project_checks("Mac", "mac/app/project.yml", selection, files(PROJECT_FILES, ("mac/",), True))
            if touched("mac/app/Core/"):
                checks.append(Check("Mac: OperatorKit compiles (app logic, no app build)",
                                    ("swift", "build", "--package-path", "mac/app/Core", "--scratch-path", f"{scratch}/core"),
                                    tools=("swift",)))
            checks.append(Check("Mac tests, helpers and app build", not_here='CI\'s "Mac: build and tests" runs them'))
        else:
            checks.append(Check("Mac Swift and project checks", not_here='they need macOS; CI\'s "Mac: build and tests" runs them'))

    if "ios" in selection.suites:
        if darwin:
            checks += swift_checks("iOS", files((".swift",), ("ios/",), broad), scratch)
            checks += project_checks("iOS", "ios/project.yml", selection, files(PROJECT_FILES, ("ios/",), True))
            if touched("ios/Keyboard/", "ios/Shared/", "ios/Recording/", "ios/Harness/"):
                checks += ios_type_checks(tracked)
            checks.append(Check("iOS app build and simulator tests", not_here='CI\'s "iOS: build and tests" runs them'))
        else:
            checks.append(Check("iOS Swift and project checks", not_here='they need macOS; CI\'s "iOS: build and tests" runs them'))
    return checks


def web_checks(tests, browser_tests) -> list:
    composer = (f"{WEB}/vendor/autoload.php", "composer install in server/web")
    generated = (f"{WEB}/resources/js/actions", "bun run build in server/web")
    php = {"cwd": WEB, "tools": ("php", "composer"), "files": (composer,)}
    checks = [
        Check("Web: PHP format (Pint)", ("composer", "--no-interaction", "lint:check"), **php),
        Check("Web: PHP analysis (PHPStan)", ("composer", "--no-interaction", "analyse", "--", "--no-progress"), **php),
        Check("Web: TypeScript, lint and format (vp check)", ("node_modules/.bin/vp", "check"), WEB, ("node",),
              ((f"{WEB}/node_modules/.bin/vp", "bun install in server/web"), generated)),
    ]
    if tests:
        names = [path[len(WEB) + 1:] for path in tests]
        checks.append(Check(f"Web: changed Pest tests ({len(names)} files)",
                            ("php", "vendor/bin/pest", "--do-not-cache-result", *names), **php))
    if browser_tests:
        checks.append(Check("Web: changed browser tests", not_here="they need a build and Chromium: composer test:browser"))
    checks.append(Check("Web: full Pest suite", not_here='CI\'s "Server: web checks" runs it'))
    return checks


PROJECT_FILES = (".plist", ".entitlements", "/project.pbxproj")


def swift_checks(part: str, sources, scratch: str) -> list:
    if not sources:
        return []
    # One file per compiler: swiftc refuses two files with the same name. xargs exits nonzero if one fails.
    script = ('list=$1; shift; printf "%s\\0" "$@" > "$list"; '
              'xargs -0 -n 1 -P "$(getconf _NPROCESSORS_ONLN)" xcrun swiftc -parse < "$list"')
    return [Check(f"{part}: Swift syntax ({len(sources)} files)",
                  ("bash", "-c", script, "bash", f"{scratch}/{part}.files", *sources), tools=("xcrun",))]


def project_checks(part: str, spec: str, selection: Selection, project_files) -> list:
    checks = [Check(f"{part}: project files and property lists", ("plutil", "-lint", "-s", *project_files), tools=("plutil",))]
    if spec in selection.paths:
        checks.append(Check(f"{part}: XcodeGen spec", ("xcodegen", "dump", "--type", "summary", "--spec", spec), tools=("xcodegen",)))
    return checks


def ios_type_checks(tracked) -> list:
    """Type-checks the two targets of ios/project.yml that need no DesignKit, with their sources and settings."""
    compiler = ("xcrun", "--sdk", "iphonesimulator", "swiftc", "-typecheck", "-parse-as-library", "-swift-version", "5",
                "-target", "arm64-apple-ios26.0-simulator")

    def sources(*prefixes) -> tuple:
        return tuple(path for path in tracked if path.startswith(prefixes) and path.endswith(".swift"))

    shared = tuple(f"ios/Shared/{name}.swift" for name in ("ProductIdentity", "RecordingAttributes", "VoiceMotion", "VoiceBarPath"))
    keyboard = tuple(path for path in sources("ios/Keyboard/", "ios/Shared/", "ios/Harness/") if path != shared[1])
    headers = tuple(flag for folder in ("ios/Keyboard", "ios/Keyboard/Engine", "ios/Keyboard/Engine/AOSPTrie/include")
                    for flag in ("-Xcc", "-I", "-Xcc", folder))
    return [
        Check("iOS: recording extension types", (*compiler, "-module-name", "OperatorRecording", *sources("ios/Recording/"), *shared),
              tools=("xcrun",)),
        Check("iOS: keyboard types", (*compiler, "-module-name", "KeyboardHarness", "-import-objc-header",
                                      "ios/Keyboard/Keyboard-Bridging-Header.h", *headers, *keyboard), tools=("xcrun",)),
    ]


def problem(root: Path, check: Check) -> Optional[str]:
    """What is missing to run a check. Installing it is left to the caller."""
    for tool in check.tools:
        if not shutil.which(tool):
            return f"missing required tool: {tool}"
    for path, setup in check.files:
        if not (root / path).exists():
            return f"missing {path} (run {setup})"
    return None


def run(root: Path, check: Check) -> bool:
    missing = problem(root, check)
    if missing:
        print(f"FAIL        {check.name}: {missing}", flush=True)
        return False
    started = time.monotonic()
    result = subprocess.run(check.command, cwd=root / check.cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    seconds = f"{time.monotonic() - started:5.1f} s"
    if result.returncode:
        print(f"FAIL {seconds}  {check.name} (exit {result.returncode})", flush=True)
        sys.stdout.buffer.write(result.stdout)
        print(flush=True)
        return False
    print(f"PASS {seconds}  {check.name}", flush=True)
    return True


def main(system: str) -> int:
    started = time.monotonic()
    if system not in ("Linux", "Darwin"):
        print(f"task-check: unsupported system {system}", file=sys.stderr)
        return 1
    base = os.environ.get("TASK_CHECK_BASE") or "origin/main"
    selection = branch_selection(ROOT, base)
    suites = ", ".join(sorted(selection.suites)) or "no suite"
    print(f"task-check on {system}: {len(selection.paths)} changed paths since the merge base with {base} affect {suites}")
    if selection.uncertain:
        print(f"Checking everything: {selection.uncertain}")
    if git(ROOT, "status", "--porcelain").strip():
        print("Note: uncommitted changes do not select checks. Commit them first.")

    tracked = [path for path in git(ROOT, "ls-tree", "-r", "-z", "--name-only", "HEAD").split("\0") if path]
    with tempfile.TemporaryDirectory(prefix="operator-task-check.") as scratch:
        checks = plan_checks(selection, tracked, system, scratch)
        failed = [check.name for check in checks if not check.not_here and not run(ROOT, check)]
    for check in checks:
        if check.not_here:
            print(f"N/A         {check.name}: {check.not_here}")
    ran = sum(not check.not_here for check in checks)
    print(f"task-check: {ran - len(failed)} of {ran} checks passed in {time.monotonic() - started:.1f} s")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
