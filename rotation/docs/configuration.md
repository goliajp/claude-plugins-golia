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
| `ROTATION_EVENT_KINDS` | no | — | event kinds of the project's own besides those of `kinds.tsv`, blank-separated, without quotes, each exact or `<prefix>.*` (`capacity.*`); they never count as the executor's activity. Unset, `event.sh` records any other kind with a warning. Set, also to nothing, it refuses one (exit 2): list what the project's scripts write before setting it, in every lane's `rotation.conf`. `doctor.sh` fails an entry that is neither form |
| `ROTATION_WAIT_COMMANDS` | no | `bench-lock (bench\|heavy)\|mini_slot\.sh wait\|mini_heavy\.sh\|firefly_slot\.sh wait` | Python regexp: a worker past `ROTATION_WORKER_STALE` whose transcript ends on an unanswered call whose command matches is `waiting` (the recover page shows the matched part), no WAKE, until 3 × `ROTATION_WORKER_STALE`, then `dead?`; set and empty = no command counts |
| `ROTATION_MESSAGES` | no | — | a `key=value` file overriding the verdict's human-read strings |
| `ROTATION_LANE_SHARED_DIRS` | no | — | lanes only: top-level directories of the main tree that `lane_enter.sh` links into the lane's worktree, space-separated (e.g. `.dev`), each added as `/<dir>` to the repository's exclude file; [lanes.md](lanes.md) |
| `ROTATION_LANE_NAME` | no | — | the name of the lane that has no directory (the project's first lane, `.claude/rotation/`): its events then carry `lane` like every other lane's. Unset, its rows are exactly what they were before lanes existed; [lanes.md](lanes.md) |
| `ROTATION_PLAN_FILE` | no | `.claude/plan-state.md` | the plan `onboard_check.sh` (steps 2–5) and `doctor.sh` (`plan.queue`, `plan.l4`) read: L1 roadmap, L2 version scope, the queue table, L3a / L3b, L4 trigger predicates. When rotation.conf sets it and the project has no bundles, `ROTATION_PLAN_REVIEW` opens a round only on a review of this file; the default path set by nobody does not count |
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
| `ROTATION_DISPATCH_MODE` | no | `observe` | `observe`: the dispatch hook records every `Agent` call of the round — the manager session's and its agents' (`agent.dispatch`) — and the SubagentStop hook checks the model and effort the agent ran on; `enforce`: also refuse `general-purpose` and a model or effort other than the type's tier; `off`: skip ordinary dispatches. A `worker-sonnet` dispatch still requires enforce and is refused (and recorded when the call belongs to the round) in off mode. The watchdog's `DEVIATION` is read only in `enforce`; in `observe` a deviation is an event and nothing more ([roles.md](roles.md#dispatch-records)) |
| `ROTATION_BEST_VIA` | no | — (no longer read) | read up to 2.9.1. From 2.10.0 the machine decides how `designer`, `reviewer-plan` and `debug` run: this machine's `~/.config/rotation/worker-backend` names the worker implementation, `helper` (the three types are started with `hardev agent launch` on a marspot account that has quota and collected with `hardev agent wait`; the dispatch hook refuses an `Agent` call of these types in observe and enforce mode) or `subagent` (they are dispatched as subagents; `launch` exits 2). A missing or failing script counts as `helper`. `doctor.sh` warns while `rotation.conf` still has the key: delete the line ([roles.md](roles.md#best-tier-roles-as-helpers)) |
| `ROTATION_DISPATCH_STEP` | no | `warn` | whether a dispatch must name its step. `warn`: as before, a dispatch whose description does not start with `<step>#<try>` is recorded with `step` null and only a review is told. `require`: every dispatch of a kernel type but a review's names its step, and work outside any step names the reserved step `round` (`round#<n>`): the dispatch hook refuses a subagent dispatch without one in enforce mode (hold `dispatch-step`) and adds a `NOTE` otherwise; `hardev agent launch` without `--step` and `--try` exits 2 (`--step round --try <n>` for work outside any step); a Codex registration (`agent_log.sh start`) without `ROTATION_AGENT_STEP` is recorded with a warning. A dispatch of a type the kernel does not know (`Explore`, `Plan`) is left alone. Under `require` a subagent's `#0` names no try, and `launch` and `ROTATION_AGENT_STEP` never take 0; under `warn` a subagent's `s3#0` is recorded as step `s3`, attempt 0. A review never takes `round`: a subagent review under it counts as one without a step, and `launch` or a Codex reviewer's registration under it is refused. A review without a step is still allowed; its verdict is advisory and does not count towards `ROTATION_DESIGN_REVIEW_LIMIT`. Only `rotation.conf` sets it, a value in the environment does nothing ([steps.md](steps.md#naming-the-step-of-a-dispatch)) |
| `ROTATION_DESIGN_REVIEW_LIMIT` | no | — (off) | a non-negative integer: when this many design reviews of one step in a row do not pass, the kernel records a `step.redesign` with `cause: "design"`, `hold: "observe"` and prints a line on stderr. It is a record only: the step's state, the holds and the review verdicts do not change, and the manager has nothing to do for it. A pass or a manager ruling (`step.ruling`) starts the count again; a step under a manager hold or closed is not counted. `0` or unset counts nothing. Only `rotation.conf` sets it, a value in the environment does nothing ([steps.md](steps.md#design-reviews-that-keep-failing)) |
| `ROTATION_PLAN_REVIEW` | no | `off` | whether the registration of an executor looks for a review of the plan made before the round (`hardev agent launch reviewer-plan --plan FILE`): `observe` warns without a valid one, `enforce` refuses the registration (exit 3), `off` looks for nothing. Needs this machine's worker implementation to be `helper` (`doctor.sh` FAILs otherwise). A round bound to a bundle opens only on a review of its own `r<n>.plan.md` (or the frozen copy) in the version it was bound to, and `enforce` refuses to bind a bundle to a round that has opened; a project without bundles that sets `ROTATION_PLAN_FILE` opens only on a review of that file. Turned on while a round is open, it lets that round's next executor register with a warning and checks from the next round on. Only `rotation.conf` sets it, a value in the environment does nothing ([roles.md](roles.md#the-review-of-a-plan-before-its-round)) |
| `ROTATION_QUOTA_CMD` | no | — (switch family at once) | where the worker implementation is `helper`: the command (a command line, split like a shell's, run in the project root) `hardev agent launch` asks when marspot has no account for the model, for a dispatch with `--work` or `--step`. It gets one JSON line on stdin, `task`, `family`, `model`, `work`, `dispatch` (strings), `retried`, `waited` (booleans) and `tried` (family names), counted from the log since the work's last helper start, and prints one JSON line `{"decision", "waitS", "why"}`, the decision being `wait`, `retry`, `switch_family`, `defer` or `give_up`, and `waitS` from 0 to 691200 (8 days: a weekly quota resets within 7). A command that exits non-zero, does not answer in time or answers out of shape is recorded as `cmd_failed` and the other family is tried at once. Its answer is read once it has exited: a child it leaves running does not hold the launch up, and at the time limit its process group is killed. Only rotation.conf sets it. The program is named by its absolute path, with its subcommand after it and no quotes around the whole: `ROTATION_QUOTA_CMD=<absolute path>/bin/dispatch quota-decide` ([roles.md](roles.md#best-tier-roles-as-helpers)) |
| `ROTATION_QUOTA_TIMEOUT_S` | no | `60` | seconds `ROTATION_QUOTA_CMD` may take; its whole process group is killed then |
| `ROTATION_MAX_COMMITTERS` | no | `3` | the committing workers (`worker`, `worker-mech`, `worker-sonnet`) of the round that may run at once: in enforce mode the dispatch hook refuses one more, naming those running; `0` = no cap ([roles.md](roles.md#dispatch-records)) |
| `ROTATION_GATE_EXPORT` | no | `0` | `adapter_run.sh gate` exports the gated commit clean and hands the gate command `ROTATION_GATE_TREE` and `ROTATION_GATE_SHA` ([the gate's tree](#the-adapter-command-contract)); `0` (default) = off, the command syncs what it syncs; turn it on once the gate command syncs `ROTATION_GATE_TREE` |
| `ROTATION_GATE_WRAP` | no | `0` | Set to `1` to let `remote_run.sh` capture each gate job's stdout and stderr in a wrapper-owned log for [collect](#the-gate-collect-command). The output reaches the launcher when the job ends |
| `ROTATION_GATE_ALSO` | no | — | git-ignored directories of the project the gate needs on the runner (relative, space-separated, e.g. `.dev/tools/fixtures`): copied from the main tree into the exported tree, for the gate command's `remote-sync --also` |
| `ROTATION_PLAN_MODE` | no | — | `bundles`: the project runs as plan → bundle → round plan ([bundles.md](bundles.md)); the escalation ladder's `escalate` and `debug` budgets are 0 unless `ROTATION_LADDER_BUDGETS` says otherwise, and a `debug` suggestion is report-only ([steps.md](steps.md)) |
| `ROTATION_BUNDLE_MODE` | no | — | With `ROTATION_PLAN_MODE=bundles`, `observe` reports v2 admission and TRIG-13 findings; `enforce` makes them blocking. An unset value keeps the legacy workflow. |
| `ROTATION_STEP_CLASS` | no | `warn` | `step.sh add` without `--class`: `warn` records `class: null` with a warning; `require` refuses it |
| `ROTATION_ARBITER_MODE` | no | `observe` | `observe`: the arbiter suggests and records (`arbiter.suggest`), an escalation names `wouldPermit`; `enforce`: an escalation also issues its permit; `off`: nothing |
| `ROTATION_LADDER_BUDGETS` | no | — | `<action>=<n>[,…]`: that rung's budget for every class, over `ladder.tsv` |
| `ROTATION_IDLE_LANE_MAX` | no | `14400` | seconds a lane may stay idle without STALE, and after which `watchdog.sh --all` repeats the STALE of a lane without an executor: its last executor ended, the manager's `manager.verify` after it passed, and no `manager.spawn`, executor, remote job or registered shell of that executor is open since. Past it the watchdog reports STALE, saying how long the lane has been idle |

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
| `ROTATION_GATE_COLLECT_PARSE_CMD` | no | `<cmd> <sha> <slice file>` prints one counts line from the verified job output ([contract](#the-gate-collect-command)) |
| `ROTATION_GATE_COLLECT_FETCH_CMD` | no | `<cmd> <host> <remote log> <dest>` copies the full wrapper-owned log. The kernel uses SSH when this is unset |
| `ROTATION_GATE_COLLECT_TIMEOUT` | no | Deadline in seconds for each fetch and parse call, default 600 |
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
| close segment | `<head> <segment\|plan> [verdict.json]` | the segment's own (0 done) · 2 usage · 3 could not start | none required; recommended `^DONE segment=<s> head=<head> ` registered as the marker | `remote.start` (`remote.kind=close.<segment>`, `remote.sha=<head>`, `remote.log`, `remote.marker`) and `remote.end` (`remote.status`, `remote.rc`; status `no-result` when no check failed and at least one had no runner, `fail` as soon as one failed, whatever the exit code). When the log is appended to by a second run on the same head, record `remote.start` before the run writes to it: recovery then looks for the marker in that run's part only |
| bench | `<sha> [segment …]` | 0 all segments ran and the stamp is written · 1 a segment failed · 2 usage or comparator not current · 3 runner lost | none required | one `remote.start` / `remote.end` pair per segment (`remote.kind=bench.<segment>`; `remote.status=no-result` when the runner was lost before the segment had a result); the axis stamp (`ROTATION_AXIS_STAMP`) written at the end |

The gate's tree: before the gate command starts, `adapter_run.sh gate <sha>` exports `<sha>` clean (`bin/gate_export.sh`: `git archive`; on alt the sha checked out from a temporary `alt export`, in the main directory and in an attached workspace alike) into a temporary `<dir>/<the project directory's name>/`, made a git repository whose index holds every exported file, with the main tree's `info/exclude` (git) and each `ROTATION_GATE_ALSO` directory copied from the main tree. The command runs with `ROTATION_GATE_TREE` (that directory) and `ROTATION_GATE_SHA` (the full sha); `gate.export` (`export{sha,tree,files,also}`) is recorded before it starts, and the directory is removed when it ends. A gate command syncs `ROTATION_GATE_TREE` to its runner (`cd "$ROTATION_GATE_TREE" && remote-sync …`, the same `--also` paths as before), never the main tree: an edit or a cherry-pick in the main tree during a 50-minute gate cannot change what it tests, and the tree no longer has to be clean or at the sha when the gate starts. A sha that names no commit exits 2 and an export that fails exits 1, without running the command. All of this happens only with `ROTATION_GATE_EXPORT=1`.

### The gate collect command

Run `adapter_run.sh gate --collect <sha>` on the machine that launched the gate. Collect can record a result after the local launcher exits and its job finishes on the runner. It selects the last `gate.start` for the resolved commit and verifies that run's events, launcher receipts and wrapper log. The launcher of that run and any earlier launcher of the same commit must have released their liveness locks on this machine. Pass four to forty lowercase hex digits that identify one commit.

A collectable gate has one runner job with `remote.kind=gate`. Set `ROTATION_GATE_WRAP=1` in `rotation.conf` and start the job through `remote_run.sh` inside the gate command. Pass the full commit from `ROTATION_GATE_SHA` in `remote.sha` and an absolute or `~/` path in `remote.log`. The wrapper creates `<remote.log>.rotation-<token>-gate` exclusively and records it as `remote.runLog`. It captures the job's stdout and stderr between `ROTATION-RUN` and `ROTATION-END` lines and returns the job's exit status. The project can continue using its own log path. The wrapper sends captured output to the launcher after the job finishes. The local launcher records each wrapped launch attempt before SSH starts and the gate command’s exit status before appending `gate.exit`. Collection requires exactly one wrapped launch attempt. The exit receipt still blocks collection of a completed gate when the event append failed. If `event.sh` cannot append a gate or runner event from inside the launcher tree, it records the write error in the same receipt file and collection refuses the run. If the receipt helper fails, the adapter discards the liveness file so a later collect cannot use it as proof.

The kernel fetches the complete wrapper log over SSH or calls `ROTATION_GATE_COLLECT_FETCH_CMD <host> <remote log> <dest>`. The optional fetch command receives the full commit as `ROTATION_GATE_SHA` and writes the file at `<dest>`. After checking the markers against the run token, commit and job kind, the kernel calls `ROTATION_GATE_COLLECT_PARSE_CMD <sha> <slice file>` with just the output between the markers. Both commands get an empty `ROTATION_GATE_PLATFORM` and read from `/dev/null`. The parser should use the same counting function as the live gate. It exits 0 and prints exactly one line:

```text
GATE-COLLECT sha=<7-40 lowercase hex digits> pass=<n> fail=<n> skip=<n>
```

The reported sha must prefix the full commit. The counts must describe at least one test, and a nonzero job exit needs a failing test count. Move projects using `ROTATION_GATE_COLLECT_CMD` to the parser and optional fetch command. The kernel ignores the old command.

On success, collect appends the missing `remote.end` and a `gate.end` with the verdict and the run token. The copy and the parsed slice stay in the lane's `gate-collect/` directory. `collect.jobs` records their paths and SHA-256 digests along with the job's exit status and the `remote.start` ID.

| Exit | Meaning |
|---|---|
| 0, 1 | Collected. A failure count greater than zero produces exit 1 |
| 2 | Usage, ambiguous commit, internal error or failed append |
| 3 | Parser missing or fetch or parse command path is invalid |
| 4 | No gate run on record for the commit |
| 6 | A `gate.end` for this run or commit is already on record |
| 7, 8 | Fetch or parse failed or timed out (7), or parser output has the wrong format (8) |
| 9, 10 | The log does not prove a finished run (9), or the commit, counts or exit status disagree (10) |
| 11 | The event record is ambiguous, malformed, incomplete or changed during collection |
| 12 | The gate exited 0–2, a job ended unsuccessfully or was abandoned, or the launcher could still be running |
| 13 | The run lacks a token or a wrapped runner job, or has the multi-platform shape |
| 14 | Another collect holds the lane's collect lock |

A refusal leaves the events log intact except for a failed append. The append error gives the original byte length. A partial final line causes the next collect to refuse with exit 11. If no writer has appended events since the failed write, the manager can restore the previous byte length. If other events followed, inspect the log and remove the cut line before collecting again.

### A lost connection

A disconnected gate whose job result is unknown writes no `gate.end` and exits 255 or another code of at least 3. The adapter records `remote.lost` for each of the run token's registered runner jobs that lacks an end. It reports multi-platform jobs known to be missing or lost and skips the host-less summary row. A lost job's registered runner PID is spared at close. Use `gate --collect` after a collectable job finishes, or rerun the gate if the job cannot be collected. To give up a lost job, the manager records `event.sh remote.abandon remote.log=<log> remote.reason=<why>`; the next close can end the runner process.

When a gate exits at least 3 and also writes a failing `gate.end`, the adapter prints `WARN gate.contract`. A recorded gate result blocks collection for that commit.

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

For a heavy bundle predicate, set `ROTATION_BUNDLE_CHECK_CMD` in
`project.sh` to an adapter script taking the full head and the predicate
command. It emits one reading line on stdout after the runner completes.
