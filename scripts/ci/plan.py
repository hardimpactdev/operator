#!/usr/bin/env python3
"""Plans one CI run: which suites run, which the change does not affect, and which a pull request
run already tested. The "Plan affected suites" job in .github/workflows/ci.yml runs it.

For each suite the output is `run`, `skip` (not affected) or `reuse`. The jobs with the required
check names read these outputs and fail on anything else, so an error here blocks the merge.

- push: every suite runs. Main is always validated in full.
- pull_request: the suites affected between the base and the tested merge commit.
- merge_group: the suites affected between the queue entry's base and the candidate. They are reused
  only when `prove` finds one pull request run that tested the identical inputs; otherwise they run.

What `prove` trusts is what GitHub records about a run, not what the run uploads: the run's
`referenced_workflows` names the merge commit it tested, that commit names its tree and parents, and
the job list gives each result with its attempt. The planner's inputs that GitHub does not record
(the DesignKit commit, the selection) are in the name of the run's evidence job, as a digest.
"""
from __future__ import annotations

import hashlib
import http.client
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from affected import SUITES, GitError, Selection, changed_paths, everything, git, select, suites_for

ROOT = Path(__file__).resolve().parents[2]
DESIGN_KIT_URL = "https://github.com/hardimpactdev/design-kit.git"
WORKFLOW = ".github/workflows/ci.yml"
SIGNING_WORKFLOW = ".github/workflows/apple-signing-inputs.yml"
SHA = re.compile(r"[0-9a-f]{40}\Z")

# Job names in ci.yml. scripts/ci/test_ci.py keeps them equal.
SUITE_JOBS = {"mac": ("Mac suite", "Mac session checks"), "ios": ("iOS suite",), "server": ("Server suite",)}
REQUIRED_JOBS = {"mac": "Mac: build and tests", "ios": "iOS: build and tests", "server": "Server: web checks"}
GATE_JOBS = ("Plan affected suites", *REQUIRED_JOBS.values(), "Checks verdict", "Required checks")
SIGNING_JOB = "Apple signing inputs"
# GitHub cuts job names off at 100 characters; this one has 79.
EVIDENCE_JOB = "PR evidence v1 "

# The queue can start while the pull request run finishes its last small jobs.
WAIT_SECONDS = 120
POLL_SECONDS = 10


class NoProof(Exception):
    """No trustworthy identical pull request run: run the affected suites."""


def need(condition, reason: str) -> None:
    if not condition:
        raise NoProof(reason)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Api:
    def __init__(self, base: str, token: str):
        self.base = base.rstrip("/")
        self.token = token
        self.opener = urllib.request.build_opener(NoRedirect)

    def get(self, path: str, **query):
        url = f"{self.base}/{path}" + ("?" + urllib.parse.urlencode(query) if query else "")
        request = urllib.request.Request(url, headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "User-Agent": "operator-ci-plan",
            "X-GitHub-Api-Version": "2022-11-28",
        })
        where = path.split("?")[0]
        try:
            with self.opener.open(request, timeout=20) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            raise NoProof(f"GitHub API {where}: HTTP {error.code}") from None
        except (OSError, ValueError, http.client.HTTPException) as error:
            # HTTPException: the connection dropped in the middle of the answer (IncompleteRead).
            raise NoProof(f"GitHub API {where}: {type(error).__name__}") from None


def commit(root, revision: str) -> dict:
    sha, tree, parents = git(root, "show", "-s", "--format=%H%n%T%n%P", f"{revision}^{{commit}}").split("\n")[:3]
    return {"sha": sha, "tree": tree, "parents": parents.split()}


def evidence_digest(root, *, repository, pr, head, merge, base, design_kit, suites, run_id, run_attempt) -> str:
    """Everything that decides what a pull request run tested, for the commit checked out in root."""
    inputs = {
        "repository": repository,
        "pull_request": int(pr),
        "head": head,
        "merge": merge,
        "tree": git(root, "rev-parse", "HEAD^{tree}").strip(),
        "base": base,
        "base_tree": git(root, "rev-parse", f"{base}^{{tree}}").strip(),
        "workflows": git(root, "rev-parse", "HEAD:.github/workflows").strip(),
        "planner": git(root, "rev-parse", "HEAD:scripts/ci").strip(),
        "design_kit": design_kit,
        "suites": sorted(suites),
        "run": [int(run_id), int(run_attempt)],
    }
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def resolve_design_kit(url: str = DESIGN_KIT_URL) -> str:
    """The commit every job of this run checks out, so DesignKit cannot move between jobs."""
    sha = git(ROOT, "ls-remote", "--exit-code", url, "HEAD").split("\t")[0]
    if not SHA.match(sha):
        raise SystemExit("DesignKit's HEAD is not a commit")
    return sha


def pull_request_selection(root, payload) -> Selection:
    tested = commit(root, "HEAD")
    head = payload["pull_request"]["head"]["sha"]
    if len(tested["parents"]) != 2 or tested["parents"][1] != head:
        return everything("the checkout is not the pull request's merge commit")
    return diff_selection(root, tested["parents"][0])


def diff_selection(root, base: str) -> Selection:
    try:
        git(root, "merge-base", "--is-ancestor", base, "HEAD")
        paths = changed_paths(root, base, "HEAD")
    except GitError:
        return everything("the base commit is missing or not an ancestor")
    return select(paths) if paths else everything("the change is empty")


def merge_group_selection(root, payload, repository, api) -> Selection:
    group = payload["merge_group"]
    if commit(root, "HEAD")["sha"] != group["head_sha"]:
        return everything("the checkout is not the queue candidate")
    # base_sha may be the entry ahead in the queue. Leaving out that entry's paths is only right when
    # its own checks must pass too, which is what ALLGREEN means.
    branch = group["base_ref"].replace("refs/heads/", "", 1)
    try:
        rules = api.get(f"repos/{repository}/rules/branches/{urllib.parse.quote(branch, safe='')}")
        queues = [rule["parameters"]["grouping_strategy"] for rule in rules if rule["type"] == "merge_queue"]
    except NoProof as error:
        return everything(str(error))
    except (AttributeError, KeyError, TypeError):
        return everything("the merge queue's rules are unreadable")
    if not queues or set(queues) != {"ALLGREEN"}:
        return everything("the merge queue does not require every entry to pass (ALLGREEN)")
    return diff_selection(root, group["base_sha"])


PASSED, SKIPPED = ("completed", "success"), ("completed", "skipped")


def check_jobs(jobs, suites, run) -> list:
    """Checks that every known job ran in this attempt and ended as this selection must end.
    Returns the other jobs with their results."""
    listed = jobs["jobs"]
    need(jobs["total_count"] == len(listed), "the job list is incomplete")
    by_name: dict = {}
    for job in listed:
        need(job["name"] not in by_name, "a job name is not unique")
        need(job["run_id"] == run["id"] and job["head_sha"] == run["head_sha"], "a job belongs to another run")
        need(job["run_attempt"] == run["run_attempt"], "the run is a partial rerun")
        by_name[job["name"]] = (job["status"], job["conclusion"])
    expected = {name: PASSED for name in GATE_JOBS}
    expected.update({job: PASSED if suite in suites else SKIPPED for suite in SUITES for job in SUITE_JOBS[suite]})
    expected[SIGNING_JOB] = SKIPPED
    for name, result in expected.items():
        need(by_name.pop(name, None) == result, f"job {name!r} did not end as planned")
    return list(by_name.items())


def finished_run(api, repository, run, sleep, clock) -> dict:
    """The run once it is complete. Waits only while its required checks already passed."""
    deadline = clock() + WAIT_SECONDS
    while run["status"] != "completed":
        jobs = api.get(f"repos/{repository}/actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs", per_page=100)
        passed = [job["name"] for job in jobs["jobs"] if job["conclusion"] == "success"]
        need(set(REQUIRED_JOBS.values()) <= set(passed), "the pull request run is still testing")
        need(clock() < deadline, "the pull request run did not finish in time")
        sleep(POLL_SECONDS)
        run = api.get(f"repos/{repository}/actions/runs/{run['id']}")
    return run


def prove(root, payload, repository, own_run_id, suites, design_kit, api, sleep=time.sleep, clock=time.monotonic) -> int:
    """The id of the one pull request run that tested exactly this candidate, or NoProof."""
    try:
        return _prove(root, payload["merge_group"], repository, own_run_id, suites, design_kit, api, sleep, clock)
    except (AttributeError, IndexError, KeyError, TypeError, ValueError, GitError) as error:
        raise NoProof(f"unexpected data ({type(error).__name__})") from None


def _prove(root, group, repository, own_run_id, suites, design_kit, api, sleep, clock) -> int:
    candidate = commit(root, "HEAD")
    base = group["base_sha"]
    need(candidate["sha"] == group["head_sha"], "the checkout is not the queue candidate")
    need(candidate["parents"] == [base], "the candidate is not one squashed pull request on its base")

    # The queue branch only says where to look. Everything it claims is checked below.
    named = re.search(r"/pr-([1-9][0-9]*)-[0-9a-f]{40}\Z", group["head_ref"])
    need(named, "the queue entry names no pull request")
    pr = int(named[1])
    pull = api.get(f"repos/{repository}/pulls/{pr}")
    need(pull["number"] == pr and pull["state"] == "open", "the pull request is not open")
    need(pull["base"]["repo"]["full_name"] == repository and f"refs/heads/{pull['base']['ref']}" == group["base_ref"],
         "the pull request has another base")
    need((pull["head"]["repo"] or {}).get("full_name") == repository, "the pull request comes from a fork")
    head = pull["head"]["sha"]

    own = api.get(f"repos/{repository}/actions/runs/{own_run_id}")
    need(own["path"] == WORKFLOW and own["event"] == "merge_group" and own["head_sha"] == candidate["sha"],
         "this run is not the candidate's CI run")
    runs = api.get(f"repos/{repository}/actions/workflows/{own['workflow_id']}/runs",
                   event="pull_request", head_sha=head, per_page=100)
    need(runs["total_count"] == len(runs["workflow_runs"]) == 1, "there is not exactly one run for the pull request's head")
    run = finished_run(api, repository, runs["workflow_runs"][0], sleep, clock)
    need(run["conclusion"] == "success", "the pull request run did not succeed")
    need(run["workflow_id"] == own["workflow_id"] and run["path"] == WORKFLOW and run["event"] == "pull_request"
         and run["head_sha"] == head and run["repository"]["full_name"] == repository
         and run["head_repository"]["full_name"] == repository, "the run is not this pull request's CI run")

    # GitHub records the commit a run took its reusable workflow from: the merge commit it tested.
    references = run["referenced_workflows"]
    need(len(references) == 1 and references[0]["ref"] == f"refs/pull/{pr}/merge"
         and references[0]["path"].startswith(f"{repository}/{SIGNING_WORKFLOW}@"), "the run names no tested merge commit")
    merge = references[0]["sha"]
    need(SHA.match(merge), "the tested merge commit is invalid")
    tested = api.get(f"repos/{repository}/git/commits/{merge}")
    need(tested["sha"] == merge and [parent["sha"] for parent in tested["parents"]] == [base, head],
         "the pull request was tested on another base or head")
    need(tested["tree"]["sha"] == candidate["tree"], "the tested tree differs from the candidate")

    jobs = api.get(f"repos/{repository}/actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs", per_page=100)
    evidence = evidence_digest(root, repository=repository, pr=pr, head=head, merge=merge, base=base, design_kit=design_kit,
                               suites=suites, run_id=run["id"], run_attempt=run["run_attempt"])
    need(check_jobs(jobs, suites, run) == [(EVIDENCE_JOB + evidence, PASSED)],
         "the evidence differs (DesignKit, selection, workflow or attempt)")
    again = api.get(f"repos/{repository}/actions/runs/{run['id']}")
    need((again["run_attempt"], again["status"], again["conclusion"]) == (run["run_attempt"], "completed", "success"),
         "the pull request run was started again")
    return run["id"]


def build_plan(root, event, payload, env, api, design_kit=resolve_design_kit) -> tuple:
    """(outputs, selection, note)"""
    repository = env["GITHUB_REPOSITORY"]
    if event == "pull_request":
        selection = pull_request_selection(root, payload)
    elif event == "merge_group":
        selection = merge_group_selection(root, payload, repository, api)
    else:
        selection = everything(f"{event} events validate everything")
    kit = design_kit() if selection.suites & {"mac", "ios"} else "none"
    outputs = {suite: "run" if suite in selection.suites else "skip" for suite in SUITES}
    outputs.update(design_kit=kit, evidence="", reused_run="")
    note = ""
    if event == "pull_request" and not selection.uncertain:
        tested = commit(root, "HEAD")
        outputs["evidence"] = evidence_digest(
            root, repository=repository, pr=payload["pull_request"]["number"], head=tested["parents"][1],
            merge=tested["sha"], base=tested["parents"][0], design_kit=kit, suites=selection.suites,
            run_id=env["GITHUB_RUN_ID"], run_attempt=env["GITHUB_RUN_ATTEMPT"])
    elif event == "merge_group" and selection.suites and not selection.uncertain:
        try:
            run = prove(root, payload, repository, env["GITHUB_RUN_ID"], selection.suites, kit, api)
            outputs.update({suite: "reuse" for suite in selection.suites}, reused_run=str(run))
            note = f"Reused the results of run {run}, which tested the identical tree, base and DesignKit."
        except NoProof as error:
            note = f"No reuse: {error}."
    return outputs, selection, note


def report(outputs, selection, note) -> str:
    lines = [f"- {REQUIRED_JOBS[suite]}: **{outputs[suite]}**" for suite in SUITES]
    lines.append(f"- DesignKit: `{outputs['design_kit']}`")
    if selection.uncertain:
        lines.append(f"- Everything is selected: {selection.uncertain}.")
    if note:
        lines.append(f"- {note}")
    lines.append(f"- Changed paths: {len(selection.paths)}")
    for path in selection.paths[:50]:
        # json.dumps keeps a hostile file name on one line.
        lines.append(f"  - {json.dumps(path)}: {', '.join(sorted(suites_for(path))) or 'no suite'}")
    if len(selection.paths) > 50:
        lines.append(f"  - and {len(selection.paths) - 50} more")
    return "\n".join(lines) + "\n"


def main() -> None:
    env = os.environ
    payload = json.loads(Path(env["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8"))
    if git(ROOT, "rev-parse", "HEAD").strip() != env["GITHUB_SHA"]:
        raise SystemExit("The checkout is not the commit this run tests")
    api = Api(env.get("GITHUB_API_URL", "https://api.github.com"), env.get("GH_TOKEN", ""))
    outputs, selection, note = build_plan(ROOT, env["GITHUB_EVENT_NAME"], payload, env, api)
    text = report(outputs, selection, note)
    print(text, end="")
    with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        summary.write("### Affected suites\n\n" + text)
    with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write("".join(f"{key}={value}\n" for key, value in outputs.items()))


if __name__ == "__main__":
    sys.exit(main())
