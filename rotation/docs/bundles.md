# Plan → bundle → round plan

An optional way to run a project's rounds: three layers of plans, each accepted before it is executed, and one
control page per layer computed from events. Nothing about a plan's state is written by hand; every acceptance,
issue, ruling and revision is an event, and every accepted plan file is kept, frozen by its sha256.

| layer | what | file | written by |
|---|---|---|---|
| plan | the project's release conditions → an ordered list of bundles; each bundle belongs to one lane | `.claude/bundles/plan.md` | manager |
| bundle | one goal worth having on its own, 1–6 round plans; its goal predicate (which reading moves from what to what) | `.claude/bundles/<lane>/<bundle>/bundle.md` | designer |
| round plan (rplan) | one round's executable plan, step by step | `.claude/bundles/<lane>/<bundle>/r<n>.plan.md` | designer |

A round of the kernel (a `rotationId`) and a round plan are not the same thing: `rplan.start` binds the round in
progress to a plan, and a plan not finished in one round is bound again in the next.

## Commands

`hardev <noun> <verb>` (or `bin/bundle.sh`, `bin/state.sh`):

| command | event | notes |
|---|---|---|
| `bundle open B GOAL…` | `bundle.open` | refused after a `bundle.close … unmet` that no `plan revise` followed |
| `bundle accept B` | `bundle.accept` | refused (exit 2, nothing recorded) unless this lane's log holds the bundle's `bundle.open`: a bundle is accepted and run in the lane that opened it; freezes `bundle.md` as `bundle.<sha8>.md` and records the rounds it plans (`bundle.rounds`): a line `rounds: <n>`, else the highest `r<n>` of its `\| r<n> \|` table rows. A page that says neither is not accepted (exit 1) |
| `bundle revise B --basis WHY TEXT…` | `bundle.revise` | |
| `bundle close B met\|unmet READING…` | `bundle.close` | |
| `rplan check B N [--base SHA]` | — | the mechanical check, below |
| `rplan accept B N [--pre]` | `rplan.accept` | refused like `bundle accept` for a bundle this lane never opened; runs the check (pre: at the plan's `base`; final: at HEAD), then freezes `r<n>.plan.<sha8>.md` |
| `rplan start B N` | `rplan.start` | refused for a bundle this lane never opened, and unless the file's sha256 equals the last acceptance and that one is final |
| `rplan revise B N --basis WHY TEXT…` | `rplan.revise` | moving unfinished steps to the next plan or round is such a revision |
| `plan revise --basis WHY TEXT…` | `plan.revise` | freezes `plan.md` when it exists |
| `account switch TEXT…` | `account.switch` | |
| `state rotation [--bundle B --n N]` / `state bundle [B]` / `state plan` | — | the control page; `--json`; `--write` keeps a copy |

All of these events are records: none counts as the executor's activity (`kinds.tsv`), so a manager writing them
during a round never hides a WAKE or a QUOTA.

## Round plan format

```markdown
# r1 of <bundle>
- base: <sha the references resolve at>
- goal: `<command>`
- expect: <its literal output when the plan is done>
- budget: <commits, wall time>

## step s1
- class: mech | general | hard
- intent: <one sentence; the commit it becomes>
- change: `path/a.rs`, `path/new.rs` (new); new names and signatures; what must not change
- affected: `git grep -n lookup_name -- path/` hits=1
  - path/a.rs:12 — change: pass the bound name
- claim: path/**
- how: <the branches that matter; `file:line` to copy from; traps>
- accept: `<command>`
- expect: <literal output>
- baseline: <the output on the base sha; must differ from expect>
- deps: <earlier steps; the ones that may run in parallel>
- return: <when the executor stops and hands this step back>
```

A worker is given only its own `## step` section. A `mech` step may list files only under `change` and one list or
command under `how`; `return` is optional.

For zero matches, use `hits=0 — <reason>` or follow `hits=0` with an indented `- none — <reason>` line.
The `affected` entry is required for `general` and `hard`. Give the search command in backquotes and a `hits`
count. List a `change` or `keep` decision with a reason for each match. A row marked `path xN` can group N matches.

## The mechanical check

`rplan check` (and every `rplan accept`) prints one `FAIL <step|plan> <what>` line per defect and exits 1:

- a required field empty; the header's `goal`, `expect` or `budget` missing; `base` not a commit; no step section
- a path under `change` that does not exist at the base and is not marked `(new)`; a `file:line` under `how` that does
  not resolve at the base; a changed file outside the step's `claim` (a `mech` step may omit the claim)
- more files or crates than the class's row in `classes.tsv` allows
- an `accept` without a command, or a `baseline` equal to `expect` (an acceptance that cannot fail)
- a reference outside the step ("same as above", "see step", "see the bundle", 同上, 见 bundle…) or a word that
  leaves the decision to the executor ("as needed", "if necessary", "where appropriate", TBD, 视情况, 必要时, 适当, 待定)

Only `bundle.sh` writes `rplan.accept`, `rplan.start` and `bundle.accept`: `event.sh` refuses them from anywhere else. The check (`bundle.sh` sets `ROTATION_BUNDLE_WRITER=1` for its own writes) only guards against an executor writing them by mistake, not against someone bypassing it on purpose. A final acceptance is checked at the lane's head (its own branch in a lane) and records that head (`rplan.head`); `rplan start` checks the plan again when the head has moved since, and refuses it when the check fails there. `rplan.start` names the frozen file (`rplan.file`): the round takes its steps from that file, and `doctor.sh` reports `rplan.drift` when the working `r<n>.plan.md` changed after the start with no acceptance since.

## Control pages

`hardev state rotation|bundle|plan` computes the page when it is run, from the frozen plan files and the events of
every lane's log:

| section | source |
|---|---|
| design and acceptance | the accepted plan file, verbatim, its version (sha8) on top |
| status | rotation: the rounds bound by `rplan.start`, each step of those rounds (class, state, branch and the branch head now, dispatches), the remote jobs; bundle: each round plan's version, stage, revisions, rounds, step counts; plan: each bundle's lane, state, version, revisions |
| issues | `step.fail` / `step.drop` texts and evidence, in time order, with event ids |
| rulings and revisions | `step.replan`, `rplan.revise`, `bundle.revise`, `plan.revise`, acceptances, with event ids and bases |

`--write` also writes the page to `r<n>.state.md`, `bundle.state.md` or `plan.state.md`, with a first line naming the
last event it was computed to. `doctor.sh` recomputes every written page and reports `WARN state.stale` for one that
no longer matches. The page is never edited; the plan layer's view is read from the local logs, which keep every
event.

A bundle page's header and the plan page's table give the rounds run (distinct rounds an `rplan.start` bound) of the rounds planned. A bundle with no close whose last bound round has ended (`rotation.end`), and no `rplan.accept` since, is `stalled`: it is neither finished nor waiting for a round plan anyone wrote.

A bundle's lane (the `lane` column of the plan page, and where its pages are written, whichever lane runs `hardev state … --write`) is the lane whose events log holds its `bundle.open`, or, for a bundle accepted before acceptance needed one, its first `bundle.*` event; never the lane that runs the page. A frozen file whose sha256 no longer matches its acceptance is not printed; the page says it changed. A step's state is the one `step.sh list` shows; a step whose last try failed and is not final reads `started (last try failed)`.

A round that lands no commit closes when its bound round plan is complete ([gates.md](gates.md#trig-111--may-this-round-close)).

## Tiers in this mode

Execution never runs at the best tier: the designer, `reviewer-plan` and `debug` do. With `ROTATION_PLAN_MODE=bundles`
the escalation ladder's `escalate` budget is 0 and `debug` reports a root cause without committing
([steps.md](steps.md)). The `designer` agent type (`roles.tsv`, tier best) is on the manager's side of the round:
registered with kernel role `manager`, it never holds the round's WAKE, STALE or close.
