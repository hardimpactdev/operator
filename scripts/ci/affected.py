"""Which test suites a change affects: the one path selector for CI and scripts/task-check.sh.

`suites_for` maps one repository path to the suites that build or test it. The first matching rule
wins, and a path that no rule knows selects every suite. Add a "no suite" rule only for a file that
no build or test reads. Standard library only, Python 3.9 or later (macOS ships 3.9).
"""
from __future__ import annotations

import re
import subprocess
from typing import NamedTuple

SUITES = ("mac", "ios", "server")
ALL = frozenset(SUITES)
NONE: frozenset = frozenset()
MAC = frozenset({"mac"})
IOS = frozenset({"ios"})
SERVER = frozenset({"server"})

RULES = tuple(
    (re.compile(pattern), suites)
    for pattern, suites in (
        # CI itself, this selector and the generators that write into all three parts.
        (r"\.github/", ALL),
        (r"scripts/", ALL),
        # The mark: server/web's BrandingTest.php reads operator.svg, and
        # scripts/generate-branding.sh turns these files into Mac, iOS and web artwork.
        (r"branding/README\.md$", NONE),
        (r"branding/", ALL),
        # Repository documents and agent settings. No build or test reads them.
        (r"(README|AGENTS|CLAUDE|DESIGNKIT-ICONS)\.md$", NONE),
        (r"(LICENSE|NOTICE|THIRD-PARTY-NOTICES|\.mcp\.json)$", NONE),
        (r"\.(agents|claude|codex)/", NONE),
        # Compiled into the Mac app (mac/app/project.yml); mac/scripts/test-voice-parity.sh also
        # checks VoiceMotion against the Mac's TypeScript port.
        (r"ios/Shared/(VoiceMotion|VoiceBarPath)\.swift$", MAC | IOS),
        (r"ios/(AGENTS|design/DESIGN|prediction-test/README)\.md$", NONE),
        (r"ios/", IOS),
        # Bundled for Settings, About (mac/app/project.yml), and read by AboutTextsTests.
        (r"mac/docs/privacy\.md$", MAC),
        (r"mac/((AGENTS|README)|docs/[^/]+)\.md$", NONE),
        (r"mac/", MAC),
        # Markdown in server/web is not listed here: `vp check` checks its format.
        (r"server/(README|docs/[^/]+|engine/(bench|fixtures|parity)/README)\.md$", NONE),
        (r"server/", SERVER),
    )
)


class Selection(NamedTuple):
    suites: frozenset
    paths: tuple
    # Why every suite is selected without looking at the paths, or "".
    uncertain: str = ""


class GitError(Exception):
    pass


def git(root, *args) -> str:
    result = subprocess.run(["git", "-C", str(root), *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise GitError(f"git {args[0]} failed with exit {result.returncode}")
    return result.stdout.decode("utf-8", "surrogateescape")


def suites_for(path: str) -> frozenset:
    for pattern, suites in RULES:
        if pattern.match(path):
            return suites
    return ALL


def changed_paths(root, base: str, head: str) -> tuple:
    """Every path that differs between two commits. Without rename detection a rename is a delete
    and an add, so both of its sides are listed."""
    out = git(root, "diff-tree", "-r", "-z", "--name-only", "--no-renames", "--no-ext-diff", base, head, "--")
    return tuple(path for path in out.split("\0") if path)


def select(paths) -> Selection:
    paths = tuple(paths)
    return Selection(frozenset().union(*(suites_for(path) for path in paths)), paths)


def everything(reason: str, paths=()) -> Selection:
    return Selection(ALL, tuple(paths), reason)
