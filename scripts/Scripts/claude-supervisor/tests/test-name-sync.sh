#!/usr/bin/env bash
# Tests for bin/name-sync on a private tmux server with a fake CLAUDE_HOME.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); sock=ns-test-$$
trap 'tmux -L $sock kill-server 2>/dev/null; rm -rf "$tmp"' EXIT
export CLAUDE_HOME=$tmp/claude XDG_STATE_HOME=$tmp/state NAME_SYNC_TMUX="tmux -f /dev/null -L $sock"
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
T() { tmux -f /dev/null -L "$sock" "$@"; }
mkdir -p "$CLAUDE_HOME/sessions"
T new-session -d -s twid -n shell -x 200 -y 40
win() {  # index name -> "window_id pane_id"
  T new-window -d -t "twid:$1" -n "$2" -P -F '#{window_id} #{pane_id}' 'sleep 600'; }
reg() {  # file pid sid wid pane name source [extra-json]
  printf '{"pid":%s,"sessionId":"%s","kind":"interactive","tmux":"twid:%s.%s","cwd":"/work","name":"%s","nameSource":"%s"%s}' \
    "$2" "$3" "$4" "$5" "$6" "$7" "${8:-}" >"$CLAUDE_HOME/sessions/$1.json"; }
name_of() { T display -p -t "$1" '#W'; }
run() { "$here/bin/name-sync"; }

read w1 p1 < <(win 1 "my window"); reg a $$ s1 "$w1" "$p1" "apps-1a" derived
read w2 p2 < <(win 2 "second");    reg b $$ s2 "$w2" "$p2" "second" user
read w3 p3 < <(win 3 "viewer win"); reg c $$ s3 "$w3" "$p3" "apps-3c" derived ',"parkedJobId":"j1"'
T select-pane -t "$p3" -T "✳ bg one"
printf '{"pid":%s,"sessionId":"bg1","kind":"bg","tmux":null,"name":"bg one","nameSource":"user"}' $$ >"$CLAUDE_HOME/sessions/bg.json"
read w4 p4 < <(win 4 "nvim")
printf '{"pid":%s,"sessionId":"sup","kind":"interactive","tmux":"twid:%s.%s","cwd":"%s","name":"supervisor","nameSource":"user"}' \
  $$ "$w4" "$p4" "$here" >"$CLAUDE_HOME/sessions/sup.json"

run
ok "first pass renames nothing" '[ "$(name_of $w1)" = "my window" ] && [ "$(name_of $w2)" = second ] && [ "$(name_of $w3)" = "viewer win" ]'

reg a $$ s1 "$w1" "$p1" "my new name" user; run
ok "user rename -> window renamed" '[ "$(name_of $w1)" = "my new name" ]'
ok "logged" 'grep -q "my new name" "$XDG_STATE_HOME/claude-supervisor/name-sync.log"'

reg b $$ s2 "$w2" "$p2" "auto name" derived; run
ok "derived name change -> window untouched" '[ "$(name_of $w2)" = second ]'

T rename-window -t "$w1" "typed by hand"; run
ok "renaming the window by hand changes nothing" '[ "$(name_of $w1)" = "typed by hand" ]'

printf '{"pid":%s,"sessionId":"bg1","kind":"bg","tmux":null,"name":"bg two","nameSource":"user"}' $$ >"$CLAUDE_HOME/sessions/bg.json"
T select-pane -t "$p3" -T "⠂ bg two"; run
ok "background session renamed -> viewer window renamed" '[ "$(name_of $w3)" = "bg two" ]'

T select-pane -t "$p3" -T "✳ some task title"; run
ok "pane title not matching a background name -> untouched" '[ "$(name_of $w3)" = "bg two" ]'

printf '{"pid":%s,"sessionId":"sup","kind":"interactive","tmux":"twid:%s.%s","cwd":"%s","name":"renamed sup","nameSource":"user"}' \
  $$ "$w4" "$p4" "$here" >"$CLAUDE_HOME/sessions/sup.json"; run
ok "supervisor window untouched" '[ "$(name_of $w4)" = nvim ]'

reg a 999999 s1 "$w1" "$p1" "dead" user; run
ok "dead pid ignored" '[ "$(name_of $w1)" = "typed by hand" ]'

# --watch --session: one instance at a time, exits when the session ends
T new-session -d -s life 'sleep 600'
"$here/bin/name-sync" --watch --session life & w=$!
sleep 1
"$here/bin/name-sync" --watch --session life & w2=$!
sleep 1
ok "second watcher exits at once" '! kill -0 $w2 2>/dev/null'
ok "first watcher running" 'kill -0 $w 2>/dev/null'
T kill-session -t life; sleep 3
ok "watcher exits when its session ends" '! kill -0 $w 2>/dev/null'
ok "stop logged" 'grep -q "session life gone" "$XDG_STATE_HOME/claude-supervisor/name-sync.log"'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
