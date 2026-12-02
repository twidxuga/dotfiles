#!/bin/sh
# tmux-reflow-fix.sh WINDOW_ID — undo tmux pushing a shell pane's output into history
# when the pane gets narrower (split-window -h, resize-pane).
#
# tmux re-wraps long lines on a narrower pane but keeps the cursor on the same screen
# row, so every extra wrapped row pushes one row off the top into history, even with
# empty rows below. `resize-pane -T` trims the empty rows below the cursor and pulls
# lines back out of history to fill them.
#
# A reflow push is the one way history grows without `history_added` growing (output
# scrolling and `clear` raise both), so a pane is fixed only when
#   history_size - (history_added - history_collected)
# rose since the last check (kept in the pane option @reflow_base), and the rise is at
# least the rest of the history (see below). Only panes running
# a shell on the normal screen with empty rows below the cursor; editors, Claude and
# other full-screen programs redraw themselves.
# Run from the after-split-window and after-resize-pane hooks in tmux.conf.
w=${1:?window id}
sleep 0.1   # let the shell redraw its prompt after SIGWINCH first
fmt='#{pane_id} #{pane_current_command} #{alternate_on} #{history_size} #{history_added} #{history_collected} #{cursor_y} #{pane_height} #{?@reflow_base,#{@reflow_base},0}'
tmux list-panes -t "$w" -F "$fmt" 2>/dev/null |
while read -r pane cmd alt hist added coll y h base; do
  drift=$((hist - added + coll))
  case $cmd in zsh|bash|sh|fish|dash|-zsh|-bash) shell=1 ;; *) shell=0 ;; esac
  pushed=$((drift - base))
  # -T refills every empty row below the cursor from history, older lines included;
  # so only fix when the pushed lines are at least half the history (after a `clear`,
  # history holds the cleared screen, and pulling that back would undo the clear)
  if [ "$pushed" -gt 0 ] && [ "$((hist - pushed))" -le "$pushed" ] && [ "$shell" = 1 ] &&
     [ "$alt" = 0 ] && [ "$((y + 1))" -lt "$h" ]; then
    tmux resize-pane -T -t "$pane"
    drift=$(tmux display -p -t "$pane" '#{e|-|:#{e|+|:#{history_size},#{history_collected}},#{history_added}}')
  fi
  tmux set -p -t "$pane" @reflow_base "$drift"
done
exit 0
