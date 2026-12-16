---
name: rotation
description: MANDATORY for any session or subagent that executes a rotation round in a project wired with the rotation kernel (a `.claude/rotation/` directory exists) — before shipping, before any gate, pre-flight, bench or close, before writing the handoff, and before `trigger.sh self`. The round closes only when the trigger gate releases it; every heavy job goes through the adapter commands; what is not recorded as an event did not happen.
---

Run `hardev manager procedure executor` from the project or lane worktree and follow the pinned kernel's procedure.
If the pinned kernel does not recognize `manager procedure`, read the pinned skill directly from the project root:

```sh
cat "$(head -n 1 .claude/rotation/kernel.path)/skills/rotation/SKILL.md"
```
