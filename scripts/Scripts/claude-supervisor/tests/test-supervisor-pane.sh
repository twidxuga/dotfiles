#!/usr/bin/env bash
# Tests for bin/supervisor-pane on a private tmux server, with `sleep` standing in
# for Claude: never touches the real tmux server.
set -u
here=$(cd "$(dirname "$0")/.." && pwd); SP=$here/bin/supervisor-pane
sock=suptest-$$; T() { tmux -L "$sock" "$@"; }
export SUPERVISOR_TMUX="tmux -L $sock" SUPERVISOR_CMD="sleep 3001" SUPERVISOR_MATCH="^sleep 3001"
trap 'T kill-server 2>/dev/null' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
sup() { T list-panes -t =twid:1 -F '#{pane_id} #{@supervisor}' | awk '$2 == 1 { print $1 }'; }
running() { pgrep -P "$(T display -p -t "$1" '#{pane_pid}')" -f "^sleep 3001" >/dev/null; }

"$SP" twid:1
ok "no tmux session: does nothing" '! T has-session 2>/dev/null'
T -f /dev/null new-session -d -s twid -x 200 -y 50; T set -g base-index 1; T new-window -t twid:1 -n nvim
T kill-window -t twid:0 2>/dev/null
"$SP" twid:1
p=$(sup)
ok "creates one supervisor pane" '[ -n "$p" ] && [ "$(T list-panes -t =twid:1 | wc -l | tr -d " ")" = 2 ]'
sleep 0.5
ok "starts the command in it" 'running "$p"'
ok "it is right of the first pane, 80 wide" '[ "$(T display -p -t "$p" "#{pane_width}")" = 80 ]'
"$SP" twid:1
ok "idempotent: still one supervisor pane" '[ "$(sup | wc -l | tr -d " ")" = 1 ] && [ "$(T list-panes -t =twid:1 | wc -l | tr -d " ")" = 2 ]'
pkill -f "^sleep 3001"; sleep 0.5
ok "command exited: pane falls back to a shell" '! running "$p" && [ "$(sup)" = "$p" ]'
"$SP" twid:1; sleep 0.5
ok "restarts the command in the same pane" '[ "$(sup)" = "$p" ] && running "$p"'
T kill-pane -t "$p"; "$SP" twid:1; sleep 0.3
ok "pane closed: recreated" '[ -n "$(sup)" ] && [ "$(sup)" != "$p" ]'
pkill -f "^sleep 3001"
echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]
