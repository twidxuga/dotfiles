#!/usr/bin/env python3
"""Snapshot every open Claude Code session and the tmux sessions, windows and
panes they live in, so session-restore can rebuild them after a shutdown.

usage: session-save.py [--out-dir DIR] [--archive-dir DIR] [--socket NAME] [--keep N]

Writes, in DIR (default ~):
  .claude-sessions.json   machine-readable snapshot, read by session-restore
  .claude-sessions.txt    the same, human-readable
and archives a timestamped copy of both in --archive-dir (the newest N kept,
default 20, minimum 1). The archive defaults to ~/.claude/state/session-snapshots/,
or to DIR/session-snapshots/ when --out-dir is given.
CLAUDE_HOME (default ~/.claude) locates the session registry and transcripts.

What each pane is recorded as:
  lead      a Claude Code session: a ~/.claude/sessions registry entry whose tmux
            field "<sess>:@<win>.%<pane>" names the pane and whose claude process
            runs inside it (descends from the pane process)
  teammate  a process with --agent-id: recorded, never restored (its lead
            re-spawns what it needs)
  pin       a pane showing a /tmp/claude-pin snapshot: transient, never restored
  dead      a pane whose process exited, kept by remain-on-exit: never restored
  shell     anything else; `command` is what runs in it: the pane process itself
            unless that is a shell, else the shell's foreground job (empty = idle)

--socket NAME reads the tmux server started with `tmux -L NAME` (for tests).
"""
import argparse
import glob
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

SHELLS = {"zsh", "bash", "sh", "fish", "-zsh", "-bash", "-sh", "-fish"}
CLAUDE_HOME = os.environ.get("CLAUDE_HOME") or os.path.expanduser("~/.claude")  # tests point this elsewhere
SEP = "\x1f"  # field separator for tmux -F output; never appears in names or paths


def tmux(args, sock):
    cmd = ["tmux"] + (["-L", sock] if sock else []) + args
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip() or f"tmux {' '.join(args)} failed")
    return [l for l in r.stdout.split("\n") if l]


def proc_table():
    """pid -> (ppid, pgid, tpgid, command)"""
    out = subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,pgid=,tpgid=,command="],
                         capture_output=True, text=True).stdout
    procs = {}
    for line in out.split("\n"):
        parts = line.split(None, 4)
        if len(parts) >= 4 and all(x.lstrip("-").isdigit() for x in parts[:4]):
            procs[int(parts[0])] = (int(parts[1]), int(parts[2]), int(parts[3]), parts[4] if len(parts) > 4 else "")
    return procs


def descends_from(pid, ancestor, procs):
    seen = set()
    while pid in procs and pid not in seen and pid > 1:
        if pid == ancestor:
            return True
        seen.add(pid)
        pid = procs[pid][0]
    return False


def is_claude(cmd):
    """A Claude Code process: the `claude` binary, the native installer's
    .../claude/versions/<ver>, or node running the npm package's cli.js.
    (Same rule as session-restore's running guard.)"""
    parts = cmd.strip().split()
    if not parts:
        return False
    exe = parts[0]
    if os.path.basename(exe) == "claude" or "/claude/versions/" in exe:
        return True
    return os.path.basename(exe) == "node" and any("claude-code/cli" in a for a in parts[1:])


def registry(procs):
    """Live lead registry entries: pid alive, not a teammate, has a session id."""
    out = []
    for f in glob.glob(os.path.join(CLAUDE_HOME, "sessions", "*.json")):
        try:
            r = json.load(open(f))
        except (OSError, ValueError):
            continue
        if not isinstance(r, dict) or not isinstance(r.get("pid"), int) or not isinstance(r.get("sessionId"), str):
            continue
        if r["pid"] not in procs or "--agent-id" in procs[r["pid"]][3]:
            continue  # dead, or a teammate's own registry entry
        if not is_claude(procs[r["pid"]][3]):
            continue  # pid reused by an unrelated process
        out.append(r)
    return out


def title_of(sid):
    """Last custom title, else last AI title, from the session transcript."""
    fs = glob.glob(os.path.join(CLAUDE_HOME, "projects", "*", f"{sid}.jsonl"))
    if not fs:
        return ""
    custom = ai = ""
    with open(fs[0], encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if '"customTitle"' not in line and '"aiTitle"' not in line:
                continue
            try:
                e = json.loads(line)
            except ValueError:
                continue
            custom = e.get("customTitle") or custom
            ai = e.get("aiTitle") or ai
    return custom or ai


def is_shell(cmd):
    exe = cmd.split(" ", 1)[0]
    return exe in SHELLS or os.path.basename(exe) in SHELLS


def fg_command(pane_pid, procs):
    """What runs in the pane: the pane process itself unless it is a shell; then
    the shell's children in the terminal's foreground process group (background
    jobs ignored), joined with ' | ' when they are a pipeline; empty for an idle
    shell. (tmux's pane_current_command names only a pipeline's first process.)"""
    if pane_pid not in procs:
        return ""
    cmd = procs[pane_pid][3]
    if not is_shell(cmd):
        return cmd
    fg = sorted(p for p, (pp, pg, tpg, _) in procs.items() if pp == pane_pid and pg == tpg)
    return " | ".join(procs[p][3] for p in fg)


def snapshot(sock):
    stamp = time.strftime("%Y%m%dT%H%M%S")
    procs = proc_table()
    regs = registry(procs)
    fields = ["#{session_created}", "#{session_id}", "#{session_name}", "#{window_id}", "#{window_index}", "#{window_name}",
              "#{window_layout}", "#{window_active}", "#{window_zoomed_flag}", "#{pane_index}", "#{pane_id}",
              "#{pane_pid}", "#{pane_current_path}", "#{pane_active}", "#{pane_left}", "#{pane_top}",
              "#{pane_width}", "#{pane_height}", "#{@restore_key}"]
    # one call for everything: no race with windows closing mid-save, and targets by id
    # never have to be built from names (which may contain '.' or ':')
    rows = [l.split(SEP) for l in tmux(["list-panes", "-a", "-F", SEP.join(fields)], sock)]
    # a window shared by grouped sessions belongs to the session created first
    rows.sort(key=lambda r: (int(r[0]), int(r[1].lstrip("$"))))
    sessions, by_sid, win_owner, seen_sids = [], {}, {}, set()
    for (_, sid_, sname, wid, widx, wname, layout, wact, zoom,
         pidx, pane_id, ppid, cwd, pact, left, top, width, height, rkey) in rows:
        if sid_ not in by_sid:
            by_sid[sid_] = {"name": sname, "windows": [], "_wins": {}}
            sessions.append(by_sid[sid_])
        sess = by_sid[sid_]
        if win_owner.setdefault(wid, sid_) != sid_:
            continue  # a window shared by a session group or link-window: record it once
        if wid not in sess["_wins"]:
            if not rkey:
                # give the window a durable identity, so session-restore can tell it
                # is still open however it is renamed or moved; restore re-applies it
                rkey = f"{socket.gethostname()}/{stamp}/{wid}"
                tmux(["set-option", "-w", "-t", wid, "@restore_key", rkey], sock)
            sess["_wins"][wid] = {"index": int(widx), "name": wname, "layout": layout, "key": rkey,
                                  "active": wact == "1", "zoomed": zoom == "1", "panes": []}
            sess["windows"].append(sess["_wins"][wid])
        pane = {"index": int(pidx), "id": pane_id, "cwd": cwd, "active": pact == "1",
                "left": int(left), "top": int(top), "width": int(width), "height": int(height)}
        if not ppid:
            # a dead pane kept by remain-on-exit (e.g. a finished teammate): no process to read
            pane.update(kind="dead")
            sess["_wins"][wid]["panes"].append(pane)
            continue
        # the lead is the registry entry naming this pane whose process runs inside it
        # (guards against a reused pid, or a second claude that inherited TMUX_PANE)
        lead = next((r for r in regs if (r.get("tmux") or "").endswith("." + pane_id)
                     and descends_from(r["pid"], int(ppid), procs)), None)
        run = fg_command(int(ppid), procs)
        if lead and lead["sessionId"] not in seen_sids:
            seen_sids.add(lead["sessionId"])
            pane.update(kind="lead", session_id=lead["sessionId"],
                        title=title_of(lead["sessionId"]) or lead.get("name", ""),
                        cwd=lead.get("cwd") or cwd)
        elif "--agent-id " in run:
            pane.update(kind="teammate", agent=run.split("--agent-id ", 1)[1].split()[0])
        elif "/claude-pin/" in run:
            pane.update(kind="pin", command=run)
        else:
            pane.update(kind="shell", command=run)
        sess["_wins"][wid]["panes"].append(pane)
    for sess in sessions:
        del sess["_wins"]
    sessions = [s for s in sessions if s["windows"]]  # a grouped session whose windows were all recorded already
    out = [{"session_id": r["sessionId"], "cwd": r.get("cwd", ""), "title": title_of(r["sessionId"]),
            "kind": r.get("kind", "")} for r in regs if r["sessionId"] not in seen_sids]
    out = list({o["session_id"]: o for o in out}.values())
    return {"version": 1, "saved_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "host": socket.gethostname(),
            "tmux_socket": sock or "", "sessions": sessions, "outside_tmux": out}


def q(s):
    return "'" + s.replace("'", "'\\''") + "'"


def render(snap, json_path):
    L = [f"Claude Code sessions and tmux layout — saved {snap['saved_at']} on {snap['host']}",
         "Save again:  ask Claude to save sessions (session-save skill)",
         f"Restore:     ask Claude to restore sessions (session-restore skill), or run",
         f"             ~/.claude/skills/session-restore/scripts/session-restore.py {json_path}", ""]
    for s in snap["sessions"]:
        L += ["=" * 64, f"tmux session: {s['name']}", "=" * 64]
        for w in s["windows"]:
            flags = ("  (active)" if w["active"] else "") + ("  (zoomed)" if w["zoomed"] else "")
            L += ["", f"--- window {s['name']}:{w['index']}  \"{w['name']}\"{flags}", f"    layout: {w['layout']}"]
            for p in w["panes"]:
                act = " *" if p["active"] else ""
                head = f"    pane {p['index']} ({p['id']}){act}"
                if p["kind"] == "lead":
                    L += [f"{head}  CLAUDE LEAD", f"        title:   {p['title']}", f"        session: {p['session_id']}",
                          f"        cwd:     {p['cwd']}",
                          f"        resume:  cd {q(p['cwd'])} && claude --resume {p['session_id']}"]
                elif p["kind"] == "teammate":
                    L.append(f"{head}  teammate {p['agent']} (not restored)")
                elif p["kind"] == "pin":
                    L.append(f"{head}  pin pane (not restored)")
                elif p["kind"] == "dead":
                    L.append(f"{head}  dead pane (not restored)")
                else:
                    L += [f"{head}  shell  cwd: {p['cwd']}", f"        running: {p['command'] or '(idle shell)'}"]
    if snap["outside_tmux"]:
        L += ["", "=" * 64, "Claude sessions outside tmux (not auto-restored)", "=" * 64]
        for o in snap["outside_tmux"]:
            L += [f"    {o['title'] or '(untitled)'}  kind={o['kind'] or '?'}", f"        session: {o['session_id']}",
                  f"        resume:  cd {q(o['cwd'])} && claude --resume {o['session_id']}"]
    return "\n".join(L) + "\n"


def write_atomic(path, text):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".session-save-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.remove(tmp)
        raise


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out-dir", default="")
    ap.add_argument("--socket", default="")
    ap.add_argument("--keep", type=int, default=20)
    ap.add_argument("--archive-dir", default="")
    a = ap.parse_args()
    # an explicit --out-dir (a test, a preview) keeps its archive beside it, so it
    # can never rotate away the real archive's history
    a.archive_dir = a.archive_dir or (os.path.join(a.out_dir, "session-snapshots") if a.out_dir
                                      else os.path.join(CLAUDE_HOME, "state", "session-snapshots"))
    a.out_dir = a.out_dir or os.path.expanduser("~")
    if not os.path.isdir(a.out_dir):
        sys.exit(f"session-save: --out-dir {a.out_dir} is not a directory")
    if not shutil.which("tmux"):
        sys.exit("tmux not found")
    try:
        snap = snapshot(a.socket)
    except RuntimeError as e:
        sys.exit(f"session-save: {e}")
    jp = os.path.join(a.out_dir, ".claude-sessions.json")
    tp = os.path.join(a.out_dir, ".claude-sessions.txt")
    write_atomic(jp, json.dumps(snap, indent=2) + "\n")
    write_atomic(tp, render(snap, jp))
    os.makedirs(a.archive_dir, exist_ok=True)
    now = time.time()
    stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime(now)) + f"-{int(now * 1000) % 1000:03d}"
    shutil.copy(jp, os.path.join(a.archive_dir, f"{stamp}.json"))
    shutil.copy(tp, os.path.join(a.archive_dir, f"{stamp}.txt"))
    for old in sorted(glob.glob(os.path.join(a.archive_dir, "*.json")))[:-max(1, a.keep)]:
        for f in (old, old[:-5] + ".txt"):
            if os.path.exists(f):
                os.remove(f)
    n = {k: 0 for k in ("lead", "shell", "teammate", "pin", "dead")}
    for s in snap["sessions"]:
        for w in s["windows"]:
            for p in w["panes"]:
                n[p["kind"]] += 1
    wins = sum(len(s["windows"]) for s in snap["sessions"])
    print(f"wrote {jp} and {tp}")
    for sess in snap["sessions"]:
        for w in sess["windows"]:
            for p in w["panes"]:
                if p["kind"] == "lead":
                    print(f"  {sess['name']}:{w['index']} \"{w['name']}\": {p['title'] or '(untitled)'}")
    print(f"{len(snap['sessions'])} tmux session(s), {wins} window(s): {n['lead']} Claude lead(s), {n['shell']} shell(s); "
          f"skipped {n['teammate']} teammate(s), {n['pin']} pin pane(s), {n['dead']} dead pane(s); {len(snap['outside_tmux'])} Claude session(s) outside tmux")


if __name__ == "__main__":
    main()
