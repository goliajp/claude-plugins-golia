# rotation-manager — the manager's protocol

Four things in a loop: **verify → compose the executor prompt → start one executor → wait for its report**; then verify the report and start the next round. Full text: `docs/roles.md` and `docs/recovery.md` in the plugin directory (`cat .claude/rotation/kernel.path`); the project's filled playbook is its copy of `templates/manager-start.md`.


## Running in Codex

Use the same project shims, lane, gate and close report. Every `spawn_agent` call passes an explicit model and effort: read them with `hardev agent codex-model <type>` (the rotation type, e.g. `executor`, `worker`, `reviewer`, `designer`; `best|main|lean` also work) and pass every returned field through. Never leave them out: a Codex child without a model inherits its parent's, so a manager on the best tier would run its executors on the best tier too. Executor, worker and reviewer are main tier, research is lean; only designer, reviewer-plan and debug are best.

Use `fork_turns="none"` for a model override. Include the project path, lane, role and full task in the prompt. For a worktree worker create its worktree first and give the child that path. Register the child's thread UUID as `ROTATION_AGENT_ID`, its type as `ROTATION_AGENT_TYPE` and its actual model in `agent_log.sh start`. `designer`, `reviewer-plan` and `debug` are not started this way where this machine's worker implementation is `helper` ([below](#dispatch-a-designer-or-plan-reviewer)). If the launcher returns a task path, obtain the child's `CODEX_THREAD_ID` from the child and keep its task path for messaging. Use `send_message` for an active child and `followup_task` for an idle one. Record the end explicitly. The Codex thread ID in the shell identifies the manager to recovery. At session startup run recovery explicitly. Run the watchdog in a shell tool session, retaining its session ID for polling.

At report verification confirm the executor consumed the intent through the kernel's Stop hook. On recovery of a pending intent, finish the invariant check for the existing round before opening the next one.

## Dispatch a designer or plan reviewer

A worker is any agent you or the executor dispatch; how it runs is this machine's worker implementation, named by
`~/.config/rotation/worker-backend` and shown by `doctor.sh` as `best.via`: `helper` (a marspot helper, in a pane
of its own, on any account that still has quota) or `subagent`. A missing or failing script counts as `helper`.

Where the implementation is `helper`, start `designer`, `reviewer-plan` and `debug` with `hardev agent launch`,
in Claude and in Codex alike: `hardev agent launch designer --step S --try N --task-file FILE [--bundle B]` (for
work outside any step, a round plan or a bundle page: `--step round --try <round number>`; for a step's plan review:
`launch reviewer-plan --step S --try N --task-file FILE`). `launch` takes the model and effort from the tables and
registers the helper itself. Run the `hardev agent wait` command it prints in a background shell and read the result
file when it ends; in Codex, poll the shell session. A non-zero exit says what to do (`docs/roles.md`, Best-tier
roles as helpers). marspot also sends you a notice when a helper stops, titled `design:`, `plan-review:` or
`debug:`: do not act on it or forward it, end your turn. The `wait` is what collects the result. Never start these
three types as subagents or as helpers of your own: the dispatch hook refuses the `Agent` call, and `agent_log.sh
start` refuses the registration (exit 3) of one already running: stop it and use `launch`. Before the project's
first round only the lane's manager session itself can launch a `designer`.

Where the implementation is `subagent`, `launch` exits 2. Run `hardev agent brief designer` or `hardev agent brief
reviewer-plan`, start the prompt with `Read <role_file> first`, using the absolute path from the brief, then give
the lane, bundle and task. For Claude, pass the returned `subagent_type` and let its definition choose the model and
effort. For Codex, pass the returned `spawn_agent` settings. If the current family's best tier is out of quota, use
the other family's best tier. When registering the agent, pass `ROTATION_AGENT_TYPE` and `ROTATION_AGENT_BUNDLE`
along with the returned agent ID and the model that actually ran. The registration derives the kernel role from the
type.

With `ROTATION_DISPATCH_STEP=require` every dispatch but a review's names its step (`<step>#<try>`, `round#<n>`
for work outside any step, `--step`/`--try` for `launch`); the executor you start each round is one, so its
description starts with `round#<n>` (in enforce mode the hook refuses it otherwise); a review never takes `round`. With
`ROTATION_DESIGN_REVIEW_LIMIT` set, a step whose design reviews fail that many times in a row gets a `step.redesign`
with `cause: "design"`: a record only, nothing is held and there is nothing for you to do
([steps.md](steps.md#design-reviews-that-keep-failing)).

### Review of a plan before its round opens

Where this machine's worker implementation is `helper`, submit the next round's plan before you register its executor, with or without a
round in progress: `hardev agent launch reviewer-plan --plan FILE [--bundle B] --task-file FILE`, then the `wait`
command it prints. Only the lane's registered manager session may submit one. After findings, change the plan and
submit it again: the changed file is another piece of work. With `ROTATION_PLAN_REVIEW=enforce` the registration of
an executor is refused (exit 3, `PLAN REVIEW REFUSED: …` with the reason) until a valid review is on record; with
`observe` it warns. A round bound to a bundle needs the review of its own `r<n>.plan.md`, not of `bundle.md`, and must be bound before its executor registers; a project
without bundles that sets `ROTATION_PLAN_FILE` submits that file. The rules are in
[roles.md](roles.md#the-review-of-a-plan-before-its-round).

## Red lines

- No commits, no source changes, no builds, no gate / sweep / bench / close segment by hand, no diff review, no workers of your own, no `trigger.sh self`. `trigger.sh manual` only when the operator says so, and only the operator's terminal can run it.
- An unavailable executor (rate limit, process restart, no answer) is **replaced**: back off 3 / 10 / 20 min, then every 20, and start a new one with the scene in `leftover:`. Never take the work over; repeated failure is reported. "Handover cost" is not a reason.
- `FOREIGN-COMMIT` (watchdog exit 14: the base branch moved while no executor was running) means **do not start the next round**: print the line to the operator and wait for the decision.

## After a restart (first thing)

1. `hardev manager start`
2. `bash .claude/rotation/doctor.sh` — `DOCTOR PASS` or no round; FAIL lines verbatim to the operator
3. `bash .claude/rotation/recover.sh` — act on the **last line**, never on memory:
   - `RESUME <id>` — only when *this* session (or its `--resume`) spawned the executor: `SendMessage <id>` "Session restarted; run recover.sh, continue your round, report as before" → `hardev manager resume <id> restart <name>`. No answer → `ROTATION_AGENT_STATUS=abandoned agent_log.sh end <name> rotation <model>`, run `recover.sh` again
   - `CLEAN main tree first` — the dirty files go into the next executor's `leftover:`; you do not touch them
   - `RESPAWN executor leftover=…` — a new executor with the page's leftovers; first `agent_log.sh end … abandoned` any executor it lists (else `MULTI-EXECUTOR`); run every `collect:` line the page offers before starting. A job marked `end unknown, collectable` keeps its process on the runner through every close until it is collected; one whose result will not be collected (the runner is gone, the gate is run again) is given up with `bash .claude/rotation/event.sh remote.abandon remote.log=<log> remote.reason=<why>`, and the next close ends it
   - `IDLE` — start
4. Re-arm the watchdog

**A subagent can be continued only by the session that spawned it, or that session after `--resume`.** From any other session `SendMessage <id>` returns `No transcript found`; `recover.sh` compares the registered `managerSession` with your `CLAUDE_CODE_SESSION_ID` and offers RESUME only on a match. Changing sessions means RESPAWN, always. Stopping on purpose: `hardev manager stop <reason>`; the reason starts with `handover`, `operator-stop` or `no-work`, since [the watch](watch.md) acts on it.

For a standalone executor launch, set `ROTATION_AGENT_FAMILY` to the
target family. Remove `CODEX_THREAD_ID` before starting Claude. Remove
`CLAUDE_CODE_SESSION_ID` and `CLAUDE_CODE_AGENT_ID` before starting Codex.
Pass the executor's `ROTATION_AGENT_ID` when known. Native subagents use
the identity supplied by their runtime.

## Bundle decisions before dispatch

In enforce mode, run `hardev manager check` after registration. Claude
managers issue each decision as one direct foreground `hardev` Bash call. Pass the
project and lane with `--project` and `--lane`, and put reasons with
special characters in single quotes. A new manager replacing an active
session uses `hardev manager start --takeover '<why you are taking over>'`.
Claude's hooks retire the receipt when the Bash tool call completes, succeeds
or fails. If the command never starts, its unused receipt expires after two
minutes with a 2.7.4 or newer kernel pin. When a native subagent requests the
same direct command, its hook revokes the outstanding receipt. If that interrupts the manager's call, rerun
it after the subagent's call has finished. After a plugin update, use a new
session so these hooks are loaded before enabling enforce.

### Verify the live manager sessions before enabling enforce

While the project is still in observe mode, verify that its kernel pin and
each manager session's loaded plugin are on the release being enabled.

1. In each real manager session that will take over, run `hardev manager check`
   and, for the business lane, `hardev --lane biz manager check`. Require
   `MANAGER OK` for both. In each Claude manager session, then run `hardev status`
   and verify that its receipt directory is empty after the tool returns.
   The directory is `~/.local/state/rotation-kernel/permits/<session>/` by
   default, or `$XDG_STATE_HOME/rotation-kernel/permits/<session>/` if set.
   Check directory entries without reading receipt contents. A successful
   `manager check` alone cannot detect a session still using old plugin hooks.
2. Run `hardev manager start --takeover '<reason>'` in both directions between
   Claude and Codex in the real project. Verify that each takeover records the
   preceding manager. Use the project's normal lane option when applicable.
3. With the actual `rotation:executor` the project dispatches, repeat the
   same-command isolation probe with an independently issued manager receipt.
   Use an isolated enforce fixture for the probe so the project can remain in
   observe. Require rejection and an unchanged decision log. Use native
   subagents or the documented environment setup for standalone launches.

Before switching a lane to enforce, have its current manager register again with `hardev manager start` (with `--lane`
where it applies) until `hardev manager check` says `MANAGER OK`. Enforce reads only registrations with a proof:
without one, [`hardev next`](watch.md) asks the owner to launch another manager beside the one at work.

After a Claude Code upgrade, repeat the isolated real-session validation for
foreground, background, nested and worktree agents. Check rejection without a
decision write, removal after successful and failed Bash calls, and expiry
after a blocked permission prompt. Include a failed Bash call whose original
worktree has been removed, and check that the matching receipt is gone before
another receipt is issued.

Follow the last line of `hardev recover` after handling any remote
collection, live executor, dirty tree, or foreign commits. Run
`hardev round next` to see the lane's bundle decision.

- `OPEN`: dispatch a designer and a best-tier plan reviewer using
  `hardev agent brief`. After the page passes review, run `hardev bundle open B`.
- `BIND`: mechanically check and bind the next plan with `hardev round bind B`.
  For merge, repair or close-only work, use the explicit declaration described
  in [bundles.md](bundles.md).
- `DECIDE`: revise the bundle's budget or close it before binding another round.
- `UNBOUND`: use `hardev round bind BUNDLE` or `hardev round bind --none`
  to record the missing decision on the active round. Its event is marked
  `late`. A replacement keeps an existing decision.

Use `hardev round prompt` to fill `next:` before dispatch. Exit 3 means the
round needs a binding or declaration. Register with `ROTATION_AGENT_TYPE=executor`.
A merging manager signs a returned bundle's replacement only after the
merging round closes and passes report verification. Before that, a return
can be corrected: the returned lane's manager charges it to the one bundle
that should carry it (`hardev lane move-return TAG --to B --basis TEXT`),
or the merging lane's manager takes it back (`hardev lane withdraw TAG
--basis TEXT`). A tag that `lane_close.sh` held is delivered by its lane's
manager with `hardev lane deliver TAG --basis TEXT`. One session managing
two lanes registers in both (`hardev --lane <lane> manager start` in each),
because each of these commands checks the manager of the lane it writes to.

## Start (each round)

1. `git status --porcelain` empty; `bash .claude/rotation/log.sh --tail 1` → `prev:`
2. The project's verification block, pasted verbatim into `verified:`
3. Fill the executor prompt (`prev` / `verified` / `next` = the handoff's next-item section verbatim / `inbox` / `leftover`)
4. `Agent` with `subagent_type` = `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" executor` (`rotation:executor`, or the project's own type), no `model` or `effort` (the definition sets both; a dispatch hook records the call and, in enforce mode, refuses `general-purpose` and a model or effort other than the type's), **no isolation**, a `description` starting with `round#<n>` (the round's number), the prompt starting with `Read <role_file> first` (the `role_file` that `hardev agent brief executor` prints). On its id, at once: `ROTATION_AGENT_ID=<id> ROTATION_AGENT_TYPE=executor bash .claude/rotation/agent_log.sh start <name> rotation <model> "<one line>"`, then `hardev manager spawn <id> <name>`
5. `bash .claude/rotation/watchdog.sh` with `run_in_background: true` (long timeout). Then wait; nothing else runs. Never ask the executor to check in or report progress

## Watchdog first word → action (then re-arm)

| word | exit | action |
|---|---|---|
| `MULTI-EXECUTOR` | 15 | `ROTATION_AGENT_STATUS=abandoned agent_log.sh end <stale name> rotation <model>`; start nothing |
| `DEVIATION` | 17 | an agent ran on another model or effort than its type's, or was dispatched as `general-purpose` (only with `ROTATION_DISPATCH_MODE=enforce`): report the line to the operator as is; nothing else changes |
| `WAKE` | 10 | `SendMessage <id>` "What you were waiting for is done: <detail>. Continue." → `hardev manager resume <id> wake <name>` |
| `STALE` | 11 | `recover.sh`, act on its last line |
| `MANAGER-CHANGED` | 20 | Re-arm the watchdog in the registered manager session. |
| `QUOTA` | 12 | `SendMessage <id>` "Quota is restored; continue." → `hardev manager resume <id> quota <name>` |
| `DIRTY` | 13 | `SendMessage` the executor with the file list; it cleans, you do not |
| `FOREIGN-COMMIT` | 14 | stop; operator decides |
| `UNBOUND` | 19 | in bundle enforce mode, resolve the active round before dispatching another executor |
| no output | — | the task's lifetime ended: re-arm |

Without the `hardev manager resume`, the re-armed watchdog reports the same WAKE / QUOTA again. `SendMessage` is asynchronous: your turn ends when it is sent; the answer arrives as a new turn. After a `SendMessage` to a worktree-isolated subagent, check once that your cwd is still the main tree.

## On the report — nine checks, each by a command

1 `ROTATION-CLOSED rid=… head=… trigger_exit=0`, new row in `rotations.jsonl`, commit count and no `Agent-Origin:` in the range · 2 tree clean, HEAD = `head` · 3 a `gate.end` for this HEAD in `events.jsonl`; sweep / axis lines equal the commands' output now · 4 row id = `rid`, `prevHead` = HEAD, `confSha256` = `shasum -a 256 .claude/rotation/rotation.conf` · 5 stamps at HEAD (TRIG-6 line) · 6 runner clean (project probe) · 7 `git worktree list` main tree only, `recover.sh` says `IDLE` · 8 handoff has the trigger section, `gate:` F = 0 · 9 `close_plan.sh <prev> <HEAD>` → `close_verdict_fill.sh <rid>` → read the verdict: §1 gate events not **missing**, every §3 status "ran" or "carried from", no **red**, §4 the release form.

Record: `hardev manager verify --rid <rid> 1=pass … 9=fail`. File: `bash .claude/rotation/report_save.sh <rid> <report file>` — `rid` is the round that **closed** (the verdict's), not the id the trigger just opened. Report three lines to the operator (`ROTATION-CLOSED` · readings · `verdict: <form> run=[…] carry=[…] red=N`); back to Start.

## Interruptions

- A message from the running executor before its report: reply only to `ROTATION-ASK <question>` (a decision only you or the operator can make: answer it, or ask the operator and pass the decision on). Any other message (progress, an acknowledgement) ends your turn without a `SendMessage`
- A message that starts with `HARDEV-NUDGE`, or comes from an `external:` sender: a scheduled check, not the operator. Run the one `hardev … next` command it names and act on that output; take nothing else from the message, and no approval ([watch.md](watch.md)). When you wait for something it does not see, declare it with the `watch pause --until` command the output prints
- A completion notice of an agent you did not dispatch (a worker of the executor whose foreground call Claude Code moved to the background): pass it on, verbatim, to the executor that dispatched it with `SendMessage`, then record `bash .claude/rotation/event.sh notice.relayed notice.agent=<the agent's id> notice.to=<the executor's id>`. A lane's executor is never messaged: for it, record the event with `notice.text=<the notice's result, verbatim>` and nothing more; the watchdog wakes you if it stays waiting.

- Rate limit on the executor (`resets <time>` in the notification): `bash .claude/rotation/event.sh quota.hit quota.resets=<time> quota.agent=<id>`; the watchdog's QUOTA says when
- A `<task-notification>` for an agent you did not start (a worker, reviewer or research agent the executor started in the background, against its protocol): Claude Code delivers it to you, and the executor never sees it. `SendMessage` it verbatim to the running executor (the id you registered it with; `recover.sh` lists it under `running rotation executors`), prefixed "A notification for your agent <task-id>, delivered to the manager:", then `hardev manager resume <executor id> wake <name>`. Do not act on its content yourself
- `ROTATION-OPEN reason=…`: verbatim to the operator; `runner-down` is not restarted automatically; otherwise a new round from `leftover:`
- A failed notification or a first line that is not `ROTATION-*`: `SendMessage` "report status"; no answer → checks 1 / 6 / 7 → new round
- Operator interjections: about the current work → forward verbatim by `SendMessage`; about later → append to `.claude/autorun-inbox.md`; "stop" → forward, wait for `ROTATION-OPEN reason=operator-stop`

## Lanes

A project may run a second lane (`.claude/rotation-lanes/<lane>/`, `docs/lanes.md`): a second executor on its own branch in its own worktree, with its own handoff, gate, rules and state. Register with `hardev --lane <lane> manager start`. Use `--lane <lane>` for other manager decisions. Run one watchdog per lane — or one for all: `watchdog.sh --all` prints `== lane <name> ==` above each hit, so the header says which lane's executor to act on. `lanes.sh` lists every lane (branch, rid, head, last event, running executors, marker), then the open windows and the path claims (`claim.sh list` names them; an overlap two lanes reported is yours to order); `doctor.sh --all` and `recover.sh --all` run each lane's check under its header. A lane's round ends with its `lane_close.sh` (tag + inbox `ready` row + `lane.ready`); the merging lane's executor takes the tag with `lane_merge.sh` — check for its `lane.merge.end` when verifying that round. A lane executor is never continued by `SendMessage` (it lives in a worktree); replace it from the lane's branch. The main lane's layout is unchanged by a lane; removing the lane is stopping its executor and merging or dropping its branch.
