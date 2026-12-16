#!/bin/sh
# tmux-teammate-hide.sh [WINDOW_ID] — move Claude Code's teammate panes out of sight.
#
# In tmux teammate mode Claude Code opens each teammate in a pane beside the lead.
# The lead already lists its teammates under the prompt, so this moves every
# teammate pane, in any window, into its own window of a detached tmux session,
# TEAMMATE_SESSION (default "claude-teammates"), named after the teammate. The
# teammate keeps running and keeps its pane id, so Claude Code, reap-teammates.sh and
# the spawn gate find it as before; `tmux attach -t claude-teammates` shows them.
#
# A teammate pane is one whose start command has "--agent-id ". Set the tmux option
# @claude_teammates_visible to 1 (globally or on a window) to keep them in place.
# Run from the after-split-window hook in tmux.conf. It checks every window, not just
# WINDOW_ID: a split made by another program (Claude Code) can expand #{window_id} to
# the window you are looking at rather than the one that was split.
dst=${TEAMMATE_SESSION:-claude-teammates}
[ "$(tmux show -gqv @claude_teammates_visible 2>/dev/null)" = 1 ] && exit 0
# Claude Code splits the pane first and starts the teammate in it a moment later, so
# wait (up to ~4s) for a pane whose start command is a teammate's.
i=0
while [ $i -lt 16 ]; do
  tmux list-panes -a -F '#{session_name}	#{pane_start_command}' 2>/dev/null |
    awk -F '\t' -v d="$dst" '$1 != d && index($2, " --agent-id ")' | grep -q . && break
  i=$((i + 1)); sleep 0.25
done
tmux list-panes -a -F '#{session_name}	#{pane_id}	#{window_id}	#{pane_start_command}' 2>/dev/null |
while IFS='	' read -r sess pane win cmd; do
  [ "$sess" = "$dst" ] && continue
  case $cmd in *" --agent-id "*) ;; *) continue ;; esac
  [ "$(tmux show -wqv -t "$win" @claude_teammates_visible 2>/dev/null)" = 1 ] && continue
  name=$(printf '%s\n' "$cmd" | sed -n 's/.* --agent-name \([^ ]*\).*/\1/p')
  # a placeholder window keeps the session alive when no teammate is left
  tmux has-session -t "=$dst" 2>/dev/null ||
    tmux new-session -d -s "$dst" -n idle "printf 'Teammate panes live in the other windows of this session.\n'; exec tail -f /dev/null"
  tmux break-pane -d -s "$pane" -t "=$dst:" -n "${name:-teammate}" 2>/dev/null
done
exit 0
