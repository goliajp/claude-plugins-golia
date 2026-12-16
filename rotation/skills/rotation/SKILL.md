---
name: rotation
description: MANDATORY for any session or subagent that executes a rotation round in a project wired with the rotation kernel (a `.claude/rotation/` directory exists) — before shipping, before any gate, pre-flight, bench or close, before writing the handoff, and before `trigger.sh self`. The round closes only when the trigger gate releases it; every heavy job goes through the adapter commands; what is not recorded as an event did not happen.
---

Run `hardev manager procedure executor` from the project or lane worktree and follow the pinned kernel's procedure.
If the pinned kernel does not recognize `manager procedure`, read the pinned skill from the project or its lane worktree:

```sh
project=.
if [ ! -f "$project/.claude/rotation/kernel.path" ]; then
  project=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
fi
if [ -z "$project" ]; then
  project=$(alt workspace list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
fi
pin=$(head -n 1 "$project/.claude/rotation/kernel.path") &&
  cat "$pin/skills/rotation/SKILL.md"
```
