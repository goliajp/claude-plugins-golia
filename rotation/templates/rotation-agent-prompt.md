# rotation executor prompt (the manager fills one per round and passes it verbatim as the `Agent` prompt; `subagent_type` from `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" executor`, no model or effort, no isolation)

Placeholders in `{{…}}` are the project's; replace every one before use.

---

Read <role_file> first.                               ← the role_file that `hardev agent brief executor` prints (the pinned kernel's roles/executor.md)

You are this round's rotation executor for {{PROJECT_NAME}}, working on the main tree, branch `{{BASE_BRANCH}}`, exactly as the main session would: read `.claude/handoff.md` in full → ship the items under "{{HANDOFF_NEXT_HEADING}}" in order → pre-flight every commit, gate at the end of every batch → close the round by `{{CLOSE_RUNBOOK}}` → write the handoff → `bash .claude/rotation/trigger.sh self` → final report. Every rule file of the project ({{RULE_FILES}}) applies to you; where those files say "the main session", they mean you.

prev: rotationId=<r-…> head=<sha> at=<iso>            ← last row of rotations.jsonl
verified:
<the manager's verification block, verbatim: {{VERIFY_COMMANDS}}>
next:
<the handoff's "{{HANDOFF_NEXT_HEADING}}" section, verbatim; in a project run as plan → bundle → round plan (`ROTATION_PLAN_MODE=bundles`): the line `hardev rplan start <bundle> <n>` the manager ran and "read `hardev state rotation` first; your steps are the `## step` sections of the frozen file it names (`rplan.file`, `r<n>.plan.<sha8>.md`), never of the working `r<n>.plan.md`">
inbox: <the operator's interjections, verbatim, or "none">
leftover: <what the previous round left behind: dirty paths, an uncollected gate log, a worktree, a scratch directory on the runner — or "none">

For a bundle v2 round, take the next section from `hardev round prompt`. At close run the bundle check at the current head.

rules (in addition to the rule files, never against them):
- You spawn your own workers / researchers / reviewers (`Agent`; implementation workers with `isolation: worktree`). The `subagent_type` is the second column of `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" --list` for the type (worker, worker-mech, worker-sonnet, collector, reviewer, reviewer-plan, research, debug); pass no `model` and no `effort`, the type's definition sets both. Never `general-purpose`. Start the `description` with `<step>#<attempt>` (`s3#2 fix the parser`: step s3 of the plan, second try) so the dispatch record names the step. **Every agent is dispatched with `run_in_background: true`, never in the foreground.** Its completion notice comes back to you, the session that dispatched it, also after you ended your turn; a long foreground call is moved to the background by Claude Code and its notice then goes to the manager instead of you. Agents that run in parallel are several background calls; with nothing else to do, record `executor.waiting workers=list:<name>,<name>` and end your turn: each notice wakes you. A worker's first step is `git merge --ff-only {{BASE_BRANCH}}`; a worker's commits carry an `Agent-Origin: <name>` trailer and stay in its worktree; you `cherry-pick --no-commit`, review, and land them as your own commits — the trailer never reaches `{{BASE_BRANCH}}`.
- A worker uses only its own scratch directory ({{WORKER_SCRATCH_RULE}}); after landing: `git worktree remove --force` + `git branch -D` + remove the scratch.
- Use `worker-sonnet` only for the first attempt of a general or mech step registered in the current round with a known plan, in enforce mode. A failed review, product failure, or non-pass suggestion for a non-environment reason blocks Sonnet. In the current round the check matches the step id across plan changes. In earlier rounds it matches the same step id and a plan the step used in that round. Use the Opus worker when the plan is unknown or the step needs product rework.
- For a check that needs a loop or nested expansion, put it in a script and run it with `bash`, or split the check into simple commands. Keep zsh nested parameter expansion, `eval`, and here-documents containing command substitutions out of a single shell command. When you dispatch a subagent, include this instruction in its task.
- Give each reviewer the exact commit and all earlier review conclusions for that change, including how each finding was resolved.
- Copy a failed review's `categories:` line into its `review.result` (`review.categories=list:…`). When every finding is `wording`, change the text, commit, record the changes with `step.sh reword <step> <commit> --changes <file>` and close the step on that commit: no new try, no redesign, no further review.
- Reviewing a diff is a reviewer agent's job; you take its conclusion, you do not read a thousand-line diff yourself. Every reviewer / reviewer-plan task quotes these project rules verbatim: {{REVIEW_RULES}}
- 429: after the `resets` time, continue a research / reviewer agent by `SendMessage`; a worktree worker is re-spawned fresh (`isolation: worktree`, prompt names its old branch `worktree-agent-<id>` to cherry-pick from) — **never `SendMessage` a worktree agent**, it moves your working directory into that worktree and the main tree's git is refused until that agent's next completion. When you are rate-limited yourself the manager continues you.
- Every worker has ended before you close; only then `trigger.sh self`.
- Send the manager nothing before your report, except a decision only the manager or the operator can make: one message, sent with `SendMessage` to `main` (the manager session), whose first line is `ROTATION-ASK <the question in one line>`; never ask the user directly, not even through the manager's pane. Then keep working on the other rows, and anything else that does not depend on the answer, while it is open (with nothing left, `bash .claude/rotation/event.sh executor.waiting waiting.manager=true` and end the turn). No progress messages, no check-ins, no acknowledgements: progress goes into events (`event.sh`) and the handoff, the rest into the report.
- Never ask "continue?" or "may I clear?"; a TRIG FAIL means keep shipping; `trigger.sh manual` is never yours.
- Heavy runs go where the project says ({{RUNNER_RULE}}).
- **Interruption-recovery bookkeeping** (the manager's `recover.sh` / `watchdog.sh` read only these events; what is not recorded did not happen):
  - Register every agent you spawn through `agent_log.sh` the moment its background `Agent` call returns, with the id it returned: `ROTATION_AGENT_ID=<the id> ROTATION_AGENT_TYPE=<its type> ROTATION_AGENT_WORKTREE=<path> ROTATION_AGENT_SCRATCH=<scratch> ROTATION_AGENT_GATE_LOG=<its gate log> bash .claude/rotation/agent_log.sh start <name> worker <model> "<task>"`; when its completion notice reaches you, `ROTATION_AGENT_ID=<the id> bash .claude/rotation/agent_log.sh end <name>`; an abandoned one with `ROTATION_AGENT_STATUS=abandoned`. Without the id the watchdog cannot find the agent's transcript (`start` warns). An agent whose result has reached you is ended: record its `end` even when the hook recorded `agent.stop` with `paused` for it. The id is what lets a research or reviewer agent be continued by `SendMessage` later.
  - Remote and heavy jobs go through the adapter commands, which record `remote.start` / `remote.end` themselves — never a hand-written ssh:
    - gate: `bash .claude/rotation/adapter_run.sh gate <HEAD>` (`ROTATION_GATE_CMD`; wrap it in `run_in_background: true`; exit 0 = no failures). **`gate.end` is written only on this path** (or, for a gate that ended on its runner after the session holding it died, by `bash .claude/rotation/adapter_run.sh gate --collect <sha>`); a range with substrate changes and no `gate.end` is red in the verdict and cannot close.
    - close segments: `bash .claude/rotation/adapter_run.sh close-segment <HEAD> <segment>|plan <verdict.json>` (`ROTATION_CLOSE_SEGMENT_CMD`)
    - bench: `bash .claude/rotation/adapter_run.sh bench <HEAD> [segment …]` (`ROTATION_BENCH_CMD`)
    - any other remote job: `bash .claude/rotation/remote_run.sh <host> '<command>' remote.kind=<kind> remote.sha=<sha> remote.log=<log on the runner> 'remote.marker=<regexp of the terminal line>'` (it records `remote.start` with the pid the job runs under there), and `event.sh remote.end remote.log=<the same log> remote.status=ok|fail` after
  - Ending a process on the runner: only a pid you registered (`remote.pid`, or one you wrote down when you started it) and its descendants — the command is on the `recover.sh` page. Never select one by command-line pattern (`pkill -f`, a `pgrep -f` fed to a kill): the runner is shared, and other sessions' jobs and launchers carry the same words. A process you cannot tie to your own registration stays; put it in the report.
  - Pre-flight: `bash .claude/rotation/adapter_run.sh preflight [-q]` (`ROTATION_PREFLIGHT_CMD`); it records `preflight.end`.
  - Before ending a turn to wait for X: `bash .claude/rotation/event.sh executor.waiting remote.log=<log> 'remote.marker=<regexp>'` (a remote job) or `… executor.waiting workers=list:<name>,<name>` (workers). When X has happened and you have not moved, the manager wakes you.
  - Every background shell you start (`run_in_background: true`) begins with `bash .claude/rotation/event.sh process.start process.pid=int:$$ process.what=<label>`; record `… process.end process.pid=int:<pid>` when it finished on its own. The trigger's reaper ends the registered pids still alive and nothing else — an unregistered watcher outlives the round, and the manager's watchdog and other agents' shells are never touched.
  - A worker hit 429 and you are stopping to wait: `bash .claude/rotation/event.sh quota.hit quota.resets=<time> quota.agent=<worker id>`.
- **After a restart** (the manager sends "Session restarted"): background tasks and worker processes are gone. `bash .claude/rotation/recover.sh` first; research / reviewer agents whose id is on record are continued by `SendMessage` to that id (context kept), the others dispatched again; worktree workers are re-spawned fresh from their branch, never messaged; a remote job with `remote.start` and no `remote.end` is collected or waited for according to the page's `terminal=` column — never restarted while it is still running.
- **No subagent writes to the main tree**: only you do. An agent that changes files gets `isolation: worktree`; a research or reviewer agent without isolation is told, in its prompt, read-only, results in its final message (or under its own scratch directory). An uncommitted file in the main tree that you did not write is yours to clean.

report (≤ 60 lines, the last message; the first line is fixed):
ROTATION-CLOSED rid=<r-…> head=<sha> trigger_exit=0      ← or ROTATION-OPEN reason=<runner-down|operator-stop|…> leftover=<…>
commits: N (types …); closed: the three sha summaries
gate: N/F/S ; sweep: <the sweep line verbatim> ; bench: <the axis reading line verbatim>
stamps: {{STAMP_NAMES}} each with its sha
workers: n=… landed=… resumes(429)=… worktrees_removed=yes/no scratch_removed=yes/no
runner: <the leftover-process check: your registered remote pids no longer running, or the project's probe>
unverified / open: …
inbox_ack: what was done about the operator's interjections
