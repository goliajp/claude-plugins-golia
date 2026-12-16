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
fd = os.open(dest, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
fcntl.flock(fd, fcntl.LOCK_EX)
mode = os.environ.get("ROTATION_BUNDLE_MODE")
if os.environ.get("ROTATION_PLAN_MODE") == "bundles" and mode in ("observe", "enforce"):
    if out["kind"] in ("agent.start", "rotation.start", "step.add"):
        sys.dont_write_bytecode = True
        from round_append import admission_problem

        if problem := admission_problem(out, dest):
            print(f"BUNDLE {'REFUSED' if mode == 'enforce' else 'OBSERVE'}: {problem}", file=sys.stderr)
            if mode == "enforce":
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
        "step.add", "step.done", "step.drop", "step.replan", "step.ruling"):
    sys.dont_write_bytecode = True
    from rework_append import checked_step

    records, rc = checked_step(out, dest, os.environ["ROTATION_REVIEW_ROUND"])
elif out["kind"].startswith("bundle.") and out.get("bundleProtocol") == 2:
    sys.dont_write_bytecode = True
    from bundle_append import checked_bundle

    records, rc = checked_bundle(out, dest)
elif (out["kind"] in ("round.unbundled", "round.attributed")
      or (out["kind"] == "rplan.start" and out.get("bundleProtocol") == 2)):
    sys.dont_write_bytecode = True
    from round_append import checked_round

    records, rc = checked_round(out, dest)
elif out["kind"] == "lane.accepted":
    sys.dont_write_bytecode = True
    from lane_receipt import checked_lane_acceptance

    if problem := checked_lane_acceptance(out, dest):
        print(f"lane accept: {problem}", file=sys.stderr)
        sys.exit(3)
elif out["kind"] == "rotation.end":
    sys.dont_write_bytecode = True
    from rework_append import close_with_carry

    records, close_next = close_with_carry(out, dest)
data = "".join(map(encode, records)).encode()
while data:
    data = data[os.write(fd, data):]
os.close(fd)
if review_receipt is not None and os.environ.get("ROTATION_CAPTURE_REVIEW_RECEIPT") == "1":
    print(json.dumps(review_receipt))
if close_next is not None and os.environ.get("ROTATION_CAPTURE_CLOSE_NEXT") == "1":
    print(close_next)
sys.exit(rc)
