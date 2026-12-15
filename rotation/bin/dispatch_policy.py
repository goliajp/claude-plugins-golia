"""Admission and refusal notices for the round's dispatch hook."""

from dispatch_holds import SONNET_WORKER, failed_reviews
from step_lib import steps

SONNET_TYPE = f"rotation:{SONNET_WORKER}"


def in_force(tiers, tier, family="claude"):
    rows = [t for t in tiers if t["tier"] == tier and t["family"] == family and t["status"] in ("active", "canary")]
    return rows[-1] if rows else None


def sonnet_hold(events, rid, step, attempt, mode, subagent_type):
    if subagent_type != SONNET_TYPE:
        why = "worker-sonnet must use the shipped rotation:worker-sonnet definition"
    elif mode != "enforce":
        why = "worker-sonnet requires ROTATION_DISPATCH_MODE=enforce in a registered round"
    else:
        plan = steps(events, rid).get((rid, step)) if rid and step else None
        if not plan or plan["class"] not in ("general", "mech"):
            why = "worker-sonnet requires a step recorded as general or mech in this round"
        elif failed_reviews(events, rid, step, reset_on_design=False):
            why = f"step {step} failed review: retry it through the Opus worker route when dispatch holds clear"
        elif attempt != 1 or (plan["tries"] and plan["tries"][-1]["attempt"] != 1):
            why = "worker-sonnet is limited to the first implementation attempt of the step"
        else:
            return []
    return [{"hold": "worker-sonnet", "why": why}]


def deny_dispatch(st, ti, expected, mismatch, held, mode, available):
    if st == "general-purpose":
        why = "general-purpose is not a rotation agent type"
    elif not mismatch:
        return f"DENY rotation dispatch refused ({mode}): " + "; ".join(h["why"] for h in held)
    else:
        why = "; ".join(f"{k} {ti.get(k)!r} is not the {expected[k]!r} {st} runs on" for k in mismatch)
        why += " (the type's definition already sets model and effort: pass neither)"
        why += "".join(f"; {h['why']}" for h in held)
    return (f"DENY rotation dispatch refused ({mode}): {why}. Dispatch one of: {available()}. "
            f'`bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" --list` prints the same.')
