"""Checks of a review.result, design.review, step.done or step.reword that read the repository or the reviewed files:
made before the event log is locked, so that other events do not wait for them."""

import os
import re
import subprocess

from dispatch_audit import read_events
from review_accounting import Reviews
from review_files import ReviewedFiles, Unreadable
from review_wording import Commits, check, wording_only
from rework_lib import calculate


class Refused(Exception):
    """the request is malformed; nothing is recorded"""


def vcs_command():
    return [os.environ.get("ROTATION_VCS_BIN") or "git", "-C", os.environ.get("ROTATION_PROJECT_DIR") or os.getcwd()]


def full_commit(name, field):
    # alt has no --end-of-options, so a value that would parse as an option is refused here
    if name.startswith("-"):
        raise Refused(f"{field} does not resolve to a commit")
    sha = subprocess.run([*vcs_command(), "rev-parse", "--verify", name + "^{commit}"],
                         text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    # git resolves ^HEAD to "^<sha>": only a bare commit id counts
    if sha.returncode or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", sha.stdout.strip()):
        raise Refused(f"{field} does not resolve to a commit")
    return sha.stdout.strip()


def code_review(doc, events_log):
    verdict = doc["review"]
    if not isinstance(verdict.get("sha"), str) or not verdict["sha"]:
        raise Refused("review.result needs review.sha=<reviewed commit>")
    verdict["sha"] = full_commit(verdict["sha"], "review.sha")
    if {"contentBasis", "fileRoots", "line"} & verdict.keys():
        raise Refused("review.contentBasis, review.fileRoots and review.line are assigned by the kernel")
    if "again" in verdict:
        if verdict.get("verdict") != "pass":
            raise Refused("review.again goes with a pass: it names the refused commit whose change the pass accepts")
        verdict["again"] = full_commit(str(verdict["again"]), "review.again")
    if isinstance(verdict.get("categories"), str):
        verdict["categories"] = [word.strip() for word in verdict["categories"].split(",")]
    if "files" in verdict:
        try:
            verdict["files"], verdict["fileRoots"] = ReviewedFiles(
                os.environ["AUTORUN_EVENT_PROJECT"], vcs_command()[0], verdict["sha"]).read(verdict["files"])
        except Unreadable as problem:
            raise Refused(f"review.files: {problem}") from problem
    if "filesChanged" in verdict:
        stated = verdict["filesChanged"]
        if not isinstance(stated, str) or not stated.strip():
            raise Refused("review.filesChanged says in words what changed in the files")
        if "files" not in verdict or verdict.get("verdict") != "pass":
            raise Refused("review.filesChanged goes with a pass that names review.files")
    if "design" in verdict:
        if verdict.get("verdict") != "pass" or not isinstance(verdict["design"], str) or not verdict["design"]:
            raise Refused("review.design goes with a pass: it names the design clearance the commit was judged against")
        if "files" in verdict:
            raise Refused("review.design goes with a pass on a commit: files in no commit count by their content")
    if verdict.get("verdict") == "pass":
        ledger = Reviews(read_events(events_log), os.environ.get("ROTATION_REVIEW_ROUND"))
        state = calculate(ledger, verdict["step"])
        if state.released >= 0:
            # a launch of a helper loads this file too: only a pass after a clearance pays for these
            from step_branch import judge
            from step_vcs import Vcs
            vcs = vcs_command()
            doc["reviewBasis"] = {"release": state.release_event, **judge(
                Vcs(vcs[2], vcs[0]), ledger, state, verdict["step"], verdict["sha"], "files" in verdict,
                again=verdict.get("again"), stated="design" in verdict)}


def prepare(kind, doc, events_log):
    """complete `doc` with what the check under the lock needs; raises Refused"""
    if kind in ("review.result", "design.review"):
        key = "review" if kind == "review.result" else "design"
        if "ordinal" in doc[key] or "type" in doc[key]:
            raise Refused(f"{key}.ordinal and {key}.type are assigned by the kernel")
        if key == "review":
            code_review(doc, events_log)
        elif "sha" in doc[key]:
            raise Refused("design.review uses design.planVersion")
        return
    step = doc["step"]
    if kind == "step.reword":
        if {"review", "reviewed"} & step.keys():
            raise Refused("step.review and step.reviewed are assigned by the kernel")
        step["sha"] = full_commit(str(step["sha"]), "step.sha")
    if not (rid := os.environ.get("ROTATION_REVIEW_ROUND")):
        return
    ledger = Reviews(read_events(events_log), rid)
    state = calculate(ledger, step["id"])
    vcs = vcs_command()[0]
    if kind == "step.reword" and state.wording:
        commits = Commits(os.environ["AUTORUN_EVENT_PROJECT"], vcs, os.environ.get("ROTATION_VCS_KIND"))
        doc["wordingCheck"] = check(commits, state, ledger, step["sha"])
    if kind == "step.done" and isinstance(step.get("sha"), str) and (passed := state.content_passes.get(step["sha"])):
        reader = ReviewedFiles(os.environ["AUTORUN_EVENT_PROJECT"], vcs, step["sha"])
        doc["reviewedFiles"] = {ident: reader.pass_problem(review) for ident, review in passed.items()}


def wording_note(review):
    """what the reviewer's categories come to, None for a review that has none"""
    if wording_only(review):
        return (f"step {review['step']}: every finding is about wording, so this review does not count towards a redesign. "
                f"Change the wording, commit, record it with step reword {review['step']} <commit> --changes <file>, "
                "then step done on that commit")
    named = review.get("categories")
    if review.get("verdict") != "fail" or named is None:
        return None
    if not isinstance(named, list) or len(named) != review.get("points") or not {"code", "wording"}.issuperset(map(str, named)):
        return (f"review.categories {named!r} is not one of code, wording for each of the {review.get('points')} findings: "
                "every finding counts as code")
    return None
