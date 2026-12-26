# shellcheck shell=bash
# code <step> <reviewer> <verdict> <path,path>: a code review of files that are in no commit, at the current HEAD
code() { local step=$1 who=$2 result=$3 files=$4; shift 4; verdict review "$step" "$who" "$result" review.sha=HEAD "review.files=list:$files" "$@"; }
# cleared <step> <path>: two failed reviews of <path>, the second of content "two", then a design clearance
cleared() {
  new_step "$1"
  echo one > "$REPO/$2"
  recorded "$BACKEND: $1: first failed review" code "$1" "$1-f1" fail "$2"
  echo two > "$REPO/$2"
  recorded "$BACKEND: $1: second failed review" code "$1" "$1-f2" fail "$2"
  recorded "$BACKEND: $1: design clearance" verdict design "$1" "$1-d" pass
}
next_round() {
  run bash "$BIN/event.sh" rotation.end "next=$1" trigger=hook >/dev/null || eq "$BACKEND: round $1" fail ok
  printf '%s\n' "$1" > "$STATE/rotation.current"
}
same='same content as in a review recorded before'

review_files_cases() {
  mkdir -p "$STATE" "$REPO/.claude/rotation" "$REPO/job"
  printf 'r-files\n' > "$STATE/rotation.current"
  : > "$TMP/conf"
  (cd "$REPO" && printf '.claude/\njob/\n' > .gitignore && echo a > a && "$VCS" add .gitignore a \
    && "$VCS" commit -m 'chore: seed') >/dev/null 2>&1
  run bash "$BIN/manager_log.sh" start >/dev/null || { eq "$BACKEND: manager log" fail ok; return; }

  same_commit_cases
  recorded_commit_cases
  listing_cases
  put_back_cases
  moved_and_more_cases
  several_lists_cases
  directory_cases
  link_cases
  unreadable_cases
  later_commit_cases
  missing_baseline_cases
  old_name_cases
  never_reviewed_cases
  replaced_step_cases
  lineage_cases
  reused_split_id_cases
  reused_parent_id_cases
}

same_commit_cases() {
  local f=job/build.sh
  cleared job $f
  denied "$BACKEND: a new review of the content reviewed last is refused after clearance" "$same" code job same-last pass $f
  echo one > "$REPO/$f"
  denied "$BACKEND: a new review of content an earlier review failed is refused after clearance" "$same" code job same-first pass $f
  mv "$REPO/$f" "$REPO/job/moved.sh"
  denied "$BACKEND: the same content at another path is refused" "$same" code job same-moved pass job/moved.sh
  mv "$REPO/job/moved.sh" "$REPO/$f"
  echo three > "$REPO/$f"
  denied "$BACKEND: without review.files the old commit is still refused" 'commit after' verdict review job bare pass review.sha=HEAD
  denied "$BACKEND: no completion before the new review" 'fresh code review pass' step_cmd done job HEAD
  recorded "$BACKEND: a review of changed files at the same commit is recorded after clearance" code job new pass $f
  echo four > "$REPO/$f"
  denied "$BACKEND: files changed after the pass cannot complete the step" 'changed after their code review' step_cmd done job HEAD
  echo three > "$REPO/$f"
  recorded "$BACKEND: the reviewed content completes the step" quiet step_cmd done job HEAD
}
quiet() { "$@" >/dev/null 2>&1; }

# the reviewed commit is a descendant of the round's head, and was recorded before the clearance
recorded_commit_cases() {
  local f=job/side.sh side seed main
  main=$("$VCS" -C "$REPO" rev-parse --abbrev-ref HEAD)
  seed=$("$VCS" -C "$REPO" rev-parse HEAD)
  (cd "$REPO" && "$VCS" checkout -b side && echo b > b && "$VCS" add b && "$VCS" commit -m 'chore: side') >/dev/null 2>&1
  side=$("$VCS" -C "$REPO" rev-parse HEAD)
  (cd "$REPO" && "$VCS" checkout "$main") >/dev/null 2>&1
  eq "$BACKEND: the side commit is not the round's head" "$([ "$side" != "$seed" ] && "$VCS" -C "$REPO" rev-parse HEAD)" "$seed"
  new_step side
  echo one > "$REPO/$f"
  recorded "$BACKEND: side: first failed review" verdict review side s-f1 fail "review.sha=$side" review.files=list:$f
  recorded "$BACKEND: side: second failed review" verdict review side s-f2 fail "review.sha=$side" review.files=list:$f
  run bash "$BIN/event.sh" agent.start agent.name=s-old agent.id=s-old agent.role=reviewer agent.review.dispatch=s-old \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=side agent.review.attempt=int:1 >/dev/null
  recorded "$BACKEND: side: design clearance" verdict design side s-d pass
  denied "$BACKEND: a recorded commit without review.files is refused" 'already recorded before' verdict review side s-bare pass "review.sha=$side"
  denied "$BACKEND: a recorded commit with the same content is refused" "$same" verdict review side s-same pass "review.sha=$side" review.files=list:$f
  echo two > "$REPO/$f"
  denied "$BACKEND: a reviewer dispatched before clearance cannot pass changed files" 'dispatch predates' \
    run bash "$BIN/event.sh" review.result review.step=side review.try=int:1 review.reviewer=s-old review.dispatch=s-old \
    review.verdict=pass review.points=int:0 "review.sha=$side" review.files=list:$f
  recorded "$BACKEND: a recorded commit with changed files is recorded" verdict review side s-new pass "review.sha=$side" review.files=list:$f
  recorded "$BACKEND: that commit completes the step" quiet step_cmd done side "$side"
}

listing_cases() {
  mkdir -p "$REPO/job/dir"
  echo x > "$REPO/job/dir/x"
  cleared listing job/listed
  echo three > "$REPO/job/other"
  denied "$BACKEND: an earlier file that still exists cannot be left out" 'leaves out job/listed' code listing l-out pass job/other
  denied "$BACKEND: one more file does not make the old content new" "$same" code listing l-more pass job/listed,job/other
  denied "$BACKEND: a missing file is refused" 'no file or directory job/none' code listing l-none pass job/none
  denied "$BACKEND: a file of the commit is refused" 'is in the reviewed commit' code listing l-tracked pass a
  denied "$BACKEND: the whole project is refused" 'holds the whole project' code listing l-root pass .
  denied "$BACKEND: review.files must be a list" 'is a list of paths' verdict review listing l-str pass review.sha=HEAD review.files=job/listed
  denied "$BACKEND: the kernel's mark cannot be supplied" 'assigned by the kernel' code listing l-basis pass job/listed review.contentBasis=x
  new_step below
  (cd "$REPO/job" && env -u ROTATION_PROJECT_DIR -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" \
    ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null bash "$BIN/event.sh" agent.start agent.name=below agent.id=below \
    agent.role=reviewer agent.review.dispatch=below agent.review.family=codex agent.review.type=reviewer \
    agent.review.step=below agent.review.attempt=int:1 >/dev/null 2>&1
   env -u ROTATION_PROJECT_DIR -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" \
    ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null bash "$BIN/event.sh" review.result review.step=below \
    review.try=int:1 review.reviewer=below review.dispatch=below review.verdict=fail review.points=int:1 review.sha=HEAD \
    review.files=list:job/listed >/dev/null 2>&1)
  eq "$BACKEND: paths are read from the project directory, called from below it" "$?" 0
  new_step dir
  recorded "$BACKEND: a failed review of a directory" code dir dir-f1 fail job/dir
  recorded "$BACKEND: a second one" code dir dir-f2 fail "$REPO/job/dir"
  recorded "$BACKEND: dir: design clearance" verdict design dir dir-d pass
  denied "$BACKEND: an unchanged directory is refused" "$same" code dir dir-same pass ./job/dir
  echo y > "$REPO/job/dir/y"
  recorded "$BACKEND: a file added to the directory is a change" code dir dir-new pass job/dir
}

put_back_cases() {
  new_step back
  echo ok > "$REPO/job/back-a"
  echo bad > "$REPO/job/back-b"
  recorded "$BACKEND: back: first failed review" code back k-f1 fail job/back-a,job/back-b
  recorded "$BACKEND: back: second failed review" code back k-f2 fail job/back-a,job/back-b
  recorded "$BACKEND: back: design clearance" verdict design back k-d pass
  mv "$REPO/job/back-b" "$TMP/back-b"
  recorded "$BACKEND: a removed file is a change" code back k-new pass job/back-a
  mv "$TMP/back-b" "$REPO/job/back-b"
  denied "$BACKEND: a failed file put back after the pass cannot complete the step" 'job/back-b is not in the pass' step_cmd done back HEAD
  rm "$REPO/job/back-b"
  recorded "$BACKEND: without it the step completes" quiet step_cmd done back HEAD
}

# failed_twice <step> <path,path>: two failed reviews of the files as they are, then a design clearance
failed_twice() {
  new_step "$1"
  recorded "$BACKEND: $1: first failed review" code "$1" "$1-f1" fail "$2"
  recorded "$BACKEND: $1: second failed review" code "$1" "$1-f2" fail "$2"
  recorded "$BACKEND: $1: design clearance" verdict design "$1" "$1-d" pass
}

# trade <path> <path>: two files swap names
trade() { mv "$REPO/$1" "$REPO/job/trade" && mv "$REPO/$2" "$REPO/$1" && mv "$REPO/job/trade" "$REPO/$2"; }

# old content under other names stays old when the list also gains a file
moved_and_more_cases() {
  echo unrelated > "$REPO/job/more"
  echo one > "$REPO/job/sw-a"
  echo two > "$REPO/job/sw-b"
  failed_twice swap job/sw-a,job/sw-b
  trade job/sw-a job/sw-b
  denied "$BACKEND: two named files that swap names are no change" "$same" code swap sw-1 pass job/sw-a,job/sw-b
  denied "$BACKEND: nor with one more file" "$same" code swap sw-2 pass job/sw-a,job/sw-b,job/more
  cp "$REPO/job/sw-a" "$REPO/job/sw-copy"
  denied "$BACKEND: nor with a copy of one of them" "$same" code swap sw-3 pass job/sw-a,job/sw-b,job/sw-copy
  denied "$BACKEND: swapped files do not complete the step" 'fresh code review pass' step_cmd done swap HEAD
  echo fixed > "$REPO/job/sw-b"
  recorded "$BACKEND: an edit after the swap is a change" code swap sw-4 pass job/sw-a,job/sw-b,job/more
  recorded "$BACKEND: swap: the step completes" quiet step_cmd done swap HEAD

  echo one > "$REPO/job/re-c"
  echo two > "$REPO/job/re-new"
  failed_twice renamed job/re-c,job/re-new
  mv "$REPO/job/re-c" "$REPO/job/re-c.old"
  mv "$REPO/job/re-new" "$REPO/job/re-c"
  denied "$BACKEND: a file that takes the name of a renamed one is no change" "$same" code renamed re-1 pass job/re-c,job/re-c.old
  denied "$BACKEND: nor with one more file" "$same" code renamed re-2 pass job/re-c,job/re-c.old,job/more
  denied "$BACKEND: renamed files do not complete the step" 'fresh code review pass' step_cmd done renamed HEAD

  mkdir "$REPO/job/rd"
  echo one > "$REPO/job/rd/a"
  failed_twice rdir job/rd
  mv "$REPO/job/rd/a" "$REPO/job/rd/b"
  cp "$REPO/job/rd/b" "$REPO/job/rd-copy"
  denied "$BACKEND: a rename in a directory and a copy outside it are no change" "$same" code rdir rd-1 pass job/rd,job/rd-copy
  cp "$REPO/job/rd/b" "$REPO/job/rd/a"
  recorded "$BACKEND: a copy added in the directory is a change" code rdir rd-2 pass job/rd
}

# the reviews before the clearance did not all name the same files
several_lists_cases() {
  echo p > "$REPO/job/l-p"
  echo q > "$REPO/job/l-q"
  new_step wider
  recorded "$BACKEND: wider: first failed review" code wider w-f1 fail job/l-p
  recorded "$BACKEND: wider: second failed review names one more file" code wider w-f2 fail job/l-p,job/l-q
  recorded "$BACKEND: wider: design clearance" verdict design wider w-d pass
  denied "$BACKEND: wider: unchanged files are refused" "$same" code wider w-1 pass job/l-p,job/l-q
  echo q2 > "$REPO/job/l-q"
  recorded "$BACKEND: an edit of the file only the later review named is a change" code wider w-2 pass job/l-p,job/l-q
  recorded "$BACKEND: wider: the step completes" quiet step_cmd done wider HEAD

  new_step apart
  recorded "$BACKEND: apart: first failed review" code apart a-f1 fail job/l-p
  recorded "$BACKEND: apart: second failed review names another file" code apart a-f2 fail job/l-q
  recorded "$BACKEND: apart: design clearance" verdict design apart a-d pass
  denied "$BACKEND: files reviewed apart are no change together" "$same" code apart a-1 pass job/l-p,job/l-q
  trade job/l-p job/l-q
  denied "$BACKEND: nor when they swap names" "$same" code apart a-2 pass job/l-p,job/l-q

  mkdir "$REPO/job/lib"
  echo a > "$REPO/job/lib/a"
  echo b > "$REPO/job/lib/b"
  new_step restored
  recorded "$BACKEND: restored: first failed review" code restored r-f1 fail job/lib
  rm "$REPO/job/lib/b"
  echo a2 > "$REPO/job/lib/a"
  recorded "$BACKEND: restored: second failed review" code restored r-f2 fail job/lib
  recorded "$BACKEND: restored: design clearance" verdict design restored r-d pass
  echo b > "$REPO/job/lib/b"
  recorded "$BACKEND: a removed file put back beside an edited one is a change" code restored r-1 pass job/lib
}

directory_cases() {
  echo in > "$REPO/job/into.sh"
  failed_twice into job/into.sh
  mkdir "$REPO/job/nd"
  mv "$REPO/job/into.sh" "$REPO/job/nd/into.sh"
  denied "$BACKEND: a file moved into a named directory is no change" "$same" code into into-dir pass job/nd

  mkdir "$REPO/job/tree"
  echo p > "$REPO/job/tree/p"
  echo q > "$REPO/job/tree/q"
  failed_twice tree job/tree
  mv "$REPO/job/tree/p" "$REPO/job/tree/r"
  denied "$BACKEND: a file renamed in a named directory is no change" "$same" code tree tree-ren pass job/tree
  mv "$REPO/job/tree/q" "$REPO/job/tree/p"
  mv "$REPO/job/tree/r" "$REPO/job/tree/q"
  denied "$BACKEND: two files that swap names are no change" "$same" code tree tree-swap pass job/tree
  mv "$REPO/job/tree" "$REPO/job/tree2"
  denied "$BACKEND: a renamed directory whose files are named is no change" "$same" code tree tree-files pass job/tree2/p,job/tree2/q
  mv "$REPO/job/tree2" "$REPO/job/tree"
  echo p2 > "$REPO/job/tree/p"
  echo new > "$REPO/job/tree/new"
  denied "$BACKEND: a new file of a directory reviewed before cannot be left out" 'leaves out job/tree/new' code tree tree-out pass job/tree/p,job/tree/q
  recorded "$BACKEND: a file changed in the directory is a change" code tree tree-new pass job/tree
  echo late > "$REPO/job/tree/late"
  denied "$BACKEND: a file added to the directory after the pass blocks completion" 'job/tree/late is not in the pass' step_cmd done tree HEAD
  rm "$REPO/job/tree/late"
  recorded "$BACKEND: the reviewed directory completes the step" quiet step_cmd done tree HEAD
}

link_cases() {
  mkdir -p "$REPO/job/real" "$REPO/job/linked"
  echo one > "$REPO/job/real/x"
  ln -s ../real "$REPO/job/linked/lib"
  failed_twice linked job/linked
  echo two > "$REPO/job/real/x"
  recorded "$BACKEND: a change behind a linked directory is a change" code linked linked-new pass job/linked
  echo three > "$REPO/job/real/x"
  denied "$BACKEND: a change behind it after the pass blocks completion" 'changed after their code review pass: job/linked/lib/x' step_cmd done linked HEAD
  echo two > "$REPO/job/real/x"
  recorded "$BACKEND: the reviewed content behind it completes the step" quiet step_cmd done linked HEAD
  new_step links
  ln -s .. "$REPO/job/linked/loop"
  denied "$BACKEND: a link back to its directory is refused" 'links back to a directory' code links links-loop fail job/linked
  rm "$REPO/job/linked/loop"
  ln -s ../a "$REPO/job/to-a"
  denied "$BACKEND: a link to a file of the commit is refused" 'is in the reviewed commit' code links links-a fail job/to-a
  mv "$REPO/job/to-a" "$REPO/job/linked/to-a"
  ln -sf ../../a "$REPO/job/linked/to-a"
  denied "$BACKEND: so is one in a named directory" 'leads to a file of the reviewed commit' code links links-b fail job/linked
  rm "$REPO/job/linked/to-a"
  ln -s nowhere "$REPO/job/linked/broken"
  recorded "$BACKEND: a link that leads nowhere is recorded" code links links-broken fail job/linked
  if [ -e "$REPO/A" ]; then
    denied "$BACKEND: another spelling of a file of the commit is refused" 'is in the reviewed commit' code links links-case fail A
    cleared spelled job/spelled
    mv "$REPO/job/spelled" "$REPO/job/SPELLED"
    denied "$BACKEND: a file whose name only changed case is no change" "$same" code spelled spelled-1 pass job/SPELLED
    echo three > "$REPO/job/SPELLED"
    recorded "$BACKEND: with an edit it is" code spelled spelled-2 pass job/SPELLED
    recorded "$BACKEND: and it completes the step" quiet step_cmd done spelled HEAD
  fi
}

unreadable_cases() {
  new_step odd
  mkdir -p "$REPO/job/odd/sub"
  echo x > "$REPO/job/odd/sub/x"
  mkfifo "$REPO/job/odd/pipe"
  denied "$BACKEND: a pipe in a named directory is refused" 'neither a file nor a directory' bounded code odd odd-pipe fail job/odd
  rm "$REPO/job/odd/pipe"
  mkdir "$REPO/job/empty" "$REPO/job/many"
  denied "$BACKEND: a directory with no file is refused" 'hold no file' code odd odd-empty fail job/empty
  (cd "$REPO/job/many" && seq -f 'file-%05.0f' 1 1500 | xargs touch)
  denied "$BACKEND: more files than an event can hold are refused" 'too many files' code odd odd-many fail job/many
  new_step grown
  mkdir "$REPO/job/grown"
  echo one > "$REPO/job/grown/x"
  recorded "$BACKEND: grown: first failed review" code grown g-f1 fail job/grown
  recorded "$BACKEND: grown: second failed review" code grown g-f2 fail job/grown
  recorded "$BACKEND: grown: design clearance" verdict design grown g-d pass
  echo two > "$REPO/job/grown/x"
  mv "$REPO/job/many" "$REPO/job/grown/logs"
  denied "$BACKEND: a directory that filled up since says what to do" 'take out logs' code grown g-1 pass job/grown/x
  mv "$REPO/job/grown/logs" "$REPO/job/many"
  recorded "$BACKEND: with the other files moved out it is recorded" code grown g-2 pass job/grown/x
  rm "$REPO/job/grown/x"
  mkfifo "$REPO/job/grown/x"
  denied "$BACKEND: a pipe in place of a reviewed file blocks completion" 'not a regular file' bounded step_cmd done grown HEAD
  new_step listed
  recorded "$BACKEND: a list near the limit is recorded" code listed listed-many fail \
    "$(cd "$REPO" && seq -f 'job/many/file-%05.0f' 1 540 | paste -sd, -)"
  if [ "$(id -u)" -eq 0 ]; then skip=$((skip + 1)); echo "SKIP $BACKEND: root reads every file"; return; fi
  chmod 0 "$REPO/job/odd/sub"
  denied "$BACKEND: an unreadable directory is refused by name" 'cannot read' code odd odd-dir fail job/odd
  chmod 755 "$REPO/job/odd/sub"
  chmod 0 "$REPO/job/odd/sub/x"
  denied "$BACKEND: an unreadable file is refused by name" 'cannot read' code odd odd-file fail job/odd
  chmod 644 "$REPO/job/odd/sub/x"
}

commit_file() { (cd "$REPO" && "$VCS" add -f "$1" && "$VCS" commit -m "chore: $1") >/dev/null 2>&1 || eq "$BACKEND: commit $1" fail ok; }

later_commit_cases() {
  new_step mixed
  echo f > "$REPO/job/mixed-f"
  echo bad > "$REPO/job/mixed-g"
  recorded "$BACKEND: mixed: first failed review" code mixed m-f1 fail job/mixed-f,job/mixed-g
  commit_file job/mixed-f
  recorded "$BACKEND: mixed: second failed review, one file now committed" code mixed m-f2 fail job/mixed-g
  recorded "$BACKEND: mixed: design clearance" verdict design mixed m-d pass
  denied "$BACKEND: the uncommitted file unchanged is refused" "$same" code mixed m-same pass job/mixed-g
  echo good > "$REPO/job/mixed-g"
  recorded "$BACKEND: a file committed since its review need not be named" code mixed m-new pass job/mixed-g
  recorded "$BACKEND: mixed: the step completes" quiet step_cmd done mixed HEAD

  new_step traded
  echo same > "$REPO/job/t-f"
  echo same > "$REPO/job/t-g"
  echo other > "$REPO/job/t-h"
  recorded "$BACKEND: traded: first failed review" code traded t-f1 fail job/t-f,job/t-g,job/t-h
  recorded "$BACKEND: traded: second failed review" code traded t-f2 fail job/t-f,job/t-g,job/t-h
  commit_file job/t-f
  recorded "$BACKEND: traded: design clearance" verdict design traded t-d pass
  denied "$BACKEND: a committed file is no change of an equal one" "$same" code traded t-1 pass job/t-g,job/t-h
  trade job/t-f job/t-h
  denied "$BACKEND: nor when a file trades names with it" "$same" code traded t-2 pass job/t-g,job/t-h

  cleared after job/after
  echo c > "$REPO/c"
  commit_file c
  recorded "$BACKEND: a commit after the clearance counts with unchanged files" code after after-new pass job/after
  echo worse > "$REPO/job/after"
  denied "$BACKEND: files named in that pass still may not change after it" 'changed after their code review' step_cmd done after HEAD
  recorded "$BACKEND: a further pass without review.files" verdict review after after-bare pass review.sha=HEAD
  denied "$BACKEND: does not lift that check" 'changed after their code review' step_cmd done after HEAD
  recorded "$BACKEND: a pass that names the files again" code after after-again pass job/after
  recorded "$BACKEND: does" quiet step_cmd done after HEAD
}

missing_baseline_cases() {
  new_step blind
  echo one > "$REPO/job/blind"
  recorded "$BACKEND: blind: first failed review" verdict review blind b-f1 fail review.sha=HEAD
  recorded "$BACKEND: blind: second failed review" verdict review blind b-f2 fail review.sha=HEAD
  recorded "$BACKEND: blind: design clearance" verdict design blind b-d pass
  denied "$BACKEND: with no content recorded before clearance a change is not shown" 'review.filesChanged=<what changed' code blind b-new pass job/blind
  denied "$BACKEND: the statement needs the files" 'names review.files' again blind b-new pass "$stated"
  denied "$BACKEND: and words" 'says in words' again blind b-new pass review.files=list:job/blind 'review.filesChanged= '
  denied "$BACKEND: and a pass" 'goes with a pass' again blind b-new fail review.files=list:job/blind "$stated"
  recorded "$BACKEND: the refused pass is recorded with a statement of the change" again blind b-new pass review.files=list:job/blind "$stated"
  eq "$BACKEND: the event keeps the statement" "$(tail -1 "$STATE/events.jsonl" | python3 -c 'import json,sys; print(json.load(sys.stdin)["review"].get("filesChanged"))')" "${stated#*=}"
  echo two > "$REPO/job/blind"
  denied "$BACKEND: files changed after that pass cannot complete the step" 'changed after their code review' step_cmd done blind HEAD
  echo one > "$REPO/job/blind"
  recorded "$BACKEND: blind: the step completes" quiet step_cmd done blind HEAD

  new_step half
  echo one > "$REPO/job/half"
  recorded "$BACKEND: half: first failed review records the content" code half ha-f1 fail job/half
  recorded "$BACKEND: half: second failed review does not" verdict review half ha-f2 fail review.sha=HEAD
  recorded "$BACKEND: half: design clearance" verdict design half ha-d pass
  denied "$BACKEND: a statement does not pass content an earlier review recorded" "$same" code half ha-same pass job/half "$stated"
  echo two > "$REPO/job/half"
  recorded "$BACKEND: with other content it does" code half ha-new pass job/half "$stated"

  new_step open
  denied "$BACKEND: no statement without a design clearance" 'has no design clearance' code open o-1 pass job/half "$stated"
  cleared known job/known
  denied "$BACKEND: no statement where the kernel compares" 'does not apply' code known kn-same pass job/known "$stated"
  echo k > "$REPO/k"
  commit_file k
  denied "$BACKEND: no statement on a new commit" 'is a new one' code known kn-new pass job/known "$stated"
}
# old_names <step>: its reviews as a kernel before 2.10.3 stored them, the names in review.files and no content
old_names() {
  python3 - "$STATE/events.jsonl" "$1" <<'PY'
import json, sys
path, step = sys.argv[1:]
rows = [json.loads(line) for line in open(path, encoding="utf-8")]
for row in rows:
    review = row.get("review")
    if row["kind"] == "review.result" and review["step"] == step and "fileRoots" in review:
        review["files"] = review.pop("fileRoots")
with open(path, "w", encoding="utf-8") as out:
    out.writelines(json.dumps(row) + "\n" for row in rows)
PY
}

# the names an older kernel kept are paths a pass must cover
old_name_cases() {
  new_step names
  echo one > "$REPO/job/n-old"
  echo other > "$REPO/job/n-other"
  recorded "$BACKEND: names: first failed review" verdict review names n-f1 fail review.sha=HEAD
  recorded "$BACKEND: names: second failed review" code names n-f2 fail job/n-old
  old_names names
  recorded "$BACKEND: names: design clearance" verdict design names n-d pass
  denied "$BACKEND: a file an old review only named cannot be left out" 'leaves out job/n-old' code names n-1 pass job/n-other
  denied "$BACKEND: nor with a statement" 'leaves out job/n-old' code names n-2 pass job/n-other "$stated"
  denied "$BACKEND: named, it still needs the statement" 'review.filesChanged=<what changed' code names n-3 pass job/n-old,job/n-other
  echo n > "$REPO/n"
  commit_file n
  denied "$BACKEND: nor can it be left out on a new commit" 'leaves out job/n-old' code names n-4 pass job/n-other
  recorded "$BACKEND: a pass that names it is recorded" code names n-5 pass job/n-old,job/n-other
  recorded "$BACKEND: names: the step completes" quiet step_cmd done names HEAD

  new_step whole
  recorded "$BACKEND: whole: first failed review" code whole wh-f1 fail job/n-old
  recorded "$BACKEND: whole: second failed review" code whole wh-f2 fail job/n-old
  old_names whole
  python3 - "$STATE/events.jsonl" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
at = text.rindex('"files": ["job/n-old"]')
open(path, "w", encoding="utf-8").write(text[:at] + text[at:].replace('["job/n-old"]', '["."]', 1))
PY
  recorded "$BACKEND: whole: design clearance" verdict design whole wh-d pass
  recorded "$BACKEND: an old review that named the whole project asks for no more" code whole wh-1 pass job/n-old "$stated"
}

never_reviewed_cases() {
  new_step fresh
  recorded "$BACKEND: fresh: the step is dropped unreviewed" quiet step_cmd drop fresh another way
  recorded "$BACKEND: fresh-b takes its place" quiet step_cmd add fresh-b --class general --from fresh work
  recorded "$BACKEND: fresh-b: design clearance" verdict design fresh-b fr-d pass
  echo one > "$REPO/job/fresh"
  denied "$BACKEND: without any earlier review the refusal says so" 'no code review of this step is recorded' code fresh-b fr-1 pass job/fresh
  eq "$BACKEND: and speaks of no such review" "$(again fresh-b fr-1 pass review.files=list:job/fresh | grep -c 'that review')" 0
  recorded "$BACKEND: the statement passes it" again fresh-b fr-1 pass review.files=list:job/fresh "$stated"
  recorded "$BACKEND: fresh-b: the step completes" quiet step_cmd done fresh-b HEAD
}
stated='review.filesChanged=quotes the path; the failed version did not'
# again <step> <reviewer> <pass|fail> [key=value ...]: another result of a reviewer that is registered already
again() {
  local step=$1 who=$2 result=$3
  shift 3
  run bash "$BIN/event.sh" review.result "review.step=$step" review.try=int:1 "review.reviewer=$who" "review.dispatch=$who" \
    "review.verdict=$result" review.points=int:0 review.sha=HEAD "$@" 2>&1
}
