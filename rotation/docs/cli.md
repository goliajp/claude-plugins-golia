# CLI: `hardev`

```
hardev <noun> [<verb>] [args] [--lane NAME] [--project DIR] [--json]
```

`bin/hardev` is one entry point for every kernel command. Each noun + verb is a row of `bin/commands.tsv`; hardev `exec`s the kernel script the row names, with the row's fixed arguments first and the caller's after them, so the script's output and exit code are the command's. `hardev help` and `hardev <noun> help` print the table; this page and `init.sh --shims hardev` read the same file.

In 2.x both spellings work: `hardev event add …` and `bash .claude/rotation/event.sh …`. The shims go away in 3.0.

## Global options

Accepted anywhere before a `--`; after `--` every argument goes to the script untouched.

`-h` or `--help` anywhere before a `--` prints the command's rows and its script's usage, exits 0 and runs nothing: no event, no file, no process ended. The launcher answers it itself, also in a project pinned to another kernel, because an older kernel may run the command instead. A `--` right after the noun or the verb is a shim's, and the script then reads its arguments as if called directly, so `.claude/rotation/trigger.sh self --help` prints the usage too. After any other argument, what follows `--` is text, whatever it begins with or holds: `hardev step note s1 -- added --help` records it. So it is right after `account switch` and `manager stop`, which take nothing but text: `hardev account switch -- --help was run`.

| Option | Effect |
|---|---|
| `--lane NAME` | the lane: exports `ROTATION_LANE=NAME`. For `init` and `onboard check` it is passed on as their own `--lane NAME` argument instead (init wires that lane; onboard check then requires step 8). `NAME` must match `[a-z0-9-]+` (exit 2 otherwise) |
| `--project DIR` | the project root: exports `ROTATION_PROJECT_DIR` (made absolute). For the commands that find their own root from the working directory (`init`, `lane enter`, `hook …`, `self …`) hardev changes into `DIR` instead |
| `--json` | appended to the script's arguments for the rows marked `--json` below; every other command refuses it: `hardev: <noun> <verb> has no --json yet`, exit 2 |

`stats.sh` has an option of its own named `--project` (the project name in the readings); pass it after `--`: `hardev stats -- --project NAME`.

`HARDEV_DRY_RUN=1` prints the line `hardev-dry-run: cwd=<dir> ROTATION_PROJECT_DIR=<dir|-> ROTATION_LANE=<name|-> exec <script> <args>` instead of running it, and exits 0. The self-test is written against it.

## Where the project root comes from

For every command marked `conf` below, in this order:

1. `--project DIR`
2. an exported `ROTATION_PROJECT_DIR` (a shim's, or the caller's)
3. the nearest directory at or above the working directory that holds `.claude/rotation/rotation.conf` — a worker's worktree under `<project>/.claude/worktrees/` finds the project, and a lane's worktree after `hardev lane enter` finds itself (its `.claude/rotation` links to the main tree's), which is what the lane's commands need: its commits, HEAD and branch are the worktree's
4. inside a git worktree: the first worktree of `git worktree list --porcelain` (the main tree), when it holds `.claude/rotation/rotation.conf`
5. nothing: no root is exported and the script uses its own default (the git top level of the working directory), as when it is called directly

## Commands

`root`: `conf` = the lookup above; `cwd` = the script finds its own root from the working directory. Exit codes are the script's; hardev's own errors are exit 2.

| Command | Arguments | Script | `--json` | root | Exit |
|---|---|---|---|---|---|
| `init` | `[--force] [--shims hardev\|legacy\|none] [--lane NAME [--from LANE]]` | `init.sh` | — | cwd | 0 · 1 not a git work tree / main lane not wired / no lane `--from` · 2 usage |
| `onboard check` | `[--lane NAME]` | `onboard_check.sh` | — | conf | 0 · 1 a step failed · 2 usage |
| `doctor` | `[--all]` | `doctor.sh` | — | conf | 0 · 1 a check failed · 2 usage |
| `status` | | `lanes.sh` | yes | conf | 0 · 2 usage |
| `lane list` | | `lanes.sh` | yes | conf | 0 · 2 usage |
| `lane enter` | `NAME [--share DIR]...` | `lane_enter.sh` | — | cwd | 0 · 1 not a worktree of a project with that lane · 2 usage |
| `lane close` | (with `--lane`) | `lane_close.sh` | — | conf | 0 · 1 a step failed · 2 usage · 3 merge conflict |
| `lane merge` | `TAG` \| `--returned TAG REASON [REVERT]` | `lane_merge.sh` | — | conf | 0 · 1 · 2 usage · 3 merge conflict |
| `lane return` | `TAG REASON [REVERT]` | `lane_merge.sh --returned` | — | conf | as `lane merge` |
| `lane withdraw` | `TAG --basis TEXT` (in the merging lane) | `lane_return.sh withdraw` | — | conf | 0 · 2 usage or the manager check · 3 refused |
| `lane move-return` | `TAG --to BUNDLE --basis TEXT` (in TAG's lane) | `lane_return.sh move` | — | conf | 0 · 2 usage, the manager check, or `ROTATION_BUNDLE_MODE` unset · 3 refused |
| `lane deliver` | `TAG --basis TEXT` (in TAG's lane) | `lane_return.sh deliver` | — | conf | 0 · 2 usage or the manager check · 3 refused |
| `window open` · `extend` | `NAME --until ISO\|+SECONDS\|EPOCH [--host H] [--reason R]` | `window.sh open` / `extend` | — | conf | 0 · 1 (extend) no such window open · 2 usage |
| `window close` | `NAME [--reason R]` | `window.sh close` | — | conf | 0 · 1 no such window open · 2 usage |
| `window status` | `[NAME]` | `window.sh status` | yes | conf | 0 a window open · 1 closed · 2 usage |
| `claim add` | `GLOB [--reason R]` | `claim.sh add` | — | conf | 0 · 2 usage · 3 recorded, overlaps another lane's claim |
| `claim drop` | `[GLOB] [--rid RID] [--reason R]` | `claim.sh drop` | — | conf | 0 · 1 no such claim in force · 2 usage |
| `claim list` | `[GLOB]` | `claim.sh list` | yes | conf | 0 · 2 usage |
| `event add` | `KIND [key=value]...` | `event.sh` | — | conf | 0 · 2 usage or a required key missing |
| `agent start` / `agent end` | `NAME ROLE MODEL [TASK] [REPORT]` (`ROTATION_AGENT_TYPE`, `ROTATION_AGENT_ID`, `ROTATION_AGENT_STEP` in the environment) | `agent_log.sh start` / `end` | — | conf | 0 · 2 usage · 3 refused: an executor's start (its round, or the review of its plan), or a `designer`, `reviewer-plan` or `debug` started as a subagent where this machine's worker implementation is `helper` |
| `agent brief` | `TYPE` | `agent_brief.sh` | — | conf | 0 · 2 usage, family unknown (set `ROTATION_AGENT_FAMILY`) or a table error |
| `agent codex-model` | `best\|main\|lean\|TYPE` (fable = best, opus = main) | `codex_model.sh` | — | cwd | 0 · 2 usage, no codex row for the tier, or a table error |
| `agent launch` | `TYPE --task-file FILE [--step ID --try N \| --plan FILE] [--work W] [--rev N] [--bundle B] [--family claude\|codex] [--worktree DIR]` | `agent_helper.sh launch` | — | conf | 0 started, queued or `EXISTS` · 1 not started · 2 usage, configuration, tables, `CONFLICT` or rev, no `--step` and `--try` under `ROTATION_DISPATCH_STEP=require` · 3 refused · 4 no account in either family, the quota rule defers or gives up, or cancelled while starting · 6 marspot did not answer, run the printed wait; a lower rev or a cancelled start not stopped; the lock not free · 7 `QUOTA-WAIT until=…` or `PANE-FULL`: launch again later |
| `agent wait` | `DISPATCH_ID [--interval SECONDS] [--accept]` | `agent_helper.sh wait` | — | conf | 0 · 1 no result file · 2 usage · 3 stopped at a prompt · 4 abandoned or cancelled · 5 round closed, or stale · 6 wait again · 7 a draft to read, then `--accept` or cancel ([roles.md](roles.md#best-tier-roles-as-helpers)) |
| `agent cancel` | `WORK` | `agent_helper.sh cancel` | — | conf | 0, also for a work waiting on quota or a full pane · 1 nothing open · 2 usage · 3 refused · 6 a helper not confirmed gone, or a start marspot cannot account for yet |
| `agent type` | `TYPE` \| `--list` | `agent_type.sh` | — | conf | 0 · 2 usage or unknown type |
| `manager start` · `spawn` · `resume` · `verify` · `stop` | as `manager_log.sh` | `manager_log.sh <verb>` | — | conf | 0 · 2 usage |
| `remote run` | `HOST COMMAND FIELD...` | `remote_run.sh` | — | conf | ssh's (255 link died) · 2 usage · 65 no pid line |
| `run preflight` · `gate` · `close-segment` · `bench` | as the adapter contract | `adapter_run.sh <verb>` | — | conf | the command's · 2 not registered · 64 exit 0 without the record |
| `run gate --collect` | `SHA` | `adapter_run.sh gate --collect` (`gate_collect.sh`) | — | conf | 0 F = 0 · 1 F > 0 · other statuses refuse collection ([configuration.md](configuration.md#the-gate-collect-command)) |
| `close plan` | `[PREV [HEAD]] [--rid RID] [--explain] [--force]` | `close_plan.sh` | — | conf | 0 · 2 cannot plan |
| `close fill` | `RID` | `close_verdict_fill.sh` | — | conf | 0 · 2 no verdict |
| `close carry` | `X HEAD REASON` | `carry_stamp.sh` | — | conf | 0 · 1 refused · 2 usage |
| `close report` | `RID FILE` | `report_save.sh` | — | conf | 0 · 1 exists · 2 usage |
| `trigger` / `trigger manual` | | `trigger.sh [manual]` | — | conf | 0 · 1 blocked · 2 usage or configuration · 3 no terminal |
| `trigger self` | | `trigger.sh self` | — | conf | as above |
| `trigger gate` | | `trig_gate.sh` | — | conf | 0 · 1 FAIL · 2 configuration |
| `trigger check` | `[RID]` | `check.sh` | — | conf | 0 · 1 · 2 |
| `reap` | | `kill_stray_shells.sh` | — | conf | 0 (`REUSED` and `REFUSED` lines name registrations left alone) · 1 no Claude Code ancestor found · 3 the check could not run (`REAP CHECK FAILED`), nothing ended |
| `watch` | `[--all] [--interval S] [--stale S] [--wake S] [--dirty S] [--once]` | `watchdog.sh` | — | conf | 10–17 the reason · 0 only with `--once` · 1 · 2 usage |
| `watch add` · `rm` · `pause` · `resume` · `list` · `report-to` | [watch.md](watch.md#the-watch-list) | `nudge.sh <verb>` | `list` | conf | 0 · 1 the lane is not on the list · 2 usage |
| `watch pass` | `[--dry-run]` | `nudge.sh pass` | — | conf | 0 · 1 marspot does not answer, or a lane could not be judged · 2 usage |
| `next` | `[--owner PANE] [--manager PANE]` | `next.sh` | yes | conf | 0 · 1 marspot does not answer · 2 usage |
| `recover` | `[--all] [--no-probe]` | `recover.sh` | yes | conf | 0 · 2 usage |
| `log` | `[--tail N]` | `log.sh` | yes | conf | 0 · 2 usage |
| `stats` | `[--tail N] [-- --project NAME]` | `stats.sh` | — | conf | 0 · 2 |
| `stats effect` | `[--tail N]` | `stats.sh --effect` | yes | conf | 0 · 2 |
| `stats suggest` | | `stats.sh --suggest` | — | conf | 0 · 2 |
| `hook stop` · `subagent-stop` · `dispatch` · `session-start` | (hook input on stdin) | `stop_hook.sh` · `subagent_stop_hook.sh` · `dispatch_hook.sh` · `session_start_hook.sh` | — | cwd | 0 |
| `self version` | | built in: `hardev <version> (conf format <n>)`, both from `bin/lib.sh` | — | — | 0 · 2 |
| `self path` | | built in: the plugin root | — | — | 0 · 2 |
| `self install` | `[--force]` | built in | — | — | 0 · 1 a different file is there · 2 |
| `self uninstall` | | built in | — | — | 0 · 1 not this hardev's link · 2 |
| `help` | `[NOUN]` | built in | — | — | 0 |

`onboard check` reports steps, not yet the project's level (L0–L5: applicability, direction, plan, measurement, cadence, lanes); the level is planned for a later version, together with `onboard guide`.

Errors of hardev itself, all exit 2 with a line on stderr: an unknown noun (the table follows), an unknown verb of a noun (the noun's rows follow), a bare word before `--` that is not a verb of a noun that has verbs, a noun without the verb it needs, `--json` where the script has none, a bad `--lane` name, a `--project` that is not a directory.

## The old spelling

`init.sh --shims MODE` decides what `.claude/rotation/<script>` (and each lane's `.claude/rotation-lanes/<lane>/<script>`) is:

| MODE | Shim |
|---|---|
| `legacy` (default in 2.x) | `exec "$(cat kernel.path)/bin/<script>" "$@"` with the root set from where the shim lives |
| `hardev` | `exec hardev --project <root> <noun> [<verb>] -- "$@"`: the noun and verb are those of the `commands.tsv` row whose legacy column names the script; a lane's shim exports `ROTATION_LANE` first. The `hardev` is the one in `kernel.path`, else the one on the PATH. A script whose first argument is its verb (`trigger.sh self`, `agent_log.sh start`, `manager_log.sh spawn`, `adapter_run.sh gate`) maps to the noun alone, and that argument becomes the verb |
| `none` | no shims and no `lib.sh` source shim |

The root is computed from the shim's location in every mode (an exported `ROTATION_PROJECT_DIR` wins), so a shim reached through a lane worktree's `.claude` link resolves to that worktree. The `lib.sh` shim — sourced by adapter scripts, not run — is the same in `legacy` and `hardev`.

## Install

```
<plugin dir>/bin/hardev self install
```

`hardev self install` links `bin/hardev` to `~/.local/bin/hardev` (no sudo). A link that is already there and points elsewhere, or a file, is left alone (exit 1) unless `--force`. When `~/.local/bin` is not on the `PATH` it prints one line saying so; it never edits a shell rc file. `hardev self uninstall` removes the link when it is this hardev's.

Inside a project, the launcher reads its `kernel.path` and forwards the original command to that kernel before looking up the command name. `--project` selects the project explicitly. The first line of the pin must be an absolute path with no surrounding whitespace. Repair an invalid pin with `hardev init --force` or `hardev hook session-start` in the project. When the pin is invalid, `hardev help` shows the launcher's table. `hardev self path` prints the selected kernel root, and `hardev self version` prints its version. `next` and the `watch` verbs of the watch list run in the launcher you invoked, whatever the pin. Set `HARDEV_KERNEL=self` to inspect or test the invoked launcher directly.

After `claude plugin update rotation`, run `self install --force` from the new plugin directory. Install and uninstall operate on the launcher you invoked, including when the working directory belongs to a pinned project.

From 2.0.0 the plugin version and the kernel version are one number: `hardev self version`, `plugin.json` and `DOCTOR PASS kernel=…` print the same. `hardev self version` prints `hardev <version> (conf format <n>)`; the conf format is the separate number a `rotation.conf` states as `ROTATION_CONF_KERNEL` ([configuration.md](configuration.md)).

A release installed with `--no-switch` stays available before its first
switch. Release cleanup also keeps the release that provides
`~/.local/bin/hardev`. Refresh that link with the selected release's
`bin/hardev self install --force` when the launcher changes.
