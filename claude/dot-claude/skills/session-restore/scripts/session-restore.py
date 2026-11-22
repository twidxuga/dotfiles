#!/usr/bin/env python3
"""Rebuild the tmux sessions, windows and panes recorded by session-save, and
resume the Claude Code sessions that lived in them.

usage: session-restore.py [SNAPSHOT] [--dry-run] [--no-launch] [--session NAME]
                          [--socket NAME] [--list]

SNAPSHOT defaults to ~/.claude-sessions.json (the latest save); --list prints the
archived snapshots in ~/.claude/state/session-snapshots/ to pick an older one.

For each saved tmux session: if a session of that name (or --session NAME) is
already running, its windows are added to it; otherwise it is created. Each window
keeps its name and, when free, its index. Panes are recreated in their saved
working directories, then:
  lead      `claude --resume <id>` is typed and run in a shell in the pane, so
            the shell remains when Claude exits. A session that is already
            running anywhere is skipped: two processes on one session corrupt it.
  shell     the command it was running (e.g. `nvim -S Session.vim`) is typed
            but NOT run; press Enter to run it.
  teammate, pin, dead   not restored.
The saved layout is applied when every pane was restored; otherwise the window
is tiled. The active pane, zoom and active window are restored where possible.

--dry-run    print the tmux commands instead of running them
--no-launch  build windows and panes but type nothing into them (for tests)
--socket     use the tmux server started with `tmux -L NAME` (for tests)
CLAUDE_HOME (default ~/.claude) locates the session registry and archive.
"""
import argparse
import glob
import json
import os
import re
import shlex
import subprocess
import sys

CLAUDE_HOME = os.environ.get("CLAUDE_HOME") or os.path.expanduser("~/.claude")
# Variables a running Claude session sets for itself and its tool shells. If
# restore has to start the tmux server, the server's global environment is copied
# from this process: without stripping these, every pane would inherit them — the
# restoring session's identity (session id, messaging socket and token), and
# GIT_EDITOR=true, which silently breaks `git commit` in every restored shell.
# Every CLAUDE* variable goes (claude re-applies its settings.json env at start).
AGENT_ENV = {"AI_AGENT", "GIT_EDITOR", "COREPACK_ENABLE_AUTO_PIN", "NoDefaultCurrentDirectoryInExePath"}


def session_env(name):
    return name.startswith("CLAUDE") or name in AGENT_ENV
UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


class Tmux:
    def __init__(self, sock, dry):
        self.base = ["tmux"] + (["-L", sock] if sock else [])
        self.dry = dry
        self.n = 0
        self.env = {k: v for k, v in os.environ.items() if not session_env(k)}

    def run(self, *args, out=False):
        """Run a tmux command; with out=True return its first output line.
        In dry-run mode print it, and return a placeholder pane id."""
        if self.dry:
            print(shlex.join(self.base + list(args)))
            self.n += 1
            return f"%new{self.n}" if out else ""
        r = subprocess.run(self.base + list(args), capture_output=True, text=True, env=self.env)
        if r.returncode != 0:
            raise RuntimeError(f"{shlex.join(self.base + list(args))}: {r.stderr.strip()}")
        return r.stdout.strip().split("\n")[0] if out else ""

    def query(self, *args):
        r = subprocess.run(self.base + list(args), capture_output=True, text=True, env=self.env)
        return [l for l in r.stdout.split("\n") if l] if r.returncode == 0 else []

    def has_session(self, name):
        return subprocess.run(self.base + ["has-session", "-t", f"={name}"], capture_output=True,
                              env=self.env).returncode == 0


def is_claude(cmd):
    """Whether a ps command line is a Claude Code process: the `claude` binary,
    the native installer's .../claude/versions/<ver>, or node running the npm
    package's cli.js (npm / Homebrew installs)."""
    parts = cmd.strip().split()
    if not parts:
        return False
    exe = parts[0]
    if os.path.basename(exe) == "claude" or "/claude/versions/" in exe:
        return True
    return os.path.basename(exe) == "node" and any("claude-code/cli" in a for a in parts[1:])


def transcript_exists(sid):
    return bool(glob.glob(os.path.join(CLAUDE_HOME, "projects", "*", f"{sid}.jsonl")))


def running_sessions():
    """Session ids of live Claude processes. A registry entry counts only if its
    pid is alive AND its executable is claude, so a pid reused after a
    reboot by an unrelated process does not hide a session."""
    ids = set()
    for f in glob.glob(os.path.join(CLAUDE_HOME, "sessions", "*.json")):
        try:
            r = json.load(open(f))
            pid = int(r["pid"])
        except (OSError, ValueError, KeyError, TypeError):
            continue
        cmd = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
        if is_claude(cmd):
            ids.add(r.get("sessionId"))
    return ids


def list_snapshots():
    arch = os.path.join(CLAUDE_HOME, "state", "session-snapshots")
    files = sorted(glob.glob(os.path.join(arch, "*.json")), reverse=True)
    if not files:
        print(f"no archived snapshots in {arch}")
    for f in files:
        try:
            s = json.load(open(f))
        except (OSError, ValueError):
            print(f"{f}  (unreadable)")
            continue
        leads = [p for x in s.get("sessions", []) for w in x["windows"] for p in w["panes"] if p["kind"] == "lead"]
        wins = sum(len(x["windows"]) for x in s.get("sessions", []))
        print(f"{f}  saved {s.get('saved_at', '?')}  {wins} window(s), {len(leads)} Claude session(s)")


def plan_window(win, running, home, planned):
    """Panes to recreate, and notes about the ones skipped."""
    keep, notes = [], []
    for p in win["panes"]:
        if p["kind"] in ("teammate", "pin", "dead"):
            continue
        cwd = p.get("cwd") or home
        if p["kind"] == "lead":
            sid = p.get("session_id", "")
            if not UUID.match(sid):
                notes.append(f"pane {p['index']}: bad session id {sid!r}, skipped")
                continue
            if sid in running:
                notes.append(f"\"{p.get('title') or sid}\" is already running, skipped")
                continue
            if not transcript_exists(sid):
                notes.append(f"\"{p.get('title') or sid}\": its transcript is gone (session deleted), skipped")
                continue
            if sid in planned:
                notes.append(f"\"{p.get('title') or sid}\" appears twice in the snapshot, resumed once")
                continue
            if not os.path.isdir(cwd):
                # claude finds a transcript by its project directory: resuming from $HOME would fail
                notes.append(f"\"{p.get('title') or sid}\": {cwd} no longer exists, skipped — "
                             f"recreate it, then: cd {shlex.quote(cwd)} && claude --resume {sid}")
                continue
        elif not os.path.isdir(cwd):
            notes.append(f"pane {p['index']}: {cwd} no longer exists, opened in {home}")
            cwd = home
        if p["kind"] == "lead":
            planned.add(p["session_id"])
        keep.append(dict(p, cwd=cwd))
    return keep, notes


def approx_layout(panes):
    """A built-in layout close to the saved geometry, for a window that lost
    panes (teammates, pins) so the saved layout string no longer fits."""
    if not all("left" in p and "top" in p for p in panes):
        return "tiled"
    if len({p["top"] for p in panes}) == 1:
        return "even-horizontal"
    if len({p["left"] for p in panes}) == 1:
        return "even-vertical"
    first, rest = panes[0], panes[1:]
    if all(p["left"] > first["left"] for p in rest) and len({p["left"] for p in rest}) == 1:
        return "main-vertical"
    if all(p["top"] > first["top"] for p in rest) and len({p["top"] for p in rest}) == 1:
        return "main-horizontal"
    return "tiled"


def window_size(layout):
    """(width, height) from a layout string 'csum,WxH,...', or None."""
    m = re.match(r"^[0-9a-f]{4},(\d+)x(\d+),", layout or "")
    return (int(m.group(1)), int(m.group(2))) if m else None


def size_main_pane(tm, layout, panes, first_id, saved):
    """Give an approximated layout the saved proportions: the first pane of a
    side-by-side (stacked) layout gets its saved share of the width (height)."""
    if not saved or "width" not in panes[0]:
        return
    if layout in ("main-vertical", "even-horizontal"):
        pct = round(100 * panes[0]["width"] / saved[0])
        tm.run("resize-pane", "-t", first_id, "-x", f"{min(max(pct, 5), 95)}%")
    elif layout in ("main-horizontal", "even-vertical"):
        pct = round(100 * panes[0]["height"] / saved[1])
        tm.run("resize-pane", "-t", first_id, "-y", f"{min(max(pct, 5), 95)}%")


def wname(name):
    return name.replace("#", "##")  # -n is format-expanded: keep a literal #


def build_window(tm, name, win, panes, launch, state, key):
    """Create one window; returns the pane id to treat as its active pane."""
    first = panes[0]
    saved = window_size(win.get("layout"))
    if not state["exists"]:
        # build at the saved size, not the detached default 80x24, so splits and
        # layouts get their real proportions; the window resizes on attach
        size = ["-x", str(saved[0]), "-y", str(saved[1])] if saved else []
        pid = tm.run("new-session", "-d", "-s", name, "-n", wname(win["name"]), "-c", first["cwd"],
                     *size, "-P", "-F", "#{pane_id}", out=True)
        state["exists"] = state["created"] = True
        if tm.dry:
            print(f"# then, if base-index is not {win['index']}:")
            tm.run("move-window", "-s", pid, "-t", f"={name}:{win['index']}")
            state["used"] = {win["index"]}
        else:
            cur = int(tm.query("display-message", "-p", "-t", pid, "#{window_index}")[0])
            if cur != win["index"]:
                tm.run("move-window", "-s", pid, "-t", f"={name}:{win['index']}")
            state["used"] = {win["index"]}
    else:
        idx = win["index"]  # the saved index, else the next free one after it: same in dry-run
        while idx in state["used"]:
            idx += 1
        pid = tm.run("new-window", "-d", "-t", f"={name}:{idx}",
                     "-n", wname(win["name"]), "-c", first["cwd"], "-P", "-F", "#{pane_id}", out=True)
        state["used"].add(idx)
    resized = False
    if saved and len(panes) > 1:
        try:
            tm.run("resize-window", "-t", pid, "-x", str(saved[0]), "-y", str(saved[1]))
            resized = True
        except RuntimeError:
            pass  # sizing is cosmetic; an attached client may hold the size
    tm.run("set-option", "-w", "-t", pid, "@restore_key", key)
    ids = [pid]
    for p in panes[1:]:
        ids.append(tm.run("split-window", "-d", "-t", ids[-1], "-c", p["cwd"], "-P", "-F", "#{pane_id}", out=True))
        tm.run("select-layout", "-t", pid, "tiled")  # keeps room for the next split
    if len(panes) > 1 or len(win["panes"]) == 1:
        layout = win["layout"] if len(panes) == len(win["panes"]) else approx_layout(panes)
        try:
            tm.run("select-layout", "-t", pid, layout)
            if layout != win["layout"] and len(panes) > 1:
                size_main_pane(tm, layout, panes, pid, saved)
        except RuntimeError:
            tm.run("select-layout", "-t", pid, "tiled")  # saved string unusable (edited, other tmux)
    if launch:
        for p, i in zip(panes, ids):
            if p["kind"] == "lead":
                tm.run("send-keys", "-t", i, f"claude --resume {p['session_id']}", "Enter")
            elif p.get("command"):
                tm.run("send-keys", "-t", i, "-l", "--", p["command"])
    if resized:
        # resize-window pins the window (window-size manual); unpin it so it
        # follows the attached client's size again, keeping its proportions
        tm.run("set-option", "-w", "-u", "-t", pid, "window-size")
    act = next((i for p, i in zip(panes, ids) if p.get("active")), ids[0])
    tm.run("select-pane", "-t", act)
    if win.get("zoomed") and len(ids) > 1:
        tm.run("resize-pane", "-Z", "-t", act)
    return act


def restore(snap, tm, target, launch, running):
    home = os.path.expanduser("~")
    report, planned = [], set()  # planned: session ids resumed this run, never twice
    for sess in snap.get("sessions", []):
        name = target or sess["name"]
        if ":" in name:
            # tmux accepts ':' in a name but can never target it again (=a:b:1 means session a)
            report.append(f"{name}: tmux cannot target a session name containing ':', using {name.replace(':', '_')!r}")
            name = name.replace(":", "_")
        exists = tm.has_session(name)
        state = {"exists": exists, "created": False,
                 "used": {int(i) for i in tm.query("list-windows", "-t", f"={name}", "-F", "#{window_index}")} if exists else set()}
        active_win = None
        # windows a previous restore built carry @restore_key (saved session/index),
        # whatever they have been renamed to since
        open_keys = set(tm.query("list-windows", "-t", f"={name}", "-F", "#{@restore_key}")) if exists else set()
        for win in sess["windows"]:
            # restore is idempotent: a window whose Claude sessions all still run, or
            # that an earlier restore already rebuilt, is still open, so leave it be
            # the window's identity: carried by session-save from the tmux window
            # (survives index shifts and renames); older snapshots: session/index
            key = win.get("key") or f"{sess['name']}/{win['index']}"
            label = f"window \"{win['name']}\" ({sess['name']}:{win['index']})"
            leads = [p for p in win["panes"] if p["kind"] == "lead"]
            live = leads and all(p.get("session_id") in running for p in leads)
            if live or key in open_keys:
                why = "its Claude session is still running" if live else "that window is already open"
                report.append(f"{name}: {label}: skipped, {why}")
                continue
            panes, notes = plan_window(win, running, home, planned)
            report += [f"{name}: {label}: {n}" for n in notes]
            if not panes:
                continue
            try:
                act = build_window(tm, name, win, panes, launch, state, key)
            except RuntimeError as e:
                report.append(f"{name}: {label}: FAILED, continuing with the rest: {e}")
                continue
            if win.get("active"):
                active_win = act
            n_leads = sum(p["kind"] == "lead" for p in panes)
            report.append(f"{name}: {label}: {len(panes)} pane(s), {n_leads} Claude session(s)"
                          + ("" if launch or not n_leads else " (not launched)"))
        if state["created"] and active_win:
            try:
                tm.run("select-window", "-t", active_win)
            except RuntimeError as e:
                report.append(f"{name}: could not select the active window: {e}")
    for o in snap.get("outside_tmux", []):
        sid, title = o.get("session_id", ""), o.get("title") or o.get("session_id", "")
        if sid in running:
            report.append(f"outside tmux: {title} is already running")
        elif not UUID.match(sid) or not transcript_exists(sid):
            report.append(f"outside tmux: {title}: its transcript is gone (session deleted)")
        else:
            report.append(f"outside tmux, not restored: {title} — "
                          f"cd {shlex.quote(o.get('cwd', '~'))} && claude --resume {sid}")
    return report


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("snapshot", nargs="?", default=os.path.expanduser("~/.claude-sessions.json"))
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-launch", action="store_true")
    ap.add_argument("--session", default="")
    ap.add_argument("--socket", default="")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    if a.list:
        return list_snapshots()
    try:
        snap = json.load(open(a.snapshot))
    except (OSError, ValueError) as e:
        sys.exit(f"session-restore: cannot read {a.snapshot}: {e}")
    if snap.get("version") != 1:
        sys.exit(f"session-restore: {a.snapshot} is not a version-1 session-save snapshot")
    tm = Tmux(a.socket, a.dry_run)
    try:
        report = restore(snap, tm, a.session, not a.no_launch, running_sessions())
    except RuntimeError as e:
        sys.exit(f"session-restore: {e}")
    print(f"snapshot saved {snap.get('saved_at', '?')} on {snap.get('host', '?')}")
    print("\n".join(report))
    if not a.dry_run and not os.environ.get("TMUX"):
        names = sorted({a.session or s["name"] for s in snap.get("sessions", [])})
        print("attach with: " + " or ".join(f"tmux {'-L ' + a.socket + ' ' if a.socket else ''}attach -t {shlex.quote(n)}" for n in names))


if __name__ == "__main__":
    main()
