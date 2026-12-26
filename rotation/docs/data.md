# Data contract

Every file the kernel reads or writes, with the fields the gates and the recovery tools depend on. Two rules hold for all of them:

- **Append-only.** `rotations.jsonl`, `events.jsonl` and `stamps.jsonl` grow by whole lines; nothing rewrites or deletes a line. A correction is a new line.
- **Schema only grows.** A field is never removed or given a new meaning; new fields are appended and may be absent in older lines. Every reader tolerates a missing field (unknown is `null`, never `0`).

## rotations.jsonl

One line per accepted trigger (`trigger.sh self|manual`), compact JSON.

| Field | Meaning |
|---|---|
| `rotationId` | `r-<unix-ts>-<4 hex>`; unique (INV-5) |
| `at`, `ts` | trigger time, RFC-3339 UTC and epoch seconds |
| `project` | `ROTATION_PROJECT_NAME`, else the checkout's directory name |
| `trigger` | `self` (gated) / `manual` (operator, terminal only) / `hook` / `daemon` (reserved) |
| `prevHead` | HEAD at trigger time: the commit the *next* round starts from and the start of the range the next verdict judges |
| `handoffSha`, `handoffAgeSec` | sha256 of the handoff and its age at trigger time (INV-1 wants < 90 s) |
| `conformanceBefore` | the `gate: N/F/S` triple from the trigger section, or `null`; INV-3 compares the first number against the previous row |
| `commitsInSession` | first-parent commits in `<previous self prevHead>..HEAD` without an `Agent-Origin:` trailer — the same count TRIG-1 judged; `null` on a cold start (no previous self row) |
| `axis` | the `axis:` line, normalised; TRIG-5 reads the streak from it |
| `triggerReason` | a legacy letter, recorded when present, never required |
| `kernelVersion` | `ROTATION_KERNEL_VERSION` that wrote the row |
| `confSha256`, `thresholds{…}` | sha256 of `rotation.conf` and every effective threshold and mode key; a changed threshold is visible in the rows that follow |
| `activeWallSec` | trigger `ts` − the round's latest `rotation.start` (else its first `agent.start` with `agent.role=rotation`); `null` when neither exists. Differs from the trigger-to-trigger wall by the idle gap between the handover and the executor starting |
| `managerCommits` | commits in the round's range on the first-parent line, without the trailer, whose committer time falls inside no executor's running interval (`agent.start role=rotation` → the same agent's `agent.end`, or now). Should be 0 |

A *self row* is a row with `trigger=self`; "the previous self row" anchors every per-round range and wall.

## events.jsonl

One line per event: `{"at","ts","id","kind","rotationId","head", …}` plus the kind's own fields. `id` (since 2.6.0) is `<ts>-<8 hex>`, the handle a control page or a ruling cites the event by; older lines have none.

**Kinds table.** `kinds.tsv` in the plugin directory lists every kind: who writes it (manager, executor, hook, job), whether it counts as the executor's activity, and its required fields. `event.sh` refuses an event that lacks a required field of its kind's row (exact, else the longest `<prefix>.*` row). A kind with no row is recorded with a warning on stderr that names the nearest kind it knows; a project that sets `ROTATION_EVENT_KINDS` ([configuration.md](configuration.md)) has it refused instead, unless the list names it. A log that holds such kinds is read as before. The watchdog and `recover.sh` count an event as the executor's activity only when its row says `activity=yes`: a kind with no row, a record (`activity=no`) and anything with `agent.role=manager` never clear a WAKE, a QUOTA or a STALE. `event.sh <kind> key=value…` is the general writer (dotted keys nest: `remote.log=x` → `{"remote":{"log":"x"}}`; value prefixes `int:`, `list:a,b`, `raw:<json>`). The kinds the kernel reads, and what each must carry (a missing required field is refused, exit 2):

| kind | required | written by |
|---|---|---|
| `agent.start` / `agent.end` | `agent{name,role,model}`; `id`, `worktree`, `scratch`, `gateLog` when the caller set `ROTATION_AGENT_*`; `type`, `family` and `bundle` from `ROTATION_AGENT_TYPE` and `ROTATION_AGENT_BUNDLE`; `step` and `attempt` (since 2.10.0) from `ROTATION_AGENT_STEP=<step>#<try>`, absent without it: `attempt` is the try the caller says the agent works on, not a count of anything; a Codex reviewer's `agent.review{type,family,dispatch,step,attempt}` gets `tryCount` and `tryMismatch` as `agent.dispatch` does (since 2.10.0); `end` adds `status` ok/fail/abandoned. A `start … rotation` needs `ROTATION_AGENT_ID` and also carries `managerSession`. `trigger.sh self` writes one more `start … rotation` when it blocks after the executor's `agent.end`: the same agent and `managerSession`, with `agent.reopened` = `trigger.result FAIL` (the executor keeps working; it is no restart and opens no `rotation.start`); `event.sh` refuses an `agent.start` with `agent.reopened`. A marspot helper has `id` `marspot-<id>`, `via: "helper"` and `helper{name,id,account,threadId,resultPath}`; its `end` carries `dispatch{id}` and `hook{event: HelperStop}`, and with `status` abandoned a `reason` (`no_account`, `launch cut off`, `cancelled` by `hardev agent cancel`, `stale` when a higher rev of its work was launched, …) | `agent_log.sh`, `agent_helper.sh` |
| `rotation.start` | `mode=subagent`, `rotationAgent`, `agent{name,id}`, `managerSession` — the round's active start; with `ROTATION_PLAN_REVIEW` on, `planReview` (the dispatch id of the plan review the round opened on, absent without a valid one) and, for a further executor when the plan has changed within the round, `planSha256`; the executor's `agent.start` carries the same two. `event.sh` refuses it | `agent_log.sh start … rotation` |
| `agent.stop` | `agent{id,…}` — the executor finished a reply; `actual{model,effort,calls,maxContext[,missing]}` read from its transcript (calls = API requests, maxContext = the largest input incl. cache; null when the transcript does not show them), `dispatch{id,toolUseId}` of the dispatch it answers (null when none was matched), `backgroundTasks` from the hook payload (the hook's `agent.end` carries the same). For any other registered agent, `agent{…,paused[]}` when it ended its reply while shells or monitors it started itself were still running (their ids): a pause, not an end; it stays registered as running | `subagent_stop_hook.sh` |
| `agent.dispatch` | `dispatch{id,mode,decision allow\|deny,caller{agentId,agentType,effort,session},subagentType,type,role,model,effort,isolation,background,description,step,attempt,toolUseId,promptSha,expected{model,effort,tier,row[,permit]},projectType,mismatch[],held[{hold,why,…}],tables{roles,tiers,tasks}}` — one `Agent` call of the round (the manager session's or an agent's of its chain); `id` is the tool call id (`d-` and 16 hex digits when the payload has none); `expected` is null for `general-purpose` and for a project's own type (`projectType`); `held` lists the holds on the call (`committers`: the running committing workers, in `running[{id,description,step}]`), recorded in every mode, refusing only in enforce; `via: "helper"` and `family` when `hardev agent launch` wrote it, with an `h-` id, and `work`, `rev`, `contentSha` (the work id, the requirement's version and the task file's sha256; a dispatch without `--work` or `--step` has its own id as `work`), and `plan{lane,bundle,path,sha256}` for a plan submitted with `--plan` (`contentSha` is then the plan's, `rotationId` null). Since 2.10.0 a review's dispatch of a step registered in the round and started carries `tryCount`, the kernel's count of the step's tries (its `step.try` events), and `tryMismatch: true` when `attempt` is above it; `attempt` is the try the dispatcher wrote, not a count of reviews, and nothing is refused for a mismatch. Absent elsewhere and in older lines, which is unknown, not 0. `held` may carry `best-via` (this machine's worker implementation is `helper` and the type is `designer`, `reviewer-plan` or `debug`: refused in observe and enforce mode) and `dispatch-step` (`ROTATION_DISPATCH_STEP=require`, no step named, enforce mode) | `dispatch_hook.sh`, `agent_helper.sh launch` |
| `agent.draft` | `dispatch{id}`, `draft{sha,why,seen,actual,transcript}` — the result of a helper that was closed before it was known to have finished: the sha256 of `rotation-state/results/<dispatch id>.md`, why it is only a draft, how the helper's last state is known, and what it ran on. No end: the dispatch stays open until `wait --accept` or `cancel` | `agent_helper.sh wait` |
| `dispatch.quota` | `quota{decision,waitS,why,work,dispatch,family,model,task,asked{retried,waited,tried}}` — what `ROTATION_QUOTA_CMD` decided after marspot had no account for a helper dispatch: `decision`, `waitS` and `why` are the only fields taken from its answer; `decision` `cmd_failed` (with the reason in `why`) when it failed, timed out or answered out of shape; `asked` is what it was given. `decision` `cancelled` with only `work` and `rev` is written by `hardev agent cancel` for a work with no open dispatch whose latest dispatch ended for no account or a full pane (its launch deciding, or told to launch again later): every launch of that rev is then refused (exit 2) and a higher `--rev` starts the work. For the review of a plan (`--plan`) it has `rotationId` null and refuses only the launch that was deciding when it was written: the plan submitted again launches | `agent_helper.sh launch`, `agent_helper.sh cancel` |
| `agent.verified` / `agent.deviation` / `agent.unverified` | `check{dispatch,toolUseId,step,attempt,agentId,subagentType,type,expected,actual,diff[],reason,transcript}`, `backgroundTasks` — once per dispatch, when its agent first stops: actual = expected / another model or effort (or `general-purpose`) / no actual value in the transcript, or `reason="project type"`; none with `ROTATION_DISPATCH_MODE=off`; for a helper `resultSha` is the sha256 of its result and `actual` is what marspot reports (Claude) or the session's rollout says (Codex). `agent.deviation` with `source: "registration"` is written by `agent_log.sh start` when the model registered is not the one the tier allows: `dispatch` is `registration:<32 hex>`, `diff` `["model"]`, `expected{model}`, `actual{model}`; registered with `ROTATION_AGENT_TYPE`, `type` is that type and `expected.model` its tier's model; registered without it (since 2.10.0), `type` and `subagentType` are `null`, `inferred: true`, and `expected.model` lists every model the kernel role's tiers allow for the family, joined by `\|`. A registration of role `manager` without a type, or one whose model belongs to no known family, is not compared. Comparing without a type also records a model above the tier, for example a research agent on a main-tier model | `subagent_stop_hook.sh`, `agent_helper.sh wait` |
| `design.review` | `design{step,try,verdict pass\|fail,reviewer,dispatch[,points]}` — a review of a step's design; `wait` alone records it for a helper reviewer, with `hook.event=HelperStop` and, since 2.10.0, `causes` (a list of words) when the result has a `causes: <word>, <word>` line (the words are not checked; the reviewer's page asks for one word per finding from `behavior`, `security`, `data`, `test`, `doc`, `rule`); absent otherwise | `agent_helper.sh wait`, `event.sh` |
| `review.result` `categories` | `review.categories`, a list with `code` or `wording` for each finding of a failed implementation review, as its reviewer wrote it; absent in events up to 2.10.8 and in a review without the line. Only a list of as many `wording` as `review.points` keeps the review out of the redesign count; anything else counts as code | `event.sh` |
| `review.result` `design` | `review.design`, on a pass after a design clearance for a commit made before it that no review had named: the id of the clearance event, as the reviewer's statement that the commit was judged against the cleared design ([steps.md](steps.md#a-commit-that-did-not-change-since-the-clearance)). Absent in every other review | `event.sh` |
| `review.result` `again` | `review.again`, on a pass after a design clearance: the full id of the refused commit whose change this pass accepts, as the reviewer named it ([steps.md](steps.md#a-refused-change-that-passes-after-all)). Absent in every other review | `event.sh` |
| `step.reword` | `step{id,sha,changes[{finding,before,after}],review,reviewed}`: the wording changed for such a review, on commit `sha`. The kernel adds `review` (the event id of the review) and `reviewed` (its commit) after comparing the two commits, and refuses the event (`step.rejected`) when more than wording changed | `step.sh reword` |
| `step.redesign` | `step{id,schema,ordinal,fails,reviews[],hold}` — written beside a review by the kernel, refused from `event.sh`. Without `cause` (`schema: 2`): two effective implementation review failures (reviews with only wording to change left out) returned the step to design, `hold` `design` (the first) or `manager` (a later one, waiting for a ruling). With `cause: "design"` (`schema: 3`, since 2.10.0, only with `ROTATION_DESIGN_REVIEW_LIMIT` set): `fails` design reviews of the step in a row did not pass, `reviews` are their ids, `ordinal` counts these records of the step in the round, `hold: "observe"`: a record only, nothing is held and the step's state does not change ([steps.md](steps.md#design-reviews-that-keep-failing)) | the event writer, in the same write as the review that completes the run (`event.sh`, `agent_helper.sh wait`) |
| `step.branch` | `step{id,branch,base,head,authored,committed,cause,basis}` — the branch a step is worked on when that is not the round's tree. `cause: "registered"`: `step.sh branch`; `cause: "clearance"`: written by the kernel right after the event that clears the step's design. `branch` is null when a commit stands in for it, `basis` is the event the base was taken from, `declared` for a base given by the caller, `fork` for the point where the branch left the others' work. `authored` and `committed` are the author and commit time of `head` in seconds: an amend or a rebase renews only the second, so an `authored` before the design clearance shows work begun before it. A pass judged by it has `review.line{event,base,head}` ([steps.md](steps.md)) |
| `plan.review` | `plan{lane,bundle,path,sha256,verdict pass\|fail,reviewer,dispatch}`, `managerSession` (the session that submitted it), `rotationId` null — the verdict of a plan review made before its round (`agent launch reviewer-plan --plan`); `path` has links and `..` resolved and is relative to the project, absolute outside it | `agent_helper.sh wait` |
| `permit.issue` / `permit.use` | `permit{id,type,model,effort,step[,attempt,tier,reason]}` / `permit{id,dispatch}` — a one-time escalation for one step of the round it is issued in, and the dispatch that spent it (`rotation-state/permits/<id>.used` marks it spent) | `event.sh` / `dispatch_hook.sh` |
| `agent.unverified` `reason="no stop matched"` | `check{dispatch,toolUseId,step,attempt,subagentType,type,expected,…}`, `agentId` and `actual` null — a dispatch of the closing round that was allowed, never checked, and whose caller has ended | `trigger.sh` |
| `plan.revise` | `plan{text,basis}`; `sha256`, `file` when `.claude/bundles/plan.md` exists (frozen as `plan.<sha8>.md`) | `bundle.sh plan revise` |
| `bundle.open` / `accept` / `revise` / `close` | `bundle{id}` and: open `text`, `lane`; accept `sha256`, `file` (the frozen `bundle.<sha8>.md`); revise `text`, `basis`; close `result` met\|unmet, `reading` | `bundle.sh` |
| `rplan.accept` / `start` / `revise` | `rplan{bundle,n}` and: accept `stage` pre\|final, `sha256`, `file` (the frozen `r<n>.plan.<sha8>.md`); start `version` (sha8), `sha256` — it binds the round's `rotationId` to the plan; revise `text`, `basis`. A revision number is never stored: it is the count of revise events | `bundle.sh rplan` |
| `account.switch` | `account{text}` — an announced account change | `bundle.sh account switch` |
| `notice.relayed` | `notice{agent,to[,text]}` — the manager passed an agent's completion notice on to the executor that dispatched it | the manager, through `event.sh` |
| `stale.reported` | `stale{last,forSec}` — a lane without an executor that `watchdog.sh --all` just reported as `STALE`; the next `--all` does not repeat it until an event follows in the lane, or for `ROTATION_IDLE_LANE_MAX` seconds | `watchdog.sh` |
| `deviation.reported` | `reported{dispatches[]}` — the dispatch ids of the `agent.deviation` events a `DEVIATION` line just reported; the watchdog does not report them again | `watchdog.sh` |
| `rotation.end` | `trigger`, `next` (the new id) — written just before the new row | `trigger.sh` |
| `trigger.result` | `trig{result,failed[],observed[],conf{…}}` | `trigger.sh self` |
| `preflight.end` | `preflight{result,quick,parent,sha,files,reasons}`; `parent` = HEAD when it ran, `sha` = the commit checked or `null` | the project's pre-flight command |
| `remote.start` | `remote{kind,log}`; `sha`, `marker` (regexp of the terminal line), `host` optional — **no host means the job ran locally and `log` is a local file**; `pid` (int, the runner shell the job runs under), `pidStart` (that process's `ps -o lstart`), `launcher` (int, the local pid holding the ssh) added by `remote_run.sh`; `platforms` (a list of names, on a multi-platform gate's host-less summary row: the platforms its run expects at least; `gate --collect` refuses a run missing one, exit 11); `by` (a worker's agent name: a job the worker started and left to the executor, who records it with `launcher` = its waiting script; the round's running job while that script is alive, for at most 3 × `ROTATION_WORKER_STALE`) | adapter commands (through `remote_run.sh` for a runner job), or `event.sh` for any other job A wrapped gate job also records `remote.wrapped: true` and the wrapper-owned `remote.runLog` |
| `remote.end` | `remote.log` (or `kind`+`sha`); `status` ok/fail/abandoned/timeout/no-result, `rc` (`rc` 75 or 124 with `status` ok is written as `timeout` by `event.sh`, and `rc` 75 with `status` fail of a `close.<segment>` as `no-result`: it got no machine; any other `status` is recorded as it is, with a warning). `no-result` is written by the job's own script when no check of it failed and at least one had no runner or lost it: the WAKE line and the page show it, and the arbiter takes it as the environment's. The kernel never derives it from `rc`: a script that returns the highest code of its checks returns 3 also when one of them failed; `via: "collect"` when `gate_collect.sh` wrote it | adapter commands; `gate_collect.sh`; `recover.sh` prints the command for a job whose end was never recorded |
| `remote.lost` | `remote{kind,log,reason}`; `sha`, `marker`, `host`, `pid` copied from the job's `remote.start`, `platform` (the part after `gate-` of a platform job's kind), `rc` (the gate command's exit). `reason` is `ssh-255` (the command exited 255) or `no-marker` (another exit of 3 or more). It is **not** an end: the job stays open, its end unknown, until a `remote.end` or a `gate.end` of its log; the close's reaper spares its registered pid until it is collected or a `remote.abandon` gives it up | `adapter_run.sh gate`, for each runner job of a gate run that exited 3 or more with no `gate.end` ([configuration.md](configuration.md#a-lost-connection)) |
| `remote.abandon` | `remote{reason}` and `log` (or `kind` and `sha`) naming a job that has a `remote.lost` and no end (`event.sh` refuses any other). It is **not** an end: it takes the job out of the lost state, so the next close's reaper ends its registered pid (the close of the round the abandon is recorded in, also for a job started in an earlier round); `recover.sh` lists the job as `lost, given up` until then | the manager, `event.sh remote.abandon remote.log=<log> remote.reason=<why>`, when a lost job's result will not be collected |
| `gate.export` | `export{sha,tree,files,also[]}` — the full sha of the commit `adapter_run.sh gate` exported, the temporary tree handed to the gate command as `ROTATION_GATE_TREE`, the number of files exported and the `ROTATION_GATE_ALSO` directories copied in | `adapter_run.sh` |
| `gate.start` | `start{sha,pid,pidStart,host}`, recorded by the adapter before the command starts. A 32-hex-digit `run` in the event envelope associates later `gate.*` and `remote.*` events with this run |
| `gate.exit` | `exit{sha,rc}`, the resolved full commit and the gate command's exit status |
| `gate.end` | `gate{sha,pass,fail,skip,log}`, with optional `host`. A collected result adds `gate.via: "collect"` and `collect{run,jobs}`. The single entry in `jobs` holds `remoteStart,rc,copy,sha256,slice,sliceSha256` (and `platform: null`) |
| `executor.waiting` | `remote{log,marker}` (a relative `log` without `host` is read from the project root) or `workers: [names]`, and/or `waiting.window` (a window name: held while it is open, satisfied by its close; `event.sh` refuses a name no lane's log has a `window.open` of) and/or `waiting.process` (`int:<pid>` of a shell registered with `process.start`: held while it runs, satisfied by its end; refused when it is not registered or not running) | the executor, before ending a turn to wait |
| `window.open` / `window.extend` / `window.close` | `window{name}`; open and extend also `until` (epoch) and `untilAt` (ISO), `host` and `reason` optional. A second open of an open window is read as an extend; an extend or close of a window not open is ignored. Readers take these from every lane's log | `window.sh` |
| `quota.hit` | `quota.resets` (epoch / ISO / local `HH:MM`); `quota.agent` | whoever received the 429 |
| `process.start` / `process.end` | `process{pid,what}` — a shell the round started (`process.pid=int:$$` at the top of the background command); `end` when it finished on its own. The trigger's reaper ends every `start` without an `end` that is still alive and is still the registered process (started no later than one second after the event's `ts`; a later start is a reused pid, reported `REUSED`), and nothing else | the executor, through `event.sh` |
| `manager.start` / `spawn` / `resume` / `verify` / `stop` | all carry `managerSession`; `spawn`/`resume` need `manager.agent{id}`; `resume` needs `manager.reason` quota/restart/wake; `verify` needs `manager.checks{"n":"pass"/"fail"}` and `manager.result` | `manager_log.sh` (never `event.sh` directly) |
| `close.plan`, `close.result` | `plan{rules,rulesSha256,…}` | `close_plan.sh`, `close_verdict_fill.sh` |
| `stamp.carried`, `report.saved`, `doctor.result` | as named | `carry_stamp.sh`, `report_save.sh`, `doctor.sh` |

"This round's events" are those with `ts` ≥ the last self row's `ts`.

## claims.jsonl

`.claude/rotation-state/claims.jsonl` (under `ROTATION_STATE_DIR` when set): one file for every lane, append-only, written by `claim.sh` only. One line per action, compact JSON: `{"kind":"claim.add"|"claim.drop","lane","rid","glob","reason","ts","at"}` — `lane` is `ROTATION_LANE`, else the first lane's `ROTATION_LANE_NAME`, else `main`; `rid` the lane's round at the time (for a drop by `lane_close.sh`, the round that closed); `ts` epoch seconds, `at` the same in RFC-3339 UTC. A claim of `(lane, glob)` is in force from its `claim.add` until a later `claim.drop` of the same pair; a second add of a pair in force replaces its `rid` and `reason`.

## manager.active

One line, present while a round is being managed: `rotation=<rid> executor=<name> id=<agentId> since=<iso> session=<managerSession>` (`rotation=` is empty before the first row exists). Written by `agent_log.sh start … rotation`, left in place by a plain `agent_log.sh end` and by the trigger (the manager is still managing between rounds), removed only by `ROTATION_MANAGER_IDLE=1 agent_log.sh end … rotation` when the manager stops on purpose. While it exists: `FOREIGN-COMMIT` is checked, and a resumed session gets the recovery page printed into its context.

An executor counts as running from its `agent.start` until an `agent.end` of the same name (`agent.stop` from the hook does not end it); the executor records `agent_log.sh end <name> rotation <model>` as its last step before `trigger.sh self`, and a blocked trigger registers it as running again (`agent.reopened`), and that registration ends again when the executor's transcript ends on its `ROTATION-OPEN` report or another executor is started ([recovery.md](recovery.md#an-executor-the-trigger-reopened)). A registration that is never ended still drops out of "this round" once the trigger has written the next row, which is why `recover.sh` says `IDLE` after a close even when the end was forgotten — but the watchdog and the doctor count it until then.

## Stamps

`ROTATION_STAMP_DIR/<name>-latest.json`, one per check, written by the project's check (the kernel only reads them). Five fixed keys, then whatever readings the check has:

| key | |
|---|---|
| `tool` | the check's name (the `stamp` column's tool in the rules table) |
| `ranAt` | RFC-3339 |
| `headSha` | the **full** sha of the commit measured; a `-dirty` suffix means the tree was not any commit |
| `headShaSource` | how the sha was obtained (`arg`, `git`, …), so a remote run that was told the sha is distinguishable from one that guessed |
| `verdict` | `ok` or the failure word; a stamp **without** this key is red (unknown is not green) |

A stamp of a check that runs a suite of named cases may also say which cases it ran, for `downSameSet` (below): `caseFile`, a text file (path relative to the stamp directory, or absolute; gzip when it ends in `.gz`) with one case per line, `<case>` or `<case>\t<verdict>[:<detail>]`; or `cases`, an inline list of names. With verdicts the file lets the fill compare the cases both stamps ran; with names only it bounds the drop by the cases removed. `caseCount` (else `total`), when the stamp has one, must equal the number of names.

A carried stamp (see [close.md](close.md)) gains `carriedTo` (the HEAD it is held valid for), `carriedReason`, `carriedAt`; `headSha` is never changed. Readers compare shas by prefix, so older short-sha stamps still read.

`ROTATION_STAMP_HISTORY` (default `<stamp dir>/stamps.jsonl`) gets one line per stamp written or carried (`carried: true`); the verdict's deltas are computed against the last history row of the same tool that measured a *different* commit. A row found wrong after the fact (a meter that measured less than it claimed) is withdrawn by appending `{"tool": "stamp.void", "ranAt": …, "void": [{"tool": …, "ranAt": …, "headSha": …}, …], "reason": …}`: the planner never takes a withdrawn row, or the void row itself, as a baseline. The row stays; only its use as a baseline ends.

## The sweep line and the axis reading

Two read-only commands the project writes (`project.sh`); both receive the stamp path in `ROTATION_SWEEP_JSON` / `ROTATION_AXIS_JSON`:

- `ROTATION_SWEEP_LINE_CMD` prints one line `sweep: head=<sha> …` from the sweep stamp; **exit 2 when there is no stamp**. TRIG-7 requires every whitespace-separated token of this line to appear in the handoff.
- `ROTATION_AXIS_READING_CMD` (optional) prints one line carrying `ran=` from the axis stamp (a bench, say); TRIG-5 requires its tokens in the `axes-review:` block. `ROTATION_AXIS_READING_FRESH_CMD` (optional) exits 0 when the reading's comparator is current, 1 stale, 2 unknown.

## The handoff's trigger section

```markdown
## rotate-trigger

axis: A
closed: 8ffa78b99 what this closed; be4efafee what that closed; a359e2d71 a third thing
dev-only: Q12 research .dev/research/alloc.md compared three allocators
  Q13 root-cause .dev/rc/crash.md the crash is a double free in the pool
gate: 3773/0/4
sweep: head=… pass=… passTotal=… …        ← pasted from ROTATION_SWEEP_LINE_CMD, never typed
```

- heading: `## ` followed by text matching `ROTATION_TRIGGER_SECTION` (default `rotate-trigger`, an extended regex); the section runs to the next `## `
- `axis:` one or more of `ROTATION_AXES`, comma-separated
- `closed:` the block from this key to the next `key:` line; at least `ROTATION_TRIG1_MIN_CLOSED` shas inside `<previous self prevHead>..HEAD`, each with a sentence
- `dev-only:` (optional) the block from this key to the next `key:` line; one entry per line or `;`-separated, `<row> <measuring|research|design|root-cause> <evidence path> <what>`: a row of the plan closed this round with no git deliverable. Each entry whose evidence path is relative, has no `..` and exists in the project adds one to TRIG-1's commit count and its closed count; a row is counted once. TRIG-1 lists the rows counted and the rows refused with the reason. TRIG-3 still wants a sha of the round on `closed:`
- `gate:` `N/F/S`, F must be 0
- `axes-review:` required only when TRIG-5 fires; must include the axis reading's tokens
- `sweep:` anywhere in the handoff, every round

## The rules table (`close_rules.tsv`)

Tab-separated, `#` lines ignored, ten columns; `-` means none. The template's header comment is the normative description; in short:

| column | |
|---|---|
| `name` | the check; also the key in the verdict |
| `paths` | trigger globs, `;`-separated, `!glob` excludes; `**` crosses `/`, `*` does not; `-` = no own trigger (a prerequisite row) |
| `artifact` | a label the project chooses for what the check reads |
| `stamp` | `<x>[:<tool>]`: `<x>-latest.json` and the `tool` name in the history; `-` = no stamp |
| `minutes` | typical duration |
| `mode` | `sync` (the next round waits) / `async` (runs alongside) / `-` (takes its dependants' mode) |
| `sync_paths` | globs whose hit turns an async check sync for this close |
| `needs` | a prerequisite row (stamp `-`) |
| `show` | stamp keys the verdict lists, `,`-separated, dotted for nested |
| `regress` | `<key>:down|up|nonzero` red when the reading moved that way against the previous stamp; `~` prefix makes it amber. `<key>:each-up:<rel>[:<k>[:<ceiling>]]`: `<key>` is a map of lower-is-better positive readings, each entry one number or a list of repeats; only entries both stamps carry are judged. Two lists of at least three are compared on their medians and the move must also clear their noise — every new reading above every old one, and the log move above `k` × the larger log-spread (max/min) of the two lists; a shorter list judges nothing. An entry hits when its median rose by more than `rel` or crossed `ceiling` from below; the red line names it (`<check>: <key>.<entry> <old> → <new>`). `<key>:notice[:<label>]`: when `<key>` is a non-empty list (or a string), the fill names its entries under `<label>` in a "listed, not judged" line and in `results.notices`; it raises no flag and never makes the close red or amber (an amber `~` notice is refused). `<key>:downSameSet[:<verdict>,…]`: `<key>` (top-level) is a count of cases carrying one of the listed verdicts (default: the key itself, e.g. `pass`), and a smaller case set is not a drop. When both stamps' case lists carry verdicts, red when any case both ran went from a counted verdict to another (`lost`; the first five are named), which covers every same-set delta below zero; when one side has names only, red when the count fell by more than the cases removed; with no usable list on either side, the `down` rule. A stamp with no list is asked of `ROTATION_CASESET_CMD` when the project sets one. A list is used only when it agrees with its stamp (its counted verdicts number the stamp's `<key>`; names only: `caseCount` or `total`). The check's row in section 3 and its red line say which rule was used: `removed b / added a / same-set delta d / lost n: <names>` and where each list came from, or why the plain rule was used. An unknown op, `each-up` without `rel`, or `downSameSet` with more than one parameter, is refused when the table is read (exit 2) |

An empty table is a configuration error (exit 2). `ROTATION_CLOSE_CHECKS_OFF` drops named rows before planning; a name the table lacks is exit 2.

## The verdict

`ROTATION_VERDICT_DIR/<rid>.verdict.md` and `.json`, written by `close_plan.sh`, section 3 filled by `close_verdict_fill.sh`:

1. **What this rotation changed** — the range, files by area, and the gate events of the round: `N gate.end` (with whether the last commit has one) or **missing** when substrate files changed and no `gate.end` belongs to the round
2. **Decision** — per check: run (the paths it hit) or carry (from which sha), sync or async
3. **Results** — per check: ran at HEAD / carried to HEAD / not at HEAD; the `show` readings with deltas; `RED` / `amber` markers
4. **Release** — one of four forms: `next` (everything carried: straight into the next round) / `sync-then-next` / `next-async` / `sync-then-next-async`

The `rid` of a verdict is the round the range *belongs to* (the row whose `prevHead` opened the range), which is the id the round's events carry — not the id the close trigger has just written. `report_save.sh <rid> <file>` files the executor's report as `<rid>.md` beside it, once.

Next: [gates.md](gates.md).

### rotation.current (cold start only)

One line, the round id `agent_log.sh start … rotation` minted (or adopted from `ROTATION_ROTATION_ID`) when the first executor of a project or a lane was registered before any `rotations.jsonl` row existed. `autorun_current_rotation_id` reads it after the intent and the last row, so it only matters until the first row is written; it is left in place afterwards.
