#!/usr/bin/env python3
"""Dispatch records for the two hooks: what an Agent call asked for, and what the agent actually ran on.

  pre  - <events log> <kernel dir>      (the hook payload on stdin)
      PreToolUse(Agent). Prints one event line (`agent.dispatch`, and `permit.use` when a one-time permit was
      taken), then `DENY <reason>` when the call is refused, or nothing at all when the call is outside the round.
  stop - <events log> <kernel dir>
      SubagentStop. Prints the end event of a registered agent (agent.stop / agent.end, as before, now with the
      actual model and effort and the payload's background_tasks), and, when the agent answers an agent.dispatch
      of this log, one check event: agent.verified, agent.deviation or agent.unverified (no evidence).

An event line is `<kind>` followed by `key=raw:<json>` fields, tab-separated (json never holds a literal tab).

Environment: ROTATION_DISPATCH_MODE (observe | enforce | off, default observe; rotation.conf), the project's
ROTATION_AGENT_TYPE_<TYPE> overrides (rotation.conf).

A call belongs to the round when it comes from the manager session (the top-level session whose id the last
manager.start / manager.spawn recorded, with no manager.stop after it) or from an agent of the round's chain (one
registered by agent.start, or one whose own dispatch this log recorded and allowed). Every other session of the
project, and the agents it starts, are outside: nothing is recorded and nothing refused.

A dispatch of a project's own type (ROTATION_AGENT_TYPE_<TYPE>) has no expectation: the project's definition sets its
model and effort, so its stop is checked as agent.unverified reason="project type".

The expected model and effort of a dispatch come from roles.tsv (type → tier) and the tiers.tsv claude row in force
for that tier, or from an unused `permit.issue` event of this log (a one-time escalation; the dispatch that takes it
records `permit.use`). A permit is taken only by a dispatch of the current round (ROTATION_CURRENT_ID, the rotationId
the issue event carries), of its type, for its step (`permit.step`, and `permit.attempt` when the permit names one,
against the description's `<step>#<attempt>`), that passes `model` explicitly (and `effort` only when equal); a
permit is spent by creating <state dir>/permits/<id>.used exclusively, so of two dispatches racing for one only one
gets it.
"""
import errno, hashlib, json, os, re, secrets, sys

sys.dont_write_bytecode = True  # the kernel directory is the installed plugin; leave no __pycache__ in it
from dispatch_audit import CHECK_KINDS, line, read_events  # noqa: E402
from transcript_lib import actual, first_prompt, own_running_tasks, tool_use_id  # noqa: E402

ALIASES = ("fable", "opus", "sonnet", "haiku")
PERMIT_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*$")
# a dispatch's description starts with `<step>#<attempt>` (`s3#2 fix the parser`): the step it runs and the how-many-th try
STEP_RE = re.compile(r"([A-Za-z0-9][A-Za-z0-9._-]*)#([0-9]+)(?:\s|$)")


def table(kdir, name):
    path = os.path.join(kdir, name)
    raw = open(path, encoding="utf-8").read()
    rows, header = [], None
    for line in raw.split("\n"):
        if not line or line.startswith("#"):
            continue
        cells = line.split("\t")
        if header is None:
            header = cells
            continue
        rows.append(dict(zip(header, cells)))
    return rows, hashlib.sha256(raw.encode()).hexdigest()[:12]


def tables(kdir):
    roles, roles_sha = table(kdir, "roles.tsv")
    tiers, tiers_sha = table(kdir, "tiers.tsv")
    return {r["type"]: r for r in roles}, tiers, {"roles": roles_sha, "tiers": tiers_sha}


def in_force(tiers, tier, family="claude"):
    rows = [t for t in tiers if t["tier"] == tier and t["family"] == family and t["status"] in ("active", "canary")]
    return rows[-1] if rows else None


def overrides():
    """subagent_type → kernel type, for the project's own types named in rotation.conf"""
    out = {}
    for k, v in os.environ.items():
        if k.startswith("ROTATION_AGENT_TYPE_") and v:
            out[v] = k[len("ROTATION_AGENT_TYPE_"):].lower().replace("_", "-")
    return out


def kernel_type(subagent_type, roles):
    if subagent_type.startswith("rotation:") and subagent_type[9:] in roles:
        return subagent_type[9:]
    ty = overrides().get(subagent_type)
    return ty if ty in roles else None


def model_matches(given, expected):
    """an explicit model is an alias (opus) or a full name; it matches the full name it stands for"""
    if given == expected:
        return True
    return given in ALIASES and expected.startswith(f"claude-{given}-")


def new_id(tool_use_id):
    return tool_use_id if isinstance(tool_use_id, str) and tool_use_id else f"d-{secrets.token_hex(8)}"


def manager_session(events):
    """the session the lane's manager runs in: the last manager.start / manager.spawn, unless a manager.stop followed"""
    session = None
    for e in events:
        k = e.get("kind")
        if k in ("manager.start", "manager.spawn"):
            session = e.get("managerSession")
        elif k == "manager.stop":
            session = None
    return session


def own_tool_use_id(payload):
    """the id of the Agent call that started the calling subagent, from its transcript's .meta.json: the payload's
    transcript_path is the subagent's own transcript, or the session's, beside a <session>/subagents/ directory"""
    aid, tp = payload.get("agent_id"), payload.get("transcript_path")
    if not aid or not isinstance(tp, str) or not tp.endswith(".jsonl"):
        return None
    for meta in (os.path.join(os.path.dirname(tp), f"agent-{aid}.meta.json"),
                 os.path.join(tp[:-len(".jsonl")], "subagents", f"agent-{aid}.meta.json")):
        try:
            with open(meta, encoding="utf-8") as f:
                return json.load(f).get("toolUseId")
        except (OSError, ValueError):
            continue
    return None


def in_round(events, payload):
    caller = payload.get("agent_id")
    if not caller:
        sid = payload.get("session_id")
        return bool(sid) and sid == manager_session(events)
    if any(e.get("kind") == "agent.start" and isinstance(e.get("agent"), dict) and e["agent"].get("id") == caller
           for e in events):
        return True
    tid = own_tool_use_id(payload)
    return bool(tid) and any(e.get("kind") == "agent.dispatch" and isinstance(e.get("dispatch"), dict)
                             and e["dispatch"].get("toolUseId") == tid and e["dispatch"].get("decision") == "allow"
                             for e in events)


def free_permits(events, rotation_id):
    """the permits issued in this round and not used yet (by a permit.use on record)"""
    used = {((e.get("permit") or {}).get("id")) for e in events if e.get("kind") == "permit.use"}
    return [e["permit"] for e in events
            if e.get("kind") == "permit.issue" and isinstance(e.get("permit"), dict) and rotation_id
            and e.get("rotationId") == rotation_id and isinstance(e["permit"].get("id"), str)
            and PERMIT_ID_RE.match(e["permit"]["id"]) and e["permit"]["id"] not in used]


def permit_fits(p, ty, given_model, given_effort, step, attempt):
    if p.get("type") != ty or not p.get("model") or not p.get("effort") or not p.get("step"):
        return False
    if given_model is None or not model_matches(given_model, p["model"]) or given_effort not in (None, p["effort"]):
        return False
    if str(p["step"]) != step or (p.get("attempt") is not None and str(p["attempt"]) != str(attempt)):
        return False
    return True


def claim(log, permit_id):
    """True when this call created the permit's .used marker; False when another call already had"""
    d = os.path.join(os.path.dirname(os.path.abspath(log)), "permits")
    os.makedirs(d, exist_ok=True)
    try:
        os.close(os.open(os.path.join(d, f"{permit_id}.used"), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
    except OSError as e:
        if e.errno == errno.EEXIST:
            return False
        raise
    return True


def type_list(roles, tiers):
    ov = {v: k for k, v in overrides().items()}
    parts = []
    for ty, r in roles.items():
        row = in_force(tiers, r["tier"])
        parts.append(f"{ov.get(ty) or 'rotation:' + ty} ({r['tier']}: {row['model'] if row else '?'} {row['effort'] if row else '?'})")
    return ", ".join(parts)


def pre(payload, log, kdir):
    mode = os.environ.get("ROTATION_DISPATCH_MODE") or "observe"
    if mode == "off" or payload.get("tool_name") not in ("Agent", "Task"):
        return []
    events = read_events(log)
    if not in_round(events, payload):
        return []
    roles, tiers, shas = tables(kdir)
    ti = payload.get("tool_input") if isinstance(payload.get("tool_input"), dict) else {}
    st = ti.get("subagent_type") or "general-purpose"
    ty = kernel_type(st, roles)
    given_model, given_effort = ti.get("model"), ti.get("effort")
    m = STEP_RE.match(ti.get("description") or "") if isinstance(ti.get("description"), str) else None
    step, attempt = (m.group(1), int(m.group(2))) if m else (None, None)
    expected, permit = None, None
    project_type = ty is not None and not st.startswith("rotation:")
    if ty and not project_type:
        row = in_force(tiers, roles[ty]["tier"])
        if row:
            expected = {"model": row["model"], "effort": row["effort"], "tier": roles[ty]["tier"], "row": row["id"]}
        for p in free_permits(events, os.environ.get("ROTATION_CURRENT_ID") or ""):
            if step and permit_fits(p, ty, given_model, given_effort, step, attempt) and claim(log, p["id"]):
                permit = p
                expected = {"model": p["model"], "effort": p["effort"], "tier": p.get("tier"), "row": None, "permit": p["id"]}
                break
    mismatch = []
    if expected:
        if given_model is not None and not model_matches(given_model, expected["model"]):
            mismatch.append("model")
        if given_effort is not None and given_effort != expected["effort"]:
            mismatch.append("effort")
    refuse = mode == "enforce" and (st == "general-purpose" or bool(mismatch))
    prompt = ti.get("prompt") if isinstance(ti.get("prompt"), str) else ""
    doc = {
        "id": new_id(payload.get("tool_use_id")), "mode": mode, "decision": "deny" if refuse else "allow",
        "caller": {"agentId": payload.get("agent_id"), "agentType": payload.get("agent_type"),
                   "effort": payload.get("effort"), "session": payload.get("session_id")},
        "subagentType": st, "type": ty, "role": roles[ty]["kernel_role"] if ty else None,
        "model": given_model, "effort": given_effort,
        "isolation": ti.get("isolation"), "background": bool(ti.get("run_in_background")),
        "description": ti.get("description"),
        "step": step, "attempt": attempt,
        "toolUseId": payload.get("tool_use_id"),
        "promptSha": hashlib.sha256(prompt.encode()).hexdigest()[:16] if prompt else None,
        "expected": expected, "projectType": project_type, "mismatch": mismatch, "tables": shas,
    }
    out = [line("agent.dispatch", dispatch=doc)]
    if permit and not refuse:
        out.append(line("permit.use", permit={"id": permit["id"], "dispatch": doc["id"]}))
    if refuse:
        if st == "general-purpose":
            why = "general-purpose is not a rotation agent type"
        else:
            why = "; ".join(f"{k} {ti.get(k)!r} is not the {expected[k]!r} {st} runs on" for k in mismatch)
            why += " (the type's definition already sets model and effort: pass neither)"
        out.append(f"DENY rotation dispatch refused ({mode}): {why}. Dispatch one of: {type_list(roles, tiers)}. "
                   f"`bash \"$(cat .claude/rotation/kernel.path)/bin/agent_type.sh\" --list` prints the same.")
    return out


def compare(dispatch, act):
    expected, subagent_type = dispatch.get("expected"), dispatch.get("subagentType")
    if dispatch.get("projectType"):
        return "agent.unverified", [], "project type"
    if expected is None:
        return ("agent.deviation", ["type"], f"{subagent_type} is not a rotation agent type") if subagent_type == "general-purpose" else (None, [], None)
    diff = []
    for k in ("model", "effort"):
        v = act.get(k)
        if v is not None and v != expected[k]:
            diff.append(k)
    if diff:
        return "agent.deviation", diff, None
    if act.get("missing"):
        return "agent.unverified", [], act["missing"]
    return "agent.verified", [], None


def stop(payload, log, kdir):
    agent_id = payload.get("agent_id") or ""
    if not agent_id:
        return []
    events = read_events(log)
    start, ended = None, False
    for e in events:
        a = e.get("agent") if isinstance(e.get("agent"), dict) else {}
        if e.get("kind") == "agent.start" and a.get("id") == agent_id:
            start, ended = a, False
        elif e.get("kind") == "agent.end" and start and a.get("name") == start.get("name"):
            ended = True
    path = payload.get("agent_transcript_path")
    # the dispatch this agent answers: the same tool call, else the same prompt; one check per dispatch and per agent
    checked = {(e.get("check") or {}).get("dispatch") for e in events if e.get("kind") in CHECK_KINDS} \
        | {(e.get("check") or {}).get("agentId") for e in events if e.get("kind") in CHECK_KINDS}
    # an agent checked at an earlier stop (an executor stops once per reply) keeps the dispatch it was matched to
    linked = next((e["check"] for e in reversed(events) if e.get("kind") in CHECK_KINDS
                   and isinstance(e.get("check"), dict) and e["check"].get("agentId") == agent_id), None)
    dispatch = None
    if agent_id not in checked and (os.environ.get("ROTATION_DISPATCH_MODE") or "observe") != "off":
        open_ = [e["dispatch"] for e in events if e.get("kind") == "agent.dispatch" and isinstance(e.get("dispatch"), dict)
                 and e["dispatch"].get("decision") == "allow" and e["dispatch"].get("id") not in checked]
        tid = tool_use_id(path) if open_ else None
        dispatch = next((d for d in reversed(open_) if tid and d.get("toolUseId") == tid), None)
        if dispatch is None and open_ and path and os.path.isfile(path):
            p = first_prompt(path)
            sha = hashlib.sha256(p.encode()).hexdigest()[:16] if p else None
            dispatch = next((d for d in reversed(open_) if sha and d.get("promptSha") == sha), None)
    if start is None and dispatch is None:
        return []
    act = actual(path)
    bg = payload.get("background_tasks")
    out = []
    if start is not None:
        doc = {"name": start.get("name"), "role": start.get("role"), "model": start.get("model"), "id": agent_id}
        kind = "agent.stop" if start.get("role") == "rotation" else ("agent.end" if not ended else None)
        paused = own_running_tasks(path, bg) if kind == "agent.end" else []
        if paused:
            # a pause, not an end: the agent is still registered as running and waits on its own background task
            kind, doc["paused"] = "agent.stop", paused
        if kind == "agent.end":
            doc["status"] = "ok"
        ref = dispatch or ({"id": linked.get("dispatch"), "toolUseId": linked.get("toolUseId")} if linked else None)
        if kind:
            out.append(line(kind, agent=doc, dispatch={"id": ref.get("id"), "toolUseId": ref.get("toolUseId")} if ref else None,
                            hook={"event": "SubagentStop", "agentType": payload.get("agent_type"), "transcript": path},
                            actual=act, backgroundTasks=bg if isinstance(bg, list) else None))
    if dispatch is not None:
        kind, diff, reason = compare(dispatch, act)
        if kind:
            out.append(line(kind, check={
                "dispatch": dispatch["id"], "toolUseId": dispatch.get("toolUseId"), "step": dispatch.get("step"),
                "attempt": dispatch.get("attempt"), "agentId": agent_id, "subagentType": dispatch.get("subagentType"),
                "type": dispatch.get("type"), "expected": dispatch.get("expected"), "actual": act, "diff": diff,
                "reason": reason, "transcript": path}, backgroundTasks=bg if isinstance(bg, list) else None))
    return out


def main(argv):
    if len(argv) == 4 and argv[0] in ("pre", "stop") and argv[1] == "-":
        payload = json.loads(sys.stdin.read() or "{}")
        lines = (pre if argv[0] == "pre" else stop)(payload, argv[2], argv[3])
        if lines:
            print("\n".join(lines))
        return 0
    print("usage: dispatch_lib.py pre|stop - <events log> <kernel dir>   (the payload on stdin)", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
