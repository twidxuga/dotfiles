---
name: session-restore
description: Use when the user asks to restore, reopen or bring back their saved Claude Code sessions and tmux windows/panes/layouts as a whole — typically after a reboot or shutdown ("restore my sessions", "bring back my tmux layout"). Reads the snapshot written by session-save. Not for resuming one particular session: that is `claude --resume <id>`.
user-invocable: true
argument-hint: "[snapshot.json] [--dry-run] [--session NAME] [--list]"
---

# session-restore

Rebuild the tmux sessions, windows and panes recorded by `session-save`, and
resume the Claude Code sessions in them.

## Steps

1. **Preview.** Always dry-run first and show the user the report lines (the
   last part of the output — not the tmux commands):

   ```bash
   python3 "${CLAUDE_SKILL_DIR}/scripts/session-restore.py" --dry-run $ARGUMENTS
   ```

   With no snapshot argument it uses the latest save, `~/.claude-sessions.json`.
   If the user wants an older one, `--list` shows the archive in
   `~/.claude/state/session-snapshots/`.

2. **Restore.** Run the same command without `--dry-run`. This starts one
   `claude --resume` per saved session, so do it once the user has seen the
   preview — unless they already asked to restore everything outright, in
   which case the dry-run is just for your report. If the request was about
   one session or one window, stop after the preview and ask.

3. **Report** the restored windows, anything skipped and why, any sessions
   that were outside tmux (their resume commands are printed), and the
   `tmux attach` command if the user is not inside tmux.

## Behaviour

- **Target session.** Each saved tmux session is restored under its own name
  (or `--session NAME`). If that session already exists — e.g. the terminal
  auto-started tmux after the reboot — the windows are added to it, never
  replacing existing windows; a saved index already in use is replaced by
  the next free one after it.
- **Idempotent.** Every saved window carries an identity, the tmux window
  option `@restore_key`, which session-save assigns and restore re-applies
  to the windows it rebuilds (older snapshots fall back to
  `<saved session>/<saved index>`). A window is skipped when all of its
  Claude sessions are still running, or when the target session already
  has a window with its key — however it has been renamed or moved since.
  Running restore twice, or with some sessions still open, adds only what
  is missing. Report lines name each window as `"name" (session:index)`.
- **Claude leads** get a shell in their saved directory with
  `claude --resume <id>` run in it, so the shell remains when Claude exits.
- **Already-running sessions are skipped.** Two processes on one session id
  corrupt its transcript; the registry (`~/.claude/sessions/`) is checked
  first, and an entry counts only if its pid is alive and is a `claude`
  process (its executable is `claude`, `…/claude/versions/<ver>`, or node
  running `…/claude-code/cli.js`; pids are reused after a reboot). A session
  id listed twice in a snapshot is resumed once, and one whose transcript
  is gone (deleted since the save) is skipped and reported.
- **Clean environment.** If restore has to start the tmux server (no tmux
  running yet), it first strips what the running Claude session set for
  itself: every `CLAUDE*` variable (session id, messaging socket and token…)
  plus `AI_AGENT`, `GIT_EDITOR=true` (which would break `git commit` in
  every pane), `COREPACK_ENABLE_AUTO_PIN` and
  `NoDefaultCurrentDirectoryInExePath`.
- **Shell panes** reopen in their directory with the old command (e.g.
  `nvim -S Session.vim`) typed but not run: press Enter to run it. Tunnels
  and editors are never started silently.
- **Not restored:** teammates (their lead re-spawns them), pin panes and
  dead panes.
  A window left with no panes is dropped.
- **Layout.** The saved layout is applied when every pane came back. When
  panes were dropped (teammates, pins), the closest built-in layout is used
  (side by side → `even-horizontal`, stacked → `even-vertical`, one big pane
  plus a column → `main-vertical`, else `tiled`). A layout tmux rejects
  falls back to `tiled`, and the first pane gets its saved share of the
  width (or height). Windows are built at their saved size rather than the
  detached default 80x24, then released (`window-size` unset) so they
  rescale to whatever terminal attaches. Active pane,
  zoom and (for a newly created session) the active window are restored.
- **Missing directories.** A shell pane whose directory is gone opens in
  `$HOME`. A Claude session whose directory is gone is skipped and its
  resume command reported: Claude finds a transcript by its project
  directory, so resuming from elsewhere fails.
- **Failures are per window.** A window tmux refuses to build is reported
  as FAILED and the rest continue; relay those lines to the user.
- **Names.** A tmux session name with `:` is restored with `_` instead
  (tmux cannot target it otherwise). Window names are kept literally,
  `#` included.
- **Dry-run** reflects whether each tmux session already exists and which
  windows are open (it queries the server read-only); the window index a new
  session starts at depends on `base-index`, so it prints the `move-window`
  it may need.

## Options

| Option | Effect |
|---|---|
| `--dry-run` | print the tmux commands and report; change nothing |
| `--list` | list archived snapshots |
| `--session NAME` | restore everything into tmux session NAME |
| `--no-launch` | build windows and panes, type nothing (testing) |
| `--socket NAME` | use `tmux -L NAME` (testing) |

## Testing

`tests/test-session-restore.sh` runs on a private tmux server with a fake
`CLAUDE_HOME` and a fake `claude` on `PATH`; it never touches the real tmux
server or starts a real Claude session.
