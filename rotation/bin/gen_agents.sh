#!/usr/bin/env bash
#
# rotation kernel — write the plugin's agent definitions from the role and tier tables.
#
# usage: gen_agents.sh [--check | --list]
#   (none)   write agents/<type>.md for every row of roles.tsv: front matter from roles.tsv and the tiers.tsv
#            row in force for the role's tier (family claude), body from roles/<type>.md
#   --check  write nothing; compare agents/ with what would be written. One line per mismatch:
#            `STALE agents/<type>.md`, `MISSING agents/<type>.md`, `EXTRA agents/<file>` (a file no row writes)
#   --list   one line per type: `<type> role=<kernel role> tier=<tier> model=<model> effort=<effort> row=<tiers id>`
#
# The row in force for a tier is the last tiers.tsv row of that tier and family whose status is active or canary.
# A model is written as its full name (claude-…), never an alias. A type of a read-only kernel role (research,
# reviewer) lists its tools, none of Edit, Write, NotebookEdit, Agent; a row that breaks this is a table error.
#
# exit: 0 written / matches / listed · 1 --check found a mismatch · 2 usage or a table error

set -u
KDIR="$(cd "$(dirname "$0")/.." && pwd)"
MODE=write
case "$#:${1:-}" in
  0:) ;;
  1:--check) MODE=check ;;
  1:--list) MODE=list ;;
  *) echo "usage: gen_agents.sh [--check | --list]" >&2; exit 2 ;;
esac

exec python3 - "$KDIR" "$MODE" <<'PY'
import os, sys

kdir, mode = sys.argv[1:3]
TOOLS = {"Bash", "Read", "Grep", "Glob", "Edit", "Write", "WebFetch", "WebSearch", "Agent", "NotebookEdit"}
# the read-only kernel roles: their types list their tools, and none of these
READ_ONLY_ROLES = {"research", "reviewer"}
WRITE_TOOLS = {"Edit", "Write", "NotebookEdit", "Agent"}


def die(msg):
    print(f"gen_agents.sh: {msg}", file=sys.stderr)
    sys.exit(2)


def table(name, columns):
    path = os.path.join(kdir, name)
    rows, header = [], None
    for n, line in enumerate(open(path, encoding="utf-8").read().split("\n"), 1):
        if not line or line.startswith("#"):
            continue
        cells = line.split("\t")
        if header is None:
            if cells != columns:
                die(f"{name}:{n}: header must be {' '.join(columns)}")
            header = cells
            continue
        if len(cells) != len(columns):
            die(f"{name}:{n}: {len(cells)} columns, want {len(columns)}")
        rows.append(dict(zip(columns, cells), line=n))
    return rows


roles = table("roles.tsv", ["type", "kernel_role", "tier", "tools", "claude_md", "note", "description", "cache_ttl"])
tiers = table("tiers.tsv", ["id", "tier", "family", "model", "effort", "status", "since", "basis", "price", "prev"])

ids = set()
for t in tiers:
    if t["id"] in ids:
        die(f"tiers.tsv:{t['line']}: id {t['id']} repeated")
    ids.add(t["id"])
    if t["status"] not in ("active", "canary", "superseded", "retired"):
        die(f"tiers.tsv:{t['line']}: status {t['status']!r}")
    if t["effort"] not in ("low", "medium", "high", "xhigh", "max"):
        die(f"tiers.tsv:{t['line']}: effort {t['effort']!r}")
    if t["family"] == "claude" and not t["model"].startswith("claude-"):
        die(f"tiers.tsv:{t['line']}: model {t['model']!r} is not a full claude-… name")
    if t["prev"] != "-" and t["prev"] not in ids:
        die(f"tiers.tsv:{t['line']}: prev {t['prev']} is not an earlier row")


def in_force(tier):
    rows = [t for t in tiers if t["tier"] == tier and t["family"] == "claude" and t["status"] in ("active", "canary")]
    return rows[-1] if rows else None


out = {}
seen = set()
for r in roles:
    ty = r["type"]
    if ty in seen:
        die(f"roles.tsv:{r['line']}: type {ty} repeated")
    seen.add(ty)
    if not ty.replace("-", "").isalnum() or ty != ty.lower():
        die(f"roles.tsv:{r['line']}: type {ty!r} must be [a-z0-9-]")
    if r["kernel_role"] not in ("rotation", "worker", "reviewer", "research", "manager"):
        die(f"roles.tsv:{r['line']}: kernel role {r['kernel_role']!r}")
    if r["claude_md"] not in ("keep", "omit"):
        die(f"roles.tsv:{r['line']}: claude_md {r['claude_md']!r}")
    tools = [] if r["tools"] == "-" else r["tools"].split(",")
    bad = [t for t in tools if t not in TOOLS]
    if bad:
        die(f"roles.tsv:{r['line']}: unknown tool(s) {','.join(bad)}")
    if r["kernel_role"] in READ_ONLY_ROLES:
        if not tools:
            die(f"roles.tsv:{r['line']}: {ty} has the read-only role {r['kernel_role']} and must list its tools, not -")
        writing = [t for t in tools if t in WRITE_TOOLS]
        if writing:
            die(f"roles.tsv:{r['line']}: {ty} has the read-only role {r['kernel_role']} and may not have {','.join(writing)}")
    row = in_force(r["tier"])
    if row is None:
        die(f"roles.tsv:{r['line']}: no active or canary claude row for tier {r['tier']!r} in tiers.tsv")
    if mode == "list":
        print(f"{ty} role={r['kernel_role']} tier={r['tier']} model={row['model']} effort={row['effort']} row={row['id']}")
        continue
    prompt = "worker" if ty == "worker-sonnet" else ty
    body_path = os.path.join(kdir, "roles", prompt + ".md")
    if not os.path.isfile(body_path):
        die(f"no prompt body roles/{prompt}.md")
    body = open(body_path, encoding="utf-8").read().strip("\n")
    fm = ["---", f"name: {ty}", f"description: {r['description']}", f"model: {row['model']}", f"effort: {row['effort']}"]
    if tools:
        fm.append("tools: " + ", ".join(tools))
    if r["claude_md"] == "omit":
        fm.append("omitClaudeMd: true")
    if r["cache_ttl"] != "-":
        fm.extend(["experimental:", f"  cacheTtl: {r['cache_ttl']}"])
    fm.append(f"# generated by bin/gen_agents.sh from roles.tsv (role {r['kernel_role']}, tier {r['tier']}), "
              f"tiers.tsv row {row['id']} and roles/{prompt}.md; edit those and regenerate")
    fm.append("---")
    out[ty + ".md"] = "\n".join(fm) + "\n\n" + body + "\n"
if mode == "list":
    sys.exit(0)

adir = os.path.join(kdir, "agents")
if mode == "write":
    os.makedirs(adir, exist_ok=True)
    for name in sorted(os.listdir(adir)):
        if name.endswith(".md") and name not in out:
            os.remove(os.path.join(adir, name))
    for name, text in sorted(out.items()):
        with open(os.path.join(adir, name), "w", encoding="utf-8") as f:
            f.write(text)
    print(f"wrote {len(out)} agent definitions to agents/")
    sys.exit(0)

problems = []
have = sorted(os.listdir(adir)) if os.path.isdir(adir) else []
for name in sorted(out):
    path = os.path.join(adir, name)
    if not os.path.isfile(path):
        problems.append(f"MISSING agents/{name}")
    elif open(path, encoding="utf-8").read() != out[name]:
        problems.append(f"STALE agents/{name}")
for name in have:
    if name not in out:
        problems.append(f"EXTRA agents/{name}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
