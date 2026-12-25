"""Run v2 bundle predicates and prepare events for the append lock."""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

from bundle_page import frozen_page, page_fields


def predicate_checkout():
    branch = os.environ.get("ROTATION_BUNDLE_BRANCH")
    if not branch:
        return Path(os.environ["ROTATION_BUNDLE_PROJECT"])
    entries = os.environ["ROTATION_BUNDLE_WORKTREES"].split("\n\n")
    for entry in entries:
        fields = dict(line.split(" ", 1) for line in entry.splitlines() if " " in line)
        if fields.get("branch") == f"refs/heads/{branch}" and fields.get("worktree"):
            return Path(fields["worktree"])
    raise ValueError(f"the lane branch {branch} has no checkout for the predicate")


def checked_reading(page, head, version):
    data = page.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if digest != version:
        raise ValueError("the accepted bundle page changed")
    settings = page_fields(data)
    worktree = predicate_checkout()
    vcs = os.environ["ROTATION_BUNDLE_VCS"]
    endpoint = [vcs, "-C", str(worktree)]
    checkout = subprocess.check_output([*endpoint, "rev-parse", "HEAD"], text=True).strip()
    if checkout != head:
        raise ValueError("bundle check must run in the lane worktree at the recorded head")
    if subprocess.check_output([*endpoint, "status", "--porcelain", "-uno"], text=True).strip():
        raise ValueError("bundle check requires a clean tracked checkout")
    predicate = settings["predicate"]
    adapter = os.environ.get("ROTATION_BUNDLE_CHECK_CMD")
    command = ["bash", adapter, head, predicate] if adapter else ["bash", "-c", predicate]
    result = subprocess.run(command, cwd=worktree, text=True, stdout=subprocess.PIPE)
    if adapter and result.returncode in (64, 75, 124, 255):
        raise ValueError(f"the bundle check adapter exited {result.returncode} without an admissible result")
    reading = result.stdout.strip()
    if not reading or len(reading.splitlines()) != 1:
        raise ValueError("the bundle predicate must print one reading line even when it exits nonzero")
    if subprocess.check_output([*endpoint, "rev-parse", "HEAD"], text=True).strip() != head:
        raise ValueError("the lane head moved during the bundle check")
    if subprocess.check_output([*endpoint, "status", "--porcelain", "-uno"], text=True).strip():
        raise ValueError("the bundle predicate changed the tracked checkout")
    return reading, result.returncode


def fields(verb, args, directory, current, head, rel):
    # --help was answered before; one that comes here stood after a `--`
    p = argparse.ArgumentParser(prog=f"hardev bundle {verb}", add_help=False)
    p.add_argument("bundle")
    if verb in ("revise", "park"):
        p.add_argument("--basis", required=True)
    if verb == "revise":
        p.add_argument("--rounds", type=int)
    if verb == "close":
        p.add_argument("--next")
        p.add_argument("--legacy-basis")
    op = p.parse_args(args)
    body = {"id": op.bundle}
    if verb == "check":
        frozen = directory / f"bundle.{current.version[:8]}.md"
        reading, status = checked_reading(frozen, head, current.version)
        return {**body, "sha256": current.version, "reading": reading, "exit": status, "head": head}
    if verb == "close":
        if op.next and not re.fullmatch(r"retry|drop|split(?::[a-z0-9._-]+(?:,[a-z0-9._-]+)*)?", op.next):
            raise ValueError("--next must be retry, split[:IDS], or drop")
        if op.legacy_basis is not None:
            if current.protocol != 1 or not op.legacy_basis.strip() or op.next != "split":
                raise ValueError("--legacy-basis requires an unconverted bundle, a reason, and --next split")
            return {**body, "next": op.next, "migrationBasis": op.legacy_basis, "head": head}
        return {**body, "next": op.next, "sha256": current.version, "head": head}
    if not op.basis.strip():
        raise ValueError("--basis must explain the decision")
    if verb == "park":
        return {**body, "basis": op.basis}
    page = frozen_page(directory / "bundle.md")
    budget = op.rounds if op.rounds is not None else page["rounds"]
    if budget < 1 or (page["kind"] == "batch" and budget != 1):
        raise ValueError("rounds must be positive and a batch is limited to one round")
    body.update(page, text=page["goal"], basis=op.basis, file=rel(page["file"]), rounds=budget)
    body["resetBudget"] = op.rounds is not None
    del body["goal"]
    return body


def dispatch(verb, args, directory, current, head, rel, record):
    try:
        payload = fields(verb, args, Path(directory), current, head, rel)
    except (ValueError, OSError, subprocess.CalledProcessError) as problem:
        print(f"bundle {verb}: {problem}", file=sys.stderr)
        raise SystemExit(1) from None
    event = "reading" if verb == "check" else verb
    record(f"bundle.{event}", bundle="raw:" + json.dumps(payload, ensure_ascii=False), bundleProtocol="int:2")
