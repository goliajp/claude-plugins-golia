# Bundles and round plans

A bundle is one lane's measurable goal with a round budget. Put its source
page at `.claude/bundles/<lane>/<bundle>/bundle.md`. Keep any project-wide
priorities in `plan.md`. The kernel derives bundle state from events.

## Set up the lane

Set `ROTATION_PLAN_MODE=bundles` and `ROTATION_BUNDLE_MODE=observe` in the
lane's rotation configuration. Change to `enforce` at a round boundary
after confirming the observed admissions and checks. A project that omits
the bundle mode keeps the previous bundle commands and close rules. Use
`hardev manager procedure` for the dispatch and recovery sequence.

With the mode unset, the bundle commands of this page and
`hardev lane move-return` are unavailable, and every lane close delivers.
`hardev lane withdraw` and `hardev lane deliver` still work: the caller must
be the session of the lane's last `manager start` or `spawn`. No manager
proof is recorded, so `hardev manager check` exits 2 and says the mode is
unset.

## Write and open the bundle

The bundle page begins with these fields:

```text
goal: Eliminate the remaining fixture differences
predicate: bash scripts/count-fixture-matches.sh
expect: same=6 of 6
baseline: same=5 of 6
rounds: 1
kind: batch
delivery: on-met
```

`delivery` is `on-met` or `each-round`; a page without it is `each-round`,
and a revision that removes it goes back to `each-round`. An `on-met`
bundle's rounds close without delivery until the bundle is met (see
[lanes.md](lanes.md#close-without-delivery)). `expect` and `baseline` must differ. A `batch` takes one round and uses
`same=N of M` for its expectation. A bundle without a kind is an outcome
bundle. Have a plan reviewer review the bundle before opening it. A round
plan receives the mechanical check during binding.

| Command | Effect |
|---|---|
| `hardev bundle open B` | Validate and freeze the page, then write `bundle.open` and `bundle.accept` together. A lane has one active bundle; a parked one does not count, and a return it carries waits until it is reopened. |
| `hardev round bind B [--n N]` | Check the next plan at the lane HEAD, freeze it and bind the current round. Records `rplan.accept` and `rplan.start` together. |
| `hardev round bind --none merge\|repair\|close-only [--for B] TEXT` | Declare an out-of-bundle round. Repair requires the bundle it relates to. |
| `hardev round next` | Print the decision for the lane. `DECIDE B` requires a revision with a budget or a close before binding again. |
| `hardev round prompt` | Print the bound plan or declared work for the executor's prompt. An unbound round exits 3. |
| `hardev bundle check B` | Run the frozen predicate in the clean lane checkout, require one stdout reading line and bind it to the exact HEAD and accepted version. A matching reading records an automatic close. |
| `hardev bundle close B [--next retry\|split:IDS\|drop]` | Close from the latest reading for this version and head. An unmet close needs a next decision. |
| `hardev bundle revise B --basis TEXT [--rounds N]` | Record a changed goal or a new budget from the edited page. An explicit round budget starts counting at the revision. A revision can reopen a bundle. |
| `hardev bundle park B --basis TEXT` | Park an open bundle, or one carrying an unsettled return, between rounds. Parking does not change the bundle's protocol. A met bundle that is parked returns to met only after `bundle revise` and a new check. |
| `hardev lane move-return TAG --to B --basis TEXT` | Attribute a return of TAG to bundle B (protocol 2) of this lane instead of the bundles the returned round was bound to. |
| `hardev round attribute RID B --basis TEXT` | Record historical attribution. It has no effect on admission or the budget. |

The predicate must emit one reading on stdout even when it exits nonzero.
A nonzero exit with a reading is recorded as an unmet result for that
head. A missing reading still blocks close. If the bundle already met its
goal in the current round and HEAD moves, check the new HEAD. A matching
reading updates the evidence without a second close. A regression requires
restoring the goal or having the manager revise it. For a heavy predicate,
configure `ROTATION_BUNDLE_CHECK_CMD` in the project adapter. The kernel
calls it with the full lane HEAD and the predicate command as two arguments.
The adapter runs the job through the project's runner entry point and
returns the recorded reading on stdout.

## Write the round plan

Put `r<N>.plan.md` beside the bundle page. Its header has `goal`, `expect`
and `budget`. Each `## step <id>` has `intent`, `claim`, `accept` (with the
command in backquotes), `expect` and `baseline`. General and hard steps must include `affected` call-site
evidence. Add file references and implementation guidance when needed. A supplied file reference
must resolve at the lane HEAD. Where `ROTATION_PLAN_REVIEW` is on, have the plan reviewed before the round opens
(`hardev agent launch reviewer-plan --plan FILE --bundle B --task-file FILE`, FILE being `r<n>.plan.md`): the bound
round opens only on the bundle's newest review of its own round plan in the version it was bound to, not on one of `bundle.md`, of another round's
plan or of any other file. Run `hardev rplan check B N` before handing
off the plan. In flight, update work using `step replan`, `step add` and
`step drop`.

## Manager decisions

Enforce mode requires the manager to register with `hardev manager start`
and check with `hardev manager check`. In Claude Code, issue each decision
as one direct `hardev` tool call. In Codex, use the registered manager
thread. Use `hardev manager start --takeover '<why you are taking over>'` to replace an active
manager. Observe records and reports missing proof while retaining its
ordinary checks. These checks guard against workflow mistakes within a
shared account.

## Recovery and returns

An active unbound round is `UNBOUND`. In enforce mode, executor registration
and step admission exit 3 and TRIG-13 prevents self-close. Observe mode
reports the same checks while keeping existing admission and close behavior.
Bound rounds need a predicate reading from that round, at the current head
and accepted version, before self-close. Adapter exits 64, 75, 124 and 255 leave the reading absent.

A returned tag reopens the integration state of every bundle the returned
round was bound to. Two commands change that, each recorded as an event:

- `hardev lane move-return TAG --to B --basis TEXT`, in the returned lane,
  attributes the return to one protocol 2 bundle of that lane instead.
- `hardev lane withdraw TAG --basis TEXT`, in the merging lane that
  returned it, takes the return back.

A return recorded before 2.6.0 has no event ID and supports neither. When
two bundles carry a return at once, park all but one.

A replacement ready tag remains pending until the merging lane's manager runs
`hardev lane accept NEW --replaces OLD --rid MERGING_ROUND` after saving the
merging round's report and recording all nine passing checks with
`hardev manager verify --rid MERGING_ROUND ...`. The current manager can
sign using a prior manager's verification. The replacement round must be
bound to the one bundle that holds the return. When that bundle was met,
its met head must be an ancestor of the ready head. An exhausted returned bundle
also requires a budget revision or a close decision before another
bundle round. An explicitly out-of-bundle merge or close can still proceed. The receipt
records the ready, return, merge, report and verification event IDs.
`lane.merge.end` remains the outcome of the Git operation.

`hardev state bundle B` lists versions, readings and historical
attributions. For migration only, `bundle close B --next split
--legacy-basis TEXT` can close an open legacy bundle from its recorded
binding count. The close is marked `legacy-migration`; it does not
manufacture a predicate reading.

A legacy bundle moves to protocol 2 by a revision: rewrite its page with
the fields above and run `hardev bundle revise B --basis TEXT`. Its round
numbers and budget carry over. Parking or a legacy-basis close never
changes a bundle's protocol.

## Upgrading the kernel

Install the updated PATH launcher first. Then pin projects to the new
kernel at their rotation boundaries. Publish the plugin update last, after
the projects it serves use the new kernel. The skill fallback serves
projects still on a kernel that predates `manager procedure`. Change the
kernel at a round boundary: from 2.8.1 a round bound to a parked protocol 2
bundle that carries a return can no longer run `bundle check`.

Register the manager before changing a bundle or binding a round. In
enforce mode the kernel verifies the manager's proof when it writes a
decision. On a lane use `hardev --lane <lane> manager start`, then
`hardev --lane <lane> manager check`. Enable enforce after these checks
succeed in a real manager session with the updated plugin. A Claude
manager's proof comes from the rotation plugin's PreToolUse permit hook:
after a plugin update or an account change, open a new session and run
`manager start --takeover`. `manager check` names this case when the last
start recorded no proof.
