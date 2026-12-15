"""Admission and refusal notices for the round's dispatch hook."""

import os

from dispatch_holds import SONNET_WORKER, failed_reviews
from evidence_lib import check_of, window
from step_lib import steps, table

SONNET_TYPE = f"rotation:{SONNET_WORKER}"


def in_force(tiers, tier, family="claude"):
    rows = [t for t in tiers if t["tier"] == tier and t["family"] == family and t["status"] in ("active", "canary")]
    return rows[-1] if rows else None


def would_permit(events, st, tr, to_tier, kdir):
    row = in_force(table(os.path.join(kdir, 'tiers.tsv')), to_tier) or {}
    disp = [e['dispatch'] for e in events if e.get('kind') == 'agent.dispatch' and isinstance(e.get('dispatch'), dict)
            and e['dispatch'].get('step') == st['id']]
    sub = disp[-1].get('subagentType') if disp else None
    if not sub or sub == f'rotation:{SONNET_WORKER}':
        sub = 'rotation:worker'
    return {'subagentType': sub, 'model': row.get('model'), 'effort': row.get('effort'), 'fromTier': tr.get('tier'), 'toTier': to_tier}


def product_retry(suggestion):
    if suggestion.get("cause") == "env":
        return False
    action = suggestion.get("action")
    if action == "to-manager":
        return not (suggestion.get("reason") or "").startswith(("rerun-same budget spent", "launch-chain budget spent"))
    return action in ("retry-same", "escalate", "debug", "replan")


def product_failed(events, rid, plan):
    current = [e for e in events if e.get("rotationId") == rid]
    if any(e.get("kind") == "arbiter.suggest" and e["arbiter"].get("step") == plan["id"]
           and product_retry(e["arbiter"]) for e in current):
        return True
    if not plan["tries"]:
        return False
    last = plan["tries"][-1]
    check = check_of(current, last, os.getcwd())
    return (bool(check and check["state"] == "fail")
            or bool(last["fail"] and not any(e["kind"] == "quota.hit" for e in window(current, plan, last))))


def review_failed(events, step):
    rounds = {e.get("rotationId") for e in events if e.get("kind") == "review.result"
              and (e.get("review") or {}).get("step") == step}
    return any(failed_reviews(events, rid, step, reset_on_design=False) for rid in rounds)


def sonnet_hold(events, rid, step, attempt, mode, subagent_type):
    if subagent_type != SONNET_TYPE:
        why = "worker-sonnet must use the shipped rotation:worker-sonnet definition"
    elif mode != "enforce":
        why = "worker-sonnet requires ROTATION_DISPATCH_MODE=enforce in a registered round"
    else:
        plan = steps(events, rid).get((rid, step)) if rid and step else None
        if not plan or plan["class"] not in ("general", "mech"):
            why = "worker-sonnet requires a step recorded as general or mech in this round"
        elif review_failed(events, step):
            why = f"step {step} failed review: retry it through the Opus worker route when dispatch holds clear"
        elif product_failed(events, rid, plan):
            why = f"step {step} needs product rework: use the Opus worker route"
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
