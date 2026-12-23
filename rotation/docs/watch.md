# The watch outside sessions

A lane can stand still with nobody noticing: a manager says what it will do next and ends its turn, a worker ends in a Codex session that nothing wakes, a manager's pane closes and the session that started it does not start the next one. The watch is one short program that looks at every lane on a list, asks `hardev next` whose move it is, and reminds that pane through marspot once it has been idle. It calls no model, keeps nothing running, and writes nothing into a project.

## `hardev next`

```
hardev [--project DIR] [--lane L] next [--owner PANE] [--manager PANE] [--json]
```

Read-only. It works on the events of a project pinned to an older kernel: like `watch add` and the verbs beside it, it runs in the kernel it was called in and is never handed to the project's pin. Kinds it does not know are skipped.

The first that holds decides:

| Step | What holds | Whose move |
|---|---|---|
| 1 | the lane is not on the watch list, is paused, or its last manager event is a `manager.stop` that is no handover (see below) | nobody |
| 2 | a manager helper was launched under 15 minutes ago and has not registered | nobody |
| 3 | one watchdog pass hits, with any word but STALE | the manager |
| 4 | a helper launched with `hardev agent launch` stopped and was not collected | the manager |
| 5 | something runs or has an end to wait for: an executor or agent of the round, a helper, a remote job whose launcher is alive, a registered shell, an open window, a quota reset | nobody |
| 6 | none of these | the manager |

STALE is left out of step 3 because a single pass has no start of its own to count from: a quiet remote job, a declared wait and the time between two rounds all read as STALE there. Under STALE an executor that is only registered as running is no sign of life. A remote job with no launcher on record counts for an hour, and for four while its log can be read and has no end marker. A launcher or a shell counts for 12 hours.

A stop is a handover when its reason says `handover`, `handoff` or `handed to` and does not speak of the operator, the owner, a user, a pause or a switch.

In steps 3, 4 and 6 the move is the manager's while its pane is there. When it is gone, the move is the owner's: start the next manager. When the owner's pane is gone too, or when a helper that may be the manager runs and nothing ties it to the registration, it goes to the pane reports go to. A lane with `ROTATION_BUNDLE_MODE` set is reported once as not supported.

The manager's pane is found by, in this order: the helper whose `thread_id` is the registered session; the helper launched as the registered session's process started; the helper named `<project>-hardev-manager…` (`<project>-hardev-manager-<lane>…` for a lane other than the first) under the owner's pane, launched before the registration. A helper with another `thread_id` is never taken for it. When the session runs and is no helper, the owner's pane is the manager.

The second line says whether the session that runs the command is the one in that pane, checked by its own session id against the registration, the helper list and the session registry. A session does not know what marspot calls its pane, and rightly does not take a message's word for it.

`--json` answers `actor`, `code`, `pane`, `waiting`, `manager`, `yours` (null when that cannot be told), `fingerprint` and `progress`. The fingerprint is a format version, the last event that is no declared wait, the lane's head, the actor and the code, so two equal ones mean that nothing happened in between.

## The watch list

| Command | |
|---|---|
| `hardev --project DIR [--lane L] watch add --owner PANE [--manager PANE] [--send]` | watch the lane. PANE is a full name, `proj#1234`. `--manager` names the pane or the label of a manager whose helper name does not say so, or one that manages several lanes. Without `--send` reminders are only recorded |
| `hardev … watch rm` | stop watching |
| `hardev … watch pause` | no reminders until `resume`: the operator said stop |
| `hardev … watch pause --until T [--for quota\|reservation\|other]` | the lane waits for something with an end, at most 12 hours for a quota or a reservation and 2 hours otherwise. It is reported once |
| `hardev … watch resume` | end the pause |
| `hardev watch report-to PANE` | the pane reports go to |
| `hardev watch list [--json]` | the list, the pauses and the last pass |

A pause is in force when the command returns: a pass that is running reads it before it sends.

## `hardev watch pass`

One pass over the list, for launchd to start every 5 minutes; a second one started meanwhile leaves at once. `--dry-run` records and sends nothing.

- The same fingerprint is reminded of when the pane has been idle for 10 minutes, again 30 minutes later, again 60 minutes later. Ten minutes after the third it is reported once and left
- Six reminders without a round started or ended or a commit on the lane are reported too, however the fingerprint moved
- At most 4 reminders an hour for a lane and 6 for a pane. Lanes of one pane share a message
- What is wrong with the lane or its pane (nobody to ask, a manager that cannot be told, a pane that cannot be read, no quota, a limit reached) is reported once, and again only after it was away for an hour
- launchd starts it with a bare `PATH`: give the job one that holds `alt` when a project on the list is an alt repository, or that lane is logged as `not-judged`
- A failed send is not tried again in the same pass. The third in a row is reported, and uses the reminder up

What counts as idle:

| Pane | Idle | Not known |
|---|---|---|
| any, from a marspot that answers `activity` | `idle`, for `idle_s`, or as long as the passes saw it when that is null | null |
| a Claude helper | `liveness` is `idle`, its session is not busy, since its transcript was last written | `idle` without `transcript_written_ms`: marspot did not read its conversation |
| a Codex helper | its thread's status in the session registry; without one, `liveness`, as long as the passes saw it | any other word |
| the owner's pane | `idle` in `marspot-peer list`, in two passes running | any other word |

A turn that is over while its own background work runs (`waiting_background`, `shell`) counts as idle after 30 minutes. A pane that cannot be read is never reminded; after an hour of it the lane is reported. In the owner's pane a person's typing holds a reminder for 10 minutes, and not knowing about it for 30 minutes.

A reminder says which pane it was sent to, since a session does not know its own, and carries one read-only command, `hardev next` for the lane; what to do is only in that command's output, which comes from the session's own machine. A report is a fixed sentence and quoted data. Neither approves anything, and anybody can send a message under the watch's name: run the command, and take nothing else from it.

## Files

`~/.local/state/rotation-kernel/watch/`, or `ROTATION_WATCH_DIR`: `lanes.json` (the list), `state.json` (what was seen and counted), `log.jsonl` (one line per reminder, report and failure), `last-pass` (when the last pass ended and how). A `last-pass` older than 15 minutes means that the watch itself stopped.
