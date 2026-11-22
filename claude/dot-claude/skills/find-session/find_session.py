#!/usr/bin/env python3
"""Find past Claude Code sessions and reopen one in a new tmux window.

  find_session.py search KEYWORD... [--since YYYY-MM-DD] [--until YYYY-MM-DD]
                                    [--project SUBSTR] [--deep] [--limit N]
  find_session.py launch SESSION_ID [--name NAME]

search: ranks sessions by how many of your prompts (~/.claude/history.jsonl)
        match the keywords; --deep also counts hits in the full transcripts.
launch: opens a detached window in the current tmux session, named after the
        Claude session, cds to the session's directory and types
        `claude --resume <id>` into an interactive shell so the `claude` alias
        applies. If the session is already open, says where instead.
"""
import argparse
import datetime as dt
import glob
import json
import os
import re
import subprocess
import sys

HOME = os.path.expanduser("~")
HISTORY = f"{HOME}/.claude/history.jsonl"
PROJECTS = f"{HOME}/.claude/projects"
LIVE = f"{HOME}/.claude/sessions"


def transcript_path(sid, cwd=None):
    if cwd:
        p = f"{PROJECTS}/{re.sub(r'[^A-Za-z0-9]', '-', cwd)}/{sid}.jsonl"
        if os.path.exists(p):
            return p
    hits = glob.glob(f"{PROJECTS}/*/{sid}.jsonl")
    return hits[0] if hits else None


def title_of(path):
    """Latest custom title, else agent name, from a transcript."""
    if not path:
        return None
    try:
        out = subprocess.run(
            ["/usr/bin/grep", "-a", "-o", "-E", '"(customTitle|agentName)":"[^"]*"', path],
            capture_output=True, text=True,
        ).stdout.splitlines()
    except OSError:
        return None
    custom = [l for l in out if l.startswith('"customTitle"')]
    pick = (custom or out or [None])[-1]
    return json.loads("{" + pick + "}").popitem()[1] if pick else None


def cwd_from_transcript(path):
    with open(path, errors="ignore") as f:
        for line in f:
            m = re.search(r'"cwd":"([^"]+)"', line)
            if m:
                return m.group(1)
    return None


def live_sessions():
    """sessionId -> {pid, tmux, name} for sessions whose process is alive."""
    live = {}
    for f in glob.glob(f"{LIVE}/*.json"):
        try:
            d = json.load(open(f))
            os.kill(int(d["pid"]), 0)
        except (OSError, ValueError, KeyError, json.JSONDecodeError):
            continue
        live[d["sessionId"]] = d
    return live


def own_session_id(live):
    """The Claude session running this script (an ancestor process), if any."""
    by_pid = {int(d["pid"]): sid for sid, d in live.items()}
    pid = os.getppid()
    while pid > 1:
        if pid in by_pid:
            return by_pid[pid]
        r = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)], capture_output=True, text=True)
        try:
            pid = int(r.stdout.strip())
        except ValueError:
            return None
    return None


def window_label(tmux_target):
    """'twid:@91.%336' -> 'twid:3 PRD 11'."""
    if not tmux_target:
        return None
    pane = tmux_target.rsplit(".", 1)[-1]
    r = subprocess.run(["tmux", "display", "-p", "-t", pane, "#S:#I #W"],
                       capture_output=True, text=True)
    return r.stdout.strip() or tmux_target


def parse_day(s):
    return dt.datetime.strptime(s, "%Y-%m-%d") if s else None


def search(a):
    kws = [k.lower() for k in a.keywords]
    since, until = parse_day(a.since), parse_day(a.until)
    if until:
        until += dt.timedelta(days=1)
    sessions = {}
    with open(HISTORY, errors="ignore") as f:
        for line in f:
            try:
                d = json.loads(line)
            except json.JSONDecodeError:
                continue
            sid = d.get("sessionId")
            if not sid:
                continue
            t = dt.datetime.fromtimestamp(d["timestamp"] / 1000)
            if (since and t < since) or (until and t >= until):
                continue
            proj = d.get("project", "")
            if a.project and a.project.lower() not in proj.lower():
                continue
            s = sessions.setdefault(sid, {"id": sid, "cwd": proj, "first": t, "last": t,
                                          "prompts": 0, "hits": [], "kw": set(), "first_prompt": d["display"]})
            s["first"], s["last"] = min(s["first"], t), max(s["last"], t)
            s["prompts"] += 1
            text = d.get("display", "").lower()
            found = {k for k in kws if k in text}
            if found:
                s["kw"] |= found
                s["hits"].append((t, d["display"]))

    if a.deep:
        for s in sessions.values():
            p = transcript_path(s["id"], s["cwd"])
            if not p:
                continue
            body = open(p, errors="ignore").read().lower()
            s["deep"] = {k: body.count(k) for k in kws}
            s["kw"] |= {k for k, n in s["deep"].items() if n}

    live = live_sessions()
    sessions.pop(own_session_id(live), None)  # the caller's own lookups always match
    for sid, d in live.items():  # sessions renamed to match, without matching prompts
        if sid in sessions and any(k in (d.get("name") or "").lower() for k in kws):
            sessions[sid]["kw"] |= {k for k in kws if k in d["name"].lower()}

    def score(s):
        return (len(s["kw"]), len(s["hits"]) + sum((s.get("deep") or {}).values()) / 100, s["last"])

    ranked = sorted((s for s in sessions.values() if s["kw"]), key=score, reverse=True)[: a.limit]
    for s in ranked:
        p = transcript_path(s["id"], s["cwd"])
        title = (live.get(s["id"]) or {}).get("name") or title_of(p)
        out = {
            "id": s["id"],
            "title": title,
            "cwd": s["cwd"],
            "first": s["first"].strftime("%a %Y-%m-%d %H:%M"),
            "last": s["last"].strftime("%a %Y-%m-%d %H:%M"),
            "prompts": s["prompts"],
            "keywords_matched": sorted(s["kw"]),
            "first_prompt": s["first_prompt"][:160].replace("\n", " "),
            "matching_prompts": [f"{t:%a %m-%d %H:%M} {x[:140]}".replace("\n", " ") for t, x in s["hits"][:4]],
            "open_in": window_label((live.get(s["id"]) or {}).get("tmux")),
        }
        if "deep" in s:
            out["transcript_hits"] = s["deep"]
        print(json.dumps(out, ensure_ascii=False))
    if not ranked:
        print("NO_MATCHES")


def tmux(*args):
    r = subprocess.run(["tmux", *args], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"tmux {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout.strip()


def launch(a):
    sid = a.session_id
    live = live_sessions().get(sid)
    if live:
        print(f"ALREADY_OPEN {window_label(live.get('tmux'))} (session name: {live.get('name')})")
        return

    cwd = None
    with open(HISTORY, errors="ignore") as f:
        for line in f:
            if sid in line:
                cwd = json.loads(line).get("project") or cwd
    path = transcript_path(sid, cwd)
    if not path:
        sys.exit(f"No transcript found for session {sid}")
    cwd = cwd or cwd_from_transcript(path)
    if not cwd or not os.path.isdir(cwd):
        sys.exit(f"Session directory missing: {cwd}")

    name = a.name or title_of(path)
    if not name:
        sys.exit("Session has no title; pass --name")
    name = re.sub(r"[.:]", "-", name).strip()

    pane = os.environ.get("TMUX_PANE")
    if not pane:
        sys.exit("Not inside tmux ($TMUX_PANE unset)")
    session = tmux("display", "-p", "-t", pane, "#S")
    taken = set(tmux("list-windows", "-t", f"{session}:", "-F", "#W").splitlines())
    base, n = name, 2
    while name in taken:
        name, n = f"{base} {n}", n + 1

    info = tmux("new-window", "-d", "-P", "-F", "#{window_id} #{pane_id} #{session_name}:#{window_index}",
                "-t", f"{session}:", "-n", name, "-c", cwd)
    win, new_pane, label = info.split(" ", 2)
    tmux("set-option", "-w", "-t", win, "automatic-rename", "off")
    tmux("set-option", "-w", "-t", win, "allow-rename", "off")
    # Typed into an interactive shell so the user's `claude` alias is used.
    tmux("send-keys", "-t", new_pane, f"claude --resume {sid}", "Enter")
    print(f"LAUNCHED {label} {name}")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("search")
    s.add_argument("keywords", nargs="+")
    s.add_argument("--since")
    s.add_argument("--until")
    s.add_argument("--project")
    s.add_argument("--deep", action="store_true")
    s.add_argument("--limit", type=int, default=8)
    l = sub.add_parser("launch")
    l.add_argument("session_id")
    l.add_argument("--name")
    a = ap.parse_args()
    search(a) if a.cmd == "search" else launch(a)


if __name__ == "__main__":
    main()
