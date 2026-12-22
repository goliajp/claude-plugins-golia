# Roles: manager, executor, worker

The manager mode: an interactive session that manages, a subagent per round that executes, the executor's own subagents that work. The protocol's reason for the split is the record of what happens without it — a session that both manages and executes drifts, and when it commits "just this one thing" between rounds, nothing in the history says who did it. `FOREIGN-COMMIT` and `managerCommits` make that visible; the role rules below keep it from happening.

The plugin ships the two prompts as templates with `{{…}}` placeholders for the project's values: `templates/manager-start.md` (the manager's playbook) and `templates/rotation-agent-prompt.md` (the executor's prompt, filled once per round). A project copies them, fills the placeholders once, and keeps the copies beside its other instructions.

## The manager

Four things, in a loop: **verify → compose the prompt → start one executor → wait for the report**. Then verify the report and start the next round.

### Red lines

- No commits, no source changes, no builds, no gate / sweep / bench / close segment run by hand, no diff review, no workers of its own. "The executor is unavailable and the handover cost is high" is not a reason: back off (3 / 10 / 20 min, then every 20) and start a **new** executor with the scene in `leftover:`; repeated failure is reported, never taken over.
- Never `trigger.sh self` (that is the executor's close). `trigger.sh manual` only when the operator says so, verbatim, and only the operator's terminal can run it.
- While a round runs, the manager starts no Bash of its own except the watchdog and the commands below.

### After a restart (first thing after a process restart, an account switch, quota restored)

1. `hardev manager start` — records `manager.start` with the current session's identity
2. `bash .claude/rotation/doctor.sh` — last line `DOCTOR PASS …` or do not start a round; print FAIL lines to the operator verbatim
3. `bash .claude/rotation/recover.sh` — act on its **last line**, never on memory. See [recovery.md](recovery.md) for the four actions; in short: `RESUME <id>` only when this session (or its `--resume`) spawned the executor; `CLEAN main tree first` → the dirty files go into the next executor's `leftover:`, the manager does not touch them; `RESPAWN executor leftover=…` → a new executor with the page's leftovers; `IDLE` → start
4. Re-arm the watchdog (background tasks did not survive the restart)

### Start (every round)

1. `git status --porcelain` empty; `bash .claude/rotation/log.sh --tail 1` gives `prev:`
2. The project's verification block (its own read-only commands); paste the output verbatim into `verified:`
3. Fill the executor prompt: `prev` / `verified` / `next` (the handoff's next-item section, verbatim) / `inbox` (the operator's queued interjections, or "none") / `leftover` (what the previous round left, or "none")
4. `Agent` with `subagent_type` = `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" executor` (`rotation:executor`, or the project's own type), no `model` or `effort`, **no isolation** — the executor works on the main tree — a `description` starting with `round#<n>` (the round's number) and the prompt starting with `Read <role_file> first` (the `role_file` that `hardev agent brief executor` prints). The moment the call returns an id: `ROTATION_AGENT_ID=<id> ROTATION_AGENT_TYPE=executor bash .claude/rotation/agent_log.sh start <name> rotation <model> "<one line>"` (records `agent.start` + `rotation.start`, writes `manager.active`; refused without the id), then `hardev manager spawn <id> <name>`
5. `bash .claude/rotation/watchdog.sh` with `run_in_background: true` (a long timeout). Its exit is the notification. Then wait; nothing else runs. Do not ask the executor to check in or report progress: the watchdog and the report are how the manager learns where it is

### The watchdog's first word (exit code) and what to do

| first word | exit | do |
|---|---|---|
| `MULTI-EXECUTOR` | 15 | two executors registered as running — end the stale one: `ROTATION_AGENT_STATUS=abandoned bash .claude/rotation/agent_log.sh end <name> rotation <model>`; do not start another |
| `DEVIATION` | 17 | an agent of the round ran on another model or effort than its dispatch expected, or was dispatched as `general-purpose` (`agent.deviation`), only with `ROTATION_DISPATCH_MODE=enforce` → print the line to the operator as is; nothing else changes |
| `WAKE` | 10 | what the executor waited for has happened (a worker ended, a remote job ended) and it has not moved → `SendMessage <id>` "What you were waiting for is done: <the line's detail>. Continue." → `hardev manager resume <id> wake <name>` (without the resume the next watchdog reports the same WAKE) |
| `STALE` | 11 | no event and no commit for `--stale` seconds → `recover.sh`, act on its last line |
| `QUOTA` | 12 | the recorded reset time passed and nothing followed → `SendMessage <id>` "Quota is restored; continue." → `hardev manager resume <id> quota <name>` |
| `DIRTY` | 13 | an uncommitted file appeared in the main tree while the executor was silent → `SendMessage` the executor with the file list; it cleans (commits or reverts) — the manager does not |
| (a `<task-notification>` for an agent you did not start) | — | a worker the executor started in the background: Claude Code delivers its end to you, not to the executor. `SendMessage` it verbatim to the running executor, prefixed "A notification for your agent <task-id>, delivered to the manager:", then `hardev manager resume <executor id> wake <name>`; do not act on its content |
| `FOREIGN-COMMIT` | 14 | the base branch moved while no executor was running — the red-line incident shape. **Do not start the next round**; print the line to the operator; wait for the operator's decision about the commit; only then follow `recover.sh` |
| (no output) | — | the background task's timeout was reached: re-arm |

After handling any of them, re-arm the watchdog.

### On the report (every round) — verify each with a command, never from the report alone

1. first line `ROTATION-CLOSED rid=… head=… trigger_exit=0`; `rotations.jsonl` has a new row (`log.sh --tail 2`); `git log --oneline <prev>..HEAD | wc -l` equals the report's `commits:`; `git log -E --grep='^Agent-Origin:' <prev>..HEAD` is empty
2. `git status --porcelain` empty; HEAD equals the report's `head`
3. a `gate.end` event for this round's HEAD in `events.jsonl` (`grep '"kind":"gate.end"' … | tail -1`), not the report's number; the sweep line and the axis reading in the report equal the commands' output now
4. the new row's `rotationId` equals the report's `rid=`, its `prevHead` is this HEAD, its `confSha256` equals `shasum -a 256 .claude/rotation/rotation.conf` (a changed threshold shows here)
5. every stamp the conf names is at HEAD (the TRIG-6 line of the trigger output); `-dirty` = fail
6. the runner is clean (the project's own probe, when it has one)
7. no worktree left: `git worktree list` shows the main tree only; `recover.sh` says `IDLE`
8. the handoff has the trigger section and `gate:` with F = 0
9. the verdict: `bash .claude/rotation/close_plan.sh <prev> <HEAD>` (reads back the one the round produced) → `bash .claude/rotation/close_verdict_fill.sh <rid>` → read `<ROTATION_VERDICT_DIR>/<rid>.verdict.md`: §1 gate events must not be **missing**; every §3 status is "ran" or "carried from …" ("not at HEAD" means the round did not finish its plan: `SendMessage` the executor to complete it); a **red** in §3 means no next round until it heads the next `leftover:`; §4 is the release form

Record the results: `hardev manager verify --rid <rid> 1=pass 2=pass … 9=fail` (record a fail too; record again when fixed). File the report: `bash .claude/rotation/report_save.sh <rid> <report file>` — `rid` is the round that just **closed** (the verdict's rid, the id the round's events carry), never the id the trigger just opened; an existing file means the rid is wrong. Segments the manager runs itself (plan, fill) are logged with `agent_log.sh start|end <name> manager <model>`.

Then report to the operator — the `ROTATION-CLOSED` line, the gate / sweep / axis readings, `verdict: <form> run=[…] carry=[…] red=N` — and go back to **Start**.

### Interruptions

- The executor hit a rate limit (the notification carries `resets <time>`): `bash .claude/rotation/event.sh quota.hit quota.resets=<HH:MM | ISO | epoch> quota.agent=<id>`; the watchdog's `QUOTA` says when
- The manager itself stops (the operator says stop, the session is being replaced): `hardev manager stop <reason>`; the next session cannot continue this executor and will `RESPAWN`
- The report's first line is `ROTATION-OPEN reason=…`: print it verbatim; `runner-down` is not restarted automatically; otherwise a new round from `leftover:`
- A failed notification that is not a rate limit, or a first line that is not `ROTATION-*`: `SendMessage` "report status"; no answer → steps 1, 6, 7 above → new round, `leftover:` filled in
- Operator interjections: about the current work → `SendMessage` the text to the executor verbatim; about later → append to `.claude/autorun-inbox.md`; "stop" → forward it and wait for `ROTATION-OPEN reason=operator-stop`
- A message from the running executor before its report: the manager never asks for check-ins and replies only to `ROTATION-ASK <question>` (a decision only the manager or the operator can make): answer it, or put it to the operator and answer with the decision. Any other message ends the manager's turn without a `SendMessage`. The checks at the report are the verification; the executor's progress is in its events
- A completion notice of an agent you did not dispatch (a worker of the executor whose foreground call Claude Code moved to the background): pass it on, verbatim, to the executor that dispatched it with `SendMessage`, then record `bash .claude/rotation/event.sh notice.relayed notice.agent=<the agent's id> notice.to=<the executor's id>`. A lane's executor is never messaged: for it, record the event with `notice.text=<the notice's result, verbatim>` and nothing more; the watchdog wakes you if it stays waiting.
- `SendMessage` is **asynchronous**: the manager's turn ends when the message is sent, and the executor's answer arrives as a new turn. Do not wait for it inside the same turn.

### Lanes

A project with a lane ([lanes.md](lanes.md)) has one more executor to manage, with `hardev --lane <lane> manager …` for manager actions and the lane's `doctor.sh`, `recover.sh`, `watchdog.sh`, and `report_save.sh` shims: one watchdog per lane, the restart procedure once per lane. The lane's executor works in a worktree, so it is never continued by `SendMessage`; a restart or a stall replaces it from the lane's branch, like a worker. The main lane's close leaves the lane's worktree alone; the main lane's report check that counts worktrees excludes it.

## Agent types

The plugin ships one agent definition per kernel role and kind of work, dispatched as `rotation:<type>`. They are generated: `roles.tsv` names each type's kernel role (the `agent_log.sh` role it is registered under), task, tools and whether the project's CLAUDE.md is loaded; `tasks.tsv` maps each task to a tier; `tiers.tsv` maps each tier (best, main, lean, sonnet-medium) to a model and effort, one row per change with the row it replaced; `roles/<type>.md` is the prompt body. `bin/gen_agents.sh` writes `agents/<type>.md` from the kernel's own copies (`--check` compares them), and `doctor.sh` FAILs `agents` when the written files no longer match. `--list` shows the mapping in force.

### Published tables

`~/.config/rotation/tiers.tsv` and `~/.config/rotation/tasks.tsv`, when that directory exists, replace the kernel's copies of the two files for every lookup at run time: `hardev agent brief`, `agent codex-model`, `agent launch`, the dispatch hook and the arbiter. A machine can so move to another model without a new kernel. The two files are read together: one missing, empty or short of a column is an error that names the file, as is a `~/.config/rotation` that is a plain file or a link to nothing; neither is a reason to use the kernel's copy. Only a registration (`agent_log.sh start`) goes on without the tables: it records the tier as `unavailable` and adds a line to `rotation-state/hook-errors.log`. The row in force for a tier and family is the last `active` or `canary` row whose `scope` is `-` or lists the project (the name of the project directory, comma-separated); a `canary` row with scope `-` counts only when its `since` is before 2026-12-17.

A Claude subagent takes its model and effort from the plugin's definition, which is generated from the kernel's copies. While a published table says otherwise, `doctor.sh` prints `WARN agents.model` with the type, the model and effort of the definition, those of the table, and the table's path and checksums: that type follows the table only after a plugin release. `doctor.sh` also prints the tables in force as `PASS tables <directory> tiers=<checksum> tasks=<checksum>`.

| type | kernel role | for |
|---|---|---|
| `executor` | rotation | the round's executor |
| `worker` | worker | ordinary and hard implementation |
| `worker-mech` | worker | mechanical changes: renames, formatting, edits by a list, tests of an existing shape |
| `worker-sonnet` | worker | Sonnet medium for the first attempt of a registered general or mech step with a known plan in enforce mode |
| `collector` | worker | the wrap-up of remote jobs that have ended (results, the close segments' wrap-up, evidence), the report numbers, clean-up; never starts or waits for a gate or close segment (no project CLAUDE.md) |
| `reviewer` | reviewer | the diff of one commit or change (read-only, no project CLAUDE.md) |
| `reviewer-plan` | reviewer | a plan, an execution plan, a whole round before its close (read-only, no project CLAUDE.md) |
| `research` | research | read-only lookup in the repository and on the web (`WebSearch`, `WebFetch`; no project CLAUDE.md) |
| `debug` | worker | the same step failed twice: reproduction, root cause, back to design when the plan is wrong |
| `designer` | manager | a bundle page or a round plan, for the manager ([bundles.md](bundles.md)); dispatched by the manager, registered under `manager`, so a running designer never holds the round's WAKE, STALE or close |

The model and effort a dispatch passes override the definition's, so a dispatch names the type and passes neither. A project that needs its own definition for a type writes it under its own name and names it in `rotation.conf` (`ROTATION_AGENT_TYPE_<TYPE>`, [configuration.md](configuration.md)); `agent_type.sh <type>` prints the type to dispatch.

### Best-tier roles as helpers

The machine decides how the three types of the best tier (`designer`, `reviewer-plan`, `debug`) run, not `rotation.conf`: each time the kernel loads its configuration it runs `sh ~/.config/rotation/worker-backend`, published with the model tables, and takes the first word of its one line. When this machine's worker implementation is `helper`, the three types run as marspot helpers (agents the marspot terminal runs in panes of their own) instead of subagents: a helper takes any account that still has quota for the model, a subagent only the session's own. A missing script, one that fails, or any word other than `subagent` counts as `helper`; the kernel carries no copy of the script. The rest of the line names the `marspot-peer` program the kernel calls; when it names none, `marspot-peer` is looked up on `PATH` (`doctor.sh` FAILs `best.via` when there is neither). Nothing falls back to a subagent. Where the implementation is `subagent`, `launch` exits 2 and the three types are dispatched as subagents. `ROTATION_BEST_VIA` is no longer read; `doctor.sh` warns while `rotation.conf` still has it.

```
hardev agent launch reviewer-plan --step s3 --try 1 --task-file task.md [--work W] [--rev N] [--bundle B] [--family claude|codex] [--worktree DIR]
hardev agent launch reviewer-plan --plan plan.md [--bundle B] --task-file task.md [--family claude|codex]
hardev agent wait h-0123456789abcdef
hardev agent cancel W
```

`launch` runs in the round's manager session, its executor, or a registered Codex executor. Before the project's first round has started, the lane's manager session itself (not an agent of it) can launch a `designer`, recorded in no round, to write that round's plan; the other types need a round. It writes `agent.dispatch` (`via=helper`, an id `h-<16 hex digits>`), starts the helper with the model and effort of the table in force, registers it as `marspot-<id>` and prints the `wait` command. The helper's task is the role file's path, the task file and, for a `reviewer-plan` with `--step` and `--try`, where its verdict is read from. Without them a review is advisory. When no account of the caller's family can take the model, that dispatch ends as `abandoned` `reason=no_account` and the other family's best tier is started; `--family` says which to try first.

With `ROTATION_QUOTA_CMD` in rotation.conf, a dispatch of a work with `--work` or `--step` first asks that command ([configuration.md](configuration.md)) and records its answer as `dispatch.quota`; a dispatch without either does not ask. `wait` and `retry`: nothing starts, exit 7, the first line `QUOTA-WAIT until=<UTC time>` (now plus `waitS`, a minute for `retry`); run the same launch again then, and the work is started once. A line break or other control character in `why` is printed as a space. `switch_family`: the other family is tried. `defer` and `give_up`: exit 4. A command that fails, times out or answers out of shape is recorded as `cmd_failed` and the other family is tried at once, as without the command. The rule of when to wait is the command's: the kernel only counts `retried`, `waited` and `tried` since the work's last helper start and passes them on.

When marspot refuses a start because the top-level pane is full (`limit_count`: it has 8 helper panes; `limit_rate`: 6 opened in the last minute), the dispatch ends `abandoned` with that reason, the other family is not tried, and `launch` exits 7 with the first line `PANE-FULL dispatch=<id> reason=<code>`, with `retry_after=<s>` when marspot gives one. It is no failure of the work: launch again when a helper of the pane has ended.

One piece of work is started once. A dispatch records its work id (`work`), the version of its requirement (`rev`, `--rev`, default 1) and the sha256 of its task file (`contentSha`). The work id is `--work`; without it a dispatch with `--step` belongs to `<project>.<round>.<step>-<type>`, and one with neither is its own work, never compared with another (as before work ids). Reading the log and recording the dispatch happen under the lock of `rotation-state/results/`, the lock `wait` collects under; for the same work:

- an open dispatch of the same rev and try: nothing is started, `launch` prints `EXISTS dispatch=<id>` and its `wait` command and exits 0
- a dispatch of the same rev and try with another task file, open or collected: `CONFLICT`, exit 2; a new try or rev is needed
- a `--work` that starts with `<project>.plan.`: exit 2; those ids belong to the reviews of plans ([below](#the-review-of-a-plan-before-its-round))
- a rev below the work's highest, or a rev that was cancelled: exit 2
- a rev above: the helpers of the lower revs' open dispatches are first stopped as by `cancel`, their dispatches end `abandoned` `reason=stale`; when one cannot be confirmed gone, exit 6 and nothing starts. A verdict collected for a lower rev no longer counts once a higher rev is dispatched
- otherwise it starts, as a failed try is dispatched again

A work id names one role's work: the default id of a step carries its type, so a step's design and the review of that design are two works. When a design is revised under a higher `--rev`, give its review a higher `--rev` too, or the verdict collected for the old design still counts. To have a second reviewer on the same try while the first still runs, or after it, give that review its own `--work` or a higher `--rev`: the same work, rev and try is one dispatch (`EXISTS`, or `CONFLICT` with another task file).

The lock is held while marspot is asked to stop a helper, up to a minute each. A command that waits for it says after 10 seconds which process holds it, and after 5 minutes gives up with exit 6, nothing recorded.

`hardev agent cancel <work>` (the callers of `launch`) takes each open dispatch of the work, copies the helper's draft to `rotation-state/results/<dispatch id>.md` (marspot deletes a stopped helper's files), stops the helper or its queued start, sees it gone from marspot's list and only then records `agent.end` `abandoned` `reason=cancelled`. A work with no open dispatch whose latest dispatch ended for no account or a full pane may still be on its way: its launch is asking `ROTATION_QUOTA_CMD`, or was told `QUOTA-WAIT` or `PANE-FULL` and is to run again. cancel then records `dispatch.quota` `decision=cancelled` for that work and rev and prints `CANCELLED work=… rev=…`; the launch still deciding, and every later launch of that rev, exits 2 saying it was cancelled, and a higher `--rev` starts the work. When marspot keeps answering running for a start its list does not show, cancel exits 6 until the 20th time in a row, as `wait` does, and then ends it `cancelled`. Exit 0 cancelled · 1 nothing open · 2 usage · 3 refused · 6 a helper could not be confirmed gone (its dispatch stays open), or the cancel could not be recorded. A launch whose dispatch was cancelled while its helper was starting stops that helper and registers nothing; when that helper cannot be stopped it exits 6. When marspot refuses the start of a dispatch that was cancelled, or replaced by a higher rev, meanwhile, the launch exits 4 too: no second end is recorded, `ROTATION_QUOTA_CMD` is not asked and the other family is not tried.

Like `launch`, cancel of a work other than a plan review needs a round in progress: between two rounds it exits 3, and a helper left over from the last round can be cancelled once the next round is open. Until then it runs on, or is collected with `wait`.

A start that timed out (launch exit 6) may still come up. When a dispatch has no helper yet and marspot cannot be asked about its start, cancel and a higher rev leave it open until two minutes after the dispatch (exit 6, try again then). Once a dispatch has ended without a helper on record, `wait` stops a helper that comes up under its id afterwards. Before it stops a helper, cancel or a higher rev writes `results/<dispatch id>.ending` with its reason; when it is killed before recording the end, the `wait` that finds the helper gone ends the dispatch with that reason (exit 4 `cancelled`, 5 `stale`).

marspot may queue a start: `launch` then prints `QUEUED dispatch=<id>` and the `wait` command and exits 0. When `wait` finds no helper for a dispatch it asks marspot for the start by its dispatch id: queued or starting is exit 6, wait again; running while its list shows no such helper is exit 6 up to the 20th `wait` in a row, then treated as unknown; only when marspot knows nothing of it, two minutes after the dispatch, is it ended `abandoned` `reason=launch cut off`. A marspot without that query is treated as one that knows nothing of it; one that does not answer is exit 6.

| `launch` exit | |
|---|---|
| 0 | started, queued by marspot, or already running (`EXISTS`) |
| 1 | marspot did not start or the kernel could not register the helper |
| 2 | usage, configuration or tables (the worker implementation is `subagent`, no `marspot-peer`); a Claude helper in a directory with a dot; `CONFLICT`, a lower rev, a cancelled rev |
| 3 | refused: the caller is not of the round, no round is open, or a hold in enforce mode |
| 4 | no account in either family (or none for Codex, and Claude refused for a directory with a dot), or `ROTATION_QUOTA_CMD` decided `defer` or `give_up`: nothing is running; or the dispatch was cancelled, or replaced by a higher rev, while its helper started (it was stopped) or while marspot refused the start |
| 6 | marspot did not answer within a minute, or its answer was not readable, and the helper may be running: the `wait` command it prints finds out; a lower rev's helper could not be stopped; the dispatch was cancelled while its helper started and that helper could not be stopped; or the lock was not free within 5 minutes |
| 7 | not now, nothing is running: `QUOTA-WAIT until=…` (wait for a quota reset, then launch again) or `PANE-FULL` (marspot's pane is full) |

`wait` polls the helper every 15 seconds and extends its budget when less than 10 minutes are left, up to 6 hours in all. It copies the result to `rotation-state/results/<dispatch id>.md`, compares the model and effort the helper ran on with the dispatch (`agent.verified`, `agent.deviation`, or `agent.unverified` when they cannot be read), records a review's verdict, writes `agent.end`, stops the helper and prints the path. A helper that left no result gets an `agent.end` and no check. Run it in a background shell (Claude) or poll its shell session (Codex), and read the result file when it ends. It can be interrupted and run again, and after the end is on record it only repeats the report. When the helper has a result file and no output for over 5 minutes while marspot still reports it running, `wait` says so once and goes on waiting. marspot does that to a Claude helper whose working directory has a dot in its path (a worktree under `.tmp/` or `.claude/`): it does not find the transcript, and never reports the helper stopped. Look at its pane. Until marspot is corrected, `launch` refuses a Claude helper whose working directory (`--worktree`, else the project root, its real path) has a dot anywhere in it, also when Claude is tried because Codex has no account (exit 4 then); `--family codex` is not refused. `cancel` keeps what it wrote in `rotation-state/results/<dispatch id>.md`, but as a draft: a review cancelled so does not count. The check carries the sha256 of the result (`resultSha`): a run again takes `results/<dispatch id>.md` for the helper's result only when it has that checksum.

| `wait` exit | |
|---|---|
| 0 | result collected |
| 1 | the helper stopped without a result file; the end of its screen is printed, the dispatch is recorded as failed |
| 2 | usage, or no such helper dispatch |
| 3 | the helper is stopped at a prompt, which is printed; nothing is recorded: have it answered, then wait again |
| 4 | abandoned: the helper is gone and left no result, its launch was cut off, or it was cancelled (the first line ends `reason=cancelled`) |
| 5 | the round closed first: the result is kept, the review does not count; or a higher rev replaced it (the first line ends `reason=stale`) |
| 6 | marspot does not answer, the start is queued or still under way, or the end could not be recorded (the helper is then left running): wait again |

The verdict is the first line of the result, `REVIEW pass n=0` or `REVIEW changes n=<findings>`: `wait` records it as `design.review` with `hook.event=HelperStop`. Any other first line records no verdict, and the review does not count. Only `launch` and `wait` write these records: `event.sh` refuses `agent.dispatch`, the check events, any `agent.start` or `agent.end` of a helper or its dispatch, and a `design.review` for a helper from anyone, the helper included. When this machine's worker implementation is `helper`, the dispatch hook refuses an `Agent` call of the three types (hold `best-via`) in observe and enforce mode alike and names the `launch` command; in off mode it does not look. The other holds of the dispatch are refused only in enforce mode, as before. A subagent of the three types that got started anyway, by a Codex executor say, is refused at `agent_log.sh start` (exit 3): stop it and start the role with `launch`. Permits and `ROTATION_AGENT_TYPE_<TYPE>` do not apply to a helper: it runs on the table's row with the kernel's role file.

`debug` is read-only unless `--worktree` names a worktree the caller made for it; the caller also lands its commits and removes the worktree. `recover.sh` lists every helper dispatch without an end and the command that collects it.

### The review of a plan before its round

`hardev agent launch reviewer-plan --plan FILE [--bundle B] --task-file FILE` has a plan reviewed before the round that carries it out opens; no round needs to be in progress. Only the lane's registered manager session may submit it, not an agent of that session (exit 3). `--step`, `--try`, `--work` and `--rev` do not go with it: the work id is `<project>.plan.<bundle or file name>.<first 8 of the plan's sha256>`, so the same version submitted while its review is open is `EXISTS` and a changed plan is another work. Its `contentSha` is the plan's sha256, so another task file for the same version is no `CONFLICT`. A collected or cancelled version can be submitted again. `hardev agent cancel <work>` by the manager session works without a round too; when the review is waiting on the quota command, or was told `QUOTA-WAIT`, the cancel stops only the launch that was deciding when it came (that launch exits 2 instead of trying the other family), and the same plan submitted after the cancel launches. So the launch run again at the time `QUOTA-WAIT` named starts the review although it was cancelled: stop whatever would repeat it. A launch that had read the log before the cancel is stopped by it. The cancel's `dispatch.quota` belongs to no round either.

A plan can be submitted while a round runs, whatever `ROTATION_PLAN_REVIEW` says. It is then not held by the holds of that round either ([dispatch records](#dispatch-records)). None of its events belongs to a round (`rotationId` null), whichever is in progress, so a round that opens or closes before it is collected does not make it late. `wait` records the verdict as `plan.review`, which `event.sh` refuses from anyone; no other review that passes leaves one. `event.sh` also refuses a `rotation.start` and an `agent.start` carrying `agent.reopened`, in every mode: the first is written only by `agent_log.sh start … rotation` after the check, the second only by `trigger.sh self`, so neither can register an executor past the check.

With `ROTATION_PLAN_REVIEW=observe` or `enforce`, the registration of an executor looks for a review its round may open on and records its dispatch id in `rotation.start` (and `agent.start`) as `planReview`:

- a round bound to a bundle takes the newest review submitted with that `--bundle` of this round's plan, `r<n>.plan.md` or its frozen copy `r<n>.plan.<sha8>.md` in the bundle's directory, and only when the reviewed sha256 is that of the version the round was bound to: a file that merely has the name of a frozen copy opens nothing; a review of `bundle.md`, of another round's plan or of any other file of the bundle opens no round
- a round declared outside every bundle (`round bind --none`) takes reviews submitted without `--bundle`
- in a project without bundles that sets `ROTATION_PLAN_FILE` in `rotation.conf`, only a review of that file counts; one that does not set it takes the newest review of any path, so set it before turning `enforce` on

It is valid when its verdict is pass, its `agent.end` is `ok`, the file still has the reviewed sha256, and no other round opened on it. Without one, `observe` prints `PLAN REVIEW WARNING` and `enforce` `PLAN REVIEW REFUSED` (exit 3, nothing registered), each with the reason. A further executor of the same round goes on the review the round was opened on. A round opened while `ROTATION_PLAN_REVIEW` was `off` (or in `observe` without a valid review) has none: when `enforce` is turned on while it is open, its next executor registers with a `PLAN REVIEW WARNING`, and the check starts with the next round. Progress written into the plan meanwhile does not stop it: it gets a warning, and `planSha256` in its `rotation.start` is the file's sha256 at that time (null when the file is gone).

With `enforce`, a round that an executor has opened takes no bundle and no other version of its round plan any more: `round bind` and `rplan start` are refused (exit 3, `PLAN REVIEW REFUSED`), since the plan of that bundle would be carried out without a check. Bind the round before its executor registers. `observe` and `off` still record a late binding.

### Dispatch records

Use `hardev agent brief TYPE` to resolve a role file and the calling
family's launch settings. Set `ROTATION_AGENT_FAMILY=claude|codex` when
both session variables are present or neither is available. Put the returned role file first in the task
prompt. Set `ROTATION_AGENT_TYPE` and, when applicable,
`ROTATION_AGENT_BUNDLE` during registration so the bundle view can group
agents by role and the family that actually ran.

The plugin's PreToolUse hook (`dispatch_hook.sh`) sees every `Agent` call of the project and records the round's as `agent.dispatch`. A call is the round's when it comes from the manager session (the session id the last `manager.start` / `manager.spawn` recorded, with no `manager.stop` since) or from an agent of its chain: one registered by `agent.start`, or one whose own dispatch is recorded (the tool call id in its transcript's `.meta.json`). Every other session of the project, and what it dispatches, is neither recorded nor refused. The record holds the caller, the step and attempt (a description that starts with `<step>#<attempt>`, e.g. `s3#2 fix the parser`; null otherwise), the `subagent_type`, the model and effort passed, the expectation (roles.tsv → task → tier → the tiers.tsv claude row in force) and the three tables' versions. When the agent stops, the SubagentStop hook reads the model and effort it actually ran on from its transcript and records one check: `agent.verified`, `agent.deviation` (another model or effort, or a `general-purpose` dispatch; the watchdog's `DEVIATION` in enforce mode), or `agent.unverified` when the transcript shows no actual value — missing evidence, never counted as no deviation — or when the dispatch named the project's own type (`ROTATION_AGENT_TYPE_<TYPE>`, `reason="project type"`: its definition, not the tier, sets the model and effort, so the dispatch has no expectation). `rotation.conf` `ROTATION_DISPATCH_MODE`: `observe` (default) records only; `enforce` also refuses `general-purpose` and a model or effort other than the expectation, the refusal lists the types, and the watchdog reports each `agent.deviation` as `DEVIATION`; `off` records and checks nothing. The hook's registration is read at session start: a manager started before the plugin had it records nothing, so switch a project to `enforce` only after its events show an `agent.dispatch`.

A one-time escalation (a step retried one tier up) is an event the kernel writes: `event.sh permit.issue permit.id=<id> permit.type=<type> permit.model=<full name> permit.effort=<effort> [permit.tier=<tier>] [permit.reason=…]`. `permit.step=<step>` is required, `permit.attempt=int:<n>` optional. A permit is taken only by a dispatch of the round it was issued in (the issue event's `rotationId`), of its type, whose description starts with its step (and attempt, when the permit names one), and that passes the permit's model (or its alias) explicitly, and its effort or none; an effort alone never takes it. Its expectation is then the permit's, it is allowed in enforce mode, and `permit.use` records that the permit is spent. Taking one creates `rotation-state/permits/<id>.used` exclusively: of parallel dispatches racing for one permit, one gets it. `event.sh` refuses a `permit.issue` without id, type, model, effort or step, or with a type `roles.tsv` does not have, or with an id the log already has (a permit id is spent once, ever: a reissued id could never be taken). Anyone who can run `event.sh` can issue a permit for now; who may is not settled yet.

Holds on a dispatch, read from the round's events and recorded in `agent.dispatch` as `held` in every mode, refusing the call only in enforce mode. `committers`: a dispatch of a committing worker (kernel type `worker`, `worker-mech`, or `worker-sonnet`) while `ROTATION_MAX_COMMITTERS` (default 3; 0 = no cap) committing workers of the round are still running; the refusal names them by description and dispatch id, and says how to free the slot of one that has stopped. A committing worker runs from its allowed `agent.dispatch` until an `agent.end` names that dispatch, or a check event answers it and the agent of that check is not registered or has an `agent.end` after its registration: a worker paused on its own background task still counts. A worker its session took down gets neither: once `ROTATION_AGENT_STATUS=abandoned agent_log.sh end <name>` records it, its slot is free only on evidence that it has stopped, and it keeps the slot whenever that cannot be told. The evidence is one of: its transcript ends on a finished reply (unless the stop hook last saw it pause on a background task of its own, which wakes it); its transcript ends on the note of a stop by hand; it was paused and the session, or another agent of it, stopped it with TaskStop since its last write (its own transcript does not say so, the result of that call does); the process the worker ran in is gone. That process is looked up in Claude Code's registry of running sessions (`<config>/sessions/<pid>.json`): it started before the worker's last write, and it is in the worker's session, in one the worker has files under, or it has changed session since that write (`sessionSince`). `/clear`, `/branch` and `/resume` change a process's session while its agents run on; after `/resume` a worker has no file under the new session before its next write, and that session may belong to another project. So a process of any session that changed session since then holds the slot until it exits, and so does every process that started before the write under a Claude Code older than 2.1.340, which does not register `sessionSince`. The dispatch is found through the agent's `.meta.json` (`toolUseId`). After `/resume` the worker's transcript goes on in the later session without that id, so the stop hook looks for it under every session the agent has files in; when those name different calls it matches none, and the worker keeps its slot. A background task the worker started before the change of session counts as its own there too. A worker recorded as abandoned still counts as running while such a process is up and its transcript ends inside a turn, however long it has been silent (one long call or reply writes nothing until it is over), when its transcript is written after that end and the stop hook has not seen it finish since, when it is registered again, and when the registry cannot tell (an entry that cannot be read, or none for the session that asks). The same holds for a worker that paused once and was recorded as abandoned later. A worker that went on after its abandoned end and finished is read from the transcript its check event names (`check.transcript`), which may be in another project after `/resume`. Two workers that have stopped still keep their slot, as nothing on record tells: one that had paused before (the hook checks a dispatch once), was recorded as abandoned, was woken and then finished; and one that paused, whose session went on with `/clear`, and which was stopped with TaskStop from the later session. After `/resume` into an entirely different repository the slot may also have to be freed by hand: when the stop hook reads that project's event log, it does not find the dispatch and the slot stays taken. When you know that a worker has stopped and it still counts, end its dispatch: `bash .claude/rotation/event.sh agent.end dispatch.id=<dispatch id> agent.name=<name> agent.status=fail`. That frees the slot at once, whatever the transcripts and the registry say, and for good: a later `agent.start` of the same agent does not take it again, so do not write it for a worker that may still run. It needs `dispatch.id`, which the refusal prints: `agent_log.sh end` names no dispatch, and as `fail` it frees only a worker that has a check event. A dispatch of an earlier round never counts. `redesign`: a committing worker for a step that failed review twice in the round and has had no passing `design.review` since ([steps.md](steps.md)). `dispatch-step`: with `ROTATION_DISPATCH_STEP=require`, a dispatch of a kernel type other than a review whose description names no step; it is recorded only in enforce mode, and in observe mode the hook adds a `NOTE` instead ([steps.md](steps.md#naming-the-step-of-a-dispatch)). `best-via` is the exception to enforce mode: where this machine's worker implementation is `helper`, a dispatch of `designer`, `reviewer-plan` or `debug` is refused in observe and enforce mode alike ([above](#best-tier-roles-as-helpers)).

`worker-sonnet` requires enforce mode and a known plan. A plan is identified by the lane, bundle and round plan number in its file path. Editable and frozen copies of the same round plan share an identity. A failed review, product failure, or non-pass suggestion for a non-environment reason blocks Sonnet. In the current round the check matches the step id across plan changes. In earlier rounds it matches the same step id and a plan the step used in that round. Earlier steps with no known plan are excluded from this comparison. Use the Opus worker for steps without a known plan.

A dispatch the SubagentStop hook never matched (no tool call id in a `.meta.json`, no transcript to read the prompt from) has no check event. Once its caller has ended (the calling agent has an `agent.end`, or a `manager.stop` or another manager session followed the manager session that called; at the close, the round's executor counts as ended), `recover.sh` lists it under `dispatches allowed, not verified, caller ended`, and `trigger.sh` records it as `agent.unverified` `reason="no stop matched"` when the round closes: missing evidence, like any other `agent.unverified`.

A hook that fails (no `python3`, `tiers.tsv` unreadable or short of a column, a payload that is not JSON) lets the call through, as it must not break the session, and adds one line to `rotation-state/hook-errors.log`; `doctor.sh` reports the file as `WARN hook.errors`. Under enforce that line is the only sign a call went unchecked.

## The executor

The round's rotation agent, on the main tree, branch `ROTATION_BASE_BRANCH`. It does exactly what a careful interactive session would: read the handoff in full → ship the items under the next-item heading in order → pre-flight every commit, gate at the end of every batch → close by the plan ([close.md](close.md)) → write the handoff → `bash .claude/rotation/trigger.sh self` → the final report. Every project rule applies to it; where a rule says "the main session", it means the executor.

### Bookkeeping that is not optional

The manager's `recover.sh` and `watchdog.sh` read **only** events; what is not recorded did not happen.

- **Never dispatch an agent in the foreground.** The completion notice of an agent you dispatched with `run_in_background: true` comes back to you, the session that dispatched it, also after you ended your turn. A foreground call that runs long is moved to the background by Claude Code, and then its notice goes to the top-level session (the manager) instead of you. Agents that run in parallel are several background calls; with nothing else to do, record `executor.waiting workers=list:<name>,<name>` and end your turn: each notice wakes you.
- Dispatch every agent with `run_in_background: true` and register it the moment the call returns, with the id the call returned: `ROTATION_AGENT_ID=<the id> ROTATION_AGENT_TYPE=<its type> ROTATION_AGENT_WORKTREE=<path> bash .claude/rotation/agent_log.sh start <name> <role> <model> "<task>"`; when its completion notice reaches you, `ROTATION_AGENT_ID=<the id> bash .claude/rotation/agent_log.sh end <name>` (`ROTATION_AGENT_STATUS=abandoned` when given up). A worker, reviewer or research agent registered without the id is recorded with a warning, but the watchdog cannot find its transcript. An agent whose result has reached you is ended: record its `end` even when the hook recorded `agent.stop` with `paused` for it
- Heavy jobs go through the adapter commands, never a hand-written remote invocation: `adapter_run.sh gate <HEAD>` (wrap in `run_in_background`; exit 0 = no failures; **`gate.end` is written only on this path**, or by `adapter_run.sh gate --collect <sha>` for a gate that ended on its runner after the session holding it died), `adapter_run.sh preflight [-q]`, `adapter_run.sh close-segment <HEAD> <segment>|plan <verdict.json>`, `adapter_run.sh bench <HEAD> [segment…]`. Any other long job: `event.sh remote.start remote.kind=… remote.sha=… remote.log=… 'remote.marker=<regexp>' [remote.host=…]` before, `event.sh remote.end remote.log=<same> remote.status=ok|fail` after
- Before ending a turn to wait: `event.sh executor.waiting remote.log=<log> 'remote.marker=<regexp>'` or `event.sh executor.waiting workers=list:<name>,<name>`, or for a window another job holds on a host `event.sh executor.waiting waiting.window=<name>`. The manager wakes you when it has happened and you have not moved
- Every background shell you start begins with `bash .claude/rotation/event.sh process.start process.pid=int:$$ process.what=<label>` (the adapter commands do not register themselves — the shell that wraps them does); `event.sh process.end process.pid=int:<pid>` when it finished on its own. The trigger's reaper ends registered pids still alive and nothing else; an unregistered watcher outlives the round
- A worker hit a rate limit and you stop to wait: `event.sh quota.hit quota.resets=<time> quota.agent=<worker id>`

### Workers

- Implementation workers get `isolation: worktree` (in an alt repository, where a git worktree cannot be made: an alt workspace named `agent-<name>` outside the repository, made before the worker starts and named in its prompt); their first step is `git merge --ff-only <base branch>`; their commits carry an `Agent-Origin: <name>` trailer and stay in the worktree. You `cherry-pick --no-commit`, review (a reviewer agent's conclusion, not your own read of a thousand-line diff) and land them as your own commits; the trailer never reaches the base branch, and TRIG-1 counts only commits without it
- A worker never waits for a long remote job itself and records no event (its worktree has no `.claude/rotation/`): it starts the job detached on the runner and ends with a `waiting:` line per job (host, pid, log, marker). The executor records the job as `remote.start … remote.by=<worker> remote.launcher=<its waiting script's pid>`, waits for all of them in one registered waiting script, records `remote.end` for each, and continues the step with a fresh worker. The watchdog and `recover.sh` count such a job as the round's running job only while that waiting script is alive, for at most 3 × `ROTATION_WORKER_STALE`
- A worker uses only its own scratch directory; after landing: `git worktree remove --force` + `git branch -D` + remove the scratch
- Research and reviewer agents run without isolation and are told in their prompt: read-only, results in the final message. **No subagent writes to the main tree**; an uncommitted file there that you did not write is yours to clean
- Every worker has ended before you close; then `bash .claude/rotation/agent_log.sh end <your name> rotation <model>` (your own registration), only then `trigger.sh self`. Nothing of yours may still be running: the trigger's reaper ends the shells you registered with `process.start` and nothing else, so a shell you never registered is yours to end by PID
- Never ask "continue?" or "may I clear?"; a TRIG FAIL means keep shipping; `trigger.sh manual` is never yours

### After a restart (the manager sends "Session restarted")

Background tasks and worker processes are gone. `recover.sh` first; agents without isolation (research, reviewer) are continued by `SendMessage` to their id when it is on record (context kept), else dispatched again; a worktree worker is never sent a message — it is re-spawned as a fresh `isolation: worktree` worker that cherry-picks the commits of its old branch `worktree-agent-<id>` first (a `SendMessage` to a worktree agent moves the sender's working directory into that worktree and locks it out of the main tree until the agent's next completion); a remote job with `remote.start` and no `remote.end` is collected or waited for according to the page's `terminal=` column, never restarted while it may still be running.

### The report (≤ 60 lines, the last message; first line fixed)

```
ROTATION-CLOSED rid=<r-…> head=<sha> trigger_exit=0      ← or ROTATION-OPEN reason=<runner-down|operator-stop|…> leftover=<…>
commits: N (types …); closed: the shas named on closed:
gate: N/F/S ; sweep: <the sweep line verbatim> ; axis: <the axis reading verbatim>
stamps: <name>=<sha> …
workers: n=… landed=… resumes=… worktrees_removed=yes/no scratch_removed=yes/no
runner: <the leftover-process check>
unverified / open: …
inbox_ack: what was done about the operator's interjections
```

`rid` is the round that is closing (the verdict's rid), not the id the trigger just opened.

Next: [recovery.md](recovery.md).
