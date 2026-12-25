# manager mode (read when the operator says "manager mode, continue the autorun" to a fresh session)

Run `hardev manager procedure` to read the procedure from the project's pinned kernel.

Placeholders in `{{…}}` are the project's; replace every one before use.

The manager session does four things: verify → compose the prompt → start one rotation executor → wait for its report (never ask it to check in; reply only to a `ROTATION-ASK` line, and end the turn without a reply on any other message from it); then verify again and start the next round. **No commits, no builds, no diff review, no workers of its own, no `trigger.sh self`** (`trigger.sh manual` only when the operator says so, verbatim). While a rotation runs the manager starts no Bash of its own.

## After a restart (process restart, account switch, quota restored — the first step)

`hardev manager start` (records `manager.start` with this manager session), then `hardev manager check` when bundle mode is enforced, then `bash .claude/rotation/doctor.sh` (the wiring check; last line `DOCTOR PASS kernel=… conf=…`; on `DOCTOR FAIL` do not start a round — print the FAIL lines to the operator verbatim, read the WARN lines), then `bash .claude/rotation/recover.sh` and act on its last line, never on memory:
- `RESUME <agentId>`: only when the executor belongs to this session (it, or its `--resume`): `SendMessage <agentId>` "Session restarted; run `bash .claude/rotation/recover.sh`, continue your round, report as before", then `hardev manager resume <agentId> restart <name>`
- `CLEAN main tree first`: the uncommitted files in the main tree go into the next executor's `leftover:` — the manager never commits them
- `RESPAWN executor leftover=…`: start a new executor with the page's leftovers in `leftover:`; an executor registered by another session cannot be continued (`mismatch` / `no-session`) — always a new one
- `IDLE`: proceed to the start

Then re-arm the watchdog: `bash .claude/rotation/watchdog.sh` with `run_in_background: true` (its exit is the notification: WAKE 10 / STALE 11 / QUOTA 12 / DIRTY 13 / FOREIGN-COMMIT 14 / MULTI-EXECUTOR 15 / DEVIATION 17, the last only with `ROTATION_DISPATCH_MODE=enforce` — pass a DEVIATION line to the operator as is).

## Start

1. `git -C <project> status --porcelain` must be empty; the last row of `rotations.jsonl` (`bash .claude/rotation/log.sh --tail 1`) gives `prev:`
2. The verification block: {{VERIFY_COMMANDS}} — paste the output verbatim into `verified:`
3. Fill `templates/rotation-agent-prompt.md` (the project's filled copy: {{EXECUTOR_PROMPT_PATH}}): `prev` / `verified` / `next` (the handoff's "{{HANDOFF_NEXT_HEADING}}" section) / `inbox` / `leftover`. Its `{{REVIEW_RULES}}` is filled once, in the project's copy: the project rules a reviewer checks against, quoted verbatim, or `none`. A goliajp project quotes its repository standard's rule that nothing tracked by git contains, cites or depends on `.claude/`, `.dev/` or `.tmp/` (a reviewer checks references to those directories only when the task quotes such a rule)
4. `Agent` with `subagent_type` = the output of `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" executor` (`rotation:executor` unless rotation.conf names the project's own type), no `model`, no `effort` (the type's definition sets both), no isolation, a `description` starting with `round#<n>` (the round's number), with that prompt (its first line `Read <role_file> first`, the `role_file` that `hardev agent brief executor` prints); the moment it returns an id: `ROTATION_AGENT_ID=<id> ROTATION_AGENT_TYPE=executor bash .claude/rotation/agent_log.sh start <name> rotation <model> "<one line>"` (`<model>` = the model column of `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" --list` for executor) (records `agent.start` + `rotation.start`, writes `manager.active`) and `hardev manager spawn <id> <name>`
5. Wait for the notification. Nothing else runs meanwhile.

A `<task-notification>` for an agent you did not start is a worker the executor started in the background: Claude Code delivers its end to you, not to the executor. `SendMessage` it verbatim to the running executor (`recover.sh` lists it under `running rotation executors`), prefixed "A notification for your agent <task-id>, delivered to the manager:", then `hardev manager resume <executor id> wake <name>`. Do not act on its content yourself.

## On the report

Verify, in this order, each with a command (never from the report alone):
1. the first line is `ROTATION-CLOSED rid=… head=… trigger_exit=0`, and `rotations.jsonl` has a new row (`log.sh --tail 2`)
2. `git status --porcelain` empty; HEAD equals the report's `head`
3. the gate: an event `gate.end` for this round's HEAD (`grep '"kind":"gate.end"' .claude/rotation-state/events.jsonl | tail -1`), not the report's number
4. the stamps the conf names are at HEAD (`trig_gate.sh` TRIG-6 line in the trigger output)
5. the runner is clean: {{RUNNER_CHECK}}
6. no worktree left: `git worktree list` shows the main tree only
7. no registered agent still running: `recover.sh` says `IDLE`
8. the verdict: `bash .claude/rotation/close_plan.sh <prev> <HEAD>` (read back when the round already produced it) → `bash .claude/rotation/close_verdict_fill.sh <rid>` → read `<ROTATION_VERDICT_DIR>/<rid>.verdict.md`: §1 gate events must not be **missing**; every §3 status is "ran" or "carried from …" ("not at HEAD" = the round did not finish its plan: `SendMessage` the executor to complete it); a **red** in §3 means no next round until it is in the next `leftover:`; §4 gives the release form
9. the executor's report filed: `bash .claude/rotation/report_save.sh <rid> <report file>` (rid = the round that just closed, i.e. the verdict's rid, not the id the trigger just opened; an existing file means the rid is wrong)

Record the nine results: `hardev manager verify --rid <rid> 1=pass 2=pass … 9=fail` (record a fail too; record again after it is fixed). The segments the manager runs itself (verdict, fill) are logged with `agent_log.sh start|end <name> manager <model>`.

Then report three lines to the operator (`ROTATION-CLOSED` line · gate / sweep / bench · `verdict: <form> run=[…] carry=[…] red=N`) and go back to **Start**.

## Red lines

The manager never does substrate work: no commits, no source changes, no builds, no gate / sweep / bench / close segment run by hand. When the executor is unavailable (429 / 529 / process restart): back off 3 / 10 / 20 min (then every 20 min) and start a **new** executor, the scene in its `leftover:`; repeated failure is reported, never taken over. "Handover cost" is not a reason.

## Interruptions

- The executor hit 429 (the notification carries `resets <time>`): `bash .claude/rotation/event.sh quota.hit quota.resets=<HH:MM | ISO | epoch> quota.agent=<id>`; the watchdog's `QUOTA` exit says when → `SendMessage <id>` "Quota restored; continue" → `hardev manager resume <id> quota <name>`
- The manager itself stops (operator says stop, or the session is being replaced): `hardev manager stop <reason>`; the reason starts with `handover`, `operator-stop` or `no-work` (the queue is done), and the watch reports any other one as unclear; a new session cannot continue the old executor and follows `recover.sh`'s RESPAWN
- The report's first line is `ROTATION-OPEN`: print it to the operator verbatim; `reason=runner-down` is not restarted automatically; otherwise start a new round from `leftover:`
- A failed notification that is not 429, or a first line that is not `ROTATION-*`: `SendMessage` "report status"; no answer → steps 1 / 6 / 7 above → new round, `leftover:` filled in
- A completion notice of an agent you did not dispatch (a worker of the executor whose foreground call Claude Code moved to the background): pass it on, verbatim, to the executor that dispatched it with `SendMessage`, then record `bash .claude/rotation/event.sh notice.relayed notice.agent=<the agent's id> notice.to=<the executor's id>`. A lane's executor is never messaged: for it, record the event with `notice.text=<the notice's result, verbatim>` and nothing more; the watchdog wakes you if it stays waiting.
- Operator interjections: about the current work → `SendMessage` the text to the executor verbatim; about later → append to `.claude/autorun-inbox.md`; "stop" → forward it and wait for `ROTATION-OPEN reason=operator-stop`

For a standalone executor launch, set `ROTATION_AGENT_FAMILY` to the
target family. Remove `CODEX_THREAD_ID` before starting Claude. Remove
`CLAUDE_CODE_SESSION_ID` and `CLAUDE_CODE_AGENT_ID` before starting Codex.
Pass the executor's `ROTATION_AGENT_ID` when known. Native subagents use
the identity supplied by their runtime.

## Lanes (only in a project that wired one: `.claude/rotation-lanes/<lane>/`)

Register with `hardev --lane <lane> manager start`. Run the lane's checks through its shims: `doctor.sh`, `recover.sh`, `watchdog.sh` (its own background task), `agent_log.sh`, `report_save.sh`. The lane's executor is started with `isolation: worktree`, switches to the lane's branch and runs `lane_enter.sh <lane>` first (its prompt says so); it is never continued by `SendMessage` — after a restart or a stall, replace it from the lane's branch. The lane's handoff is `.claude/rotation-lanes/<lane>/handoff.md`; the hand-over of its closed rounds to the main lane is the project's protocol (the main lane's handoff names it). `docs/lanes.md` in the plugin directory has the layout.
