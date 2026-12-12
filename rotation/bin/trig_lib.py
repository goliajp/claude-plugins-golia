#!/usr/bin/env python3
"""Readings trig_gate.sh takes from python.

  axis-tail <rotations log> <project> <need>
      TRIG-5: the axes of the project's last <need> self rows, comma-separated, oldest first (`?` for a row with
      none); `SHORT:<n>` when fewer than <need> rows exist (fewer rows are not a streak).
  dev-only <project dir>        (the handoff's `dev-only:` block on stdin)
      TRIG-1: the rows closed this round with no git deliverable. An entry is
      `<row> <measuring|research|design|root-cause> <evidence path> <what>`, one per line or `;`-separated; it counts
      when the evidence path is relative, has no `..`, and exists under the project dir. Prints three lines:
      the number counted, `<row> (<path>), …` for those, and `<row> (<why not>), …` for the rest (either may be empty).
"""
import json
import os
import sys

KINDS = ("measuring", "research", "design", "root-cause")


def axis_tail(log, project, need):
    rows = []
    try:
        with open(log) as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if r.get("project") == project and r.get("trigger") == "self":
                    rows.append(r)
    except FileNotFoundError:
        pass
    tail = rows[-need:] if need > 0 else []
    # a row written before the axis field existed carries None: an unknown axis breaks the streak
    if len(tail) < need:
        return "SHORT:%d" % len(tail)
    return ",".join((r.get("axis") or "?") for r in tail)


def dev_only(text, root):
    counted, rejected, seen = [], [], set()
    for entry in (p.strip().lstrip("-*").strip() for line in text.split("\n") for p in line.split(";")):
        if not entry:
            continue
        parts = entry.split(None, 3)
        if len(parts) < 3:
            rejected.append(f"{parts[0]} (want <row> <kind> <evidence path> <what>)")
            continue
        row, kind, path = parts[:3]
        if row in seen:
            rejected.append(f"{row} (named twice)")
            continue
        if kind not in KINDS:
            rejected.append(f"{row} (kind {kind} is not measuring, research, design or root-cause)")
        elif os.path.isabs(path) or ".." in path.split("/"):
            rejected.append(f"{row} (evidence {path} is not a path inside the project)")
        elif not os.path.exists(os.path.join(root, path)):
            rejected.append(f"{row} (evidence {path} does not exist)")
        else:
            seen.add(row)
            counted.append(f"{row} ({path})")
    return counted, rejected


def main(argv):
    if len(argv) == 4 and argv[0] == "axis-tail":
        print(axis_tail(argv[1], argv[2], int(argv[3])))
        return 0
    if len(argv) == 2 and argv[0] == "dev-only":
        counted, rejected = dev_only(sys.stdin.read(), argv[1])
        print(len(counted))
        print(", ".join(counted))
        print(", ".join(rejected))
        return 0
    print("usage: trig_lib.py axis-tail <rotations log> <project> <need> | dev-only <project dir>", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
