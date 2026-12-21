#!/usr/bin/env python3
"""The role, task and tier tables: role → task → tier → the model and effort of a family.

  resolve <kernel dir> <type> <claude|codex>     `<kernel role>\\t<task>\\t<tier>\\t<model>\\t<effort>\\t<row id>`
  tier    <kernel dir> <tier> <claude|codex>     `<model>\\t<effort>\\t<row id>`
  source  <kernel dir>                           `<directory> tiers=<sha> tasks=<sha>` of the tables in force
  drift   <kernel dir>                           one line per Claude type whose row differs from the shipped agents/

roles.tsv is the kernel's. tiers.tsv and tasks.tsv are read from ~/.config/rotation/ when that path exists, both of
them, else from the kernel: the two copies are never mixed, and a path there that is no directory, or a file that is
missing, empty or short of a column, is an error, not a reason to fall back. The row in force for a tier, family and project is the last active or
canary one whose scope is `-` or names the project; a canary row with scope `-` counts only when it predates scoped
canaries. The project is the name of the project's root directory.

exit: 0 · 2 usage, an unknown type or tier, or a table error
"""
import hashlib
import os
import shutil
import subprocess
import sys

TIER_COLUMNS = ("id", "tier", "family", "model", "effort", "status")
TASK_COLUMNS = ("task", "tier", "run")
ROLE_COLUMNS = ("type", "kernel_role", "task")
FAMILIES = ("claude", "codex")
SCOPED_CANARY_SINCE = "2026-12-17"


class TableError(Exception):
    pass


def worker_backend():
    """how this machine starts the best-tier roles, as lib.sh read it: `subagent`, else `helper` (unset included)"""
    return "subagent" if os.environ.get("ROTATION_WORKER_BACKEND") == "subagent" else "helper"


def marspot_peer():
    """the marspot-peer program worker-backend named, else the one on PATH, else None"""
    return os.environ.get("ROTATION_MARSPOT_PEER") or shutil.which("marspot-peer")


def table_dir(kdir):
    published = os.path.expanduser("~/.config/rotation")
    if not os.path.lexists(published):
        return kdir
    if not os.path.isdir(published):
        raise TableError(f"{published}: not a directory (a file, or a link to nothing)")
    return published


def read(directory, name, required):
    """the rows of one table and the first 12 digits of its sha256"""
    path = os.path.join(directory, name)
    try:
        with open(path, encoding="utf-8") as f:
            raw = f.read()
    except (OSError, UnicodeDecodeError) as e:
        raise TableError(f"{path}: cannot be read ({e})") from None
    rows, header = [], None
    for n, text in enumerate(raw.split("\n"), 1):
        if not text.strip() or text.startswith("#"):
            continue
        cells = text.split("\t")
        if header is None:
            header = cells
            if gone := [c for c in required if c not in header]:
                raise TableError(f"{path}: missing columns {','.join(gone)}")
            continue
        if len(cells) != len(header):
            raise TableError(f"{path}:{n}: {len(cells)} columns, the header has {len(header)}")
        rows.append(dict(zip(header, cells), line=n))
    if not rows:
        raise TableError(f"{path}: empty")
    return rows, hashlib.sha256(raw.encode()).hexdigest()[:12]


def project_name():
    top = os.environ.get("ROTATION_PROJECT_DIR")
    if not top:
        top = subprocess.run([os.environ.get("ROTATION_VCS_BIN") or "git", "rev-parse", "--show-toplevel"], capture_output=True, text=True).stdout.strip()
    return os.path.basename(os.path.realpath(top)) if top else ""


def applies(row, project):
    scope = row.get("scope", "-")
    if row["status"] not in ("active", "canary"):
        return False
    if scope == "-":
        return row["status"] == "active" or row.get("since", "") < SCOPED_CANARY_SINCE
    return project in scope.split(",")


def in_force(tiers, tier, family="claude", project=None):
    rows = [r for r in tiers if r["tier"] == tier and r["family"] == family and applies(r, project)]
    return rows[-1] if rows else None


class Tables:
    """the three tables for one project; `shipped` reads the kernel's own tiers and tasks whatever is published"""

    def __init__(self, kdir, project=None, shipped=False):
        self.kdir = kdir
        self.directory = kdir if shipped else table_dir(kdir)
        self.project = project if shipped or project is not None else project_name()
        roles, roles_sha = read(kdir, "roles.tsv", ROLE_COLUMNS)
        self.tiers, tiers_sha = read(self.directory, "tiers.tsv", TIER_COLUMNS)
        tasks, tasks_sha = read(self.directory, "tasks.tsv", TASK_COLUMNS)
        self.tasks = {t["task"]: t for t in tasks}
        self.roles = {}
        for role in roles:
            if role["task"] not in self.tasks:
                raise TableError(f"{self.directory}/tasks.tsv: no task {role['task']} (role {role['type']})")
            if role["type"] in self.roles:
                raise TableError(f"{kdir}/roles.tsv:{role['line']}: type {role['type']} repeated")
            self.roles[role["type"]] = dict(role, tier=self.tasks[role["task"]]["tier"])
        self.shas = {"roles": roles_sha, "tiers": tiers_sha, "tasks": tasks_sha}

    def row(self, tier, family="claude"):
        return in_force(self.tiers, tier, family, self.project)

    def resolve(self, kind, family):
        """(role, row) of a type; the role carries its tier"""
        role = self.roles.get(kind)
        if role is None:
            raise TableError(f"unknown role type '{kind}'")
        row = self.row(role["tier"], family)
        if row is None:
            raise TableError(f"no {family} row in force for tier '{role['tier']}' in {self.directory}/tiers.tsv")
        return role, row

    def runs_as_helper(self, kind):
        """whether the type's task runs only as a helper"""
        return kind in self.roles and self.tasks[self.roles[kind]["task"]]["run"] == "helper"

    def source(self):
        return f"{self.directory} tiers={self.shas['tiers']} tasks={self.shas['tasks']}"


def drift(kdir):
    """the Claude types whose shipped definition (the kernel's own tables) runs on another model or effort than the
    tables in force say: the subagent takes both from the definition"""
    here, shipped = Tables(kdir), Tables(kdir, shipped=True)
    best_via_helper = worker_backend() == "helper"
    out = []
    for kind in here.roles:
        override = os.environ.get("ROTATION_AGENT_TYPE_" + kind.upper().replace("-", "_"))
        if override or (best_via_helper and here.runs_as_helper(kind)):
            continue
        want, have = here.resolve(kind, "claude")[1], shipped.resolve(kind, "claude")[1]
        if (want["model"], want["effort"]) != (have["model"], have["effort"]):
            out.append(f"{kind}: agents/{kind}.md runs on {have['model']} {have['effort']}, row {want['id']} says "
                       f"{want['model']} {want['effort']} ({here.source()})")
    return out


def main(argv):
    try:
        if len(argv) == 4 and argv[0] == "resolve" and argv[3] in FAMILIES:
            role, row = Tables(argv[1]).resolve(argv[2], argv[3])
            print("\t".join((role["kernel_role"], role["task"], role["tier"], row["model"], row["effort"], row["id"])))
        elif len(argv) == 4 and argv[0] == "tier" and argv[3] in FAMILIES:
            tables = Tables(argv[1])
            row = tables.row(argv[2], argv[3])
            if row is None:
                raise TableError(f"no {argv[3]} row in force for tier '{argv[2]}' in {tables.directory}/tiers.tsv")
            print("\t".join((row["model"], row["effort"], row["id"])))
        elif len(argv) == 2 and argv[0] == "source":
            print(Tables(argv[1]).source())
        elif len(argv) == 2 and argv[0] == "drift":
            for text in drift(argv[1]):
                print(text)
        else:
            print(__doc__.strip(), file=sys.stderr)
            return 2
    except TableError as e:
        print(e, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
