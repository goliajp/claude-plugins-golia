# rotation

Machine-governed session rotation for long autonomous Claude Code runs. A round of work ends with a handover only when a gate of measured facts says so — enough commits, a plausible duration, fresh check stamps from this round's source, a gate that actually ran; the next session starts from an archived handoff; the close is planned from a rules table and written up as a verdict; an interrupted round is recovered from append-only event logs rather than from memory. Run for several hundred rounds on a compiler project before it was packaged as a plugin.

The kernel knows no project. A project plugs in through three files it owns (`project.sh`, `rotation.conf`, `close_rules.tsv`) and four adapter commands (gate, pre-flight, close segment, bench) that it writes to a fixed contract.

The project may be a git repository or a native alt repository (the nearest `.git` or `.alt`, git when both are at one level; `ROTATION_VCS` overrides it): [docs/adoption.md](docs/adoption.md#an-alt-repository).

## Documentation

| Read | For |
|---|---|
| [docs/protocol.md](docs/protocol.md) | scope and non-goals, the three roles, the five properties and what holds each up, where files live |
| [docs/data.md](docs/data.md) | the data contract: `rotations.jsonl`, `events.jsonl`, stamps, the handoff's trigger section, the rules table, the verdict |
| [docs/gates.md](docs/gates.md) | the trigger gate TRIG-1..8 (every threshold as its `rotation.conf` key) and the turn-end gate INV-1..6 |
| [docs/close.md](docs/close.md) | the close: plan, run, carry, fill, release forms |
| [docs/roles.md](docs/roles.md) | the manager's loop, red lines, watchdog table and report checks; the executor's duties and report; workers |
| [docs/recovery.md](docs/recovery.md) | `recover.sh`, `watchdog.sh`, the hooks, the reaper, and the cross-session facts the protocol is written around |
| [docs/cli.md](docs/cli.md) | the `hardev` command: every noun and verb, the script it runs, `--json`, exit codes, the global options, how the project root is found, install |
| [docs/configuration.md](docs/configuration.md) | every `rotation.conf` key and `project.sh` variable; the adapter command contract |
| [docs/adoption.md](docs/adoption.md) | install → init → configure → doctor → observe mode → `stats.sh --suggest` → enforce; measuring with `stats.sh --effect` |
| [docs/history.md](docs/history.md) | appendix: how the first adopter's thresholds were arrived at, the incidents behind each gate, retired routes |

Two skills load the protocol into a session: `rotation` (for the session or subagent that executes a round) and `rotation-manager` (for the session that manages rounds). Both point back at `docs/`.

## Install

```
claude plugin marketplace add https://github.com/goliajp/claude-plugins-golia
claude plugin install rotation@golia
```

Development install (local checkout, hot-reloads on the next session):

```
git clone https://github.com/goliajp/claude-plugins-golia.git
claude plugin marketplace add ./claude-plugins-golia
claude plugin install rotation@golia
```

## CLI

`bin/hardev` runs every kernel command as `hardev <noun> [<verb>] [args] [--lane NAME] [--project DIR] [--json]` — `hardev doctor`, `hardev event add <kind> k=v…`, `hardev --lane <lane> lane close`, `hardev recover --json`; `hardev help` prints the table. `hardev self install` links it to `~/.local/bin/hardev`. The full table, the root lookup and the exit codes are in [docs/cli.md](docs/cli.md).

In 2.x the two spellings live side by side: `hardev <noun> <verb>` and `.claude/rotation/<script>` (the shims, which `init.sh --shims hardev` can also route through `hardev`). 3.0 removes the shims.

## Wire a project: `/rotation:init`

In a session whose working directory is inside the project's git or alt repository, run `/rotation:init`. It runs `bin/init.sh`, which writes under the repository's `.claude/`:

| Path | What |
|---|---|
| `.claude/rotation/kernel.path` | the plugin's install root; rewritten by the SessionStart hook at every session start, so a plugin update is picked up without editing anything |
| `.claude/rotation/<script>` | two-line shims for every kernel entry point (`trigger.sh`, `doctor.sh`, `recover.sh`, `watchdog.sh`, `agent_log.sh`, `event.sh`, `close_plan.sh`, …): `exec "$(cat kernel.path)/bin/<script>" "$@"`. Documents and adapter scripts keep calling `.claude/rotation/<script>`; `lib.sh` is a one-line source shim |
| `.claude/rotation/project.sh` | from `templates/project.sh.example`, written once, never overwritten: directories and the adapter commands |
| `.claude/rotation/rotation.conf` | from `templates/rotation.conf.example`, written once: thresholds, axes, stamp list, switches |
| `.claude/rotation/close_rules.tsv` | from `templates/close_rules.tsv.example`, written once: the close planner's rules table |
| `.claude/rotation-state/` | `rotations.jsonl`, `events.jsonl`, `manager.active`, `handoff/<rid>.md` — append-only state, never inside the plugin directory |
| `.claude/rotation-lanes/<lane>/`, `.claude/rotation-state/lanes/<lane>/` | a lane (`init.sh --lane <name> [--from <lane>]`): a second instance of the protocol — its own shims, conf, project.sh, rules table, handoff and state — run by its own executor in its own worktree on its own branch; [docs/lanes.md](docs/lanes.md) |

Without Claude: `CLAUDE_PLUGIN_ROOT=<plugin dir> bash <plugin dir>/bin/init.sh` from inside the repository does the same. `--force` rewrites the shims and `kernel.path`; it never touches the three project files.

After wiring, `/rotation:init` walks the project through onboarding: eight steps — vision, roadmap L1 and version scope L2, the queue table, the hot and cold queues L3a / L3b, the L4 trigger predicates, the stamps and rules table, the handoff's trigger section, and (with lanes) each lane's description — each checked by `bin/onboard_check.sh` before the next (`PASS|WARN|FAIL step.<n> …`, last line `ONBOARD PASS|FAIL`). The step-by-step guide with an example project is the command itself, `commands/init.md`.

Then edit `project.sh` and `rotation.conf`, write the adapter commands they name ([docs/configuration.md](docs/configuration.md); a complete minimal adapter is in [docs/adoption.md](docs/adoption.md)), and run the doctor:

```
bash .claude/rotation/doctor.sh
```

Last line `DOCTOR PASS kernel=<x.y.z> conf=<sha256 prefix>` means the project can start a round; every `FAIL` line names what to fix.

## What runs when

| Piece | Entry | Runs |
|---|---|---|
| Trigger gate TRIG-1..8 | `trigger.sh self` → `trig_gate.sh` | at the end of a round, by the executor; exit 0 writes the `rotations.jsonl` row, archives the handoff and sets the intent; FAIL = keep working |
| Turn-end gate INV-1..6 | `Stop` hook → `stop_hook.sh` → `check.sh` | at every turn end while an intent is pending; green consumes the intent, red keeps it for the next turn end |
| Close planner | `close_plan.sh [<prev> [<head>]]`, `close_verdict_fill.sh <rid>`, `carry_stamp.sh` | at close: per check, diff from its stamp's sha to HEAD against its trigger paths → run or carry; the verdict `<rid>.verdict.md/.json` in `ROTATION_VERDICT_DIR` |
| Adapter commands | `adapter_run.sh gate\|preflight\|close-segment\|bench …` | the kernel's only call site for the project's heavy commands; exit 0 without the contract's terminal line and events is refused (exit 64) |
| Onboarding | `onboard_check.sh [--lane <name>]` | while wiring a project (`/rotation:init`); `doctor.sh` re-runs steps 3, 5 and 7 as `plan.queue`, `plan.l4`, `plan.handoff` |
| Lanes | `lanes.sh [--json]`, `doctor.sh --all`, `recover.sh --all`, `watchdog.sh --all` | any time with more than one lane: every lane on one page, each command once per lane under `== lane <name> ==` |
| Lane close and merge | `lane_close.sh`, `lane_merge.sh <tag>`, `lane_merge.sh --returned <tag> <reason> [<revert>]` | a lane's executor closes its round (merge the base, hook, trigger, tag, inbox row, `lane.ready`); the merging lane takes the tag (`lane.merge.start` / `.end`) or hands it back (`lane.returned`); [docs/lanes.md](docs/lanes.md) |
| Lane worktree | `lane_enter.sh <lane> [--share <dir>]` | once, inside a lane executor's worktree: a `.claude/` of links to the main tree's (own `worktrees/`, the lane's handoff) and the shared directories the lane's conf names |
| Recovery | `recover.sh [--json] [--no-probe]` | after any interruption: one page of the scene, last line `RESUME <id>` / `CLEAN main tree first` / `RESPAWN executor leftover=…` / `IDLE` |
| Watchdog | `watchdog.sh [--interval] [--stale] [--wake] [--dirty] [--once]` | beside a running round; exits with the reason: WAKE 10 / STALE 11 / QUOTA 12 / DIRTY 13 / FOREIGN-COMMIT 14 / MULTI-EXECUTOR 15 |
| Events | `event.sh <kind> k=v…`, `agent_log.sh start\|end …`, `manager_log.sh …`, `report_save.sh` | whenever an agent, a remote job, a wait, a quota hit or a manager action happens |
| Readings | `log.sh`, `stats.sh --effect\|--suggest` | any time; `--suggest` proposes thresholds once `ROTATION_BOOTSTRAP_ROUNDS` self rows exist |

## Hooks

`hooks/hooks.json` registers four hooks; all run in the session's working directory and find the project root with `git rev-parse --show-toplevel`.

- `Stop` → `bin/stop_hook.sh`: runs the project's after-write hook, then the INV-1..6 gate while an intent is pending. Always exits 0.
- `SessionStart` (`startup` and `resume`) → `bin/session_start_hook.sh`: writes `kernel.path`; on `resume`, while `manager.active` exists, prints the recovery page into the session.
- `PreToolUse` on `Agent` → `bin/dispatch_hook.sh`: records an `Agent` call of the round (from the manager session or an agent of its chain) as `agent.dispatch` with the model and effort its type's tier expects; with `ROTATION_DISPATCH_MODE=enforce` it refuses `general-purpose` and a model or effort other than the tier's. Calls from other sessions are left alone.
- `SubagentStop` → `bin/subagent_stop_hook.sh`: when the stopping subagent's id is one the session registered through `agent_log.sh`, records `agent.stop` for the round's executor or one `agent.end` for a worker — the mechanical event the watchdog's WAKE reads — with the model and effort read from its transcript; when it answers a recorded dispatch, one check event (`agent.verified`, `agent.deviation`, `agent.unverified`). Unknown ids write nothing.

A project that has not run `/rotation:init` is untouched by all four: no `.claude/rotation/`, no intent, no registered agents, nothing written.

## Exit codes

Scripts print their usage on a wrong argument count or an unknown option (exit 2); none takes `--help`. `trig_gate.sh` 0 / 1 FAIL / 2 configuration · `trigger.sh` 0 / 1 blocked / 2 usage or configuration / 3 `manual` without a terminal · `check.sh` 0 / 1 / 2 · `close_plan.sh` 0 / 2 · `adapter_run.sh` the command's own / 2 not registered / 64 claim without record · `doctor.sh` 0 / 1 / 2 · `watchdog.sh` 10–17 as above, 0 only with `--once` · `window.sh` 0 / 1 closed or not open / 2 · `recover.sh` 0 / 2 · `--all` modes the highest of the lanes' codes · `onboard_check.sh` 0 / 1 / 2 · `lanes.sh` 0 / 2 · `claim.sh` 0 / 1 (drop) no such claim / 2 / 3 (add) overlaps another lane's claim · `lane_close.sh` 0 / 1 / 2 / 3 conflict · `lane_merge.sh` 0 / 1 / 2 / 3 conflict · `agent_log.sh`, `manager_log.sh`, `event.sh` 0 / 2.

## Tests

```
bash <plugin dir>/tests/run_all.sh
```

Twelve self-tests (trigger gate, turn-end gate, close planner, recovery and watchdog, doctor, hooks, init, the `hardev` CLI and its shims, lanes — including `--from`, `lanes.sh`, the `--all` modes, `lane_close.sh` and `lane_merge.sh` —, onboarding, the version-control adapter — git, alt speaking git, and the installed alt once it takes every form the kernel sends —, and one whole round end to end — including the Stop hook consuming the intent and a round interrupted in every way the recovery page and the watchdog know) against throwaway repositories and state; none reads any installed project.

## Update

```
claude plugin marketplace update golia
claude plugin update rotation
```

Then `bash .claude/rotation/doctor.sh`: a changed major means the conf needs a change; a changed minor is a WARN naming the keys added since.

## Uninstall

```
claude plugin uninstall rotation
```

`.claude/rotation/` and `.claude/rotation-state/` stay in the project; remove them by hand if the project is leaving the protocol.

## Changelog

- **2.4.1** — An executor `trigger.sh self` reopened after a block ends again when its transcript ends on its `ROTATION-OPEN` report, or when the manager starts another executor (`manager.spawn` of another id, or the new executor's `agent.start` / `rotation.start`). `watchdog.sh` no longer wakes on, and `recover.sh` / `doctor.sh` no longer count, the executor the new one replaced: a manager that spawned a new executor in the same round got `WAKE executor stopped … agent=<the old id>` before the new one registered, and `MULTI-EXECUTOR` after.
- **2.4.0** — Rotation agent types: `roles.tsv` (type → tier) and `tiers.tsv` (tier → model and effort per family) generate `agents/*.md` (`gen_agents.sh`), and `agent_type.sh` prints the type to dispatch (`rotation:<type>`, or the project's own type named by `ROTATION_AGENT_TYPE_<TYPE>`). The manager and executor templates and the skills dispatch these types with no model or effort instead of `general-purpose`, and start a dispatch's description with `<step>#<attempt>`. A new PreToolUse hook on `Agent` records each dispatch of the round as `agent.dispatch`, and the SubagentStop hook adds the model and effort the agent actually ran on, the payload's `background_tasks`, and one check per dispatch (`agent.verified`, `agent.deviation`, `agent.unverified`). `ROTATION_DISPATCH_MODE` (rotation.conf): `observe` (default) only records; `enforce` also refuses `general-purpose` and mismatched model or effort, and the watchdog reports deviations as `DEVIATION` (exit 17); `off` neither. None of these events counts as executor activity for the watchdog. Events are appended with one locked write. The rotation-agent prompt template has a new placeholder, `{{REVIEW_RULES}}`: the project rules a reviewer task quotes (a reviewer checks references to `.claude/` only when such a rule is quoted). `hardev agent codex-model` reads the tiers table and takes `best|main|lean` (`fable` and `opus` still work); its `opus` output now also carries `"reasoning_effort"`.
- **2.3.6** — The watchdog's STALE waits while a worker, reviewer or research agent of the round is open (an `agent.start` with no `agent.end`): the executor starts them in the foreground, and a foreground `Agent` call records nothing and returns the agent's id only when it ends, so its silence is a wait. STALE fires once the oldest open agent has been open `ROTATION_OPEN_WORKER_STALE` seconds (new conf key, default 7200), as `STALE <role> <name> open for <n> s …`.
- **2.3.5** — A blocked `trigger.sh self` registers the executor that recorded its `agent.end` for the close as running again (an `agent.start` with the same id and `managerSession`, `agent.reopened` = `trigger.result FAIL`, no new `rotation.start`; `stats.sh` does not count it as a restart): the executor keeps shipping after a block, and its commits were reported as `FOREIGN-COMMIT`. The executor protocol starts workers in the foreground only, parallel ones as several `Agent` calls in one message, registered before the call and given their id on the end: Claude Code delivers a background agent's completion notification to the top-level session, so an executor waiting on one never heard it end. The manager forwards such a notification verbatim to the executor and records `manager.resume … wake`.
- **2.3.4** — `lane_enter.sh` adds each shared directory it links (`ROTATION_LANE_SHARED_DIRS`, `--share`) as `/<dir>` to the repository's exclude file (git `info/exclude`, alt `.alt/git-import/info/exclude`): an ignore rule written `.dev/` matches directories only, so the link showed as untracked on git and alt alike and failed the clean-tree check. `lane_close.sh` writes its inbox row into the main tree's inbox, creating it when missing, instead of the worktree's when the main tree had none; on a lane's first round, where the trigger has no earlier `self` row to count from, the row's commit count is the lane's own commits instead of `?`.
- **2.3.3** — the `remote.end` WAKE waits while another `remote.start` of the round has no `remote.end` / `gate.end` (a gate or sweep split into sub-jobs is waited for as a whole; the recover page's `last remote.end` line counts the jobs still running); `doctor --all`, `recover --all` and `watchdog --all` start each lane from the caller's environment, so a lane no longer inherits what the previous lane's `project.sh` and `rotation.conf` exported (a `${ROTATION_STAMP_DIR:-…}` default kept the first lane's value).
- **2.3.2** — TRIG-4 matches an all-ASCII blacklist entry as a whole word only (`ROI` no longer hits "Android"; this also applies to `ROTATION_BLACKLIST_EXTRA`); the watchdog does not report a stopped executor while a shell it registered with `process.start` is still alive and its waiting is not seen to hold; only a shell started after an `executor.waiting` ends it with its `process.end`.
- **2.3.1** — the executor's own `agent.stop` no longer cancels the waiting it declared.
- **2.3.0** — joins the 2.2 line (alt repositories) with the batch-check work (the round keeps its own steps in `step.sh`; a check switched off by `ROTATION_CLOSE_CHECKS_OFF` is not asked for at TRIG-6; a check recorded on a same-tree commit counts for its reworded twin; `agent_log end` takes the name alone) and the watchdog work: a third WAKE when the executor stopped (`watchdog.sh --stopped`), `executor.waiting` accepts `waiting.manager=true`, `agent=` and `note=` must be objects (readers still accept the old string form), active duration sums the executor's on-duty intervals, and `agent_log` refuses a name given as the id.
- **2.2.1** — on alt, a repository whose `.alt/daemon.sock` path is longer than 100 bytes runs with `ALT_NO_DAEMON=1`: alt 0.1.0 cannot bind a socket path past `sun_path` and then waits 5 s on every command for a daemon that never started (deep worktree and session directories hit this). A workspace's `.alt` file is followed to its repository. `lane_close.sh` tags the commit `rev-parse HEAD` names instead of the word `HEAD` (alt 0.1.0 resolves `HEAD` in a workspace to the main tree's head), and on alt `lane_merge.sh` runs its one merge with `ALT_PROTECTED_OVERRIDE=1`, since the merging lane's tree may be on `develop`.
- **2.2.0** — the kernel runs in native alt repositories as well as git. `bin/vcs.sh` picks the backend per project root (the nearest `.git` or `.alt`, a directory or a workspace's file; git when both are at one level, and when neither is found) and `rotation.conf` `ROTATION_VCS=git|alt` overrides it; every version-control call in the kernel, the shell scripts and the python helpers alike, is now `"$ROTATION_VCS_BIN" -C <dir> <git arguments>`, alt taking git's arguments and printing git's output. On git the commands, their arguments and every message are what they were. Branched on the backend: the list of parallel trees (`worktree list --porcelain` / `workspace list --porcelain`), and INV-6, which on alt counts every workspace named `agent-*` (alt keeps workspaces outside the repository). `init.sh` accepts an alt tree. New conf key `ROTATION_VCS` with a default; the conf format stays 1. On alt 0.1.0 the kernel does not run yet: alt lacks `-C` and several git forms the kernel sends; `tests/vcs_self_test.sh` lists them and skips the real-alt part until alt provides them ([docs/adoption.md](docs/adoption.md#an-alt-repository), [docs/lanes.md](docs/lanes.md#lanes-on-alt)).
- **2.1.0** — protocol v3 for several lanes side by side: rules that lived only in prompts are now checked by the kernel ([docs/lanes.md](docs/lanes.md#protocol-v3)). Lanes: `lane_close.sh` step 0 refuses, before anything is merged, a round commit whose message carries an `Agent-Origin:` trailer or matches `ROTATION_TRACE_PATTERN`, a handoff missing a `ROTATION_HANDOFF_SECTIONS` title, and a non-zero `ROTATION_LANE_CLOSE_PRECHECK` (the project's own check, run with `ROTATION_MERGE_BASE` and `ROTATION_HEAD`, its last 20 lines printed); `claim.sh add|drop|list` (`hardev claim …`) keeps one append-only `claims.jsonl` for every lane, prints another lane's overlapping claim as `CONFLICT` with exit 3 (the claim is still recorded, for the manager to order), `lane_close.sh` drops the round's claims after the tag and `lanes.sh` ends with a `claims:` line; `event.sh` without `ROTATION_LANE` in a lane's tree refuses (exit 2) instead of writing the first lane's log. Windows: `window.sh open|extend|close|status` (`hardev window …`) records `window.*` events read from every lane's log; `executor.waiting waiting.window=<name>` is a legal wait (no WAKE, no `dead?` worker while the window is open); a window past its `until` with no extend or close is `WINDOW-OVERDUE` (watchdog exit 16); `lanes.sh` shows the open windows. Gates: TRIG-10 (`ROTATION_PREFLIGHT_PER_COMMIT=1`) wants a `preflight.end` with the sha of every first-parent commit of the session; TRIG-11 (`ROTATION_BATCH_MAX`) caps the commits between two `gate.end`; INV-6 (`ROTATION_WORKTREE_CHECK`, default on) fails the turn-end gate while `.claude/worktrees/agent-*` holds more worktrees than agents still open, listing the extra ones; a `remote.end` with rc 75 or 124 and status `ok` is recorded `timeout`. Recovery: an unmet `executor.waiting` holds the `remote.end` WAKE; a worker whose open call matches `ROTATION_WAIT_COMMANDS` (default `bench-lock (bench|heavy)`, `mini_slot.sh wait`, `mini_heavy.sh`, `firefly_slot.sh wait`) is `waiting`, with the matched command on the recover page, until 3 × `ROTATION_WORKER_STALE`; an executor that ended within 10 minutes of a blocked trigger is RESUME, not RESPAWN; a relative local wait log is read from the project root. The executor skill names its one way out (the trigger, or `lane_close.sh` in a lane) and the exits it may not take. New conf keys `ROTATION_TRACE_PATTERN`, `ROTATION_HANDOFF_SECTIONS`, `ROTATION_LANE_CLOSE_PRECHECK`, `ROTATION_PREFLIGHT_PER_COMMIT`, `ROTATION_BATCH_MAX`, `ROTATION_WAIT_COMMANDS`, `ROTATION_WORKTREE_CHECK`, all with defaults; no existing key changed meaning, so the conf format stays 1 and `ROTATION_CONF_KERNEL=1` is unchanged. Behaviour an existing project sees without touching its conf: INV-6 is on (a leftover agent worktree keeps the intent until it is removed; `ROTATION_WORKTREE_CHECK=0` turns it off) and `lane_close.sh` refuses trailers and trace lines in the round's commit messages. A project wired earlier gets the `window.sh` and `claim.sh` shims with `init.sh --force` (and `init.sh --lane <name> --force` per lane).
- **2.0.0** — from 2.0.0 the plugin version and the kernel version are one number (this release was 0.3.0 / kernel 1.3.0 while in development). CLI: `bin/hardev` dispatches `hardev <noun> <verb>` to the kernel scripts from one table, `bin/commands.tsv`, with `--lane`, `--project` and `--json` as global options and `self version|path|install|uninstall`; `init.sh --shims hardev|legacy|none` (default `legacy`) can write shims that call `hardev`; [docs/cli.md](docs/cli.md). `ROTATION_CONF_KERNEL` is now the conf format number and independent of the product version: the format stays 1 (no key changed meaning), so an existing `rotation.conf` keeps `ROTATION_CONF_KERNEL=1` unchanged; it rises only when a key's meaning changes incompatibly ([docs/configuration.md](docs/configuration.md)). Onboarding: `/rotation:init` walks a project through eight checked steps (vision, roadmap L1 / version scope L2, the queue table, L3a / L3b, L4 trigger predicates without percentages, stamps and rules, the handoff's trigger section, lane descriptions); `bin/onboard_check.sh` checks them, and `doctor.sh` adds `plan.queue`, `plan.l4`, `plan.handoff` before its verdict line (WARN while the plan or the handoff does not exist yet). Lanes: `init.sh --lane <name> --from <lane>` copies another lane's files with its name replaced; `lanes.sh` lists every lane; `doctor.sh`, `recover.sh` and `watchdog.sh` take `--all`; `lane_close.sh` closes a lane's round (merge the base, hook, trigger, tag `lane/<lane>/<rid>`, inbox row, `lane.ready`) and `lane_merge.sh` merges a tag or hands it back (`lane.merge.start` / `lane.merge.end` / `lane.returned`, joined by `tag`). New conf keys `ROTATION_PLAN_FILE`, `ROTATION_VISION_FILE`, `ROTATION_QUEUE_HEADER`, `ROTATION_QUEUE_STATES`, `ROTATION_QUEUE_FINAL_STATES`, `ROTATION_LANES_DOC`, `ROTATION_MERGE_FROM`, `ROTATION_INBOX_FILE`, `ROTATION_INBOX_INSERT_LINE`, all with defaults. Existing commands keep their output, except that `doctor.sh` now FAILs a plan file whose queue table or L4 section is out of shape (run `onboard_check.sh` first). A project wired earlier gets the new shims with `init.sh --force` (and `init.sh --lane <name> --force` per lane).
- **0.1.6** — kernel 1.1.7. The watchdog no longer takes an executor that polls its workers in one foreground call for stopped: while a worker, reviewer or research agent of the round is still registered as running and its transcript was written within `--wake` seconds, neither WAKE on a silent executor fires, and that transcript write counts as a sign of life for STALE. `--wake` now also sets the wait after a `remote.end`; the `ROTATION_WAKE_AFTER` conf key is gone (`doctor.sh` warns while a conf still sets it). Self-tests +20.
- **0.1.5** — kernel 1.1.6. A worktree-isolated worker is never continued by `SendMessage`: in Claude Code 2.1.28x–2.1.29x that moves the sender's working directory into the worker's worktree and the worktree guard refuses the sender's main-tree git until the worker's next completion (five rounds hit it). The recover page's `dead?` line, the executor skill, the executor template and the recovery notes now say: re-spawn a fresh isolated worker from the old worker's branch `worktree-agent-<id>`; `SendMessage` remains for agents without isolation. Self-tests +2.
- **0.1.4** — kernel 1.1.5. Runner jobs are ended only by the pid they registered: `remote_run.sh <host> <command> <fields…>` has the runner's shell print its pid first and records `remote.start` with `remote.pid`, `remote.pidStart` and `remote.launcher`; the recover page marks an open job whose launcher is gone `orphan?` and prints the command that ends that pid and its descendants (start time checked first), or, with no pid registered, a note to confirm by hand; the trigger's reaper ends the round's open runner jobs the same way and no longer runs `ROTATION_REAP_REMOTE_CMD` (a pattern kill). No kernel output contains `pkill -f` or `pgrep -f`. Self-tests +30.
- **0.1.3** — kernel 1.1.4. A `dead?` worker no longer wakes the watchdog again once a `manager.resume` of the round is recorded after it went `dead?` (the manager relayed it to the executor); the recover page still shows it `dead?`, marked with when it was relayed, and it wakes the watchdog again only after its transcript is written after that resume and stops for `ROTATION_WORKER_STALE` seconds once more. Self-tests +11.
- **0.1.2** — kernel 1.1.3. TRIG-9 (`ROTATION_TRIG9_VERDICT_RED`, default off): `trigger.sh self` fails while the round's filled close verdict has red, naming each red line, and fails when the round has no verdict or one never filled. Recovery: a worker still registered as running whose transcript (`<config>/projects/<project>/<session>/subagents/agent-<id>.jsonl`, looked up by the registering session across every config directory) has not been written for `ROTATION_WORKER_STALE` seconds (default 1200) is `dead?` on the recover page, with how to continue it or end and re-dispatch it, and a WAKE for the watchdog. Close planner: a new `regress` op, `<key>:each-up:<rel>[:<k>[:<ceiling>]]`, judges a map of repeated readings per entry (only entries both stamps carry; the move must clear the repeats' own noise); an unknown op is refused when the table is read instead of judging nothing; a stamp row withdrawn by a later `stamp.void` row is never a baseline. Self-tests +31.
- **0.1.1** — kernel 1.1.2. The trigger's reaper ends only the pids the round registered (`event.sh process.start process.pid=int:$$ …` / `process.end`), with a STALE guard for a pid no longer under the session; it no longer walks the Claude Code process tree, so the manager's watchdog and other agents' shells are never touched; in manager mode the remote reap is skipped, registered pids are reaped all the same. `close_verdict_fill.sh` judges a reading against the last stamp at or before the round's start (the verdict's `prevSha`) — never a mid-round stamp — and the results header names the baseline sha. Self-tests +14.
- **0.1.0** — initial release: kernel 1.1.1 (trigger gate TRIG-1..8, turn-end gate INV-1..5, close planner and verdict, adapter command contract, recovery page, watchdog, manager events, doctor, stats), three hooks, `/rotation:init`, templates, the protocol documentation under `docs/`, the `rotation` and `rotation-manager` skills, seven self-tests.
