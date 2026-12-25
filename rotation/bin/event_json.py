import fcntl, json, os, sys
out = {}
for arg in sys.argv[1:]:
    if "=" not in arg:
        continue
    k, v = arg.split("=", 1)
    if v == "" or v == "null":
        out[k] = None
    elif v.startswith("int:"):
        try:
            out[k] = int(v[4:])
        except ValueError:
            out[k] = None
    elif v.startswith("raw:"):
        # Already valid JSON literal (e.g. nested object); paste through.
        try:
            out[k] = json.loads(v[4:])
        except ValueError:
            out[k] = v[4:]
    else:
        out[k] = v
def encode(record):
    return json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n"


dest = os.environ.get("AUTORUN_APPEND_TO")
if not dest:
    sys.stdout.write(encode(out))
    raise SystemExit
rc = 0
review_receipt = None
close_next = None
registered = None
recorded_return = None
fd = os.open(dest, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
fcntl.flock(fd, fcntl.LOCK_EX)
mode = os.environ.get("ROTATION_BUNDLE_MODE")
decision = False
proof = None
problem = None
if mode in ("observe", "enforce"):
    sys.dont_write_bytecode = True
    from manager_auth import DECISIONS, authorization, finish
    from step_lib import read_events

    decision = out["kind"] in DECISIONS
    if decision:
        import copy

        candidate = copy.deepcopy(out)
        problem, proof = authorization(candidate, read_events(dest))
        if problem and mode == "enforce":
            print(f"manager: {problem}", file=sys.stderr)
            sys.exit(2)
        if proof:
            out = candidate
if os.environ.get("ROTATION_PLAN_MODE") == "bundles" and mode in ("observe", "enforce"):
    if out["kind"] in ("agent.start", "rotation.start", "step.add"):
        sys.dont_write_bytecode = True
        from round_append import admission_problem

        if problem := admission_problem(out, dest):
            print(f"BUNDLE {'REFUSED' if mode == 'enforce' else 'OBSERVE'}: {problem}", file=sys.stderr)
            if mode == "enforce":
                sys.exit(5)
reviewed = None
if out["kind"] in ("agent.start", "rotation.start") and os.environ.get("ROTATION_PLAN_REVIEW") in ("observe", "enforce"):
    sys.dont_write_bytecode = True
    from dispatch_audit import read_events
    from plan_review import admit

    reviewed, said = admit(out, read_events(dest), dest)
    refused = reviewed is None and os.environ["ROTATION_PLAN_REVIEW"] == "enforce"
    if said:
        print(f"PLAN REVIEW {'REFUSED' if refused else 'WARNING'}: {said}", file=sys.stderr)
    if refused:
        sys.exit(5)
if out["kind"] == "rplan.start" and os.environ.get("ROTATION_PLAN_REVIEW") == "enforce":
    sys.dont_write_bytecode = True
    from dispatch_audit import read_events
    from plan_review import late_binding

    if problem := late_binding(out, read_events(dest)):
        print(f"PLAN REVIEW REFUSED: {problem}", file=sys.stderr)
        sys.exit(5)
records = [out]
if origin := out.pop("reviewHookRound", None):
    sys.dont_write_bytecode = True
    from review_append import checked_hook

    records, rc, review_receipt = checked_hook(out, dest, origin)
elif "ROTATION_REVIEW_ROUND" in os.environ and (out["kind"] in ("review.result", "design.review")
        or (out["kind"] in ("agent.start", "agent.end") and isinstance(out.get("agent"), dict)
            and out["agent"].get("review"))):
    sys.dont_write_bytecode = True
    from review_append import checked_records

    records, rc, review_receipt = checked_records(out, dest, os.environ["ROTATION_REVIEW_ROUND"])
elif "ROTATION_REVIEW_ROUND" in os.environ and out["kind"] in (
        "step.add", "step.done", "step.drop", "step.replan", "step.ruling", "step.reword", "step.branch"):
    sys.dont_write_bytecode = True
    from rework_append import checked_step

    records, rc = checked_step(out, dest, os.environ["ROTATION_REVIEW_ROUND"])
elif out["kind"] == "agent.start" and mode in ("observe", "enforce") and os.environ.get("AUTORUN_BUNDLE_ACTIVATION") == "1":
    sys.dont_write_bytecode = True
    from round_append import executor_start

    records, rc = executor_start(out, dest)
    if rc == 0:
        registered = out["rotationId"]
elif out["kind"].startswith("bundle.") and out.get("bundleProtocol") == 2:
    sys.dont_write_bytecode = True
    from bundle_append import checked_bundle

    records, rc = checked_bundle(out, dest)
elif (out["kind"] in ("round.unbundled", "round.attributed")
      or (out["kind"] == "rplan.start" and out.get("bundleProtocol") == 2)):
    sys.dont_write_bytecode = True
    from round_append import checked_round

    records, rc = checked_round(out, dest, defer_initial=decision)
elif out["kind"] == "manager.verify" and (out.get("manager") or {}).get("rid") and not out.get("managerStart"):
    sys.dont_write_bytecode = True
    from manager_auth import legacy_record_manager
    from step_lib import read_events

    if legacy_problem := legacy_record_manager(out, read_events(dest)):
        print(f"manager verify: {legacy_problem}", file=sys.stderr)
        sys.exit(2)
elif out["kind"] == "lane.accepted":
    sys.dont_write_bytecode = True
    from lane_receipt import checked_lane_acceptance

    records, rc = checked_lane_acceptance(out, dest)
elif out["kind"] in ("lane.return.withdrawn", "lane.return.moved", "lane.delivered"):
    sys.dont_write_bytecode = True
    from return_append import checked_return

    records, rc = checked_return(out, dest)
    if rc == 0 and any(row is out for row in records):
        recorded_return = out["id"]
elif out["kind"] == "rotation.end":
    sys.dont_write_bytecode = True
    from rework_append import close_with_carry

    if os.environ.get("ROTATION_PLAN_MODE") == "bundles" and mode == "enforce" and out.get("trigger") == "self":
        from bundle_append import close_evidence, same_lane_head
        from review_append import round_end
        from step_lib import read_events

        rid = out.get("rotationId")
        if not round_end(read_events(dest), rid).get("next"):
            ok, detail = close_evidence(dest, rid, out["head"])
            if ok and not same_lane_head(out):
                ok, detail = False, "the lane head changed during close"
            if not ok:
                print(f"TRIG-13 FAIL {detail}", file=sys.stderr)
                sys.exit(5)
    records, close_next = close_with_carry(out, dest)
if decision and rc == 0 and any(row is out for row in records):
    if proof:
        problem = finish(out, proof)
    if problem:
        if mode == "enforce":
            print(f"manager: {problem}", file=sys.stderr)
            sys.exit(2)
        print(f"MANAGER OBSERVE: {problem}", file=sys.stderr)
        out.update(managerProof=None, managerProofProblem=problem)
        out.pop("managerStart", None)
        if out["kind"] == "manager.start" and isinstance(out.get("manager"), dict):
            for field in ("takeover", "replaces", "threadKind", "warning"):
                out["manager"].pop(field, None)
    initial = out.pop("_managerInitial", None)
    for row in records:
        row.pop("_managerInitial", None)
        if row is not out and row.get("kind") in DECISIONS:
            for key in ("managerSession", "managerStart", "managerProof", "managerProofProblem"):
                if key in out:
                    row[key] = out[key]
    if initial:
        from round_append import write_initial

        write_initial(initial)
if reviewed:
    for row in records:
        if row["kind"] in ("agent.start", "rotation.start"):
            row.update(reviewed)
data = "".join(map(encode, records)).encode()
while data:
    data = data[os.write(fd, data):]
os.close(fd)
if registered is not None:
    print(registered)
if recorded_return is not None and os.environ.get("ROTATION_CAPTURE_RETURN") == "1":
    print(recorded_return)
if review_receipt is not None and os.environ.get("ROTATION_CAPTURE_REVIEW_RECEIPT") == "1":
    print(json.dumps(review_receipt))
if close_next is not None and os.environ.get("ROTATION_CAPTURE_CLOSE_NEXT") == "1":
    print(close_next)
sys.exit(rc)
