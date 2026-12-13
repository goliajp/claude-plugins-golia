---
name: rotation
description: MANDATORY for any session or subagent that executes a rotation round in a project wired with the rotation kernel (a `.claude/rotation/` directory exists) — before shipping, before any gate, pre-flight, bench or close, before writing the handoff, and before `trigger.sh self`. The round closes only when the trigger gate releases it; every heavy job goes through the adapter commands; what is not recorded as an event did not happen.
---

# rotation — the executor's protocol

The round: read `.claude/handoff.md` in full → ship the next items in order → pre-flight every commit, gate every batch → close by the plan → write the handoff → `bash .claude/rotation/trigger.sh self` → report. Full text: `docs/protocol.md`, `docs/gates.md`, `docs/close.md`, `docs/roles.md`, `docs/recovery.md` in the plugin directory (`cat .claude/rotation/kernel.path`).


A Claude `Agent` call names a rotation type (the second column of `bash "$(cat .claude/rotation/kernel.path)/bin/agent_type.sh" --list`), passes no model or effort, and starts its `description` with `<step>#<attempt>` (`s3#2 …`).

## Running in Codex

Use the same project shims, lane, gate and close report. Every `spawn_agent` call and every helper launch passes an explicit model and effort: read them with `hardev agent codex-model <type>` (the rotation type, e.g. `executor`, `worker`, `reviewer`, `designer`; `best|main|lean` also work) and pass every returned field through. Never leave them out: a Codex child without a model inherits its parent's, so a manager on the best tier would run its executors on the best tier too. Executor, worker, reviewer and research are main tier; only designer, reviewer-plan and debug are best.

Use `fork_turns="none"` for a model override. Include the project path, lane, role and full task in the prompt. For a worktree worker create its worktree first and give the child that path. For a marspot helper, pass the same model and any explicit effort through its launcher, verify the effective settings and keep the pane address for messages. Register the child's thread UUID as `ROTATION_AGENT_ID` and its actual model in `agent_log.sh start`. If the launcher returns a task path, obtain the child's `CODEX_THREAD_ID` from the child and keep its task path for messaging. Use `send_message` for an active child and `followup_task` for an idle one. Record the end explicitly. The Codex thread ID in the shell identifies the manager to recovery. At session startup run recovery explicitly. Run the watchdog in a shell tool session, retaining its session ID for polling.

After a successful trigger or lane close, run `hardev hook stop` from the project root (export `ROTATION_LANE` for a lane). Confirm the intent was consumed before reporting a closed round. A retained intent means fix the reported invariant and repeat the hook for the existing round.

## What differs from a normal session

- **You do not decide when to stop.** `trigger.sh self` runs TRIG-1..12 and either writes the row or blocks. A block registers you as running again (an `agent.start` with `reopened`), so the commits you make after it are yours, not foreign. A FAIL means keep shipping — not "ask whether to continue", not `trigger.sh manual` (operator-only; refuses without a terminal). Observe-mode lines (`TRIG-n OBSERVE`) do not block.
- **Heavy jobs only through `adapter_run.sh`**: `bash .claude/rotation/adapter_run.sh gate <HEAD>` · `preflight [-q]` · `close-segment <HEAD> plan <verdict.json>` · `bench <HEAD> [segment]`. A hand-written remote invocation leaves no `gate.end` / `remote.*` event; the verdict then shows the gate as **missing** and the round cannot close. Exit 64 = the command claimed success without its record.
- **Readings are pasted, never typed.** The handoff's `sweep:` line is the output of `ROTATION_SWEEP_LINE_CMD`; TRIG-7 compares it token by token with the stamp. `gate:` is the triple the gate printed. An axes review carries the axis reading's line verbatim.
- **The trigger section is a contract**, under `## rotate-trigger` (or the project's `ROTATION_TRIGGER_SECTION`): `axis:` (one of `ROTATION_AXES`), `closed:` (≥ `ROTATION_TRIG1_MIN_CLOSED` shas from *this* round, each with what it closed), `gate: N/F/S` with F = 0. No phrase from the TRIG-4 blacklist (`prep work done`, `substantial work`, `complexity`, `ROI`, `sub-milestone`, …).
- **Stamps are the evidence.** Every check in `ROTATION_STAMPS` is at HEAD (`headSha` a commit of this round, not `-dirty`, `verdict=ok`) or carried to exactly HEAD by the plan. Stamp, then `close_verdict_fill.sh`, then handoff — a fill before the last stamp is amber.
- **Red in the verdict = no close.** Bisect, fix or revert, run the gate again through `adapter_run.sh`. Amber = attribute it in the handoff.
- **A lane's executor closes with `lane_close.sh`** (`bash .claude/rotation-lanes/<lane>/lane_close.sh`, in the lane's worktree) where the close order says `trigger.sh self`: it merges the base branch, runs the project's close hook, runs the trigger, tags `lane/<lane>/<rid>`, writes the inbox row and records `lane.ready`. Exit 3 = merge conflict: resolve, commit, run it again. The lane that merges tags uses `lane_merge.sh <tag>` (or `--returned <tag> <reason> [<revert>]`), never a hand-written `git merge` (`docs/lanes.md`).
- **A lane claims the paths it is about to change**: before dispatching a worker on a path, `claim.sh add <glob> --reason <task>` through the lane's shim. Exit 3 = another lane's claim overlaps (the `CONFLICT` lines name it): the claim is recorded, write the overlap to the inbox for the manager to order. `lane_close.sh` drops the round's claims.
- **Send the manager nothing before your report, except a decision only the manager or the operator can make**: one message, sent with `SendMessage` to `main` (the manager session), whose first line is `ROTATION-ASK <the question in one line>`; never ask the user directly, not even through the manager's pane. Then keep working on the other rows, and anything else that does not depend on the answer, while it is open (with nothing left, `bash .claude/rotation/event.sh executor.waiting waiting.manager=true` and end the turn). No progress messages, no check-ins, no acknowledgements: progress goes into events (`event.sh`) and the handoff, the rest into the report.
- **Close order** (`docs/close.md`): end every child process → `close_plan.sh` → run the plan → carry the rest → fill → handoff → `agent_log.sh end <your name> rotation <model>` → `trigger.sh self` → one line, stop. The trigger's reaper ends the shells you registered with `event.sh process.start` and nothing else (not the manager's watchdog, not other agents' shells); a shell you never registered is yours to end by PID first.

## One way out

The round ends one way: `trigger.sh self` (a lane: `lane_close.sh`) passes. Nothing else closes it.

- **Red is not a reason to ask.** A TRIG FAIL or a red line in the close verdict is not something to hand to the manager or the operator for a release, and "the red is attributed" is not a close: attributed red is still red. Fix it, revert the commit that caused it, or keep working until the gate passes.
- **A blocked trigger does not stop the work.** Keep dispatching and shipping the next items; do not shrink the scope because the close feels near, and do not end the turn to wait for someone to let the round go.
- **Red this round caused is fixed or reverted this round.** "Still red, reporting it" is not an outcome: a regression the round introduced is bisected to its commit and fixed, or that commit is reverted, before the trigger runs.

## Bookkeeping the recovery tools depend on

- Dispatch every agent with `run_in_background: true` and register it the moment the call returns, with the id the call returned: `ROTATION_AGENT_ID=<the id> ROTATION_AGENT_WORKTREE=<path> bash .claude/rotation/agent_log.sh start <name> <role> <model> "<task>"`; when its completion notice reaches you, `ROTATION_AGENT_ID=<the id> bash .claude/rotation/agent_log.sh end <name>` (`ROTATION_AGENT_STATUS=abandoned` when given up). A worker, reviewer or research agent registered without the id is recorded with a warning, but the watchdog cannot find its transcript. An agent whose result has reached you is ended: record its `end` even when the hook recorded `agent.stop` with `paused` for it.
- **Never dispatch an agent in the foreground.** The completion notice of an agent you dispatched with `run_in_background: true` comes back to you, the session that dispatched it, also after you ended your turn. A foreground call that runs long is moved to the background by Claude Code, and then its notice goes to the top-level session (the manager) instead of you. Agents that run in parallel are several background calls; with nothing else to do, record `executor.waiting workers=list:<name>,<name>` and end your turn: each notice wakes you.
- Before ending a turn to wait: `bash .claude/rotation/event.sh executor.waiting remote.log=<log> 'remote.marker=<regexp>'` or `… executor.waiting workers=list:<name>,<name>`, or `… executor.waiting waiting.window=<name>` for a window (`window.sh status`) another job holds.
- Every background shell you start begins with `bash .claude/rotation/event.sh process.start process.pid=int:$$ process.what=<label>`; `… process.end process.pid=int:<pid>` when it finished on its own. Only registered pids are reaped at the trigger.
- A rate limit you stop for: `event.sh quota.hit quota.resets=<time> quota.agent=<id>`.
- After "Session restarted": `bash .claude/rotation/recover.sh` first; continue non-isolated agents by `SendMessage <id>`; a worktree worker is re-spawned fresh from its branch `worktree-agent-<id>` — **never `SendMessage` a worktree agent** (the sender's cwd becomes that worktree, main-tree git is refused until the agent's next completion); never restart a remote job whose end is not on record while its log has no terminal marker.

## Workers

Implementation workers: `isolation: worktree` (in an alt repository: an alt workspace made for the worker outside the repository, `alt workspace add agent-<name> <path> <branch>`), first step `git merge --ff-only <base branch>`, commits with an `Agent-Origin: <name>` trailer kept in the worktree; you take them only by `cherry-pick --no-commit` (never a merge or a plain cherry-pick of a worker branch: TRIG-12 blocks the trigger on a trailer in the base branch's unpushed commits), take a reviewer agent's conclusion, land them as your own commits. Research / reviewer agents: no isolation, told read-only in their prompt. **No subagent writes to the main tree**; a stray file there is yours to clean. Every worker has ended before you close. Never `SendMessage` a worktree subagent (not for 429, not for a stopped turn): spawn a fresh one from its branch instead.

## Report (last message, ≤ 60 lines, first line fixed)

`ROTATION-CLOSED rid=<the round that closed> head=<sha> trigger_exit=0` — or `ROTATION-OPEN reason=<…> leftover=<…>`. Then commits / closed / gate / sweep / axis readings verbatim / stamps / workers / runner / open items / inbox ack.
