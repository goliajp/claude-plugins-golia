---
name: rotation-manager
description: MANDATORY when a session is asked to manage rotation rounds ("manager mode", "continue the autorun", "start the next round") in a project wired with the rotation kernel, and whenever such a session resumes or restarts. The manager verifies, starts one executor per round, waits, verifies the report and starts the next; it never commits, builds or runs the project's checks itself, and a lost executor is replaced, never continued from another session.
---

Run `hardev manager procedure` from the project or lane worktree and follow the pinned kernel's procedure.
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
  cat "$pin/skills/rotation-manager/SKILL.md"
```
