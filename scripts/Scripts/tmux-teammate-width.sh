#!/bin/sh
# tmux-teammate-width.sh WINDOW_ID — give Claude Code's teammate panes half the window
# instead of 70%.
#
# Claude Code (tmux teammate mode) splits the first teammate off with
# `split-window -h -l 70%`, and from the second one on runs `select-layout
# main-vertical` and `resize-pane -t <leader> -x 30%`. There is no setting for it,
# so this resizes the leader back to TEAMMATE_LEADER_PCT (default 50) of the window.
#
# It acts only when the window looks like that layout: the top-left pane runs Claude,
# spans the full height (no pin pane above it), has other panes beside it, and is
# within 2 columns of 30% of the window. A width you set yourself is left alone.
# Run from the after-split-window and after-resize-pane hooks in tmux.conf; the
# resize it makes fires the hook again, which then finds nothing to do.
w=${1:?window id}
pct=${TEAMMATE_LEADER_PCT:-50}
sleep 0.2   # let Claude finish its split/resize sequence
ww=$(tmux display -p -t "$w" '#{window_width}' 2>/dev/null) || exit 0
n=$(tmux display -p -t "$w" '#{window_panes}')
[ "${n:-1}" -ge 2 ] || exit 0
tmux list-panes -t "$w" -F '#{pane_id} #{pane_left} #{pane_top} #{pane_width} #{pane_height} #{window_height} #{pane_current_command}' |
while read -r pane left top pw ph wh cmd; do
  [ "$left" = 0 ] && [ "$top" = 0 ] || continue
  [ "$ph" = "$wh" ] || exit 0
  case $cmd in claude|[0-9]*.[0-9]*.[0-9]*) ;; *) exit 0 ;; esac
  d=$((pw - ww * 30 / 100)); [ "$d" -lt 0 ] && d=$((-d))
  [ "$d" -le 2 ] && tmux resize-pane -t "$pane" -x "$((ww * pct / 100))"
  exit 0
done
exit 0
