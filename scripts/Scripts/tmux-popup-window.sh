#!/bin/sh
# C-g C-f floating window: show window $WINDOW of $SESSION in a popup, through a
# hidden session grouped with $SESSION ("$SESSION-popup"), so it is the same window
# and the same nvim, not a copy.
#
#   popup-window.sh toggle CLIENT CLIENT_PID CLIENT_SESSION [SESSION [WINDOW]]
#       run by the key binding:
#       - pressed inside the popup: detach the popup's client, closing the popup
#       - pressed in a terminal that ended up attached to the hidden session (a
#         plain `tmux attach` picks the most recent session): switch it back
#       - otherwise: open the popup
#   popup-window.sh attach SESSION WINDOW
#       run inside the popup: attach to the hidden session at WINDOW
unset TMUX
mode=$1; shift
case $mode in
toggle)
  client=$1 cpid=$2 csess=$3 SESSION=${4:-twid} WINDOW=${5:-1}
  # the popup's client is the popup job itself, so its parent is the tmux server;
  # a terminal's client is a child of its shell
  if [ "$(ps -o ppid= -p "$cpid" | tr -d ' ')" = "$(tmux display-message -p '#{pid}')" ]; then
    exec tmux detach-client -t "$client"
  fi
  case $csess in
  *-popup) exec tmux switch-client -c "$client" -t "=${csess%-popup}:" ;;
  esac
  exec tmux display-popup -c "$client" -E -w 80% -h 80% \
    -T " $SESSION:$WINDOW (C-g C-f to hide) " "$0 attach $SESSION $WINDOW"
  ;;
attach)
  SESSION=${1:-twid} WINDOW=${2:-1} VIEW="${1:-twid}-popup"
  if ! tmux has-session -t "=$VIEW" 2>/dev/null; then
    tmux new-session -d -t "$SESSION" -s "$VIEW" || exit 1
    tmux set-option -t "=$VIEW:" status off
  fi
  # the Claude supervisor pane beside nvim: create it, or restart Claude in it, if needed
  sup=$HOME/Scripts/claude-supervisor/bin/supervisor-pane
  [ -x "$sup" ] && "$sup" "$SESSION:$WINDOW"
  tmux select-window -t "=$VIEW:$WINDOW" 2>/dev/null ||
    tmux display-message "popup: no window $WINDOW in $SESSION"
  # destroy-unattached: the hidden session dies when the popup's client detaches,
  # so it never outlives the popup and a plain `tmux attach` (which picks the most
  # recent session) can't land a terminal on it. Set only AFTER attaching: on an
  # unattached session tmux destroys it the moment the option is set.
  exec tmux attach-session -t "=$VIEW" \; set-option -t "=$VIEW:" destroy-unattached on
  ;;
*)
  sed -n '2,15p' "$0" >&2; exit 2 ;;
esac
