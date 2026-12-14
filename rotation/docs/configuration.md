# Configuration: rotation.conf, project.sh, the adapter command contract

Two files the project owns, written once by `init.sh` from the templates and never overwritten. `rotation.conf` holds **values** (thresholds, modes, names); `project.sh` holds **actions** (directories, commands) and is sourced. The kernel's defaults and the full comment for each key are in `templates/rotation.conf.example` and `templates/project.sh.example`.

## rotation.conf

`key=value`, one per line, `#` comments, only `ROTATION_*` keys. These keys are read **from this file only**: the kernel clears them from the environment first. `trigger.sh` writes every effective value and the file's sha256 into each `rotations.jsonl` row; `doctor.sh` validates the file.

| Key | Required | Default | Meaning |
|---|---|---|---|
| `ROTATION_CONF_KERNEL` | yes | — | the conf format this file is written in: `1`. A conf in another format is exit 2 everywhere (see below) |
| `ROTATION_TRIG1_MIN_COMMITS` | yes | — | TRIG-1a: commit floor N. No kernel default on purpose: it is the project's measurement |
| `ROTATION_TRIG1_MIN_CLOSED` | yes | — | TRIG-1b: shas on `closed:` from this round (template: 3) |
| `ROTATION_TRIG2_MIN_WALL_SEC` / `_MAX_WALL_SEC` | yes | — | TRIG-2 floor and cap in seconds; past the cap TRIG-1a is waived |
| `ROTATION_TRIG2_MEASURE` | no | `trigger` | `trigger` (since the previous self row, idle gap included) or `active` (since this round's `rotation.start`; unknown = FAIL) |
| `ROTATION_TRIG1A_MODE`, `ROTATION_TRIG2_MODE` | no | `enforce` | `observe` computes, prints and records without blocking |
| `ROTATION_BOOTSTRAP_ROUNDS` | no | 20 | self rows `stats.sh --suggest` wants before proposing N and the cap |
| `ROTATION_TRIG5_SAME_AXIS_MAX` | yes | — | consecutive same-axis rounds before `axes-review:` is required (template: 8) |
| `ROTATION_TRIG5_BENCH_MAX_AGE_DAYS` | yes | — | how old the axis reading may be (template: 14) |
| `ROTATION_TRIG8_GATE_COVERAGE` | no | `off` | `on` judges gate coverage; `off` prints no line. Switch on in a gap between rounds and note it in that round's handoff |
| `ROTATION_PREFLIGHT_PER_COMMIT` | no | 0 | `1`: TRIG-10 FAILs while a first-parent non-merge commit of the session has no `preflight.end` whose `sha` equals it (prefix match); `0` prints no line |
| `ROTATION_BATCH_MAX` | no | 0 | N > 0: TRIG-11 FAILs when more than N first-parent non-merge commits stand between two commits named by `gate.end` events (or between the session's start or its last gate and HEAD); `0` prints no line |
| `ROTATION_TRIG9_VERDICT_RED` | no | `off` | `on`: the trigger FAILs while the round's filled close verdict has red, or has no filled verdict; `off` prints no line. Switch on in a gap |
| `ROTATION_COLD_START_WINDOW` | no | 25 | commits TRIG-3 looks back on a cold start |
| `ROTATION_AXES` | yes | — | the axis names, comma-separated |
| `ROTATION_TRIGGER_SECTION` | no | `rotate-trigger` | extended regex matched against the text after `## ` |
| `ROTATION_BLACKLIST_EXTRA` | no | — | TRIG-4 additions, `;`-separated extended regexes (an all-ASCII one matches whole words only) |
| `ROTATION_STAMPS` | yes | — | the stamps TRIG-6 requires fresh, space-separated; empty = FAIL |
| `ROTATION_SWEEP_STAMP` | yes | — | the stamp TRIG-7 re-derives the sweep line from |
| `ROTATION_AXIS_STAMP` | no | — | the stamp the axis reading is rendered from (TRIG-5) |
| `ROTATION_CLOSE_RULES` | yes | — | the rules table path (relative to the project root allowed); empty table = exit 2 |
| `ROTATION_CLOSE_CHECKS_OFF` | no | — | rows dropped before planning, comma-separated; an unknown name = exit 2 |
| `ROTATION_WORKER_STALE` | no | 1200 | seconds a worker still registered as running may go without its transcript being written before it is `dead?` (recover page) and a WAKE (watchdog) |
| `ROTATION_WORKTREE_CHECK` | no | 1 | `0` skips INV-6 (agent worktrees at `.claude/worktrees/agent-*` no more than the agents still open; on alt, workspaces named `agent-*` wherever they are) |
| `ROTATION_VCS` | no | detected | `git` or `alt`: the version control the project is kept in. Unset, the kernel takes the nearest `.git` or `.alt` (a directory, or the file a worktree or workspace has) from the project root up, git when both are at one level and when neither is found. Set it where the tree cannot show it; any other value is a conf error. The kernel runs `git`, or `alt` (`ROTATION_ALT_BIN` in the environment names another command), with git's arguments for both; [adoption.md](adoption.md#an-alt-repository) |
| `ROTATION_OPEN_WORKER_STALE` | no | 7200 | seconds a worker, reviewer or research agent of the round may stay open (an `agent.start`, no `agent.end`) before the watchdog's STALE fires; until then the executor is taken as waiting on it in a foreground `Agent` call. The STALE line then names it: `STALE <role> <name> open for …` |
| `ROTATION_WAIT_COMMANDS` | no | `bench-lock (bench\|heavy)\|mini_slot\.sh wait\|mini_heavy\.sh\|firefly_slot\.sh wait` | Python regexp: a worker past `ROTATION_WORKER_STALE` whose transcript ends on an unanswered call whose command matches is `waiting` (the recover page shows the matched part), no WAKE, until 3 × `ROTATION_WORKER_STALE`, then `dead?`; set and empty = no command counts |
| `ROTATION_MESSAGES` | no | — | a `key=value` file overriding the verdict's human-read strings |
| `ROTATION_LANE_SHARED_DIRS` | no | — | lanes only: top-level directories of the main tree that `lane_enter.sh` links into the lane's worktree, space-separated (e.g. `.dev`), each added as `/<dir>` to the repository's exclude file; [lanes.md](lanes.md) |
| `ROTATION_LANE_NAME` | no | — | the name of the lane that has no directory (the project's first lane, `.claude/rotation/`): its events then carry `lane` like every other lane's. Unset, its rows are exactly what they were before lanes existed; [lanes.md](lanes.md) |
| `ROTATION_PLAN_FILE` | no | `.claude/plan-state.md` | the plan `onboard_check.sh` (steps 2–5) and `doctor.sh` (`plan.queue`, `plan.l4`) read: L1 roadmap, L2 version scope, the queue table, L3a / L3b, L4 trigger predicates |
| `ROTATION_VISION_FILE` | no | `.claude/vision.md` | the one-page direction file (step 1): a positioning section and a non-goals section |
| `ROTATION_QUEUE_HEADER` | no | `通道\|id\|状态\|一句话\|出处\|登记\|验收\|blocked_by\|done` | the queue table's header, `\|`-separated: the same nine columns in the same order (lane, id, state, summary, source, registered, acceptance, blocked_by, done) under the project's own names. The English `lane\|id\|status\|summary\|source\|registered\|acceptance\|blocked_by\|done` is always accepted too |
| `ROTATION_QUEUE_STATES` | no | `在做,排队,已完成,等决定,撤回` and `active,queued,done,decision,withdrawn` | the states a queue row may be in, comma-separated; setting it replaces both default lists |
| `ROTATION_QUEUE_FINAL_STATES` | no | `已完成,撤回,done,withdrawn` | the final states: a row in one of them may leave acceptance empty (it is history), comma-separated |
| `ROTATION_LANES_DOC` | no | the plan file | where each lane's description lives (step 8): a section headed by the lane's name naming its work line, independence, verification machine and merge protocol |
| `ROTATION_MERGE_FROM` | no | `develop` | lanes: the branch `lane_close.sh` merges into the lane before its trigger |
| `ROTATION_INBOX_FILE` | no | `.claude/autorun-inbox.md` | the inbox `lane_close.sh` and `lane_merge.sh --returned` write their rows into (created when missing); always the main tree's, also when written from a lane's worktree |
| `ROTATION_INBOX_INSERT_LINE` | no | 65 | the line those rows land on (past the end of the file: appended) |
| `ROTATION_TRACE_PATTERN` | no | `Co-Authored-By\|Generated with\|generated with\|🤖\|[Cc]laude` | lanes: an extended regexp `lane_close.sh` (step 0) refuses in any line of a commit message of the round's range, alongside `ROTATION_AGENT_ORIGIN_PATTERN` (default `^Agent-Origin:`) |
| `ROTATION_HANDOFF_SECTIONS` | no | — (not checked) | lanes: titles the handoff must carry before `lane_close.sh` merges, `\|`-separated; a title is present when a line is `#`..`######`, a space and text containing it, or starts with `**` and it (literal text) |
| `ROTATION_LANE_CLOSE_PRECHECK` | no | — (none) | lanes: a command `lane_close.sh` runs with `sh -c` in the lane's worktree after the trace and handoff check and before merging, with `ROTATION_MERGE_BASE` (the merge-base sha) and `ROTATION_HEAD` (HEAD's sha) in its environment; non-zero exit = exit 1, nothing merged or tagged, its last 20 output lines printed |
| `ROTATION_AGENT_TYPE_<TYPE>` | no | `rotation:<type>` | the agent type dispatched for one of the kernel's types ([roles.md](roles.md#agent-types)) instead of the plugin's: the project's own definition, e.g. `ROTATION_AGENT_TYPE_WORKER_MECH=mech` for `.claude/agents/mech.md` (TYPE is the type upper-cased, `-` as `_`; a project definition with the plugin's name does not replace it, the plugin's stays `rotation:<type>`). `agent_type.sh <type>` prints the type in force; `doctor.sh` checks each key names a type of `roles.tsv` and a definition the project has |
| `ROTATION_DISPATCH_MODE` | no | `observe` | `observe`: the dispatch hook records every `Agent` call of the round — the manager session's and its agents' (`agent.dispatch`) — and the SubagentStop hook checks the model and effort the agent ran on; `enforce`: also refuse `general-purpose` and a model or effort other than the type's tier; `off`: neither. The watchdog's `DEVIATION` is read only in `enforce`; in `observe` a deviation is an event and nothing more ([roles.md](roles.md#dispatch-records)) |
| `ROTATION_MAX_COMMITTERS` | no | `3` | the committing workers (`worker`, `worker-mech`) of the round that may run at once: in enforce mode the dispatch hook refuses one more, naming those running; `0` = no cap ([roles.md](roles.md#dispatch-records)) |
| `ROTATION_GATE_EXPORT` | no | `0` | `adapter_run.sh gate` exports the gated commit clean and hands the gate command `ROTATION_GATE_TREE` and `ROTATION_GATE_SHA` ([the gate's tree](#the-adapter-command-contract)); `0` (default) = off, the command syncs what it syncs; turn it on once the gate command syncs `ROTATION_GATE_TREE` |
| `ROTATION_GATE_ALSO` | no | — | git-ignored directories of the project the gate needs on the runner (relative, space-separated, e.g. `.dev/tools/fixtures`): copied from the main tree into the exported tree, for the gate command's `remote-sync --also` |
| `ROTATION_PLAN_MODE` | no | — | `bundles`: the project runs as plan → bundle → round plan ([bundles.md](bundles.md)); the escalation ladder's `escalate` and `debug` budgets are 0 unless `ROTATION_LADDER_BUDGETS` says otherwise, and a `debug` suggestion is report-only ([steps.md](steps.md)) |
| `ROTATION_STEP_CLASS` | no | `warn` | `step.sh add` without `--class`: `warn` records `class: null` with a warning; `require` refuses it |
| `ROTATION_ARBITER_MODE` | no | `observe` | `observe`: the arbiter suggests and records (`arbiter.suggest`), an escalation names `wouldPermit`; `enforce`: an escalation also issues its permit; `off`: nothing |
| `ROTATION_LADDER_BUDGETS` | no | — | `<action>=<n>[,…]`: that rung's budget for every class, over `ladder.tsv` |
| `ROTATION_IDLE_LANE_MAX` | no | `14400` | seconds a lane may stay idle without STALE: its last executor ended, the manager's `manager.verify` after it passed, and no `manager.spawn`, executor, remote job or registered shell of that executor is open since. Past it the watchdog reports STALE, saying how long the lane has been idle |

`ROTATION_CONF_KERNEL` names the conf format, not a kernel version. From 2.0.0 it is independent of the product version (`hardev self version` prints both: `hardev 2.0.0 (conf format 1)`); the kernel declares the format it reads as `ROTATION_CONF_FORMAT` in `bin/lib.sh`. The format is still `1`: no key has changed meaning, and a key added with a default does not change the format. It rises only when an existing key's meaning changes incompatibly, and then the release notes say what to rewrite. A value written before 2.0.0 with a dot (`1.1`) is still read; only the part before the dot is compared.

## project.sh

Sourced by the kernel with `PROJECT_DIR` set to the git top level; every value is `export`ed. `doctor.sh` fails without the seven required ones.

| Variable | Required | What |
|---|---|---|
| `ROTATION_STAMP_DIR` | yes | where `<name>-latest.json` stamps live |
| `ROTATION_STAMP_HISTORY` | no | `stamps.jsonl` (default `<stamp dir>/stamps.jsonl`) |
| `ROTATION_VERDICT_DIR` | yes | verdicts `<rid>.verdict.{md,json}` and filed reports `<rid>.md` |
| `ROTATION_SWEEP_LINE_CMD` | yes | read-only: renders the sweep stamp as one `sweep: head=<sha> …` line; exit 2 without a stamp |
| `ROTATION_AXIS_READING_CMD` | no | read-only: renders the axis stamp as one line carrying `ran=` |
| `ROTATION_AXIS_READING_FRESH_CMD` | no | exit 0 comparator current · 1 stale · 2 unknown |
| `ROTATION_GATE_CMD` | yes | the gate (contract below) |
| `ROTATION_GATE_COLLECT_CMD` | no | `<cmd> <sha> <remote log> <host or -> <local copy path>`: copies a gate job's log and prints its counts from the gate command's own parse function ([below](#the-gate-collect-command)); without it a gate whose session died is run again, and `doctor.sh` says so (WARN `gate.collect`) |
| `ROTATION_PREFLIGHT_CMD` | yes | the pre-flight |
| `ROTATION_CLOSE_SEGMENT_CMD` | yes | the close segment |
| `ROTATION_BENCH_CMD` | yes | the bench (or any axis-reading producer) |
| `ROTATION_AFTER_WRITE_CMD` | no | run after every row or event the kernel appends and at every turn end (a dashboard repack); must exit 0 |
| `ROTATION_REAP_REMOTE_CMD` | no | no longer run since kernel 1.1.5 (it was a pattern kill on a shared runner); the reaper prints `IGNORED` when it is set and ends runner jobs only by their registered `remote.pid` |
| `ROTATION_REMOTE_PROBE_CMD` | no | output shown verbatim on the recovery page (what runs on the runner) |
| `ROTATION_REMOTE_GREP_CMD` | no | `<cmd> <log> <marker> [host]`: exit 0 marker seen in the remote log · 1 not · other unknown. Not called for jobs recorded without a host |
| `ROTATION_REMOTE_COLLECT_CMD` | no | `<cmd> <kind> <sha> <log> <host> <rid>`: prints the commands that collect a finished job's results, one per line |
| `ROTATION_CASESET_CMD` | no | `<cmd> <tool> <sha>`: prints the cases the stamp of `<tool>` at `<sha>` ran, in the `caseFile` line format, exit 0; read by `downSameSet` for a stamp that names no case list (stamps written before the check recorded one). The verdict names it as the list's source |
| `ROTATION_CASESET_ACK_FILE` | no | re-baselined cases for `downSameSet`: a tab-separated file, `#` comments, rows `<tool>\t<baseline sha prefix, 7+>\t<case>\t<reason>`. A lost case with a row for this tool and this baseline is named in the check's row as `rebaselined` with its reason and is not a hit; a row judges against that one baseline only; a malformed file acknowledges nothing and the row says so |
| `ROTATION_BASE_BRANCH` | no | the branch worktrees are measured against (default: the main tree's current branch) |
| `ROTATION_PROJECT_NAME` | no | the `project` field of each row (default: the checkout's directory name) |
| `ROTATION_LANE_CLOSE_HOOK` | no | lanes: a command `lane_close.sh` runs (`sh -c`, in the lane's worktree) after merging `ROTATION_MERGE_FROM` and before the trigger — what the project regenerates after that merge. May be set in `rotation.conf` instead; non-zero exit stops the close |

A project with no remote runner leaves the three `ROTATION_REMOTE_*` variables unset: its jobs record no `remote.host`, and the recovery tools read the local log files.

Every `*_CMD` must name an executable file (a bare word is looked up on `PATH`); `doctor.sh` checks each.

## The adapter command contract

The kernel does not know how a gate, a pre-flight, a close segment or a bench is run. `project.sh` registers one command for each; the kernel calls them **only** through `adapter_run.sh`, and everything else in the kernel reads the events they write. A command that exits 0 has claimed success, and the claim must be on record: `adapter_run.sh` checks the terminal line and the events appended during the run, and exits **64** when either is missing. Any non-zero exit is passed through untouched (only success is verified).

| Command | Arguments | Exit | Terminal line on stdout (extended regex) | Events it must append |
|---|---|---|---|---|
| gate | `<sha> [project options]` | 0 ran and F = 0 · 1 F > 0 · 2 usage · ≥ 3 did not finish | `[0-9]+ pass / [0-9]+ fail / [0-9]+ skip` | `remote.start` (`remote.kind=gate`, `remote.sha`, `remote.log`, `remote.marker`; `remote.host` optional) before; `gate.end` (`gate{sha,pass,fail,skip,log}`, `host` optional) and `remote.end` (same `remote.log`, `remote.status=ok\|fail`) after. On exit ≥ 3 the end may be missing: the job may still be running, and recovery judges by the marker. When the end marker was not obtained the command writes **no** `gate.end` and exits 255 or its own code ≥ 3 ([a lost connection](#a-lost-connection)) |
| pre-flight | `[-q] [project options]` | 0 pass · 1 fail · 2 usage | `^PREFLIGHT PASS` (or `^PREFLIGHT FAIL: …` with exit 1) | `preflight.end` (`preflight{result=pass\|fail, quick, parent=HEAD when run, sha=the commit checked or null, files, reasons}`) |
| close segment | `<head> <segment\|plan> [verdict.json]` | the segment's own (0 done) · 2 usage · 3 could not start | none required; recommended `^DONE segment=<s> head=<head> ` registered as the marker | `remote.start` (`remote.kind=close.<segment>`, `remote.sha=<head>`, `remote.log`, `remote.marker`) and `remote.end` (`remote.status`, `remote.rc`) |
| bench | `<sha> [segment …]` | 0 all segments ran and the stamp is written · 1 a segment failed · 2 usage or comparator not current · 3 runner lost | none required | one `remote.start` / `remote.end` pair per segment (`remote.kind=bench.<segment>`); the axis stamp (`ROTATION_AXIS_STAMP`) written at the end |

The gate's tree: before the gate command starts, `adapter_run.sh gate <sha>` exports `<sha>` clean (`bin/gate_export.sh`: `git archive`; on alt a local clone switched to the sha, its `.alt` removed) into a temporary `<dir>/<the project directory's name>/`, made a git repository whose index holds every exported file, with the main tree's `info/exclude` (git) and each `ROTATION_GATE_ALSO` directory copied from the main tree. The command runs with `ROTATION_GATE_TREE` (that directory) and `ROTATION_GATE_SHA` (the full sha); `gate.export` (`export{sha,tree,files,also}`) is recorded before it starts, and the directory is removed when it ends. A gate command syncs `ROTATION_GATE_TREE` to its runner (`cd "$ROTATION_GATE_TREE" && remote-sync …`, the same `--also` paths as before), never the main tree: an edit or a cherry-pick in the main tree during a 50-minute gate cannot change what it tests, and the tree no longer has to be clean or at the sha when the gate starts. A sha that names no commit exits 2 and an export that fails exits 1, without running the command. All of this happens only with `ROTATION_GATE_EXPORT=1`.

### The gate collect command

A gate command holds an ssh to its runner, reads the counts from it and writes `gate.end`. When the local session dies mid-gate, the suite may still finish on the runner and leave a complete log, and no `gate.end` is ever written. `adapter_run.sh gate --collect <sha>` (`bin/gate_collect.sh`) writes it from that log, without running anything:

- the run is the latest `remote.start` with `remote.kind=gate` whose `remote.sha` matches `<sha>` (full or prefix, either way). A single-platform gate is that one job; its `remote.log`, `remote.marker` and `remote.host` are what the kernel works from. A multi-platform gate records that row as a host-less local summary plus one `remote.start` per platform with `remote.kind=gate-<platform>`: its jobs are the platform rows of the sha recorded after the summary row (or, when none follows it, those between the previous summary row of the sha and it), the latest row of each platform, each with its own log, marker and host. A rerun of the sha is a new run; only the most recent one is collected
- the kernel calls `ROTATION_GATE_COLLECT_CMD <registered sha> <remote.log> <remote.host or -> <local copy path>`, once per job; for a platform job `ROTATION_GATE_PLATFORM=<platform>` is in its environment (empty for a single-platform gate), so one command can choose a platform's parser. The call form, the line and the exit codes are those of 2.6.8: a single-platform command needs no change, and a multi-platform project's command is called once per platform log. The command copies the job's log to the local path and prints one line `GATE-COLLECT sha=<the sha the log records> pass=<n> fail=<n> skip=<n>`, exit 0; any other exit means it could not. **It must call the same parse function the gate command uses for its normal path**, not a second parser: two parsers drift, and a collected gate would then count differently from one that ran. The kernel never reads counts out of the log itself
- the kernel writes only when every job's registered end marker (`remote.marker`, as `grep -E`) is in its local copy, every line's sha matches the registered one (full or prefix), and no `gate.end` of that sha exists yet; a `remote.end` already on record for a job (its launcher wrote it, then died before the `gate.end`) does not stop it. It then appends `gate.end` (`gate{sha,pass,fail,skip,log,host,via:"collect"}` and `collect{copy,sha256,remoteStart}`: the local copy, its sha256 as the kernel computed it, the id of the `remote.start` collected) and a `remote.end` (`remote.status` ok or fail by the fail count, `remote.via=collect`) for each row of the run that has none yet, prints `N pass / F fail / S skip` and exits as a gate does. A multi-platform `gate.end` has the counts summed over the platforms, the summary row's log, no host, `gate.platforms[]` (each platform's counts, log and host) and `collect{remoteStart,platforms[]}` (each platform's copy, sha256 and `remote.start`); each platform's `remote.end` has its own status, the summary row's the total's. One call per platform log, summed by the kernel, keeps the 2.6.8 call form: the command needs no second mode
- exit: 0 collected, F = 0 · 1 collected, F > 0 · 2 usage · 3 the command not registered or not a file · 4 no `remote.start` of a gate for `<sha>` · 5 a job of the run has no `remote.marker` · 6 a `gate.end` of that sha exists (no override: a recorded result is not replaced) · 7 the command exited non-zero · 8 no well-formed `GATE-COLLECT` line · 9 a local copy missing or without the end marker · 10 a log records another sha. On every refusal one line on stderr names the condition (prefixed with the platform for a platform job), and nothing is appended
- the copy stays under the lane's state directory (`gate-collect/`) as the evidence the sha256 names

Every reader takes such a `gate.end` like any other: `via` and `collect` only say where it came from. The recovery page offers the command first on the `collect:` lines of an open gate job whose marker is seen, when the command is registered.

### A lost connection

A gate's result is the end marker read from each runner job's log. When it was not obtained — the ssh to a runner exited 255 (the network dropped for a minute), or the log has no end marker — the result of that job is **unknown, not a failure**: the job may still be running and may finish clean. The gate command then:

- writes no `gate.end`, and no failing `remote.end` for a multi-platform gate's summary row
- exits 255, or its own code ≥ 3 (a project already exiting 3 for "sync failed or the ssh died; the job may still be running" keeps it)
- when it merges several platforms into one `gate.end`, writes that `gate.end` only when every platform has a result

`adapter_run.sh gate` takes any exit ≥ 3 with no `gate.end` written during the run as a lost run: for each gate `remote.start` of the run (`gate`, or `gate-<platform>`) with no `remote.end`, it records `remote.lost` (`remote{kind,sha,log,marker,host,pid,platform,reason,rc}`, `reason` `ssh-255` for exit 255, else `no-marker`); the host-less summary row of a multi-platform gate gets none. `remote.lost` does not end the job: the recovery page lists it as `end unknown, collectable`, with `adapter_run.sh gate --collect <sha>` on its `collect:` line, and once the job has ended that command writes the `gate.end` from its log. If the command exited ≥ 3 and did write a `gate.end` with failures, the adapter prints `WARN gate.contract` on stderr: those failures may be the dropped connection's, and the sha cannot be collected any more (exit 6).

A paragraph a project can copy into its own docs:

> A gate's result is the end marker read from each runner job's log. If the marker was not obtained — ssh to a runner exited 255, or the log has no end marker — that job's result is unknown, not a failure: the job may still be running and finish clean. In that case the gate script writes no `gate.end` (and, for a multi-platform gate, no failing `remote.end` for the summary row) and exits 255 or its existing code of 3 or more. A gate that merges several platforms into one `gate.end` writes it only when every platform has a result. `adapter_run.sh gate` then records `remote.lost` for each gate job of the run that has no recorded end (`reason` is `ssh-255` for exit 255, `no-marker` otherwise). `remote.lost` does not end the job: `recover.sh` lists it as "end unknown, collectable". Once the job has ended on its runner, record the result with `adapter_run.sh gate --collect <sha>`. It reads the most recent run of the sha, checks the end marker in every job's log and writes the `gate.end`. For a multi-platform gate it calls the collect command once per platform log and sums the counts. Nothing changed in the collect command since 2.6.8: same arguments (`<sha> <remote log> <host or -> <local copy>`), same `GATE-COLLECT sha= pass= fail= skip=` line, same exit codes (0 F = 0, 1 F > 0, 2–10 refused, nothing recorded). For a platform job the only addition is `ROTATION_GATE_PLATFORM=<platform>` in the command's environment. A sha that already has a `gate.end` is refused (exit 6), so a gate script that writes a failing `gate.end` on a dropped connection blocks the collect. The adapter warns about that with `WARN gate.contract`.

Common to all four:

- called with the single argument `--doctor-probe`, each must **exit 2 without doing anything**. `doctor.sh` calls them that way; it never runs the real thing. A usage check on the first argument (a sha must be hex, a segment name must be known, `-q` must be the only option) satisfies this naturally
- `remote.host` absent or `null` means the job ran on this machine and `remote.log` is a local file
- a job on a runner is started with `.claude/rotation/remote_run.sh <host> <command> <remote.start fields…>` (the shim): it holds the ssh, has the runner's shell print its own pid first, and records `remote.start` with the fields given plus `remote.host`, `remote.pid` (that shell; everything the job starts is under it), `remote.pidStart` (its `ps -o lstart`) and `remote.launcher` (the local pid holding the ssh). Those pids are the only way the kernel ever ends a runner job: the recovery page prints the command for an `orphan?` job, the trigger's reaper runs it. A runner is shared with other sessions, so nothing — kernel, adapter or person — selects a process there by a command-line pattern (`pkill -f`, a `pgrep -f` fed to a kill)
- events are written with `.claude/rotation/event.sh` (the shim); nested fields as `gate=raw:{"sha":"…","pass":12,"fail":0,"skip":1,"log":"…","host":null}` or as dotted keys `remote.kind=gate remote.sha=…`
- the close segment reads the verdict's `.json`: `checks[]` with `name`, `decision` (`run` / `carry` / `current`), `mode`, `stampFile`, `tool`; it runs the `run` ones, writes each stamp (`<stampFile>` under `ROTATION_STAMP_DIR`, five fixed keys plus the readings, full `headSha`) and appends the same line to `stamps.jsonl`

### What the kernel reads back

| event | read by |
|---|---|
| `gate.end` | the verdict's §1 and TRIG-8 (coverage); the plan (a fail turns a check sync); the manager's report check 3 |
| `preflight.end` | the recovery page's activity; reserved for a per-commit coverage gate |
| `remote.start` / `remote.end` | `recover.sh` (open jobs, `terminal=`, `orphan?` and the command ending the job by `remote.pid`), `watchdog.sh` (WAKE after a `remote.end`), the trigger's reaper (open jobs of the round with a `remote.pid`, session mode) |
| the stamps | TRIG-6, TRIG-7, the plan, the fill, `stats.sh --effect` |

## Overrides for tests

`ROTATION_PROJECT_DIR`, `ROTATION_CONF`, `ROTATION_PROJECT_SH`, `ROTATION_STATE_DIR`, `ROTATION_ROTATIONS_LOG`, `ROTATION_EVENTS_LOG`, `ROTATION_HANDOFF_FILE` point the kernel at a fixture; `ROTATION_ALT_BIN` replaces the `alt` command (the self-test points it at an `alt` that is git underneath). `ROTATION_LANE` is not one of them: it selects a lane the project wired (`init.sh --lane`), and the lane's shims export it; see [lanes.md](lanes.md). They are for self-tests and for reading a real project's state **without writing to it** (set `ROTATION_EVENTS_LOG` to a throwaway copy before running anything against a live project from a side session). Unset in every real invocation.

Next: [adoption.md](adoption.md).
