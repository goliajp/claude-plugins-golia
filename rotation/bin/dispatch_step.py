"""The step a dispatch names, and what the kernel records beside it.

rotation.conf ROTATION_DISPATCH_STEP:
  warn (default)  as before: a dispatch without `<step>#<try>` is recorded with step null, and only a review is told
  require         every dispatch but a review's names its step: a subagent dispatch without one is refused under
                  ROTATION_DISPATCH_MODE=enforce and noted otherwise, `hardev agent launch` exits 2, a Codex
                  registration without ROTATION_AGENT_STEP is warned about. Work outside any step uses the reserved
                  step `round`, which a review never takes: two failed reviews under one step name hold every worker
                  of that name, so a review of the whole round has a step of its own (final-review)

A review dispatch of a step registered in the round and started also records tryCount, the kernel's count of the
step's tries, and tryMismatch when the attempt the dispatcher wrote is above it. Nothing is refused for it.
"""
import os

from review_identity import TYPES, reviewer_type
from step_lib import steps

ROUND = "round"
HOLD = {"hold": "dispatch-step", "why": "ROTATION_DISPATCH_STEP=require: the description must start with <step>#<try> "
                                       "(round#<n> for work outside any step)"}
NOTE = ("Under ROTATION_DISPATCH_STEP=require a dispatch description starts with <step>#<try> (round#<n> for work "
        "outside any step); this one is recorded without a step.")
ROUND_REVIEW = ("under ROTATION_DISPATCH_STEP=require a review does not take the reserved step round: give the round's "
                "review a step of its own (for example final-review)")


def required():
    return os.environ.get("ROTATION_DISPATCH_STEP") == "require"


def described(step, attempt, ty):
    """(step, attempt, stepless) of a subagent dispatch: a review under `round` counts as one without a step, and
    stepless says that a dispatch of a kernel type other than a review names none while require is on; a subagent
    the kernel has no type for (Explore, Plan) is left alone"""
    review = ty in TYPES
    if required() and review and step == ROUND:
        return None, None, False
    if required() and not review and attempt == 0:
        # try 0 names no try, as for `hardev agent launch` and ROTATION_AGENT_STEP
        return None, None, ty is not None
    return step, attempt, required() and ty is not None and not review and step is None


def launch_problem(ty, step):
    """why `hardev agent launch` refuses these arguments under require, None when it does not"""
    if not required():
        return None
    if ty not in TYPES and step is None:
        return "ROTATION_DISPATCH_STEP=require: give --step and --try (--step round --try <n> for work outside any step)"
    if ty in TYPES and step == ROUND:
        return ROUND_REVIEW
    return None


def registration_problem(step):
    """why a reviewer's registration under this step is refused under require, None when it is not"""
    return ROUND_REVIEW if required() and step == ROUND else None


def tries(events, rid, ty, step, attempt):
    """{"tryCount": n} for a review of a step registered in round `rid` and started (one with a try), with
    "tryMismatch": True when the attempt is above n; {} for anything else"""
    st = steps(events, rid).get((rid, step)) if rid and step and ty in TYPES else None
    if not st or not st["tries"]:
        return {}
    n = len(st["tries"])
    return {"tryCount": n, "tryMismatch": True} if isinstance(attempt, int) and attempt > n else {"tryCount": n}


def role_note(prompt, kdir, ty):
    """the note for a dispatch whose prompt does not name the role file of the project's kernel, the role_file that
    `hardev agent brief` prints"""
    name = "worker" if ty == "worker-sonnet" else ty  # its page is the worker's, as in agent_brief.sh
    if any(os.path.join(d, "roles", f"{name}.md") in prompt for d in (kdir, os.path.realpath(kdir))):
        return None
    return f"Start the prompt with: Read {os.path.join(kdir, 'roles', name + '.md')} first (hardev agent brief {ty} prints it as role_file)."


def notes(doc, stepless, prompt, kdir):
    """the hook's one NOTE line for an allowed dispatch, or none: the hook keeps only the last NOTE it is given"""
    said = []
    if reviewer_type(doc) and not (doc["step"] and doc["attempt"]):
        said.append("Review dispatch descriptions should start with <step>#<try>; this review's verdict will be advisory.")
    if stepless:
        said.append(NOTE)
    if doc["type"] and doc["subagentType"].startswith("rotation:") and (note := role_note(prompt, kdir, doc["type"])):
        said.append(note)
    return ["NOTE " + " ".join(said)] if said else []
