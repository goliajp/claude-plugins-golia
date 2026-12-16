---
name: rotation
description: MANDATORY for any session or subagent that executes a rotation round in a project wired with the rotation kernel (a `.claude/rotation/` directory exists) — before shipping, before any gate, pre-flight, bench or close, before writing the handoff, and before `trigger.sh self`. The round closes only when the trigger gate releases it; every heavy job goes through the adapter commands; what is not recorded as an event did not happen.
---

Run `hardev manager procedure executor` from the project or lane worktree and follow the procedure
printed by the pinned kernel.
