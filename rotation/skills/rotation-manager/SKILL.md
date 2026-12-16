---
name: rotation-manager
description: MANDATORY when a session is asked to manage rotation rounds ("manager mode", "continue the autorun", "start the next round") in a project wired with the rotation kernel, and whenever such a session resumes or restarts. The manager verifies, starts one executor per round, waits, verifies the report and starts the next; it never commits, builds or runs the project's checks itself, and a lost executor is replaced, never continued from another session.
---

Run `hardev manager procedure` from the project or lane worktree and follow the pinned kernel's procedure.
If the pinned kernel does not recognize `manager procedure`, read the pinned skill directly from the project root:

```sh
cat "$(head -n 1 .claude/rotation/kernel.path)/skills/rotation-manager/SKILL.md"
```
