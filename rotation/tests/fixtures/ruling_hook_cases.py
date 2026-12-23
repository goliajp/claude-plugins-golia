"""Check the Bash matcher and send each case through the actual ruling hook."""

import json
from pathlib import Path
import subprocess
import sys


bin_dir = Path(sys.argv[1]).resolve()
rules = json.loads((bin_dir.parent / "hooks" / "hooks.json").read_text())["hooks"]["PreToolUse"]
hooks = [hook for rule in rules if rule["matcher"] == "Bash" for hook in rule["hooks"]]
assert len(hooks) == 2
assert all("if" not in hook and hook["timeout"] == 10 for hook in hooks)
[ruling_hook] = [hook for hook in hooks if "/ruling_hook.sh" in hook["command"]]
invocation = ruling_hook["command"].replace("${CLAUDE_PLUGIN_ROOT}", str(bin_dir.parent))
ruling = "hardev step rule s1 abandon --reason x"
former_bundle_denials = (
    "hardev bundle revise b --basis more --rounds 9",
    'V=revise; hardev bundle "$V" b --rounds 9',
    "hardev --project . manager verify --rid r-100-aaaa 1=pass",
    "bash bin/manager_log.sh verify --rid r-100-aaaa 1=pass",
    "hardev event add manager.verify manager.rid=r-100-aaaa",
    "hardev --project . round bind --none close-only reason",
    "bash bin/bundle.sh revise b --basis more --rounds 9",
    "hardev lane accept lane/biz/r-100-ffff --replaces lane/biz/r-99-aaaa --rid r-101-eeee",
)
refused = (
    ruling,
    "hardev step [r]ule s1 abandon --reason x",
    "bash step.sh ru[l]e s1 abandon --reason x",
    "hardev step r*e s1 abandon --reason x",
    "hardev step r?le s1 x > /tmp/o",
    "hardev step r?le s1 x 2>&1",
    "hardev step r?le s1 x &",
    "hardev step 'r?le' s1 x 'unterminated",
    "cd docs && hardev --lane main step r*e s1 abandon --reason x",
    "bash .claude/rotation/step.sh rule s1 abandon --reason x",
    "bash .claude/rotation/event.sh step.ruling step.id=s1",
    'hardev st""ep rule s1 abandon --reason x',
    'hardev event add step.rul""ing step.id=s1',
    'hardev event add "step".ruling step.id=s1',
    r"hardev step r\ule s1 abandon --reason x",
    r"hardev step $'\x72ule' s1 abandon --reason x",
    r"hardev step $'\162ule' s1 abandon --reason x",
    "bash bin/Step.sh rule s1 abandon --reason x",
    'hardev step ru$""le s1 abandon --reason x',
    "hardev step ru$()le s1 abandon --reason x",
    "hardev step ru``le s1 abandon --reason x",
    r"grep 'x$' f; hardev step rul\e s1 abandon --reason 'fixture'",
    r"hardev event add step.ruli\ng step.id=s1",
    r"hardev st\ep rule s1 abandon --reason x",
    "hardev step r{u,}le s1 abandon --reason x",
    "hardev event add step.ruling step.id=s1",
    "hardev --project . step rule held abandon --reason x",
    "hardev step -- rule held abandon --reason x",
    "hardev --project 'a b' step rule held abandon --reason x > out.txt",
    "bash step.sh  rule held abandon --reason x > out.txt",
    "hardev --lane main event add step.ruling step.id=s1",
    "FOO=1 " + ruling,
    "S=.claude/rotation/step.sh; bash $S rule s1 abandon --reason x",
    'x=step.sh\nbash "$x" rule s1 split --into a,b --reason x',
    "for s in step.sh; do bash .claude/rotation/$s rule s1 change-plan --plan p; done",
    "h='hardev step'; $h rule s1 abandon --reason x",
    "alias s='hardev step'; s rule s1 abandon --reason x",
    's() { hardev step "$@"; }; s rule s1 abandon --reason x',
    's() { bash .claude/rotation/step.sh "$@"; }; s rule s1 abandon --reason x',
    "S=step; hardev $S rule s1 abandon --reason x",
    'set -- hardev step; "$@" rule s1 abandon --reason x',
    """python3 -c 'import subprocess; subprocess.run(["bash","step.sh"] + ["rule", "s1", "abandon"])'""",
    """bash -c 'bash step.sh "$0" s1 abandon --reason x' rule""",
    "printf 'hardev step %s s1 abandon --reason x' rule | sh",
    f'bash "{bin_dir}/step.sh" rule held abandon --reason x',
    "hardev step --lane=main rule held abandon --reason x",
    "true && " + ruling,
    f'out="$({ruling})"',
    f'out=`{ruling}`',
    f"sh -c '{ruling}'",
    f"bash -lc '{ruling}'",
    f"bash <<< '{ruling}'",
    f"echo '{ruling}' | sh",
    f"cat <<'DOC'\n{ruling}\nDOC",
    f"cat it's\n{ruling}",
    f"printf %s $'can\\'t'\n{ruling}",
    *(f"{prefix} {ruling}" for prefix in ("exec", "env -i", "timeout 60", "nohup", "time -p", "xargs")),
    f"{{ {ruling}; }}",
    f"if false; then true; else {ruling}; fi",
    f"> result.txt {ruling}",
    "har\\\ndev st\\\nep ru\\\nle s1 abandon --reason x",
    "H=hardev; $H step rule s1 abandon --reason x",
    "$H step rule s1 abandon --reason x",
    f'cat "$({ruling})"',
    "cat step.ruling > notes.txt",
    "cat step.ruling <(bash script.sh)",
    "sed -n 'w step.ruling' events.jsonl",
    "sed -n '1e touch step.ruling' events.jsonl",
    """awk 'BEGIN {system("touch step.ruling")}'""",
    "awk -f step.ruling events.jsonl",
    "rg --pre=step.ruling event",
    "rg --hostname-bin step.ruling event",
    "hardev step r*e s1 x > /tmp/o",
    "x=$(hardev --lane biz step r* s1)",
    "h=hardev; $h step r*e s1 abandon --reason x",
    "R=rule; hardev step $R s1 abandon --reason x",
    'set -- rule s1 abandon --reason x; hardev step "$@"',
    'read -r R; hardev step "$R" s1 abandon --reason x',
    "git diff --output=step.ruling",
    "git show --ext-diff step.ruling",
    "less -ostep.ruling events.jsonl",
    'S=.claude/rotation/step.sh; bash $S rule s1 --reason "no longer needed" abandon',
    "S=.claude/rotation/step.sh; bash $S rule --reason x s1 abandon",
    'S=.claude/rotation/step.sh\nbash "$S" rule s1 --into a,b split --reason x',
    "S=.claude/rotation/step.sh; bash $S rule $I $A --reason x",
    'S=.claude/rotation/step.sh; bash ${S} rule s1 "$A" --reason x',
    "S=.claude/rotation/step.sh; bash $S rule $ARGS",
    'H="hardev step"; $H rule s1 --plan p#x change-plan --reason x',
    "H=hardev; $H step rule --reason x s1 abandon",
    "bash step.sh 2>&1 rule s1 --reason x abandon",
    # what writes a text down is let through only as a whole, and with no ruling in the text
    "git commit -m 'docs: the next step, no rule changes'; S=step.sh; bash $S rule s1 --reason x abandon",
    "git commit -m 'hardev next step: no rule' && bash x.sh",
    "git commit -m \"hardev next step: $(bash x.sh) rule\"",
    "cat > notes.md <<'DOC'\nhardev next names a step\nDOC\nbash x.sh rule\nDOC",
    "cat > notes.md <<'DOC'\nhardev next names a step now\\\nDOC\nbash x.sh rule\nDOC",
    "cat > notes.md <<DOC\nhardev next names one step; a rule\nDOC",
    "cat > run.sh <<'DOC'\nhardev next names one step; a rule\nDOC",
    "cat > notes.md <<'DOC'\nhardev step rule s1 --reason x\nDOC",
    "cat > notes.md <<'DOC'\nhardev step; rule s1 --reason x abandon\nDOC",
    "gh issue create --title 'the step rule text' --body \"$(bash x.sh)\"",
    "bash step.sh done s1 abc > out.txt; echo 'a rule' | sh",
    "bash step.sh rule s1 abandon > out.txt; echo 'a rule' >> notes.md",
)
# where the program stands and how the ruling after it is spelled, each with each
programs = (
    "bash .claude/rotation/step.sh", "hardev step", "hardev --project /p step", "S=.claude/rotation/step.sh; bash $S",
    'S=.claude/rotation/step.sh\nbash "$S"', 'H="hardev step"; $H', "H=hardev; $H step", "H=hardev; $H --lane biz step",
    "H=hardev; $H --lane=biz step", 'H="hardev step"; $H --', 'H="hardev --lane biz"; $H step',
    's() { bash .claude/rotation/step.sh "$@"; }; s', 's() { hardev step "$@"; }; s', "alias s='hardev step'; s",
    "alias s='bash step.sh'\ns", 'C=(hardev step); ${C[@]}', "C=(bash step.sh); ${C[*]}", "bash ${S:-step.sh}",
    "D=.claude/rotation; bash $D/step.sh", 'D=.claude/rotation/; bash "$D"step.sh', "P=step.sh; bash .claude/rotation/$P",
    "bash step.sh 2>&1", "hardev step >out.txt", "hardev step 2> out.txt", "$(which hardev) step", "bash `ls step.sh`",
    'S="hardev step"; eval "$S"', "set -- hardev step; $1 $2", "env -i S=step.sh bash $S",
    """python3 -c 'import subprocess,sys; subprocess.run(["bash","step.sh"]+sys.argv[1:])'""",
)
spellings = (
    "rule s1 abandon --reason x", "rule --reason x s1 abandon", "rule s1 --reason 'no longer needed' abandon",
    "rule s1 --into a,b split --reason x", "rule s1 --plan p#x change-plan --reason x", 'rule s1 "$A" --reason x',
    'rule "$I" abandon --reason x', "rule $I $A --reason x", "rule $ARGS", "rule  s1   abandon --reason x -- t",
)
allowed = (
    "git commit -m 'fix: bundle close keeps the reading'",
    "cargo test bundle close",
    "echo 'next: hardev bundle open b' >> handoff",
    "hardev bundle check b",

    "cat > notes.md <<'DOC'\nhardev next names one step; the rule is in the manual\nDOC",
    "git commit -m 'docs: hardev prints the next step, no rule changes'",
    "gh issue create --title 'the step rule text' --body \"$(cat body.md)\"",
    "hardev agent wait h-1 > out.txt; echo \"next step: read the rule\" >> notes.md",
    "bash step.sh done s1 abc > out.txt; echo 'a rule' >> notes.md",
    "bash step.sh note s1 'split the file' > out.txt",
    "hardev step fail s1 abandon the first idea > out.txt",
    "git grep 'step.ruling'",
    "git log --oneline -- step.ruling",
    "git show HEAD:step.ruling",
    "git diff -- step.ruling",
    "rg -n 'hardev step rule' docs | head -n 2",
    "grep -c step.ruling events.jsonl && wc -l events.jsonl",
    "cat notes.txt; tail -n 1 step.ruling",
    "sed -n '1,3p' step.ruling",
    "awk '/step.ruling/ {print $1}' events.jsonl",
    "jq '.[] | select(.kind == \"step.ruling\")' events.json",
    "less -N step.ruling",
    "rg 'step.ruling' docs\ncat notes.txt",
    "cd docs && rg -n 'step.ruling' ./*.md 2>/dev/null | head -n 2",
    "rg -- 'step.ruling' *.md 2> /dev/null",
    "grep -n 'step.ruling' *.md 2>/dev/null",
    'hardev step note s1 "lint rule fixed"',
    'hardev --project . step --lane main add s1 "review rule"',
    'hardev step start s1 --branch rule',
    'hardev step -- done s1 "rule checked"',
    'cd docs && hardev step note s1 "step.ruling explained"',
    *(f'hardev step {verb} s1 "lint rule fixed"' for verb in ("fail", "drop", "retry", "replan", "list", "next")),
    *(f'bash "{bin_dir}/step.sh" {verb} s1 "rule fixed"'
      for verb in ("note", "add", "start", "done", "fail", "drop", "retry", "replan")),
    f'"{bin_dir}/step.sh" note s1 "rule fixed"',
    "hardev step note s1 progress",
    "x=$(ls *); hardev step list",
    "hardev step done s1 > out.txt; ls *",
)
indirect_limits = (
    "echo rule s1 abandon --reason x | xargs hardev step",
)
for command, denied in [(c, True) for c in refused] + [(c, False) for c in (*allowed, *indirect_limits, *former_bundle_denials)]:
    for agent in ("child", None):
        payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash",
                   "tool_input": {"command": command}, "session_id": "s1"}
        if agent:
            payload["agent_id"] = agent
        result = subprocess.run(["bash", "-c", invocation], input=json.dumps(payload),
                                capture_output=True, text=True, check=True)
        if agent and denied:
            assert result.stdout, command
            decision = json.loads(result.stdout)["hookSpecificOutput"]
            assert decision["permissionDecision"] == "deny", command
            assert decision["permissionDecisionReason"] == "step rulings belong to the manager session", command
        else:
            assert not result.stdout, (command, result.stdout)
sys.path.insert(0, str(bin_dir))
import ruling_command  # noqa: E402
passed = [f"{program} {spelling}" for program in programs for spelling in spellings
          if not ruling_command.denied(f"{program} {spelling}")]
assert not passed, passed
for raw in ("{", "[]", '{"tool_input":null}', '{"tool_input":{"command":1}}'):
    result = subprocess.run(["bash", "-c", invocation], input=raw, capture_output=True, text=True)
    assert result.returncode == 1 and not result.stdout, (raw, result)
print(f"ruling hook: {len(refused)} and {len(programs) * len(spellings)} combined denied, {len(allowed)} allowed for subagents; {len(indirect_limits)} indirect limits; all allowed for managers")
