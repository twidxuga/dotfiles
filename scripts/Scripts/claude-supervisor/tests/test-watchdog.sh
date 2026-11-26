#!/usr/bin/env bash
# Tests for bin/watchdog on a private tmux server with a fake CLAUDE_HOME and hub.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); sock=wd-test-$$
trap 'tmux -L $sock kill-server 2>/dev/null; rm -rf "$tmp"' EXIT
export CLAUDE_HOME=$tmp/claude XDG_STATE_HOME=$tmp/state WATCHDOG_TMUX="tmux -f /dev/null -L $sock" \
  WATCHDOG_HUB_URL=http://127.0.0.1:9   # nothing listens: hub "not ready" unless faked
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
T() { tmux -f /dev/null -L "$sock" "$@"; }
mkdir -p "$CLAUDE_HOME/sessions" "$CLAUDE_HOME/projects/p"
T new-session -d -s twid -n shell -x 200 -y 40
# a pane that looks like an idle Claude prompt and records what is typed into it
pane() { T new-window -d -t "twid:$1" -n "$2" -P -F '#{pane_id}' \
  "printf '❯\xc2\xa0\n'; exec cat >$tmp/typed-$1"; }
reg() {  # sid pane [status]
  printf '{"pid":%s,"sessionId":"%s","tmux":"twid:@x.%s","kind":"interactive","status":"%s","cwd":"/work"}' \
    $$ "$1" "$2" "${3:-idle}" >"$CLAUDE_HOME/sessions/$1.json"; }
say() {  # sid timestamp text [error] [isApiErrorMessage]
  printf '{"type":"assistant","timestamp":"%s","isApiErrorMessage":%s,"error":"%s","message":{"content":[{"type":"text","text":"%s"}]}}\n' \
    "$2" "${5:-true}" "${4:-}" "$3" >>"$CLAUDE_HOME/projects/p/$1.jsonl"; }
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%S.000Z; }
typed() { sleep 0.5; cat "$tmp/typed-$1" 2>/dev/null; }
now=$(date +%s)

p1=$(pane 1 net); reg s1 "$p1"; say s1 "$(iso $((now-600)))" "API Error: Can't reach the API server" server_error
p2=$(pane 2 fresh); reg s2 "$p2"; say s2 "$(iso $((now-30)))" "API Error: Connection lost" server_error
p3=$(pane 3 limit); reg s3 "$p3"; say s3 "$(iso $((now-600)))" "You've hit your 5-hour limit · resets 11:59pm (Europe/London)" rate_limit
p4=$(pane 4 login); reg s4 "$p4"; say s4 "$(iso $((now-600)))" "Please run /login · API Error: 403" authentication_failed
p5=$(pane 5 busy); reg s5 "$p5" busy; say s5 "$(iso $((now-600)))" "API Error: Can't reach the API server" server_error
p6=$(pane 6 fine); reg s6 "$p6"; say s6 "$(iso $((now-600)))" "All done" "" false
sleep 1

WATCHDOG_NOW=$now "$here/bin/watchdog" >/dev/null
ok "network error 10 min old: /recover" '[ "$(typed 1)" = "/recover" ]'
ok "network error 30 s old: wait" '[ -z "$(typed 2)" ]'
ok "limit not reset yet: wait" '[ -z "$(typed 3)" ]'
ok "login error, nobody replied since: wait" '[ -z "$(typed 4)" ]'
ok "busy session untouched" '[ -z "$(typed 5)" ]'
ok "healthy session untouched" '[ -z "$(typed 6)" ]'
ok "logged" 'grep -q "/recover -> twid:1 net" "$XDG_STATE_HOME/claude-supervisor/watchdog.log"'

WATCHDOG_NOW=$((now+60)) "$here/bin/watchdog" >/dev/null
ok "same error not retried" '[ "$(typed 1)" = "/recover" ]'

say s6 "$(iso $((now-60)))" "Back after login" "" false
WATCHDOG_NOW=$((now+60)) "$here/bin/watchdog" >/dev/null
ok "login error: recovered once another session replied" '[ "$(typed 4)" = "/recover" ]'

WATCHDOG_NOW=$((now+86400)) "$here/bin/watchdog" >/dev/null
ok "limit: recovered after the reset time" '[ "$(typed 3)" = "/recover" ]'

# mcphub restart: pid change -> /mcp reconnect into idle sessions with empty prompts
python3 -m http.server 0 --bind 127.0.0.1 --directory "$tmp" >"$tmp/http.log" 2>&1 & srv=$!
mkdir -p "$tmp/api"; echo '{"state":"ready"}' >"$tmp/api/health"; sleep 1
port=$(lsof -a -p $srv -iTCP -sTCP:LISTEN -Fn | sed -n 's/^n.*://p' | head -1)
p7=$(pane 7 hub); reg s7 "$p7"; say s7 "$(iso $((now-600)))" "ok" "" false; sleep 1
export WATCHDOG_HUB_URL=http://127.0.0.1:$port
WATCHDOG_HUB_PID=100 WATCHDOG_NOW=$((now+90000)) "$here/bin/watchdog" >/dev/null
ok "first sight of the hub: nothing typed" '[ -z "$(typed 7)" ]'
WATCHDOG_HUB_PID=200 WATCHDOG_NOW=$((now+90060)) "$here/bin/watchdog" >/dev/null
ok "hub restarted: /mcp reconnect typed" '[ "$(typed 7)" = "/mcp reconnect mcp_hub" ]'
WATCHDOG_HUB_PID=200 WATCHDOG_NOW=$((now+90120)) "$here/bin/watchdog" >/dev/null
ok "reconnect sent once" '[ "$(typed 7 | wc -l | tr -d " ")" = 1 ]'
kill $srv

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
