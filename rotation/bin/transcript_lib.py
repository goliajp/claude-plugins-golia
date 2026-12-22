#!/usr/bin/env python3
"""Reading Claude Code (and Codex) subagent transcripts: where an agent's transcript is, how its last turn ended, and
what it actually ran on. Shared by recover_lib.py (the watchdog and the recovery page) and dispatch_lib.py (the
SubagentStop check); nothing here writes.

A Claude Code subagent's transcript is <config>/projects/<project>/<session>/subagents/agent-<id>.jsonl, <session>
being the session that started it, under any of the config directories (several accounts may run side by side):
ROTATION_CLAUDE_CONFIG_DIRS (`:`-separated), else $CLAUDE_CONFIG_DIR, ~/.claude and every ~/.claude-* directory.
"""
import glob
import json
import os
import re


def config_dirs():
    raw = os.environ.get('ROTATION_CLAUDE_CONFIG_DIRS')
    if raw:
        return [d for d in raw.split(':') if d]
    home = os.path.expanduser('~')
    dirs = [os.environ.get('CLAUDE_CONFIG_DIR') or '', os.path.join(home, '.claude')]
    return [d for d in dirs if d] + sorted(glob.glob(os.path.join(home, '.claude-*')))


def project_dirs():
    """<config>/projects of every config directory, one per real directory: accounts side by side may share it"""
    real = {}
    for d in config_dirs():
        path = os.path.join(d, 'projects')
        real.setdefault(os.path.realpath(path), path)
    return list(real.values())


def agent_files(aid, suffix):
    """agent-<aid><suffix> under every session of every project: one per session the agent wrote in, as /clear, /branch
    and /resume take a process with its running agents to another session. Claude Code never reuses the id"""
    if not re.fullmatch(r'[A-Za-z0-9_-]+', aid or ''):
        return []
    return [p for d in project_dirs() for p in glob.glob(os.path.join(d, '*', '*', 'subagents', f'agent-{aid}{suffix}'))]


def find_transcript(aid, session, anywhere=True):
    """the newest <config>/projects/*/<session>/subagents/agent-<aid>.jsonl under any config directory, else the
    newest agent-<aid>.jsonl under any session, else None. without a session on record (a worker's agent.start never
    carries one), by the id alone. anywhere=False: under that session only, which spares the search of every session"""
    if not aid:
        return None
    if session and session.startswith('codex:'):
        # A Codex child has its own rollout named after its thread UUID.
        if not re.fullmatch(r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}', aid):
            return None
        home = os.environ.get('CODEX_HOME') or os.path.expanduser('~/.codex')
        # A helper can run under a different local account from its manager.
        roots = [home, os.path.expanduser('~/.codex'), *glob.glob(os.path.expanduser('~/.codex-profile-[0-9]*'))]
        paths = [path for root in {os.path.realpath(d) for d in roots}
                 for path in glob.glob(os.path.join(root, 'sessions', '*', '*', '*', f'rollout-*-{aid}.jsonl'))]
        return max(paths, key=os.path.getmtime, default=None)
    found = {}
    for d in project_dirs() if session else ():
        for path in glob.glob(os.path.join(d, '*', session, 'subagents', f'agent-{aid}.jsonl')):
            found[os.path.realpath(path)] = path
    # not under that session: an agent started from another session (a background start, a manager restarted under
    # another account) is still found by its id
    if not found and anywhere:
        found = {os.path.realpath(path): path for path in agent_files(aid, '.jsonl')}
    return found[max(found, key=os.path.getmtime)] if found else None


def open_tool_call(path):
    """the tool call the transcript's last entry makes and nothing has answered yet, as {name, input}, else None.
    a worker blocked in one long foreground call (polling a remote job, say) writes nothing until it returns, so its
    transcript ends on that call; a worker whose session died mid-turn looks the same, which is why this only
    softens a dead? and never clears it"""
    if os.path.basename(path).startswith('rollout-'):
        return last_turn(path)[1]
    try:
        with open(path, 'rb') as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 262144))
            tail = f.read().decode('utf-8', 'replace').splitlines()
    except OSError:
        return None
    for line in reversed(tail):
        line = line.strip()
        if not line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            return None
        if entry.get('type') != 'assistant':
            return None
        content = (entry.get('message') or {}).get('content') or []
        calls = [c for c in content if isinstance(c, dict) and c.get('type') == 'tool_use']
        return {'name': calls[-1].get('name') or 'tool', 'input': calls[-1].get('input')} if calls else None
    return None


def last_turn(path):
    """(type, open call) of the transcript's last user / assistant entry, skipping the other entry types
    (attachments, request records): ('assistant', None) is a reply that ended, ('assistant', {name, input}) a
    tool call nothing has answered yet, ('user', None) a reply under way (a tool result or a message it has not
    answered); (None, None) when no such entry is in the last 256 KiB"""
    try:
        with open(path, 'rb') as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 262144))
            tail = f.read().decode('utf-8', 'replace').splitlines()
    except OSError:
        return None, None
    for line in reversed(tail):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        kind = entry.get('type') if isinstance(entry, dict) else None
        payload = entry.get('payload', {}) if isinstance(entry, dict) else {}
        if kind == 'event_msg' and payload.get('type') in ('task_complete', 'turn_aborted'):
            return 'assistant', None
        if kind == 'response_item':
            item = payload.get('type')
            if item in ('function_call', 'custom_tool_call'):
                try:
                    args = json.loads(payload.get('arguments', ''))
                except (TypeError, ValueError):
                    args = {}
                cmd = args.get('cmd') if isinstance(args, dict) else None
                return 'assistant', {'name': payload.get('name'), 'input': {'command': cmd or payload.get('input')}}
            if item in ('function_call_output', 'custom_tool_call_output'):
                return 'user', None
            if item == 'message' and payload.get('role') in ('assistant', 'user'):
                return payload['role'], None
        if kind not in ('user', 'assistant'):
            continue
        if kind == 'user':
            return 'user', None
        content = (entry.get('message') or {}).get('content') or []
        calls = [c for c in content if isinstance(c, dict) and c.get('type') == 'tool_use'] if isinstance(content, list) else []
        return 'assistant', ({'name': calls[-1].get('name') or 'tool', 'input': calls[-1].get('input')} if calls else None)
    return None, None


def final_text(path):
    """the text of the transcript's last user / assistant entry when it is a finished reply (an assistant entry with
    no tool call, nor text ahead of one: that carries stop_reason tool_use), else None; read like last_turn"""
    try:
        with open(path, 'rb') as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 262144))
            tail = f.read().decode('utf-8', 'replace').splitlines()
    except OSError:
        return None
    for line in reversed(tail):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        kind = entry.get('type') if isinstance(entry, dict) else None
        payload = entry.get('payload', {}) if isinstance(entry, dict) else {}
        if kind == 'response_item':
            item = payload.get('type')
            if item == 'message' and payload.get('role') == 'assistant':
                parts = payload.get('content') or []
                return '\n'.join(c.get('text') or '' for c in parts if isinstance(c, dict) and c.get('type') in ('output_text', 'text'))
            if item in ('function_call', 'custom_tool_call', 'function_call_output', 'custom_tool_call_output', 'message'):
                return None
            continue
        if kind == 'user':
            return None
        if kind != 'assistant':
            continue
        message = entry.get('message') or {}
        content = message.get('content') or []
        if message.get('stop_reason') == 'tool_use':
            return None
        if isinstance(content, str):
            return content
        if any(isinstance(c, dict) and c.get('type') == 'tool_use' for c in content):
            return None
        return '\n'.join(c.get('text') or '' for c in content if isinstance(c, dict) and c.get('type') == 'text')
    return None


def interrupted(path):
    """whether the agent of this transcript was stopped by hand: its last user / assistant entry is the note Claude
    Code leaves then"""
    with open(path, 'rb') as f:
        f.seek(0, os.SEEK_END)
        f.seek(max(0, f.tell() - 262144))
        tail = f.read().decode('utf-8', 'replace').splitlines()
    for line in reversed(tail):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and entry.get('type') in ('user', 'assistant'):
            content = (entry.get('message') or {}).get('content') or []
            texts = [content] if isinstance(content, str) else [c.get('text') or '' for c in content if isinstance(c, dict)]
            return entry['type'] == 'user' and any(t.startswith('[Request interrupted by user') for t in texts)
    return False


def first_prompt(path):
    """the text of the transcript's first user entry: the prompt the Agent call passed"""
    with open(path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            if e.get("type") != "user":
                continue
            c = (e.get("message") or {}).get("content")
            if isinstance(c, list):
                c = "".join(b.get("text", "") for b in c if isinstance(b, dict) and b.get("type") == "text")
            return c if isinstance(c, str) else None
    return None


def actual(path):
    """the models and efforts of the transcript's assistant entries; `missing` says which evidence is absent"""
    if not path:
        return {"model": None, "effort": None, "calls": None, "maxContext": None, "missing": "no transcript path in the payload"}
    if not os.path.isfile(path):
        return {"model": None, "effort": None, "calls": None, "maxContext": None, "missing": "transcript not found"}
    models, efforts, calls, context = [], [], set(), None
    with open(path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            if '"assistant"' not in raw:
                continue
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            if e.get("type") != "assistant":
                continue
            m = (e.get("message") or {}).get("model")
            if isinstance(m, str) and m and not m.startswith("<"):
                models.append(m)
            if isinstance(e.get("effort"), str) and e["effort"]:
                efforts.append(e["effort"])
            # one API call is one request: its content blocks arrive as several assistant entries with the same id
            msg = e.get("message") or {}
            call = e.get("requestId") or msg.get("id")
            if call:
                calls.add(call)
            u = msg.get("usage") if isinstance(msg.get("usage"), dict) else None
            if u and isinstance(u.get("input_tokens"), int):
                n = u["input_tokens"] + (u.get("cache_read_input_tokens") or 0) + (u.get("cache_creation_input_tokens") or 0)
                context = n if context is None else max(context, n)
    doc = {"model": sorted(set(models)) or None, "effort": sorted(set(efforts)) or None}
    doc = {k: (v[0] if v and len(v) == 1 else v) for k, v in doc.items()}
    doc["calls"] = len(calls) or None
    doc["maxContext"] = context
    gone = [k for k in ("model", "effort") if doc[k] is None]
    if gone:
        doc["missing"] = " and ".join(gone) + " not in the transcript"
    return doc


def own_running_tasks(path, bg):
    """the shells and monitors the payload's background_tasks lists as running that this agent started itself (their
    id is in a tool result of its transcript, or of the one it wrote before its process changed session): an agent that
    ends its reply while one of them runs has paused to wait for it, and the task's notification starts it again. The
    list also holds the spawning session's own tasks and the subagents (the agent itself among them, always `running` at
    its stop), which say nothing about this agent"""
    ids = [t.get("id") for t in bg if isinstance(t, dict) and t.get("status") == "running" and t.get("type") != "subagent"
           and isinstance(t.get("id"), str) and t.get("id")] if isinstance(bg, list) else []
    if not ids or not path or not os.path.isfile(path):
        return []
    aid = os.path.splitext(os.path.basename(path))[0].removeprefix("agent-")
    found = set()
    for p in {os.path.realpath(p) for p in (path, *agent_files(aid, ".jsonl"))}:
        with open(p, encoding="utf-8", errors="replace") as f:
            for raw in f:
                if '"tool_result"' not in raw:
                    continue
                found.update(i for i in ids if i in raw)
    return [i for i in ids if i in found]


def tool_use_id(path):
    """the id of the Agent call that started the agent of this transcript, from the .meta.json beside it"""
    if not path:
        return None
    meta = path[:-len(".jsonl")] + ".meta.json" if path.endswith(".jsonl") else None
    try:
        return json.load(open(meta)).get("toolUseId") if meta else None
    except (OSError, ValueError):
        return None


def started_by(aid):
    """the same id, from any session the agent has files under: after /resume its transcript goes on in the later session
    with no .meta.json beside it, or one without the id. None when they name different calls: which one cannot be told"""
    ids = {tool_use_id(p.removesuffix(".meta.json") + ".jsonl") for p in agent_files(aid, ".meta.json")} - {None}
    return ids.pop() if len(ids) == 1 else None
