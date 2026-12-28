#!/usr/bin/env python3
"""Tests for the path selector, the CI planner, ci.yml, the suites' runners and scripts/task-check.sh.

    python3 scripts/ci/test_ci.py [name of a test or class]

Needs git and bash, no network. Every API answer, commit and tool here is synthetic.
"""
import copy
import http.client
import io
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import affected
import plan
import task_check
from affected import SUITES, changed_paths, everything, select, suites_for

ROOT = Path(__file__).resolve().parents[2]
CI = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
REPO = "hardimpactdev/operator"
KIT, OTHER = "d" * 40, "e" * 40
GIT_ENV = {
    **{key: value for key, value in os.environ.items() if not key.startswith("GIT_")},
    "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
    "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
}
PR_5 = """mac/AGENTS.md mac/app/App/Dictionary/DictionaryPage.swift mac/app/App/MacDemo.swift
    mac/app/Core/Sources/OperatorCore/Settings/Settings.swift mac/docs/dictionary-notes.md mac/docs/privacy.md
    mac/native/Sources/OperatorNative/CorrectionWatcher.swift mac/scripts/run-native.sh mac/scripts/test.sh""".split()


class Repository:
    """A scratch git repository."""

    def __init__(self, test):
        self.root = Path(tempfile.mkdtemp(prefix="operator-ci-test."))
        test.addCleanup(shutil.rmtree, self.root)
        self.git("init", "-q", "-b", "main")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), *args], env=GIT_ENV, check=True, stdout=subprocess.PIPE).stdout.decode().strip()

    def commit(self, files, message="change"):
        for path, content in files.items():
            target = self.root / path
            if content is None:
                target.unlink()
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")


class SelectorTest(unittest.TestCase):
    def assertSelects(self, paths, *suites):
        self.assertEqual(select(paths).suites, frozenset(suites), paths)

    def test_ordinary_changes_select_their_own_suite(self):
        self.assertSelects(PR_5, "mac")
        self.assertSelects(["ios/AGENTS.md", "ios/App/RecordingLive.swift", "ios/scripts/dictation-fixture.py"], "ios")
        self.assertSelects(["ios/Shared/ProductStorage.swift"], "ios")
        self.assertSelects(["server/web/app/Models/User.php"], "server")
        self.assertSelects(["server/engine/operator_server/server.py"], "server")

    def test_shared_inputs_select_every_consumer(self):
        self.assertSelects(["ios/Shared/VoiceMotion.swift"], "mac", "ios")
        self.assertSelects(["ios/Shared/VoiceBarPath.swift"], "mac", "ios")
        self.assertSelects(["mac/docs/privacy.md"], "mac")
        self.assertSelects(["mac/package.json", "mac/bun.lock"], "mac")
        self.assertSelects(["ios/project.yml"], "ios")
        self.assertSelects(["server/web/composer.lock"], "server")
        # `vp check` checks the format of Markdown in server/web.
        self.assertSelects(["server/web/AGENTS.md"], "server")
        for path in ("branding/operator.svg", "scripts/generate-branding.py", "scripts/generate-branding.sh"):
            self.assertSelects([path], *SUITES)

    def test_ci_and_unknown_paths_select_everything(self):
        for path in (".github/workflows/ci.yml", ".github/workflows/apple-signing-inputs.yml", ".github/actionlint.yaml",
                     "scripts/ci/affected.py", "scripts/task-check.sh", ".gitignore", ".gitmodules", "shared/Client.swift",
                     "Makefile", "docs/new.md", "macOS/App.swift"):
            self.assertSelects([path], *SUITES)

    def test_documents_without_a_consumer_select_nothing(self):
        self.assertSelects(["README.md", "AGENTS.md", "LICENSE", "mac/README.md", "mac/docs/routines.md", "ios/AGENTS.md",
                            "server/README.md", "server/docs/platform.md", "branding/README.md", ".mcp.json",
                            ".agents/skills/evaluate-speech-model/SKILL.md"])

    def test_mixed_paths_select_the_union(self):
        self.assertSelects(["README.md", "mac/src/App.tsx", "server/web/routes/web.php"], "mac", "server")
        self.assertSelects(["README.md", "ios/App/Info.plist", "something-new"], *SUITES)

    def test_sources_outside_a_project_select_that_project(self):
        spec = (ROOT / "mac/app/project.yml").read_text(encoding="utf-8")
        outside = re.findall(r"- path: (\.\./\S+)", spec)
        self.assertGreaterEqual(len(outside), 3)
        for path in outside:
            self.assertIn("mac", suites_for(os.path.normpath(f"mac/app/{path}")), path)
        web = "".join(path.read_text(encoding="utf-8") for path in (ROOT / "server/web/tests").rglob("*.php"))
        for path in re.findall(r"base_path\('(\.\./[^']+)'\)", web):
            self.assertIn("server", suites_for(os.path.normpath(f"server/web/{path}")), path)
        for script in (ROOT / "mac/scripts").glob("*.sh"):
            for path in re.findall(r"(?<!\S)\.\./(ios/\S+\.swift)", script.read_text(encoding="utf-8")):
                self.assertIn("mac", suites_for(path), path)

    def test_only_documents_and_agent_settings_are_ignored(self):
        for path in affected.git(ROOT, "ls-files", "-z").split("\0"):
            if path and not suites_for(path):
                self.assertRegex(path, r"\.md$|^(LICENSE|NOTICE|THIRD-PARTY-NOTICES|\.mcp\.json)$|^\.(agents|claude|codex)/")

    def test_deletes_and_both_sides_of_a_rename_count(self):
        repository = Repository(self)
        base = repository.commit({"mac/a.swift": "a\n" * 50, "ios/b.swift": "b\n", "server/web/c.php": "c\n"})
        renamed = repository.commit({"mac/a.swift": None, "ios/a.swift": "a\n" * 50})
        self.assertEqual(select(changed_paths(repository.root, base, renamed)).suites, {"mac", "ios"})
        deleted = repository.commit({"server/web/c.php": None})
        self.assertEqual(changed_paths(repository.root, renamed, deleted), ("server/web/c.php",))

    def test_large_diffs_and_odd_names_are_complete(self):
        repository = Repository(self)
        base = repository.commit({"README.md": "x"})
        files = {f"mac/docs/note-{number}.md": "x" for number in range(4000)}
        files.update({"server/web/z\u00e9\n name.php": "x"})
        head = repository.commit(files)
        paths = changed_paths(repository.root, base, head)
        self.assertEqual(len(paths), 4001)
        self.assertEqual(select(paths).suites, {"server"})


class FakeApi:
    def __init__(self, answers):
        self.answers = answers
        self.calls = []

    def get(self, path, **query):
        self.calls.append((path, query))
        answer = self.answers.get(path)
        if isinstance(answer, list) and answer and isinstance(answer[0], tuple):
            answer = answer.pop(0)[0] if len(answer) > 1 else answer[0][0]
        if answer is None:
            raise plan.NoProof(f"GitHub API {path}: HTTP 403")
        return copy.deepcopy(answer)


class PlanTest(unittest.TestCase):
    """One pull request with a mac/ change, its tested merge commit and its squashed queue candidate."""

    changes = {"mac/App.swift": "new"}

    def setUp(self):
        self.repository = Repository(self)
        self.base = self.repository.commit({
            "README.md": "x", "mac/App.swift": "old", "ios/App.swift": "x", "server/web/a.php": "x",
            ".github/workflows/ci.yml": "x", "scripts/ci/plan.py": "x",
        })
        self.repository.git("checkout", "-q", "-b", "task")
        self.head = self.repository.commit(self.changes)
        self.repository.git("checkout", "-q", "--detach", self.base)
        self.repository.git("merge", "-q", "--no-ff", "-m", "merge", self.head)
        self.merge = self.repository.git("rev-parse", "HEAD")
        self.tree = self.repository.git("rev-parse", "HEAD^{tree}")
        self.pr_payload = {"pull_request": {"number": 7, "head": {"sha": self.head}}}
        self.pr_outputs, _, _ = self.plan("pull_request", self.pr_payload, FakeApi({}), run_id="100")
        self.candidate = self.queue(self.base)
        self.answers = self.github()

    def queue(self, base, tree=None):
        candidate = self.repository.git("commit-tree", tree or self.tree, "-p", base, "-m", "squashed (#7)")
        self.repository.git("checkout", "-q", "--detach", candidate)
        self.queue_payload = {"merge_group": {
            "base_sha": base, "base_ref": "refs/heads/main", "head_sha": candidate,
            "head_ref": f"refs/heads/gh-readonly-queue/main/pr-7-{base}"}}
        return candidate

    def github(self):
        selected = {suite for suite in SUITES if self.pr_outputs[suite] == "run"}
        results = {name: "success" for name in plan.GATE_JOBS}
        results.update({job: "success" if suite in selected else "skipped" for suite, jobs in plan.SUITE_JOBS.items() for job in jobs})
        results.update({plan.SIGNING_JOB: "skipped", plan.EVIDENCE_JOB + self.pr_outputs["evidence"]: "success"})
        self.run = {
            "id": 100, "workflow_id": 9, "path": plan.WORKFLOW, "event": "pull_request", "head_sha": self.head,
            "status": "completed", "conclusion": "success", "run_attempt": 1,
            "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
            "referenced_workflows": [{"path": f"{REPO}/{plan.SIGNING_WORKFLOW}@{self.merge}", "sha": self.merge, "ref": "refs/pull/7/merge"}]}
        self.jobs = {"total_count": len(results), "jobs": [
            {"name": name, "status": "completed", "conclusion": result, "run_attempt": 1, "run_id": 100, "head_sha": self.head}
            for name, result in results.items()]}
        self.runs = {"total_count": 1, "workflow_runs": [self.run]}
        self.pull = {"number": 7, "state": "open", "head": {"sha": self.head, "repo": {"full_name": REPO}},
                     "base": {"ref": "main", "repo": {"full_name": REPO}}}
        self.own = {"id": 200, "workflow_id": 9, "path": plan.WORKFLOW, "event": "merge_group", "head_sha": self.candidate}
        self.tested = {"sha": self.merge, "tree": {"sha": self.tree}, "parents": [{"sha": self.base}, {"sha": self.head}]}
        self.rules = [{"type": "merge_queue", "parameters": {"grouping_strategy": "ALLGREEN"}}, {"type": "required_status_checks"}]
        prefix = f"repos/{REPO}"
        return {
            f"{prefix}/rules/branches/main": self.rules,
            f"{prefix}/pulls/7": self.pull,
            f"{prefix}/actions/runs/200": self.own,
            f"{prefix}/actions/workflows/9/runs": self.runs,
            f"{prefix}/actions/runs/100": self.run,
            f"{prefix}/actions/runs/100/attempts/1/jobs": self.jobs,
            f"{prefix}/git/commits/{self.merge}": self.tested,
        }

    def plan(self, event, payload, api, run_id="200", kit=KIT):
        env = {"GITHUB_REPOSITORY": REPO, "GITHUB_RUN_ID": run_id, "GITHUB_RUN_ATTEMPT": "1"}
        return plan.build_plan(self.repository.root, event, payload, env, api, lambda: kit)

    def decisions(self, kit=KIT):
        outputs, _, self.note = self.plan("merge_group", self.queue_payload, FakeApi(self.answers), kit=kit)
        return {suite: outputs[suite] for suite in SUITES}

    def assertRunsAffected(self, reason=None, **options):
        self.assertEqual(self.decisions(**options), {"mac": "run", "ios": "skip", "server": "skip"})
        self.assertIn("No reuse", self.note)
        if reason:
            self.assertIn(reason, self.note)

    def assertRunsEverything(self):
        self.assertEqual(self.decisions(), dict.fromkeys(SUITES, "run"))

    # Selection by event

    def test_pull_request_runs_the_affected_suite_and_records_evidence(self):
        self.assertEqual([self.pr_outputs[suite] for suite in SUITES], ["run", "skip", "skip"])
        self.assertEqual(self.pr_outputs["design_kit"], KIT)
        self.assertRegex(self.pr_outputs["evidence"], r"^[0-9a-f]{64}$")

    def test_push_runs_everything_and_looks_nothing_up(self):
        api = FakeApi({})
        outputs, _, _ = self.plan("push", {}, api)
        self.assertEqual([outputs[suite] for suite in SUITES], ["run"] * 3)
        self.assertEqual((api.calls, outputs["evidence"], outputs["reused_run"]), ([], "", ""))

    def test_pull_request_checkout_that_is_not_its_merge_runs_everything(self):
        outputs, _, _ = self.plan("pull_request", self.pr_payload, FakeApi({}))
        self.assertEqual([outputs[suite] for suite in SUITES], ["run"] * 3)
        self.assertEqual(outputs["evidence"], "")

    def test_documents_only_select_nothing(self):
        tree_source = self.repository
        tree_source.git("checkout", "-q", "--detach", self.base)
        tree_source.commit({"README.md": "y"})
        self.queue(self.base, tree_source.git("rev-parse", "HEAD^{tree}"))
        self.assertEqual(self.decisions(), dict.fromkeys(SUITES, "skip"))

    def test_missing_base_or_empty_change_runs_everything(self):
        self.queue_payload["merge_group"]["base_sha"] = OTHER
        self.assertRunsEverything()
        self.queue(self.base, self.repository.git("rev-parse", f"{self.base}^{{tree}}"))
        self.assertRunsEverything()

    def test_other_grouping_or_unreadable_rules_run_everything(self):
        path = f"repos/{REPO}/rules/branches/main"
        for rules in ([{"type": "merge_queue", "parameters": {"grouping_strategy": "HEADGREEN"}}], [], None, {"message": "x"}, [{}]):
            with self.subTest(rules=rules):
                self.answers[path] = rules
                self.assertRunsEverything()

    def test_unresolved_design_kit_stops_the_plan(self):
        def broken():
            raise affected.GitError("git ls-remote failed with exit 128")
        with self.assertRaises(affected.GitError):
            plan.build_plan(self.repository.root, "push", {}, {"GITHUB_REPOSITORY": REPO}, FakeApi({}), broken)

    # Reuse

    def test_identical_solo_candidate_reuses_the_pull_request_run(self):
        self.assertEqual(self.decisions(), {"mac": "reuse", "ios": "skip", "server": "skip"}, self.note)
        self.assertIn("Reused the results of run 100", self.note)

    def test_reuse_reads_only(self):
        api = FakeApi(self.answers)
        self.plan("merge_group", self.queue_payload, api)
        runs = [query for path, query in api.calls if path.endswith("workflows/9/runs")]
        self.assertEqual(runs, [{"event": "pull_request", "head_sha": self.head, "per_page": 100}])
        self.assertNotRegex((ROOT / "scripts/ci/plan.py").read_text(), r"method=|data=|artifacts")

    def test_changed_base_or_predecessor_runs(self):
        # The entry ahead changed ios/ only, so this entry still selects just mac.
        self.repository.git("checkout", "-q", "--detach", self.base)
        ahead = self.repository.commit({"ios/App.swift": "ahead"})
        stacked = self.repository.commit({"mac/App.swift": "new"})
        self.own["head_sha"] = self.queue(ahead, self.repository.git("rev-parse", f"{stacked}^{{tree}}"))
        self.assertRunsAffected("another base or head")
        # The same tree on another base commit does not count either.
        same = self.repository.git("commit-tree", f"{self.base}^{{tree}}", "-p", self.base, "-m", "same tree")
        self.own["head_sha"] = self.queue(same)
        self.assertRunsAffected("another base or head")

    def test_changed_candidate_tree_runs(self):
        self.repository.git("checkout", "-q", "--detach", self.base)
        self.repository.commit({"mac/App.swift": "different"})
        self.own["head_sha"] = self.queue(self.base, self.repository.git("rev-parse", "HEAD^{tree}"))
        self.assertRunsAffected("tested tree differs")

    def test_candidate_with_more_than_one_commit_runs(self):
        first = self.repository.git("commit-tree", f"{self.base}^{{tree}}", "-p", self.base, "-m", "first")
        self.own["head_sha"] = self.queue(first)
        self.queue_payload["merge_group"]["base_sha"] = self.base
        self.assertRunsAffected("not one squashed pull request")

    def test_changed_design_kit_runs(self):
        self.assertRunsAffected("evidence differs", kit=OTHER)

    def test_changed_selection_or_planner_runs(self):
        for change in ({"suites": {"mac", "ios"}}, {"run_attempt": 2}, {"run_id": 101}, {"pr": 8}):
            with self.subTest(change=change):
                inputs = dict(repository=REPO, pr=7, head=self.head, merge=self.merge, base=self.base, design_kit=KIT,
                              suites={"mac"}, run_id=100, run_attempt=1)
                self.assertEqual(plan.evidence_digest(self.repository.root, **inputs), self.pr_outputs["evidence"])
                self.assertNotEqual(plan.evidence_digest(self.repository.root, **{**inputs, **change}), self.pr_outputs["evidence"])

    def test_every_doubt_about_the_run_runs(self):
        def job(name):
            return next(item for item in self.jobs["jobs"] if item["name"].startswith(name))

        doubts = {
            "failed run": lambda: self.run.update(conclusion="failure"),
            "cancelled run": lambda: self.run.update(conclusion="cancelled"),
            "other workflow": lambda: self.run.update(workflow_id=10),
            "other workflow file": lambda: self.run.update(path=".github/workflows/other.yml"),
            "other event": lambda: self.run.update(event="push"),
            "stale head": lambda: self.run.update(head_sha=OTHER),
            "fork run": lambda: self.run.update(head_repository={"full_name": "someone/operator"}),
            "fork pull request": lambda: self.pull["head"].update(repo={"full_name": "someone/operator"}),
            "deleted fork": lambda: self.pull["head"].update(repo=None),
            "closed pull request": lambda: self.pull.update(state="closed"),
            "other base branch": lambda: self.pull["base"].update(ref="release"),
            "pushed again": lambda: self.pull["head"].update(sha=OTHER),
            "no run": lambda: self.runs.update(total_count=0, workflow_runs=[]),
            "two runs": lambda: self.runs.update(total_count=2, workflow_runs=[self.run, self.run]),
            "unlisted run": lambda: self.runs.update(total_count=2),
            "no merge commit": lambda: self.run.update(referenced_workflows=[]),
            "other pull request's merge": lambda: self.run["referenced_workflows"][0].update(ref="refs/pull/8/merge"),
            "invalid merge commit": lambda: self.run["referenced_workflows"][0].update(sha="main"),
            "tested on another base": lambda: self.tested.update(parents=[{"sha": OTHER}, {"sha": self.head}]),
            "tested another tree": lambda: self.tested.update(tree={"sha": OTHER}),
            "partial rerun": lambda: (self.run.update(run_attempt=2), self.answers.update(
                {f"repos/{REPO}/actions/runs/100/attempts/2/jobs": self.jobs}), job("Mac suite").update(run_attempt=2)),
            "full rerun with old evidence": lambda: (self.run.update(run_attempt=2), self.answers.update(
                {f"repos/{REPO}/actions/runs/100/attempts/2/jobs": self.jobs}),
                [item.update(run_attempt=2) for item in self.jobs["jobs"]]),
            "failed suite": lambda: job("Mac suite").update(conclusion="failure"),
            "skipped suite": lambda: job("Mac suite").update(conclusion="skipped"),
            "failed session checks": lambda: job("Mac session checks").update(conclusion="failure"),
            "skipped session checks": lambda: job("Mac session checks").update(conclusion="skipped"),
            "no session checks": lambda: (self.jobs["jobs"].remove(job("Mac session checks")), self.jobs.update(total_count=11)),
            "failed gate": lambda: job("Required checks").update(conclusion="failure"),
            "unselected suite ran": lambda: job("iOS suite").update(conclusion="success"),
            "missing job": lambda: self.jobs.update(total_count=11, jobs=self.jobs["jobs"][1:]),
            "incomplete job list": lambda: self.jobs.update(total_count=13),
            "duplicate job": lambda: self.jobs["jobs"].append(dict(job("Mac suite"))),
            "job of another run": lambda: job("Mac suite").update(run_id=99),
            "unknown job": lambda: self.jobs["jobs"].append({**job("Mac suite"), "name": "Extra"}),
            "no evidence": lambda: self.jobs["jobs"].remove(job(plan.EVIDENCE_JOB)),
            "wrong evidence": lambda: job(plan.EVIDENCE_JOB).update(name=plan.EVIDENCE_JOB + "0" * 64),
            "failed evidence": lambda: job(plan.EVIDENCE_JOB).update(conclusion="failure"),
            "own run unknown": lambda: self.own.update(event="push"),
            "own run of another workflow": lambda: self.own.update(path=".github/workflows/other.yml"),
            "own run of another candidate": lambda: self.own.update(head_sha=OTHER),
            "other pull request": lambda: self.pull.update(number=8),
            "other base repository": lambda: self.pull["base"].update(repo={"full_name": "someone/operator"}),
            "other run repository": lambda: self.run.update(repository={"full_name": "someone/operator"}),
            "listed as failed": lambda: self.runs.update(workflow_runs=[{**self.run, "conclusion": "failure"}]),
            "listed with a stale head": lambda: (self.run.update(head_sha=OTHER),
                                                 [item.update(head_sha=OTHER) for item in self.jobs["jobs"]]),
            "two merge commits": lambda: self.run["referenced_workflows"].append(dict(self.run["referenced_workflows"][0])),
            "merge commit of another workflow": lambda: self.run["referenced_workflows"][0].update(path=f"{REPO}/other.yml@{self.merge}"),
            "another commit answered": lambda: self.tested.update(sha=OTHER),
            "one job of another attempt": lambda: job("Mac suite").update(run_attempt=2),
            "one job of another commit": lambda: job("Mac suite").update(head_sha=OTHER),
            "restarted meanwhile": lambda: self.answers.update(
                {f"repos/{REPO}/actions/runs/100": {**self.run, "run_attempt": 2, "status": "queued", "conclusion": None}}),
            "nonsense": lambda: self.run.update(referenced_workflows=7),
        }
        for name, doubt in doubts.items():
            with self.subTest(name):
                self.answers = self.github()
                doubt()
                # Keep the list's own count right unless the count is the point.
                if name in ("duplicate job", "unknown job", "no evidence"):
                    self.jobs["total_count"] = len(self.jobs["jobs"])
                self.assertRunsAffected()

    def test_any_denied_api_call_runs(self):
        for path in list(self.answers):
            if "/rules/" in path:
                continue
            with self.subTest(path):
                self.answers = self.github()
                self.answers[path] = None
                self.assertRunsAffected("HTTP 403")

    def test_a_connection_dropped_inside_any_answer_runs(self):
        class Truncated(io.BytesIO):
            def read(self, *args):
                raise http.client.IncompleteRead(b'{"par', 100)

        class Opener:
            """Real Api, synthetic answers: every GET succeeds except the one for `dropped`."""

            def __init__(self, answers, dropped, response):
                self.answers, self.dropped, self.response = answers, dropped, response

            def open(self, request, timeout):
                path = request.full_url.split("api.invalid/")[1].split("?")[0]
                return self.response() if path == self.dropped else io.BytesIO(json.dumps(self.answers[path]).encode())

        def planned(dropped, response=Truncated):
            api = plan.Api("https://api.invalid", "synthetic")
            api.opener = Opener(self.answers, dropped, response)
            outputs, _, self.note = self.plan("merge_group", self.queue_payload, api)
            return [outputs[suite] for suite in SUITES], outputs["reused_run"]

        self.assertEqual(planned(None), (["reuse", "skip", "skip"], "100"))
        for path in self.answers:
            with self.subTest(path):
                rules = path.endswith("/rules/branches/main")
                self.assertEqual(planned(path), (["run"] * 3 if rules else ["run", "skip", "skip"], ""))
                if not rules:
                    self.assertIn("IncompleteRead", self.note)

        def broken():
            raise RuntimeError("a defect in the planner")
        with self.assertRaises(RuntimeError):
            planned(f"repos/{REPO}/rules/branches/main", broken)

    def test_waits_only_for_a_run_that_already_passed_its_required_checks(self):
        unfinished = {**self.run, "status": "in_progress", "conclusion": None}
        self.runs["workflow_runs"] = [unfinished]
        slept = []

        def prove(clock=lambda: 0):
            return plan.prove(self.repository.root, self.queue_payload, REPO, "200", {"mac"}, KIT, FakeApi(self.answers), slept.append, clock)

        self.assertEqual((prove(), slept), (100, [plan.POLL_SECONDS]))
        self.answers[f"repos/{REPO}/actions/runs/100"] = unfinished
        ticks = itertools.count(0, 50)
        with self.assertRaisesRegex(plan.NoProof, "in time"):
            prove(lambda: next(ticks))
        slept.clear()
        next(job for job in self.jobs["jobs"] if job["name"] == "Mac: build and tests").update(status="in_progress", conclusion=None)
        with self.assertRaisesRegex(plan.NoProof, "still testing"):
            prove()
        self.assertEqual(slept, [])

    def test_report_keeps_hostile_names_on_one_line(self):
        outputs = {**dict.fromkeys(SUITES, "run"), "design_kit": KIT}
        text = plan.report(outputs, select(["mac/a\n::error::x"]), "")
        self.assertNotRegex(text, r"(?m)^::")


def job(name):
    """The text of one job in ci.yml."""
    return re.search(rf"(?ms)^  {name}:\n.*?(?=^  \S|\Z)", CI)[0]


def script(name):
    return textwrap.dedent(job(name).split("        run: |\n", 1)[1])


GATES = {"mac": "mac-tests", "ios": "ios-tests", "server": "server-checks"}


class WorkflowTest(unittest.TestCase):
    def bash(self, name, **env):
        with tempfile.NamedTemporaryFile() as output:
            result = subprocess.run(["bash", "-c", script(name)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    env={"PATH": os.environ["PATH"], "GITHUB_OUTPUT": output.name, "GITHUB_RUN_ATTEMPT": "1", **env})
        return result.returncode == 0

    def test_required_names_are_exact_unique_and_always_evaluated(self):
        for suite, gate in GATES.items():
            name = plan.REQUIRED_JOBS[suite]
            self.assertEqual(len(re.findall(rf'(?m)^    name: "?{re.escape(name)}"?$', CI)), 1, name)
            text = job(gate)
            jobs, result = f"{suite}-suite", f"needs.{suite}-suite.result"
            if suite == "mac":  # Two jobs; test_mac_check_requires_both_mac_jobs evaluates this expression.
                jobs, session = "mac-suite, mac-session", "needs.mac-session.result"
                result = f"{result} == {session} && {result} || format('{{0}}, session checks {{1}}', {result}, {session})"
            self.assertIn(f'    name: "{name}"\n    if: always()\n    needs: [plan, {jobs}]\n    runs-on: ubuntu-24.04\n', text)
            for value in (f"DECISION: ${{{{ needs.plan.outputs.{suite} }}}}", f"SUITE_RESULT: ${{{{ {result} }}}}\n",
                          "PLAN_RESULT: ${{ needs.plan.result }}", "permissions: {}"):
                self.assertIn(value, text)
            self.assertEqual(script(gate), script("mac-tests"))

    def test_names_match_the_planner(self):
        names = set(re.findall(r'(?m)^    name: "?(.+?)"?$', CI))
        self.assertEqual(names, {*plan.GATE_JOBS, *(name for names in plan.SUITE_JOBS.values() for name in names), plan.SIGNING_JOB,
                                 plan.EVIDENCE_JOB + "${{ needs.plan.outputs.evidence }}"})
        self.assertLessEqual(len(plan.EVIDENCE_JOB) + 64, 100)

    def test_required_check_accepts_only_the_planned_result(self):
        accepted = {("success", "run", "success", event, run) for event in ("pull_request", "merge_group", "push") for run in ("", "12")}
        accepted |= {("success", "skip", "skipped", event, run) for event in ("pull_request", "merge_group") for run in ("", "12")}
        accepted.add(("success", "reuse", "skipped", "merge_group", "12"))
        results = ("success", "failure", "cancelled", "skipped", "")
        for case in itertools.product(results, ("run", "skip", "reuse", "", "RUN"), results, ("pull_request", "merge_group", "push"), ("", "12")):
            # A failed plan fails whatever else happened; one combination of the rest is enough.
            if case[0] != "success" and case[1:] != ("skip", "skipped", "merge_group", "12"):
                continue
            with self.subTest(case):
                passed = self.bash("mac-tests", PLAN_RESULT=case[0], DECISION=case[1], SUITE_RESULT=case[2],
                                   GITHUB_EVENT_NAME=case[3], REUSED_RUN=case[4])
                self.assertEqual(passed, case in accepted)

    def test_suites_run_only_when_planned_and_on_the_planned_design_kit(self):
        for suite in SUITES:
            self.assertIn(f"    needs: [plan]\n    if: needs.plan.outputs.{suite} == 'run'", job(f"{suite}-suite"))
        for suite in ("mac", "ios"):
            self.assertIn("&& needs.plan.outputs.design_kit != ''\n", job(f"{suite}-suite"))
            self.assertIn("repository: hardimpactdev/design-kit\n          ref: ${{ needs.plan.outputs.design_kit }}\n", job(f"{suite}-suite"))

    def test_mac_check_requires_both_mac_jobs(self):
        expression = re.search(r"SUITE_RESULT: \$\{\{(.+)\}\}", job("mac-tests"))[1]
        results = ("success", "failure", "cancelled", "skipped")
        for suite, session in itertools.product(results, repeat=2):
            combined = evaluate(expression, needs={"mac-suite": {"result": suite}, "mac-session": {"result": session}})
            for decision, accepted in (("run", "success"), ("skip", "skipped"), ("reuse", "skipped")):
                with self.subTest(suite=suite, session=session, decision=decision):
                    passed = self.bash("mac-tests", PLAN_RESULT="success", DECISION=decision, SUITE_RESULT=combined,
                                       GITHUB_EVENT_NAME="merge_group", REUSED_RUN="12")
                    self.assertEqual(passed, suite == session == accepted)

    def test_session_checks_run_hosted_and_cover_what_the_suite_leaves_out(self):
        session = job("mac-session")
        self.assertIn("    needs: [plan]\n    if: needs.plan.outputs.mac == 'run'\n    runs-on: xcode-27\n", session)
        self.assertIn("run: bash mac/scripts/test-session.sh\n", session)
        suite, helpers, checks = ((ROOT / f"mac/scripts/{name}.sh").read_text() for name in ("test-ci", "test", "test-session"))
        self.assertIn("OPERATOR_SKIP_SESSION_CHECKS=1 bash scripts/test.sh\n", suite)
        self.assertIn("bash scripts/test-native.sh --skip WindowServerTests\n", suite)
        self.assertIn("    bash scripts/test-session.sh helpers\n", helpers)
        self.assertIn("--filter WindowServerTests\n", checks)
        tests = (ROOT / "mac/app/Core/Tests/OperatorPlatformTests/Keyboard/KeyboardPlatformTests.swift").read_text()
        self.assertIn("@Suite struct WindowServerTests {\n", tests)
        for name in ("test-clipboard.swift", "test-cursor-insertion.swift"):
            self.assertIn(name, checks)
            self.assertNotIn(name, helpers)

    def test_verdict_requires_all_three_checks(self):
        self.assertIn("    if: always()\n    needs: [mac-tests, ios-tests, server-checks]\n", job("checks-verdict"))
        for results in itertools.product(("success", "failure", "skipped", "cancelled"), repeat=3):
            passed = self.bash("checks-verdict", **dict(zip(("MAC_RESULT", "IOS_RESULT", "SERVER_RESULT"), results)))
            self.assertEqual(passed, results == ("success",) * 3, results)

    def test_required_checks_keep_same_attempt_signing_on_canonical_main_only(self):
        def passes(**changes):
            env = {"VERDICT_RESULT": "success", "VERDICT_ATTEMPT": "1", "APPLE_SIGNING_RESULT": "success", "MACOS_ATTEMPT": "1",
                   "IOS_ATTEMPT": "1", "GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "GITHUB_REPOSITORY": REPO}
            return self.bash("required-checks", **{**env, **changes})

        self.assertTrue(passes())
        for change in ({"VERDICT_RESULT": "failure"}, {"VERDICT_ATTEMPT": "2"}, {"MACOS_ATTEMPT": "2"}, {"IOS_ATTEMPT": ""},
                       {"APPLE_SIGNING_RESULT": "skipped"}, {"APPLE_SIGNING_RESULT": "failure"},
                       {"GITHUB_EVENT_NAME": "pull_request"}, {"GITHUB_REPOSITORY": "someone/operator"}):
            self.assertFalse(passes(**change), change)
        self.assertTrue(passes(GITHUB_EVENT_NAME="merge_group", APPLE_SIGNING_RESULT="skipped", MACOS_ATTEMPT="", IOS_ATTEMPT=""))
        self.assertIn("""    needs: [checks-verdict]
    if: >-
      github.event_name == 'push' && github.ref == 'refs/heads/main'
      && github.repository == 'hardimpactdev/operator'
      && needs.checks-verdict.result == 'success'
""", job("apple-signing-inputs"))

    def test_only_signing_can_write_and_nothing_uses_secrets(self):
        writers = [name for name in re.findall(r"(?m)^  ([a-z-]+):$", CI.split("\njobs:\n")[1]) if ": write" in job(name)]
        self.assertEqual(writers, ["apple-signing-inputs"])
        self.assertNotIn("secrets", CI)
        self.assertNotIn("pull_request_target", CI)
        self.assertEqual(CI.count("github.token"), 1)
        self.assertIn("GH_TOKEN: ${{ github.event_name == 'merge_group' && github.token || '' }}", job("plan"))
        self.assertEqual(CI.count("uses: actions/checkout@"), CI.count("persist-credentials: false"))


def runner(name, **context):
    """Evaluates the runs-on expression of one job for a GitHub context, e.g. event_name="push"."""
    expression = re.search(r"(?s)    runs-on: >-\n +\$\{\{(.+?)\}\}\n", job(name))[1]
    return evaluate(expression, github={"repository": REPO, **context}, vars=context.get("vars", {}))


def evaluate(expression, **contexts):
    """Evaluates a GitHub expression that uses only contexts, literals, ==, &&, || and format()."""
    def value(match):
        node = contexts
        for key in match[0].split("."):
            node = node.get(key) if isinstance(node, dict) else None
        return repr(node)

    parts = re.split(r"('[^']*')", expression)  # The odd parts are string literals.
    parts[::2] = [re.sub(r"\b(?:github|vars|needs)(?:\.[\w-]+)+", value, part).replace("&&", " and ").replace("||", " or ") for part in parts[::2]]
    return eval(" ".join("".join(parts).split()), {"__builtins__": {}, "format": lambda text, *values: text.format(*values)})


class RunnerTest(unittest.TestCase):
    """Where the Mac and iOS suites run, and what they do to that machine."""

    owner, orbit, queue, stranger = 18613261, 331678173, 118344674, 7

    def assertRuns(self, expected, **context):
        for name in ("mac-suite", "ios-suite"):
            with self.subTest(job=name, **context):
                self.assertEqual(runner(name, **{"vars": {"ORBIT_STUDIO_CI_ENABLED": "true"}, **context}), expected)

    def pull_request(self, user, association="NONE", repo=REPO):
        return {"event_name": "pull_request", "ref": "refs/pull/7/merge", "actor_id": str(user), "event": {"pull_request": {
            "head": {"repo": repo and {"full_name": repo}}, "user": {"id": user}, "author_association": association}}}

    def trusted(self):
        yield from (self.pull_request(self.stranger, association) for association in ("OWNER", "MEMBER", "COLLABORATOR"))
        yield from (self.pull_request(user) for user in (self.owner, self.orbit))
        yield from ({"event_name": "push", "ref": "refs/heads/main", "actor_id": str(user)} for user in (self.owner, self.queue))
        yield from ({"event_name": "merge_group", "ref": "refs/heads/gh-readonly-queue/main/pr-7-0", "actor_id": str(user)}
                    for user in (self.owner, self.orbit))

    def test_trusted_runs_use_orbit_studio_only_when_enabled(self):
        for context in self.trusted():
            self.assertRuns("orbit-studio", **context)
            for variables in ({}, {"ORBIT_STUDIO_CI_ENABLED": ""}, {"ORBIT_STUDIO_CI_ENABLED": "false"}):
                self.assertRuns("xcode-27", **{**context, "vars": variables})
            self.assertRuns("xcode-27", **{**context, "repository": "someone/operator"})

    def test_forks_and_untrusted_runs_stay_hosted(self):
        for repo in ("someone/operator", None):
            for user, association in itertools.product((self.owner, self.orbit, self.stranger), ("OWNER", "MEMBER", "COLLABORATOR", "NONE")):
                self.assertRuns("xcode-27", **self.pull_request(user, association, repo))
        for association in ("CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", "NONE", None):
            for user in (self.stranger, self.queue):
                self.assertRuns("xcode-27", **self.pull_request(user, association))
        for user in (self.stranger, self.orbit):
            self.assertRuns("xcode-27", event_name="push", ref="refs/heads/main", actor_id=str(user))
        self.assertRuns("xcode-27", event_name="push", ref="refs/heads/other", actor_id=str(self.owner))
        for user in (self.stranger, self.queue):
            self.assertRuns("xcode-27", event_name="merge_group", actor_id=str(user))
        self.assertRuns("xcode-27", event_name="workflow_dispatch", ref="refs/heads/main", actor_id=str(self.owner))

    def test_no_other_job_can_use_orbit_studio(self):
        jobs = [name for name in re.findall(r"(?m)^  ([a-z-]+):$", CI.split("\njobs:\n")[1]) if "'orbit-studio'" in job(name)]
        self.assertEqual(jobs, ["mac-suite", "ios-suite"])

    def test_suites_keep_installed_tools_and_clean_up_a_self_hosted_runner(self):
        steps = {name: job(name).split("\n      - name: ")[1:] for name in ("mac-suite", "ios-suite")}
        for name in steps:
            for line in re.findall(r".*brew install.*", job(name)):
                self.assertRegex(line, r"command -v (\S+) \|\| brew install (xcodegen|ripgrep)$")
            self.assertIn("bash ../scripts/ci/prepare-runner.sh /Applications/Xcode_27.2.app/Contents/Developer", job(name))
            self.assertNotIn("DEVELOPER_DIR:", job(name))
            self.assertIn("if: always() && runner.environment == 'self-hosted'\n", steps[name][-1])
        self.assertEqual(steps["mac-suite"][-1].strip(), steps["ios-suite"][-1].strip())
        cache = next(step for step in steps["mac-suite"] if "Swatinem/rust-cache@" in step)
        self.assertIn("if: runner.environment == 'github-hosted'\n", cache)
        self.assertEqual(CI.count("Swatinem/rust-cache@"), 1)

        root = self.scratch({"xcrun": 'echo "$*" >> "$LOG"'})
        (root / "operator-ci/tmp").mkdir(parents=True)
        (root / "operator-ci/simulator").write_text("CREATED\n")
        for _ in range(2):  # The second time there is nothing left to clean up.
            self.assertEqual(self.clean_up(root)[0], 0)
        self.assertFalse((root / "operator-ci").exists())
        self.assertEqual((root / "log").read_text().splitlines(), ["simctl shutdown CREATED", "simctl delete CREATED"])

    def clean_up(self, root):
        """Runs the last step of the suites with `root` as the runner's temporary folder."""
        step = job("ios-suite").split("\n      - name: ")[-1]
        return self.run_script(root, "-e", "-c", textwrap.dedent(step.split("run: |\n", 1)[1]))

    def scratch(self, tools):
        root = Path(tempfile.mkdtemp(prefix="operator-ci-test."))
        self.addCleanup(shutil.rmtree, root)
        (root / "bin").mkdir()
        for tool, body in tools.items():
            (root / "bin" / tool).write_text(f"#!{shutil.which('bash')}\n{body}\n")
            (root / "bin" / tool).chmod(0o755)
        return root

    def run_script(self, root, *command, **env):
        env = {"PATH": f"{root}/bin:{os.environ['PATH']}", "HOME": str(root), "LOG": f"{root}/log", **env}
        result = subprocess.run(["bash", *command], cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return result.returncode, result.stdout.decode()

    def prepare(self, environment, installed):
        root = self.scratch({"xcodebuild": 'echo "Xcode at $DEVELOPER_DIR"', "xcode-select": "echo /selected", "brew": "", "cargo": ""})
        (root / "Xcode").mkdir()
        (root / "operator-ci").mkdir()
        (root / "operator-ci/old").touch()
        code, out = self.run_script(root, str(ROOT / "scripts/ci/prepare-runner.sh"), str(root / ("Xcode" if installed else "Missing")),
                                    RUNNER_ENVIRONMENT=environment, RUNNER_TEMP=str(root), GITHUB_ENV=f"{root}/env", GITHUB_PATH=f"{root}/path")
        lines = (root / "env").read_text().splitlines() if (root / "env").exists() else []
        return root, code, out, dict(line.split("=", 1) for line in lines)

    def test_prepare_selects_the_wanted_xcode_or_the_one_of_a_self_hosted_runner(self):
        root, code, out, env = self.prepare("github-hosted", True)
        self.assertEqual((code, env), (0, {"DEVELOPER_DIR": f"{root}/Xcode"}), out)
        _, code, out, env = self.prepare("github-hosted", False)
        self.assertEqual((code, env), (1, {}), out)
        root, _, _, env = self.prepare("self-hosted", True)
        self.assertEqual(env["DEVELOPER_DIR"], f"{root}/Xcode")
        _, code, out, env = self.prepare("self-hosted", False)
        self.assertEqual((code, env["DEVELOPER_DIR"]), (0, "/selected"), out)

    def test_prepare_isolates_a_self_hosted_runner(self):
        root, _, _, env = self.prepare("self-hosted", True)
        self.assertFalse((root / "operator-ci/old").exists())
        self.assertTrue(Path(env["TMPDIR"]).is_dir())
        self.assertEqual(env.pop("TMPDIR"), env["OPERATOR_SCRATCH"])
        del env["DEVELOPER_DIR"]
        scripts = "".join((ROOT / path).read_text() for path in ("mac/scripts/test.sh", "mac/scripts/test-native.sh", "ios/scripts/test-ci.sh"))
        for name, path in env.items():
            self.assertTrue(path.startswith(f"{root}/operator-ci/"), path)
            self.assertIn(f"${{{name}:-", scripts)

    # The scripts of both suites that create temporary files, with the empty files each one needs here.
    helpers = {
        "mac/scripts/test.sh": ("mac/scripts/test-session.sh", "mac/scripts/test-whisper.sh", "mac/scripts/test-speech-presence.sh", "mac/scripts/test-publish-models.py"),
        "mac/scripts/test-native.sh": ("mac/scripts/vm-build-cleanup.sh",),
        **{f"mac/scripts/{name}.sh": () for name in ("test-whisper", "test-speech-presence", "test-voice-parity", "test-demo-storage", "test-update-watcher", "test-session")},
        "ios/scripts/test-storage.sh": (), "ios/scripts/test-ci.sh": ()}

    def test_a_killed_helper_leaves_files_only_where_the_job_cleans_up(self):
        for path, needed in self.helpers.items():
            if path == "ios/scripts/test-ci.sh":
                continue
            for isolated in (True, False):
                if not isolated and path.startswith("ios/"):
                    continue  # Its default is /tmp.
                with self.subTest(path, isolated=isolated):
                    # The first compiler run kills the script, so its trap cannot clean up.
                    root = self.scratch({"swiftc": "kill -9 $PPID", "gunzip": "echo {}"})
                    for name in needed:
                        (root / name).parent.mkdir(parents=True, exist_ok=True)
                        (root / name).touch()
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy(ROOT / path, root / path)
                    work = root / "operator-ci/tmp"
                    work.mkdir(parents=True)
                    env = {"OPERATOR_SCRATCH": str(work), "TMPDIR": str(work)} if isolated else {}
                    code, out = self.run_script(root, path, *["helpers"] * path.endswith("/test.sh"), **env)
                    self.assertEqual(code, -9, out)
                    build = root / "mac/build"
                    left = list(build.iterdir()) if build.exists() else []
                    self.assertEqual((len(list(work.iterdir())), len(left)), (1, 0) if isolated else (0, 1))
                    self.assertEqual(self.clean_up(root)[0], 0)
                    self.assertFalse((root / "operator-ci").exists())

    def test_a_killed_ios_suite_leaves_files_only_where_the_job_cleans_up(self):
        code, out, log, _ = self.ios("self-hosted", kill=True)
        self.assertEqual((code, log[-1]), (-9, "build id=CREATED port="), out)
        root = self.root
        self.assertEqual(len(list((root / "operator-ci/tmp").iterdir())), 2)
        self.assertEqual(self.clean_up(root)[0], 0)
        self.assertFalse((root / "operator-ci").exists())
        self.assertEqual((root / "log").read_text().splitlines()[-2:], ["simctl shutdown CREATED", "simctl delete CREATED"])

    def test_no_check_names_its_own_temporary_folder(self):
        # Every shell script that the suites start, from the two entry points.
        found, queue = set(), ["mac/scripts/test-ci.sh", "ios/scripts/test-ci.sh"]
        while queue:
            path = queue.pop()
            if path not in found:
                found.add(path)
                text = (ROOT / path).read_text()
                queue += [f"{path.split('/')[0]}/{name}" for name in re.findall(r"(?m)^\s*(?:\w+=\S+ )*(?:bash|source) (scripts/[\w-]+\.sh)", text)]
        creating = {path for path in found if "mktemp" in (ROOT / path).read_text()}
        self.assertEqual(creating, set(self.helpers))
        for path in creating:
            for line in re.findall(r".*mktemp.*", (ROOT / path).read_text()):
                self.assertIn('"${OPERATOR_SCRATCH:-', line, path)
        # On macOS these ignore TMPDIR; scratchDirectory does not.
        checks = [*(ROOT / "mac/app/Core/Tests").rglob("*.swift"), *(ROOT / "mac/whisper/Tests").glob("*.swift"),
                  ROOT / "mac/scripts/test-audio-stream.swift", ROOT / "mac/scripts/test-update-watcher.swift"]
        for path in checks:
            self.assertNotRegex(path.read_text(), r"\.temporaryDirectory|NSTemporaryDirectory", path)

    simulators = {"devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [{"name": "iPad Pro", "udid": "IPAD"}, {"name": "iPhone 18 Pro", "udid": "PRO"},
                                                        {"name": "iPhone Air", "udid": "AIR"}],
        # A runtime for one iPhone model only.
        "com.apple.CoreSimulator.SimRuntime.iOS-27-3-iPhone19-4": [{"name": "iPhone 19", "udid": "MODEL"}],
        "com.apple.CoreSimulator.SimRuntime.iOS-9-3": [{"name": "iPhone 18 Pro", "udid": "OLD"}],
        "com.apple.CoreSimulator.SimRuntime.watchOS-28-0": [{"name": "Apple Watch", "udid": "WATCH"}]}}
    started = "Test Case '-[DictationTests.A testB]' started."

    def ios(self, environment, *attempts, simulators=None, kill=False):
        """Runs ios/scripts/test-ci.sh with stubbed Xcode tools. `attempts` are the outputs of failing test runs.
        `kill` ends the script during the first build."""
        root = self.scratch({
            "xcodegen": "", "xcrun": 'echo "$*" >> "$LOG"\ncase "$2" in list) cat simulators.json;; create) echo CREATED;; esac',
            "xcodebuild": 'for last; do case "$last" in build|build-for-testing|test|test-without-building) action=$last;; esac; done\n'
                          'echo "$action $4 port=${TEST_RUNNER_OPERATOR_FIXTURE_PORT:-}" >> "$LOG"\n'
                          '[[ ! -e kill ]] || kill -9 $PPID\n'
                          '[[ $action == test-without-building ]] || exit 0\n'
                          'for failure in failure-*; do [[ -e $failure ]] || exit 0; cat "$failure"; rm "$failure"; exit 65; done'})
        scripts = root / "ios/scripts"
        scripts.mkdir(parents=True)
        shutil.copy(ROOT / "ios/scripts/test-ci.sh", scripts)
        for name in ("test-storage.sh", "test-simulator-preflight.py", "sync-product-identity.py"):
            (scripts / name).touch()
        (scripts / "dictation-fixture.py").write_text("import sys, time\nopen(sys.argv[-1], 'w').write('4242')\ntime.sleep(60)\n")
        (root / "ios/simulators.json").write_text(json.dumps(self.simulators if simulators is None else simulators))
        for number, output in enumerate(attempts):
            (root / f"ios/failure-{number}").write_text(output + "\n")
        if kill:
            (root / "ios/kill").touch()
        work = root / "operator-ci"
        (work / "tmp").mkdir(parents=True)
        env = {"OPERATOR_SCRATCH": f"{work}/tmp"} if environment == "self-hosted" else {}
        code, out = self.run_script(root, "ios/scripts/test-ci.sh", RUNNER_ENVIRONMENT=environment, OPERATOR_CI_SIMULATOR=f"{work}/simulator", **env)
        self.root = root
        self.assertEqual(list((root / "ios/build").iterdir()), [], "temporary files are left")
        if not kill:
            self.assertEqual(list((work / "tmp").iterdir()), [], "temporary files are left")
        created = (work / "simulator").read_text().strip() if (work / "simulator").exists() else None
        return code, out, (root / "log").read_text().splitlines(), created

    def test_ios_uses_and_keeps_an_installed_simulator_on_a_hosted_runner(self):
        code, out, log, created = self.ios("github-hosted")
        self.assertEqual((code, created), (0, None), out)
        self.assertEqual(log, ["simctl list devices available -j", "simctl boot PRO", "build id=PRO port=", "build-for-testing id=PRO port=",
                               "simctl bootstatus PRO -b", "test-without-building id=PRO port=4242"])

    def test_ios_creates_and_deletes_its_simulator_elsewhere(self):
        for environment, simulators in (("self-hosted", None), ("", None), ("github-hosted", {"devices": {}})):
            with self.subTest(environment):
                code, out, log, created = self.ios(environment, simulators=simulators)
                self.assertEqual((code, created), (0, "CREATED"), out)
                self.assertIn("test-without-building id=CREATED port=4242", log)
                self.assertEqual(log[-2:], ["simctl shutdown CREATED", "simctl delete CREATED"])
        code, _, log, _ = self.ios("self-hosted", "a failure")
        self.assertEqual((code, log[-1]), (1, "simctl delete CREATED"))

    def test_ios_retries_once_and_only_when_no_test_started(self):
        install = "Error Domain=IXErrorDomain Code=13"
        for failures, expected, runs in (
            ([install], 0, 2), (["Simulator device failed to launch com.nckrtl.operator.ios.dictationharness."], 0, 2),
            ([install, install], 65, 2), ([f"{self.started}\n{install}"], 1, 1), ([f"{self.started}\nfailed"], 1, 1), (["other"], 1, 1),
        ):
            with self.subTest(failures):
                code, out, log, _ = self.ios("github-hosted", *failures)
                self.assertEqual((code, sum(line.startswith("test-without-building") for line in log)), (expected, runs), out)
                self.assertEqual(log.count("simctl shutdown PRO"), runs - 1)
                self.assertEqual(sum(line.startswith("build") for line in log), 2)
                self.assertNotIn("simctl delete PRO", log)


class TaskCheckTest(unittest.TestCase):
    tracked = [path for path in affected.git(ROOT, "ls-tree", "-r", "-z", "--name-only", "HEAD").split("\0") if path]

    def names(self, system, paths, uncertain=False):
        selection = everything("no base") if uncertain else select(paths)
        checks = task_check.plan_checks(selection, [*self.tracked, *paths], system, "/scratch")
        return [check.name for check in checks if not check.not_here], [check.name for check in checks if check.not_here]

    def test_linux_runs_web_and_workflow_checks_and_names_the_rest(self):
        run, skipped = self.names("Linux", ["server/web/app/Models/User.php", "server/web/tests/Unit/ExampleTest.php"])
        self.assertEqual(run, ["Web: PHP format (Pint)", "Web: PHP analysis (PHPStan)", "Web: TypeScript, lint and format (vp check)",
                               "Web: changed Pest tests (1 files)"])
        self.assertEqual(skipped, ["Web: full Pest suite"])
        run, skipped = self.names("Linux", ["mac/app/App/MacDemo.swift", "ios/App/Info.plist"])
        self.assertEqual((run, skipped), ([], ["Mac Swift and project checks", "iOS Swift and project checks"]))
        run, skipped = self.names("Linux", [".github/workflows/ci.yml", "mac/app/App/MacDemo.swift"])
        self.assertEqual(run[:2], ["Workflows (actionlint)", "CI planner and task check tests"])
        self.assertIn("Web: PHP analysis (PHPStan)", run)
        self.assertIn("Mac Swift and project checks", skipped)
        run, skipped = self.names("Linux", ["server/engine/check.py"])
        self.assertEqual(run, ["Python syntax (1 files)", "Server: engine and container defaults", "Server: cleanup code and data load"])
        self.assertEqual(skipped, ["Server: other engine tests"])

    def test_linux_checks_every_kind_of_server_file_it_can(self):
        defaults, load = "Server: engine and container defaults", "Server: cleanup code and data load"
        for path, expected in {
            "server/engine/operator_server/cleanup_data/layout.json": ["JSON syntax (1 files)", defaults, load],
            "server/engine/parity/corpus.jsonl": ["JSON syntax (1 files)", defaults, load],
            "server/docker/php": ["Shell syntax, sh (1 files)", defaults],
            "server/docker/artisan": ["Shell syntax, sh (1 files)", defaults],
            "server/docker/environment.sh": ["Shell syntax, bash (1 files)", defaults],
            "server/compose.yml": [defaults, "Server: compose.yml syntax"],
            "server/Dockerfile": [defaults],
            "server/.dockerignore": [defaults],
        }.items():
            with self.subTest(path):
                self.assertEqual(self.names("Linux", [path])[0], expected)
        for path in self.tracked:
            if suites_for(path) == {"server"}:
                self.assertNotEqual(self.names("Linux", [path])[0], [], path)

    def test_darwin_runs_swift_and_project_checks_and_names_the_rest(self):
        run, skipped = self.names("Darwin", ["mac/app/Core/Sources/OperatorCore/Settings/Settings.swift", "server/web/a.php"])
        self.assertEqual(run, ["Mac: Swift syntax (1 files)", "Mac: project files and property lists",
                               "Mac: OperatorKit compiles (app logic, no app build)"])
        self.assertEqual(skipped, ["Server checks", "Mac tests, helpers and app build"])
        run, _ = self.names("Darwin", ["ios/project.yml", "ios/Shared/VoiceMotion.swift"])
        self.assertEqual(run, ["Mac: Swift syntax (1 files)", "Mac: project files and property lists", "iOS: Swift syntax (1 files)",
                               "iOS: project files and property lists", "iOS: XcodeGen spec", "iOS: recording extension types",
                               "iOS: keyboard types"])

    def test_nothing_affected_runs_nothing_and_a_missing_base_everything(self):
        self.assertEqual(self.names("Linux", ["README.md"]), ([], []))
        for system, check in (("Linux", "Web: PHP analysis (PHPStan)"), ("Darwin", "iOS: keyboard types")):
            self.assertIn(check, self.names(system, [], uncertain=True)[0])

    def test_no_check_builds_an_app_starts_a_simulator_or_installs(self):
        for system in ("Linux", "Darwin"):
            for check in task_check.plan_checks(everything("no base"), self.tracked, system, "/scratch"):
                self.assertNotRegex(" ".join(check.command[:4]), r"xcodebuild|simctl|install|brew|swift test", check.name)

    def test_type_checks_use_the_sources_of_the_xcode_targets(self):
        checks = {check.name: check.command for check in task_check.ios_type_checks(self.tracked)}
        keyboard, recording = checks["iOS: keyboard types"], checks["iOS: recording extension types"]
        self.assertIn("ios/Keyboard/KeyboardView.swift", keyboard)
        self.assertIn("ios/Harness/HarnessApp.swift", keyboard)
        self.assertNotIn("ios/Shared/RecordingAttributes.swift", keyboard)
        self.assertIn("ios/Shared/RecordingAttributes.swift", recording)
        for path in (*keyboard, *recording):
            if path.startswith("ios/"):
                self.assertTrue((ROOT / path).exists(), path)

    def entry(self, system, changes, missing=(), failing=(), base="", real_server=False):
        """Runs scripts/task-check.sh in a scratch checkout, with only stubbed platform tools on PATH.
        The engine is synthetic unless the test asks for it: macOS's Python 3.9 cannot import the real one."""
        repository = Repository(self)
        server = {"server/engine/test_environment.py": "", "server/engine/operator_server/cleanup_terms.py": ""}
        if real_server:
            wanted = re.compile(r"server/(docker/|engine/(test_environment\.py|operator_server/(environment|cleanup_\w+)\.py|operator_server/cleanup_data/))")
            server = {path: (ROOT / path).read_text() for path in self.tracked if wanted.match(path)}
        first = repository.commit({
            **{path: (ROOT / path).read_text() for path in ("scripts/task-check.sh", "scripts/ci/affected.py", "scripts/ci/task_check.py")},
            "scripts/ci/test_ci.py": "", ".gitignore": "bin/\nlog\nserver/web/vendor/\nserver/web/node_modules/\nserver/web/resources/js/actions/\n",
            "mac/app/Core/A.swift": "", "mac/app/Operator.xcodeproj/project.pbxproj": "", "ios/App/A.swift": "",
            "ios/Operator.xcodeproj/project.pbxproj": "", "ios/Shared/Shared.swift": "", **server})
        repository.git("update-ref", "refs/remotes/origin/main", first)
        repository.commit(changes)
        tools = repository.root / "bin"
        tools.mkdir()
        stubs = {tool: f'echo "{tool} $*" >> "{repository.root}/log"; exit {int(tool in failing)}'
                 for tool in ("xcrun", "swift", "plutil", "xcodegen", "actionlint", "composer", "php", "node", "xcodebuild") if tool not in missing}
        stubs["uname"] = f"echo {system}"
        # The real tools by full path: macOS finds some of them by the path they were started with.
        real = {"python3": sys.executable, **{tool: shutil.which(tool) for tool in ("bash", "sh", "git", "xargs", "getconf", "dirname")}}
        stubs.update({tool: f'exec "{path}" "$@"' for tool, path in real.items()})
        for tool, body in stubs.items():
            (tools / tool).write_text(f"#!{shutil.which('bash')}\n{body}\n")
            (tools / tool).chmod(0o755)
        for path in ("vendor/autoload.php", "node_modules/.bin/vp", "resources/js/actions/a.ts"):
            target = repository.root / "server/web" / path
            target.parent.mkdir(parents=True)
            target.write_text(f'#!{shutil.which("bash")}\necho "vp $*" >> "{repository.root}/log"\n')
            target.chmod(0o755)
        environment = {**GIT_ENV, "PATH": str(tools), "TASK_CHECK_BASE": base}
        result = subprocess.run(["bash", "scripts/task-check.sh"], cwd=repository.root, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        log = repository.root / "log"
        self.assertEqual(repository.git("status", "--porcelain"), "")
        return result.returncode, result.stdout.decode(), log.read_text() if log.exists() else ""

    def test_entry_dispatches_a_mixed_change_on_darwin(self):
        code, out, log = self.entry("Darwin", {"mac/app/Core/A.swift": "x", "ios/App/A.swift": "x", "server/web/a.php": "x"})
        self.assertEqual(code, 0, out)
        self.assertIn("xcrun swiftc -parse -swift-version 6 mac/app/Core/A.swift", log)
        self.assertIn("xcrun swiftc -parse -swift-version 5 ios/App/A.swift", log)
        self.assertIn("swift build --package-path mac/app/Core --scratch-path", log)
        self.assertEqual(log.count("plutil -lint"), 2)
        self.assertNotRegex(log, "composer|php|vp|xcodebuild")
        self.assertRegex(out, "N/A +Server checks")

    def test_entry_dispatches_a_mixed_change_on_linux(self):
        code, out, log = self.entry("Linux", {"mac/app/Core/A.swift": "x", "server/web/a.php": "x"})
        self.assertEqual(code, 0, out)
        self.assertEqual(log.splitlines(), ["composer --no-interaction lint:check", "composer --no-interaction analyse -- --no-progress", "vp check"])
        self.assertRegex(out, "N/A +Mac Swift and project checks")

    def test_entry_fails_for_failed_checks_and_missing_tools(self):
        code, out, _ = self.entry("Darwin", {"ios/App/A.swift": "x"}, failing=("xcrun",))
        self.assertEqual(code, 1)
        self.assertRegex(out, r"FAIL .*iOS: Swift syntax[\s\S]*PASS .*iOS: project files")
        code, out, _ = self.entry("Darwin", {"ios/App/A.swift": "x"}, missing=("xcrun",))
        self.assertEqual(code, 1)
        self.assertIn("missing required tool: xcrun", out)
        code, out, _ = self.entry("Linux", {".github/workflows/ci.yml": "x"}, missing=("actionlint",))
        self.assertEqual(code, 1)
        self.assertIn("missing required tool: actionlint", out)

    def test_entry_type_checks_ios_against_ios_27_only(self):
        code, out, log = self.entry("Darwin", {"ios/Shared/Shared.swift": "x"})
        self.assertEqual(code, 0, out)
        checks = [line for line in log.splitlines() if "-typecheck" in line]
        self.assertEqual(len(checks), 2, log)
        for line in checks:
            self.assertIn("xcrun --sdk iphonesimulator swiftc -typecheck", line)
            self.assertIn("-target arm64-apple-ios27.0-simulator", line)
        self.assertNotRegex(log, r"ios26|simctl|xcodebuild")

    @unittest.skipIf(sys.version_info < (3, 10), "the engine needs Python 3.10 or later; the Linux task check and CI run this")
    def test_entry_validates_server_files_on_linux(self):
        data, scripts = "server/engine/operator_server/cleanup_data", "server/docker"
        valid = {f"{data}/layout.json": '{"synthetic": true}', f"{scripts}/php": '#!/bin/sh\nexec true "$@"\n'}
        code, out, _ = self.entry("Linux", valid, real_server=True)
        self.assertEqual(code, 0, out)
        defaults = (ROOT / scripts / "environment.sh").read_text()
        for path, content, failure in (
            (f"{data}/layout.json", '{"synthetic": ', "JSON syntax"),
            (f"{data}/prompt.json", "[1,]", "JSON syntax"),
            (f"{data}/stopwords.json", "{}", "cleanup code and data load"),
            (f"{scripts}/php", "#!/bin/sh\nif true; then\n", "Shell syntax, sh"),
            (f"{scripts}/artisan", '#!/bin/sh\necho "open\n', "Shell syntax, sh"),
            (f"{scripts}/entrypoint.sh", "#!/bin/bash\nif true; then\n", "Shell syntax, bash"),
            (f"{scripts}/environment.sh", defaults.replace("-/data}", "-/other}"), "engine and container defaults"),
            (f"{scripts}/environment.sh", defaults.replace("DATA-", "DATA:-"), "engine and container defaults"),
        ):
            with self.subTest(path=path, content=content[:20]):
                code, out, _ = self.entry("Linux", {path: content}, real_server=True)
                self.assertEqual(code, 1, out)
                self.assertRegex(out, f"FAIL .*{failure}")

    def test_entry_base(self):
        code, out, _ = self.entry("Linux", {"README.md": "x"})
        self.assertEqual(code, 0, out)
        self.assertIn("affect no suite", out)
        code, out, _ = self.entry("Linux", {"README.md": "x"}, base="missing-branch")
        self.assertEqual(code, 0, out)
        self.assertIn("Checking everything: no merge base with 'missing-branch'", out)
        self.assertRegex(out, "PASS .*Server: engine and container defaults")
        code, out, log = self.entry("Darwin", {"README.md": "x"}, base="missing-branch")
        self.assertEqual(code, 0, out)
        self.assertIn("-target arm64-apple-ios27.0-simulator", log)
        self.assertRegex(out, "PASS .*CI planner and task check tests")
        self.assertRegex(out, "N/A +Server checks")


if __name__ == "__main__":
    unittest.main()
