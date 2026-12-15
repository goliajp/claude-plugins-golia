# Steps, classes and the arbiter

A round's work is a list of steps kept as events (`step.sh`, or `hardev step …`). Each step has a class that bounds
its size, a plan version, and one or more tries. After every try the arbiter reads the events and suggests the next
move from a fixed ladder. In the default `observe` mode the suggestion is printed and recorded, and nothing is
blocked.

## Registering a step

```
step.sh add s3 --class general --plan r1.plan.md --claim 'crates/pdf-core/**' --by manager split the parser
step.sh start s3 --branch w/s3 --worktree .claude/worktrees/w-s3
step.sh done s3 <sha>
```

- `--class mech|general|hard` is checked against `classes.tsv`. Without a class the step is recorded with
  `class: null` and a warning; `ROTATION_STEP_CLASS=require` refuses it.
- `--plan <file>[#<section id>]`: the plan version is the sha256 (first 8 hex) of the file's `## step <id>` section,
  so editing another step does not change this one's version. A file without that section is hashed whole
  (`planScope: file`). Once an `rplan.start` has bound the round to round plans ([bundles.md](bundles.md)), `add`
  needs `--plan`, and the file must lie under one of the bound bundles' directories: a step outside them cannot be
  counted to any bundle.
- `start` records the base commit, and the branch and worktree (given, or the working directory's when it is a linked
  worktree). The step's last checkpoint is its branch head: `step.sh list` prints it with how many commits the branch
  is ahead and how many files are uncommitted. No event is written per checkpoint.
- `done <sha>` computes `step.features` from `base..sha`: files, diff lines, crates (the nearest directory holding a
  `Cargo.toml` or `package.json`), files outside the step's claim (or, without one, the lane's claims), and the calls
  and largest context of the agents dispatched for the step. A step larger than its class gets
  `step.misclassified direction=under`; a small step that passes on its first try gets `direction=over`. A step started without a branch of its own measures
  `base..sha` of the tree, which holds whatever else landed meanwhile: its features say `range: true`, `check: range`,
  and it is never judged misclassified.
- For a measurement round, use `step.sh done s3 'reading: 1234567 B (log /tmp/measure.log)'`. The marker accepts
  `reading <number>`, `reading: <number>`, or `reading=<number>` in any case. A decimal can include a sign, an
  exponent, and a unit. Unmarked readings require a unit, as in `1234567 B`, `p99=12ms`, `1.5x`, or `93%`.
  When `step.sh` puts the first token in `step.sha`, count a reading from the remaining evidence, as in
  `<sha> reading: 1234567` or `<sha> p99 12ms`. When supplying `step.sha` independently with `event.sh`, begin
  the evidence with `reading:` or `reading=` to distinguish it from an older commit reference named `reading`.
  Legacy free text remains ambiguous when an all-digit SHA has no separate `step.sha` field and is followed by a
  recognized unit, as in `merged 1234567 h ago`. Record the commit and reading explicitly to avoid that ambiguity.
- `retry <id> --as <action>` opens the next try; `fail <id> <evidence> [--final]` records a try that did not work;
  `replan <id> --plan <file>` moves the step to a new plan version (`step.replan from → to`).
- `list --all` also lists steps of earlier rounds that are still open.

## The ladder

`ladder.tsv`, read top to bottom; the first rung whose trigger holds and whose budget for the class is left wins.

| rung | action | when |
|---|---|---|
| 0 | `pass` | no failure, and the records are there: a commit, a passing check on it, a passing review when the class requires one |
| 1 | `launch-chain` | the try failed and its agent ran on the wrong model or effort, or there is no evidence of what it ran on |
| 2 | `rerun-same` | a failure without a verdict: a job that timed out or was abandoned, an adapter exit 64, 75, 124 or 255, a quota, `debug.result cause=env` |
| 3 | `retry-same` | a failure with a verdict (a failing gate or pre-flight, a failing review, `step.fail`) |
| 4 | `escalate` | the same, after the retry, when the try runs below the best tier |
| 5 | `debug` | the same, after the escalation |
| 6 | `replan` | `debug.result cause=plan`, or a class without a debug budget after rungs 3 and 4 |
| 7 | `to-manager` | a budget that sends there is spent, or `step.fail --final` |

A check covers a try when its sha is the try's commit or a descendant of it. When one failing check (a gate, a pre-flight
or a remote gate job) covers several steps that have no verdict yet, the arbiter prints `ARBITER unattributed` and records nothing: run the steps' checks
apart, or record `step.fail` on the step at fault.

Reviews and debug results are events: `event.sh review.result review.step= review.try=int: review.verdict=pass|fail
review.points=int: review.reviewer=` and `event.sh debug.result debug.step= debug.try=int: debug.cause=code|plan|env
debug.report=`. A review by the step's own implementer, or with no reviewer dispatched or registered in the log, is
refused.

A step whose review fails twice in a round goes back to design. The second `review.result verdict=fail` of the step
in the round (counted since the step's last passing design review) also records `step.redesign`
(`step{id,fails,reviews[<review event ids>]}`), and from then on the dispatch hook holds every `worker` and
`worker-mech` dispatch whose description starts with that step (`redesign` in the dispatch's `held`, refused in
enforce mode) until the revised design passes review: `event.sh design.review design.step=<step>
design.verdict=pass|fail design.reviewer=<the reviewer-plan agent>`. A failing design review keeps the hold; reviews
of an earlier round never count.

Each suggestion is recorded once as `arbiter.suggest` under `<round>/<lane>/<step>/<plan version>/<try>/<action>`;
asking again prints the recorded line with `duplicate`. A try that once had a failing verdict never gets `pass`.

## Settings

These are `rotation.conf` keys, read from that file only: set in a shell they have no effect.

| setting | effect |
|---|---|
| `ROTATION_ARBITER_MODE` | `observe` (default): suggest and record; an escalation names `wouldPermit`. `enforce`: an escalation also issues its permit (`permit.issue`). `off`: nothing |
| `ROTATION_LADDER_BUDGETS` | `<action>=<n>[,…]`: that action's budget for every class |
| `ROTATION_PLAN_MODE=bundles` | escalate and debug budgets are 0 unless overridden, so a step that fails its retry goes back to the designer (`replan`); a debug suggested here is report-only (`commit: false`) |
| `ROTATION_STEP_CLASS` | `warn` (default) or `require` |

The arbiter runs after `step.sh done|fail`, after every `adapter_run.sh` run (on the steps the run covers), and after
`review.result` / `debug.result`. Its failure never changes the exit code of the command that called it. In
`observe` every `ARBITER` line ends with `(observe: recorded, no action asked)`.
