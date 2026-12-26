# Steps, classes and the arbiter

A round's work is a list of steps kept as events (`step.sh`, or `hardev step …`). Each step has a class that bounds
its size, a plan version, and one or more tries. After every try the arbiter reads the events and suggests the next
move from a fixed ladder. In the default `observe` mode the suggestion is printed and recorded, and nothing is
blocked.

## Registering a step

```
step.sh add s3 --class general --plan .claude/bundles/main/parser/r1.plan.md#s3 --claim 'crates/pdf-core/**' --by manager split the parser
step.sh start s3 --branch w/s3 --worktree .claude/worktrees/w-s3
step.sh done s3 <sha>
```

- `--class mech|general|hard` is checked against `classes.tsv`. Without a class the step is recorded with
  `class: null` and a warning; `ROTATION_STEP_CLASS=require` refuses it.
- `--plan <file>[#<section id>]`: both `add` and `replan` resolve relative paths from the project root and store a normalized project-relative path
  with the file's on-disk spelling. The plan version is the sha256 (first 8 hex) of the file's `## step <id>` section,
  so editing another step does not change this one's version. A file without that section is hashed whole
  (`planScope: file`). Once an `rplan.start` has bound the round to round plans ([bundles.md](bundles.md)), `add`
  needs `--plan`, and both commands require the file to lie under one of the bound bundles' directories. The
  worker-sonnet plan identity is lane / bundle / `r<n>`. The current round matches failures by step ID.
  An earlier round matches when any `add` or `replan` for that step used the same plan identity.
- `-h` or `--help` anywhere before a `--` prints the usage and records nothing; another unknown option in place of the id or the text is
  refused (exit 2). Text that begins with an option goes after `--`.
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
| 3 | `retry-same` | a failure with a verdict (a failing gate or pre-flight, a failing review with a finding of `code`, `step.fail`) |
| 4 | `escalate` | the same, after the retry, when the try runs below the best tier |
| 5 | `debug` | the same, after the escalation |
| 6 | `replan` | `debug.result cause=plan`, or a class without a debug budget after rungs 3 and 4 |
| 7 | `to-manager` | a budget that sends there is spent, or `step.fail --final` |

A check covers a try when its sha is the try's commit or a descendant of it. When one failing check (a gate, a pre-flight
or a remote gate job) covers several steps that have no verdict yet, the arbiter prints `ARBITER unattributed` and records nothing: run the steps' checks
apart, or record `step.fail` on the step at fault.

For an implementation review use `event.sh review.result review.step= review.sha=<commit> review.verdict=pass|fail
review.points=int: review.reviewer=<agent id> review.dispatch=<dispatch id>`. For a design review use
`event.sh design.review design.step= design.try=int: design.verdict=pass|fail design.reviewer=<agent id>
design.dispatch=<dispatch id>`. The canonical reviewer type is `reviewer` for implementation and `reviewer-plan`
for design. The kernel derives the implementation try from the dispatch and numbers outcomes for each step and
review type. The reviewed commit is recorded as a full object id. A change's implementer cannot review that change.

When the reviewed files are in no commit (ignored, or kept outside version control), the commit id does not change
with them. Add `review.files=list:<path>,<path>` to every implementation review of such a step, a fail included, and
record the result before anything edits the files. Paths are relative to the project directory; a directory stands for
every file under it, links followed, so name none that also collects logs or other output. The kernel reads the files
and stores the sha256 of each one in place of the list. It refuses a path that is missing, unreadable, neither a file
nor a directory, or in the reviewed commit (also through a link), and a list too long for one event (100,000 bytes,
about 700 files).

### A review with only wording to change

A failed implementation review carries `review.categories=list:<word>,<word>`: `code` or `wording` for each finding, in
the order of the findings, written by the reviewer (the `categories:` line of its result). A public interface described
wrongly is `code`; an internal comment that is wrong while the code is right is `wording` (the full definition is in
`roles/reviewer.md`). When every finding is `wording`, the review does not count towards a redesign and the arbiter
suggests no retry. In every other case the review counts as it always did: one finding of `code` is enough, and so is a
missing list, another word, or a number of words other than `review.points`. The event keeps what the reviewer wrote.

The step cannot close until the changes are recorded, finding by finding, on the commit that holds them:

```bash
step.sh reword s3 <commit> --changes changes.json   # [{"finding": 1, "before": "old text", "after": "new text"}]
step.sh done s3 <commit>
```

Each finding needs at least one entry; an empty `before` or `after` stands for text that was added or removed. The
kernel compares the files of the reviewed commit with those of the new one, which may be an amended commit, and records
`step.reword` only when nothing but this changed:

| where | what may change |
|---|---|
| the commit message | everything, also when no file changed |
| `.rs` | lines that hold only a `//` comment |
| `.py` | lines that hold only a `#` comment |

Everything else is code, and so is whatever the kernel cannot tell apart with certainty:

- files of any other kind, Markdown and TOML included; a file added, removed or renamed; a changed mode
- a changed comment line that has fewer than three words, separated by spaces, before or after the change
- in Rust `///`, `//!` and `/* … */`; in both languages a comment behind code on the same line; a blank line in a source
  file
- a block of comment lines with a word that tools read anywhere in it (`noqa`, `type:`, `NOLINT`, `SAFETY`, `@…`), or
  that begins like a setting (`word: …`, `word=…`)
- a comment next to a line that ends in a backslash; a file with a NUL byte; a Python file with `# /// script` or an
  encoding line
- a program that may read its own source: a Python file with `__file__`, `argv[0]`, `inspect` or `linecache`, a Rust file
  with `file!`
- any file under `expected`, `fixtures`, `golden`, `prompts`, `snapshots`, `templates` or `testdata`, or under `tests/ui`
- when any Rust file of the commit uses `include_str!`, another `include…!` macro, `flate!`, `#[files(…)]`, an
  embedding or a template:
  - every Python file
  - a Rust file whose name is in a string of any Rust file
  - a Rust file under a directory with the name of an embedded one (`include_dir!("…")`, `#[folder = "…"]`)
  - every Rust file, when the path of an embedded directory is not a plain string (a variable, the parameter of a macro,
    parts put together, a variable of the environment other than a leading `$CARGO_MANIFEST_DIR`) or is the package itself
  - every Rust file, when a `concat!` in any Rust file puts a name ending in `.rs` together from parts, except one that
    stands directly inside `include!`

The kernel does not see:

- a source file that another program reads in some other way, for example a script that prints it
- a Rust file whose name `include_str!` or `include_bytes!` takes from a variable of the environment
  (`include_str!(env!("PAGE"))`) or from a string with an escape (`"src\x2fa.rs"`)
- a Rust file whose name a `concat!` puts together when the ending `.rs` of an assembled name comes from a parameter,
  another macro or single characters
- a Rust file that `#[files("src/*.rs")]` of `rstest` finds by a pattern: only a file named in full is looked up

A commit with the same files and message as the reviewed one is refused, and so is every record while a review with a
finding of `code` on the same commit has no later pass: the arbiter then goes by that review. This holds for the same
commit only, and for a commit already recorded as its rewording. When a finding of `code` is on one commit and a later
commit that was not recorded gets a review of wording, the kernel does not hold the earlier finding against it, because
that review covers the later commit.

Only the last review of wording has to be answered. When an earlier one was never recorded and no pass came after it,
`reword` names it, its commit and the number of its findings, whether it records the changes or refuses them.

A refusal does not make the review count. Have the new commit reviewed again: a pass answers the review, and another
review of wording needs its own `step.reword`. The same holds for a review that names `review.files`, whose earlier text
the kernel does not have, and for a commit that contains other work landed since the review: record the changes on the
reviewed branch. After a design clearance the reviewed commit and the new one must both come after the clearance, judged
[like the commit of a pass](#after-a-design-clearance), by the step's branch when one is recorded; the
new one then closes the step without a further pass, unless a later review fails it.

### After a design clearance

After a design clearance a pass must show something new: a commit after the clearance that no earlier review names, or,
on an old commit (the one at the clearance included), files whose content differs from every review before the clearance
that recorded them. Files that only moved, were renamed or traded names are not a change, neither is one more file in
the list, nor both together; a file edited, removed, copied over another one, or added under a directory named before
is. A commit that no review named, was made before the clearance and did not change, because only the design did,
needs neither: the review
[says that it judged the commit against the cleared design](#a-commit-that-did-not-change-since-the-clearance).

When the last review before the clearance recorded no content (it named no `review.files`, or a kernel before 2.10.3
recorded it, which kept the names only), the kernel cannot compare and refuses the pass on an old commit. Do not edit
the event log. Look at what changed in the files since that review; if they did change, record the same pass again,
with the same reviewer and dispatch, and add the change in words:

```sh
event.sh review.result … review.verdict=pass review.files=list:<path>,<path> \
  review.filesChanged="<what changed in the files since that review>"
```

The kernel keeps the text in the event as the recorder's statement; it does not check it. It still compares the files
with the reviews before the design pass that did record content, and refuses the same content. The pass records the
content, so `step.sh done` checks it as usual. The field is refused where the kernel can judge by itself: the last
review before the clearance recorded content, the commit is a new one, or the step has no clearance. When the log
holds no code review of the step before the clearance at all, the refusal says so, and the text states what was made or
changed in the files.

If the files did not change, the field has nothing to state. When they have to change for the corrected design, change
them and have them reviewed. When only the design changed and the files are right as they are, the kernel has no content
to tell that review from the one before the clearance, and
[`review.design`](#a-commit-that-did-not-change-since-the-clearance) is for commits only: put the files into a commit of
the step, have that commit reviewed after the clearance, and record the pass on it without `review.files`.

For a commit judged by the step's branch (below), the reviews that failed after the clearance count as well, except
those with only wording to change: the files are compared with the content they recorded. When the last of them recorded
none, `review.filesChanged` does not help and is refused. The pass needs
[`review.again`](#a-refused-change-that-passes-after-all) with the commit that review refused. A commit that was there
before the clearance needs both: amend it once without a change (`commit --amend --no-edit`), have the new commit
reviewed, and record its pass with `review.again`. The refusal says so.

A step added with `--from` in place of a dropped one is compared with the reviews of the step of this round it
replaces, also when its id was once that of a split child. A split child is compared with the reviews of the step that
was split, in the round of the split, also when a later round has another step of the parent's name. When the log does
not show which step it came from, the pass is refused, and a statement does not change that.

A pass after a clearance that names `review.files` answers for every path the step's reviews named, on a new commit too,
those included of which an older kernel kept the names only: it is refused when it leaves out a file that exists under
one of them and is in no commit, and `step.sh done` is refused when a file it lists changed or another one appeared
under those paths. A further pass on the same commit without `review.files` does not lift that check: name the files
again.

"After the clearance" is read from the round's own tree: the commit descends from the tree's head at the clearance.
A step worked on another branch mostly does not, so its commits are compared with the branch recorded for the step:

```
step.sh start s3 --branch w/s3                    # before the work: the usual way
step.sh branch s3 --branch w/s3 [--base <commit>] # at any time, also once the step was cleared
```

- With the clearance the kernel records a `step.branch` event of its own (`cause: clearance`): the branch, its base (where
  the step's own commits begin) and its head at that moment. When no branch is recorded and the last reviewed commit
  lies outside the round's tree, that commit takes the place of the branch. A step on the round's tree gets no event.
- With a branch recorded, a pass is judged by the branch first, also when the branch left the tree's present head. The
  commit has to be made on the branch: between the base and the branch's present head, or on top of the recorded head
  when a commit is recorded or the branch is gone.
- Refused, each with its reason:
  - the head at the clearance, a commit reviewed before it, and everything in their history or in that of the tree's
    head. A head that no review named counts when
    [the review states the cleared design](#a-commit-that-did-not-change-since-the-clearance)
  - a commit that makes a refused change again. The kernel remembers the commits above, those a review refused after the
    clearance (a review with [only wording to change](#a-review-with-only-wording-to-change) refuses none) and up to 50
    commits before each. It compares what a commit changes, not its id, its branch or its base: the lines removed and
    added against a parent, or since the commit left `develop` and the branches of the other steps. An amend that only
    rewords, a rebase or a cherry-pick onto any branch, a squash, or a merge that adds nothing of its own is the refused
    change under a new id. It counts like the refused commit: only through `review.files` whose content changed, or when
    [the review names that commit](#a-refused-change-that-passes-after-all)
  - an empty commit, whatever lies under it
  - a commit others landed on `develop`, `main`, `master`, the default branch of `origin` or the round's own branch,
    and one a merge brought in. When the branch was merged by fast-forward the step's own commit looks the same: record
    it by its id, `step.sh branch <id> --branch <commit>`
  - a commit on the branch recorded for another step of the round
  - a commit made before the clearance, by its commit time, also when the step's branch was moved onto it afterwards,
    unless [the review states the cleared design](#a-commit-that-did-not-change-since-the-clearance)
- A commit on the round's own branch after the clearance counts as before, for example the merge of the step's branch into
  the tree, unless it is old or changes nothing by the rules above. The pass keeps the `step.branch` event it was judged
  by in `review.line`.
- `step.sh branch` takes a commit in place of a branch, for work on a detached head. Without `--base`, the base is the
  point where the branch left the last commit the step's reviews named, or where it left the others' work when no review
  named one; a `--base` before all of the reviewed points is refused. Run it again when a refusal says that the commit
  does not descend from the recorded base: the branch was amended or rebased past it, or had commits before `step.sh start`.
- A branch recorded for another step of the round that was not dropped is refused, and so is a commit on it. For two steps
  one after the other on one branch, record the first one's last commit (`step.sh branch <first> --branch <commit>`).
- **What the kernel cannot see**: a refused change passes when it is split into several commits, or only some of its
  commits are squashed, on a branch that no step has recorded; when an unrelated line is added to it; when others have
  landed one of its lines on the trunk by the time it is rebased onto the trunk or merged with it, so that less of it is
  left; and when it lies more than 50 commits before the refused one. The kernel also believes the caller that a branch
  no other step has is the step's. A wrong branch or commit named there lets its commits pass, work made before the
  clearance on a branch nobody recorded and amended since included; the `step.branch` event shows who relied on what,
  and the author time of the head. The same holds when the step's branch is rebased onto a branch that is neither one of
  those above nor recorded for a step: the commits of others under it count as the step's. A step on the round's own
  tree, with no branch recorded, is judged only by whether the commit comes after the tree's head at the clearance: an
  empty commit, the refused change made again, and a commit made elsewhere before the clearance and brought into the
  tree after it all count. On a step's branch, when a review that failed after the clearance recorded `review.files`
  and the files are then put back to what they were at an earlier failed review that recorded no content, the kernel
  has nothing to compare that content with, and the pass counts. And the kernel cannot tell whether a review that
  [states the cleared design](#a-commit-that-did-not-change-since-the-clearance) read it.
- **A step cleared under an older kernel** (2.11.0 or earlier) has no `step.branch` event, and its pass was refused as
  `stale-design`. After the upgrade run `step.sh branch <id> --branch <branch or commit>` once, submit the same
  `review.result` again with the same reviewer and dispatch (a refused result does not use the dispatch up), then
  `step.sh done <id> <commit>`. This works within the round that holds the review; the clearance itself is not repeated.
  Name the commit when the branch was merged and deleted.

#### A commit that did not change since the clearance

A step can come back from design with code that is already right: two reviews failed, a further commit was made, and
then the design page was corrected and cleared without asking anything else of the code. That commit is older than the
clearance, and nobody has to make a commit of the same content. Have it reviewed after the clearance, give the
reviewer the id of the clearance event (the passing `design.review`; a refused pass prints it) and the design, and add
the reviewer's statement to the result:

```
event.sh review.result review.step=s3 review.sha=<commit> review.verdict=pass … review.design=<clearance event>
```

The line belongs there only when the review itself says so (the `design:` line of the reviewer's result): the
reviewer has read the design as cleared, has seen that what changed in it asks nothing of the code that the commit
does not do, and has judged the commit against it. The event keeps it as `review.design`. The kernel checks that it
names the clearance in force for the step and that the review was dispatched after that clearance: a review made
before the design was cleared does not count, with or without the line.

The statement lifts one reason only, that a commit no review has named is older than the clearance: the head of the
step's branch or of the round's tree at the clearance, and a commit made earlier by its commit time. Everything else
stays refused: a commit a review named before the clearance, the history under the heads, a commit a review refused
after the clearance, an empty commit, and a commit outside the step's recorded branch. When the step's design was
cleared more than once, only the head at the clearance in force counts: the head at an earlier clearance stays
refused, with `review.again` too. A commit that is not the step's
work stays refused as well, also when it was the head at the clearance: the base of the step's branch, a commit of
the trunk the branch was moved onto, and a commit on the branch recorded for another step, or one that the clearance
of another step recorded in place of a branch. For a step on the round's
tree the kernel checks the last of these only, as it does not know whose the other commits of the tree are. Where the
pass would be refused with the line too, the refusal gives that reason and does not offer the line.

A head from before the clearance that a review refused after it passes when the reviewer takes that refusal back: the
result then carries both lines, `review.design` and [`review.again`](#a-refused-change-that-passes-after-all) with the
commit itself.

The line is refused where it has nothing to say: on a commit made after the clearance, on a step without a clearance,
with a fail, and together with `review.files`. Files in no commit count by their content, with or without a corrected
design; when they did not change, [put them into a commit](#after-a-design-clearance) and have that reviewed.

A step cleared under an older kernel on a branch nobody recorded needs its commit recorded first (`step.sh branch`,
above); the refusal names both.

#### A refused change that passes after all

Only the submitted commit is compared, because the kernel cannot tell whose commits lie under it. When the fix went into
an earlier commit of the branch, as with `rebase --autosquash`, the last commit makes the change it made before and the
pass is refused. The same happens when the fix was made on a branch from the trunk and merged into the step's branch,
and the merge is submitted. The refusal prints the line to add to the same command:

```
event.sh review.result review.step=s3 review.sha=<commit> review.verdict=pass … review.again=<refused commit>
```

For example, a step has two commits, the fix of a collector and `docs: note the two collector fixes`. A review after the
clearance refuses the second one, `1a2b3c4`, for a comment in the first. The comment is corrected in the first commit and
the second is put on top of it again, as `5d6e7f8`: it changes what `1a2b3c4` changed, so its pass needs the full id of
`1a2b3c4` as `review.again`.

The line belongs there only when the review itself names the refused commit (the `again:` line of the reviewer's
result): the reviewer has seen that the last commit is unchanged and that what was asked for is in an earlier one or in
the branch it merged, or takes its own refusal of that commit back. Otherwise have the commit reviewed again, or submit
one with a new line. Another commit than one whose change is repeated does not help, an empty commit stays refused, and
`review.again` with a fail is refused. A commit from before the clearance itself stays refused on this line alone; the
head at the clearance that no review had named before it passes when the result
[states the cleared design](#a-commit-that-did-not-change-since-the-clearance) as well. The event keeps the line. The
kernel cannot tell who wrote it.

For Claude, copy the allowed Agent dispatch id and the actual agent id returned by the call. To submit before the
completion hook, the dispatcher registers the identity first with `event.sh agent.start agent.name= agent.id=
agent.role=reviewer agent.review.family=claude agent.review.type=<reviewer or reviewer-plan>
agent.review.dispatch=<dispatch id> agent.review.step= agent.review.attempt=int:<try>`. After the completion hook
the check can establish the same identity. A Codex dispatcher registers its actual agent id with the same fields,
sets family to `codex` and uses a unique id for that generation in place of the Claude dispatch id. Close a manual
review with `event.sh agent.end agent.name= agent.id= agent.review.dispatch=<generation id>`. Use the same id
to link the result even when the result is recorded after completion. The try a dispatch names (`<step>#<try>`,
`agent.review.attempt`, `--try`) is the try the dispatcher says the work is on, not a count of reviews: the kernel
records its own count of the step's tries beside it as `tryCount`, on the `agent.dispatch` of a review and on a Codex
reviewer's `agent.start` (`agent.review.tryCount`), and adds `tryMismatch: true` when the named try is above that
count. Nothing is refused for a mismatch. One real agent id has one review dispatch in a
round across both families. Continuing a paused call reuses that recorded identity. For a distinct review assignment
use an independently dispatched reviewer; a new display name or generation string is not a new execution.

A `reviewer-plan` started with `hardev agent launch` is registered by the kernel, and `hardev agent wait` records its
`design.review` from the first line of its result. Nobody records one by hand, not the helper either
([roles.md](roles.md#best-tier-roles-as-helpers)).

A second result for the same dispatch is refused and logged with its reason. Separate reviewers on one try each
have their own dispatch and result (as helpers, each with its own `--work` or `--rev`). An early Claude result is recorded as pending until the real SubagentStop
check confirms the same identity and dispatch. Before that check, it cannot affect the arbiter or redesign,
including a passing design review. The first effective implementation result automatically calls the arbiter
after the event is written, for the result's step and try while that try is current and the round is open.
A conflicting declaration remains in the report. If one real identity is
confirmed, that reviewer can still record its own verdict. Conflicting authoritative identities prevent a verdict
from taking effect. The close report distinguishes linked results, completed reviewers missing a
result, conflicts, paused, abandoned or unresolved dispatches, and legacy records without a dispatch link. These
findings are advisory. A review dispatch without a description beginning with `<step>#<try>` is unlinkable and
outside the completed-review denominator. The dispatch hook warns the caller. For an unambiguously bound reviewer
on that dispatch, the result command can still receive one explicit verdict as `review.unlinked`. The report retains
the caller's stated topic and verdict; this entry cannot drive the arbiter or the redesign hold. Deviations and unverified stops are shown as abnormal evidence, apart from
normal verification. New results need a dispatch link. A command that omits the id can still succeed when one
registered identity or completion check uniquely establishes the link. Historical unlinked events remain visible
even when later evidence identifies a role mismatch. Their decisions use the identity evidence available when the
verdict was recorded. An abandoned reviewer is outside the completed-review denominator. When a legacy result can
already be associated with the same actual reviewer, step and try, a new linked result cannot add another verdict.

The close fill reads the current lane's `EVENTS_LOG` resolved by its kernel entry point. Identical generation
spelling across lane logs creates independent registrations. A completion or result that arrives after rotation
closure is saved as a rejection in the dispatch's original lane and round with the observed round; it does not
complete the review. The observed round's close report automatically includes the rejection and names the original
round. Re-filling the original round also includes the later evidence.

Two effective implementation review failures, those with [only wording to change](#a-review-with-only-wording-to-change)
left out, return a step to design and record the result ids in `step.redesign`.
While the redesign is open, the kernel refuses implementation passes and completion, including submissions from the
executor. A qualifying design pass clears the current batch. Completion after clearance needs a fresh trusted code
review pass for the exact new commit: descended from the clearance head, or on the step's own branch. A late review confirmation can reopen a
previously completed step.

A second redesign for the same step and round waits for a manager ruling. Only `step.sh rule <id> split --into <a,b>
--reason <text>`, `step.sh rule <id> abandon --reason <text>`, or `step.sh rule <id> change-plan --plan <file>
--reason <text>` resolves that hold. A split child is registered with `step.sh add <child> --from <id> ...` and starts
under design review. In a bound round, a change-plan ruling needs a plan under a bound bundle with a matching
final `rplan accept`. With `ROTATION_BUNDLE_MODE` on, where nobody runs `rplan accept`, revise the round's own
`r<n>.plan.md` in place and rule with it: the ruling runs the mechanical check, freezes the file and records the
`rplan.accept` itself, and the round is judged by that version from then on. The revised design still needs review. A design pass alone does not release a manager hold.

A step that does such a step again under another id keeps the hold. `step.sh add <new> --from <id>` takes the place of
a step of this round that was dropped (`step.sh drop`) or ruled `abandon`, and starts under design review
with the count of redesigns of the step it replaces: the next one is the manager's to rule. Without
`--from`, an add is refused while a step of the round was returned to design and not cleared since, and the new one
has an id that extends that step's (`s27a` or `s27-redo` for `s27`; any `s27-…` once `s27` has ended), the same section of the same plan (`<file>#<section>`), or,
when one of the two names no plan, the same text. Any other step is taken as new work.

A pending manager ruling stays out of the completed count and is carried into the handoff and the next round's
queue. The kernel compares the caller with the current manager session and records the available session and agent
identifiers. The Bash hook is the subagent check for Claude, whose shell does not receive an agent identifier.
Codex uses its thread as the session. For a Claude session, the kernel can additionally reject a call when a
managed launcher supplies the subagent identifier.
For subagents, the Bash hook searches both the original text and an ANSI-C-decoded copy. For each search it
lowercases the text and retains only ASCII letters, digits, periods, underscores, slashes, hyphens and whitespace.
It allows narrowly defined read-only commands and ordinary step operations. Read-only commands may use globs,
discard stderr to `/dev/null`, or follow a literal `cd <dir> &&` prefix. Any other command with `rule` somewhere after
`step.sh` or `hardev … step`, or with `step rule`, is denied, unless the whole command has one of these forms and its
text spells no ruling: `cat > <file> <<'DOC'`, `git commit -m <text>`, `gh issue create --title <text> --body "$(cat <file>)"`,
and `hardev agent wait <id> > <file>; echo <text> >> <file>`, also with a `step.sh` verb other than `rule` in front. The
files are `.md` or `.txt`; the text is one quoted string without `$`, backquote or backslash. Text that happens to use
these words in another form is denied: write it to a file with an editing tool.
A malformed hook payload exits 1 without a denial, which Claude Code treats as nonblocking.
These checks guard against accidental invocation. An indirect command name or noun, including a glob in either
position, may escape recognition; one with `step.sh` or `hardev step` in a variable, an alias or a function is
recognised by the `rule` after it. A ruling put together from variables, `xargs` or stdin may
escape as well. Rulings in another script and direct event-log writes require separate
identity controls.

Record debug findings with `event.sh debug.result debug.step= debug.try=int: debug.cause=code|plan|env
debug.report=`.

Each suggestion is recorded once as `arbiter.suggest` under `<round>/<lane>/<step>/<plan version>/<try>/<action>`;
asking again prints the recorded line with `duplicate`. A try that once had a failing verdict never gets `pass`.

## Naming the step of a dispatch

A dispatch names the step and try it works on at the start of its description, `<step>#<try>` (`s3#2 …`); `hardev
agent launch` takes them as `--step` and `--try`, a Codex registration as `ROTATION_AGENT_STEP=<step>#<try>`
(recorded as `agent.step` and `agent.attempt`). A try is a positive number: under `require` a subagent's `#0` names no try, and `launch` and
`ROTATION_AGENT_STEP` never take 0; under `warn` a subagent's `s3#0` is recorded as step `s3`, attempt 0. Work outside any
step, such as the round's plan, a bundle page or the close, uses the reserved step `round` with the round's number
(`round#3`, `--step round --try 3`).

With `ROTATION_DISPATCH_STEP=warn` (the default) a dispatch without a step is recorded with `step` null, and only a
review is told that its verdict will be advisory. With `ROTATION_DISPATCH_STEP=require`, every dispatch of a kernel
type except a review must name its step:

- a subagent dispatch without one is refused under `ROTATION_DISPATCH_MODE=enforce` (hold `dispatch-step`); in
  observe mode it is recorded with `step` null and the hook adds a `NOTE` saying so
- `hardev agent launch` of any type but a review without `--step` and `--try` exits 2
- a Codex session's `agent_log.sh start` of anything but a reviewer without `ROTATION_AGENT_STEP` is recorded with a
  warning on stderr (a manager segment registered without `ROTATION_AGENT_TYPE` is exempt)
- a dispatch of a type the kernel does not know (`Explore`, `Plan`, a `general-purpose` call) is not checked

A review without a step is still allowed, as with `warn`: its verdict is advisory, and a design review without a step
is not counted towards `ROTATION_DESIGN_REVIEW_LIMIT`. A review never takes the step `round`: two failed reviews under
one step name hold every worker of that name, so a review of the whole round gets a step of its own (`final-review`,
say). Under `require` a subagent review named `round#<n>` is recorded as one without a step, and `launch` or a Codex
reviewer's registration under `round` is refused.

The hook's `NOTE` is one line, and it also says when a rotation type's prompt does not name the pinned kernel's role
file: start such a prompt with `Read <role_file> first`, the path `hardev agent brief <type>` prints.

## Design reviews that keep failing

With `ROTATION_DESIGN_REVIEW_LIMIT=<n>` (unset or `0`: off), when `n` design reviews (`design.review`) of one step
in a row do not pass, the kernel records a `step.redesign` with `schema: 3`, `cause: "design"`, `hold: "observe"`,
`fails: n`, `reviews` (the ids of those reviews) and `ordinal` (the how-manyth such record of the step in the round),
and the process that recorded the review prints `step <id>: <n> design reviews in a row did not pass (run <ordinal>
this round); recorded only, nothing is held` on stderr. It is a record for the operator's statistics: the step's
state, the holds and whether a verdict counts do not change, and the manager has nothing to do for it. A passing
review (design or implementation) or a manager ruling (`step.ruling`) starts the count again; reviews launched before
the ruling are not counted, and neither is a review of a step under a manager hold or closed. A design verdict
replaced by a higher `--rev` still counts as one of the `n`.

The `step.redesign` that two implementation review failures write (`schema: 2`, `hold` `design` or `manager`) has
no `cause`: a `step.redesign` without `cause` is the one the implementation reviews caused, and it is the one that
holds the step.

## Settings

These are `rotation.conf` keys, read from that file only: set in a shell they have no effect.

| setting | effect |
|---|---|
| `ROTATION_ARBITER_MODE` | `observe` (default): suggest and record; an escalation names `wouldPermit`. `enforce`: an escalation also issues its permit (`permit.issue`). `off`: nothing |
| `ROTATION_LADDER_BUDGETS` | `<action>=<n>[,…]`: that action's budget for every class |
| `ROTATION_PLAN_MODE=bundles` | escalate and debug budgets are 0 unless overridden, so a step that fails its retry goes back to the designer (`replan`); a debug suggested here is report-only (`commit: false`) |
| `ROTATION_STEP_CLASS` | `warn` (default) or `require` |
| `ROTATION_DISPATCH_STEP` | `warn` (default) or `require`: whether a dispatch must name its step ([above](#naming-the-step-of-a-dispatch)) |
| `ROTATION_DESIGN_REVIEW_LIMIT` | unset or `0` (default): off; `n`: record `n` design review failures of a step in a row ([above](#design-reviews-that-keep-failing)) |

The arbiter runs after `step.sh done|fail`, after every `adapter_run.sh` run (on the steps the run covers), and after
`review.result` / `debug.result`. Its failure never changes the exit code of the command that called it. In
`observe` every `ARBITER` line ends with `(observe: recorded, no action asked)`.
