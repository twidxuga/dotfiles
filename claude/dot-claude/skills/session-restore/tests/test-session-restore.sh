#!/usr/bin/env bash
# test-session-restore.sh — session-restore against a private tmux server (-L),
# a fake CLAUDE_HOME and a fake `claude` on PATH. Never touches the real tmux
# server, ~/.claude, or a real Claude session.
set -uo pipefail
RESTORE="$(cd "$(dirname "$0")/../scripts" && pwd)/session-restore.py"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }
SOCK="srtest-$$"; T="$(mktemp -d)"; RUNPID=""
cleanup(){ tmux -L "$SOCK" kill-server 2>/dev/null; [ -n "$RUNPID" ] && kill "$RUNPID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
tm(){ tmux -L "$SOCK" "$@"; }
export CLAUDE_HOME="$T/home"; mkdir -p "$CLAUDE_HOME/sessions" "$CLAUDE_HOME/state/session-snapshots" "$T/bin" "$T/w 1"
# fake claude: records how it was launched; /bin/sh panes so no rc file can reset PATH
printf '#!/bin/sh\necho "$PWD|$*" >> %s/launched\nexec sleep 300\n' "$T" > "$T/bin/claude"; chmod +x "$T/bin/claude"
export PATH="$T/bin:$PATH" SHELL=/bin/sh
unset TMUX
A=aaaaaaaa-1111-2222-3333-44444444444a; B=bbbbbbbb-1111-2222-3333-44444444444a; R=cccccccc-1111-2222-3333-44444444444a
mkdir -p "$CLAUDE_HOME/projects/p"
for x in $A $B $R eeeeeeee-1111-2222-3333-44444444444a 99999999-1111-2222-3333-44444444444a; do : > "$CLAUDE_HOME/projects/p/$x.jsonl"; done   # transcripts exist
bash -c 'exec -a claude sleep 400' & RUNPID=$!; disown   # argv[0] "claude", as ps shows a real one
printf '{"pid":%d,"sessionId":"%s"}\n' "$RUNPID" "$R" > "$CLAUDE_HOME/sessions/$RUNPID.json"   # R is "already running"
# a registry entry whose pid is alive but is not claude (pid reused after a reboot): B must still
# restore. This shell's command line holds a ~/.claude path, so a substring match would be fooled.
printf '{"pid":%d,"sessionId":"%s"}\n' "$$" "$B" > "$CLAUDE_HOME/sessions/$$.json"
cat > "$T/snap.json" <<JSON
{"version":1,"saved_at":"2026-10-08T23:00:00+0100","host":"test","sessions":[{"name":"r sess","windows":[
 {"index":3,"name":"it's three","layout":"","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%1","cwd":"$T/w 1","active":false,"kind":"lead","session_id":"$A","title":"A"},
   {"index":2,"id":"%2","cwd":"$T","active":true,"kind":"shell","command":"echo typed-not-run"},
   {"index":3,"id":"%3","cwd":"$T","active":false,"kind":"teammate","agent":"x@session-1"}]},
 {"index":7,"name":"seven","layout":"","active":true,"zoomed":true,"panes":[
   {"index":1,"id":"%4","cwd":"$T","active":true,"kind":"lead","session_id":"$B","title":"B"},
   {"index":2,"id":"%5","cwd":"$T/gone","active":false,"kind":"shell","command":""},
   {"index":3,"id":"%6","cwd":"$T","active":false,"kind":"lead","session_id":"$R","title":"Running one"},
   {"index":4,"id":"%7","cwd":"$T","active":false,"kind":"pin","command":"less /tmp/claude-pin/x"}]},
 {"index":9,"name":"only skipped","layout":"","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%8","cwd":"$T","active":true,"kind":"teammate","agent":"y@session-1"}]},
 {"index":11,"name":"solo","layout":"","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%9","cwd":"$T","active":true,"kind":"lead","session_id":"$R","title":"Running solo"},
   {"index":2,"id":"%10","cwd":"$T","active":false,"kind":"shell","command":""}]}]}],
 "outside_tmux":[{"session_id":"99999999-1111-2222-3333-44444444444a","cwd":"/tmp","title":"Outside","kind":"interactive"}]}
JSON

echo "dry run touches nothing"
out=$(python3 "$RESTORE" "$T/snap.json" --socket "$SOCK" --dry-run); rc=$?
check "dry-run exit 0" "$rc" "0"
check "no server started" "$(tm list-sessions 2>/dev/null | wc -l | tr -d ' ')" "0"
check "dry-run prints the resume" "$(printf '%s\n' "$out" | grep -c "send-keys -t %new1 'claude --resume $A' Enter")" "1"

echo "restore into a new tmux session"
out=$(python3 "$RESTORE" "$T/snap.json" --socket "$SOCK"); rc=$?
check "exit 0" "$rc" "0"
sleep 1.5
check "windows keep index and name; all-skipped window dropped" "$(tm list-windows -t '=r sess' -F '#{window_index}:#{window_name}' | tr '\n' ' ')" "3:it's three 7:seven "
check "window 3 panes (teammate dropped)" "$(tm list-panes -t '=r sess:3' | wc -l | tr -d ' ')" "2"
check "window 7 panes (running lead and pin dropped)" "$(tm list-panes -t '=r sess:7' | wc -l | tr -d ' ')" "2"
check "launched A in its cwd and B" "$(sort "$T/launched" | tr '\n' ' ')" "$T/w 1|--resume $A $T|--resume $B "
check "running session not relaunched" "$(grep -c "$R" "$T/launched")" "0"
check "shell command typed, not run" "$(tm capture-pane -p -t '=r sess:3.2' | grep -c 'typed-not-run')" "1"
check "active window restored" "$(tm list-windows -t '=r sess' -F '#{window_active} #{window_index}' | awk '$1==1{print $2}')" "7"
check "zoom restored" "$(tm display -p -t '=r sess:7' '#{window_zoomed_flag}')" "1"
check "active pane of window 3 restored" "$(tm display -p -t '=r sess:3' '#{pane_index}')" "2"
check "missing cwd falls back to home" "$(tm list-panes -t '=r sess:7' -F '#{pane_current_path}' | grep -c "^$HOME$")" "1"
check "report names the running skip" "$(printf '%s\n' "$out" | grep -c '"Running one" is already running, skipped')" "1"
check "a window whose only lead runs is skipped whole" "$(printf '%s\n' "$out" | grep -c 'window "solo" (r sess:11): skipped, its Claude session is still running')" "1"
check "report lists outside-tmux session" "$(printf '%s\n' "$out" | grep -c 'outside tmux, not restored: Outside')" "1"
check "attach hint" "$(printf '%s\n' "$out" | grep -c "tmux -L $SOCK attach -t 'r sess'")" "1"

echo "restore again into the existing session: windows appended, nothing clobbered"
rm -f "$T/launched"
python3 "$RESTORE" "$T/snap.json" --socket "$SOCK" --no-launch >/dev/null; rc=$?
check "exit 0" "$rc" "0"
check "idempotent: no window duplicated" "$(tm list-windows -t '=r sess' | wc -l | tr -d ' ')" "2"
tm rename-window -t '=r sess:3' renamed
tm kill-window -t '=r sess:7'
tm new-window -d -t '=r sess:7' -n mine
python3 "$RESTORE" "$T/snap.json" --socket "$SOCK" --no-launch >/dev/null
check "renamed window not duplicated; closed one back at the next free index" "$(tm list-windows -t '=r sess' -F '#{window_index}:#{window_name}' | tr '\n' ' ')" "3:renamed 7:mine 8:seven "
check "a user window that shares a saved name is not mistaken for it" "$(python3 "$RESTORE" "$T/snap.json" --socket "$SOCK" --session fresh2 --dry-run | grep -c 'already open')" "0"
check "--no-launch launches nothing" "$(cat "$T/launched" 2>/dev/null | wc -l | tr -d ' ')" "0"
check "active window left alone in an existing session" "$(tm list-windows -t '=r sess' -F '#{window_active} #{window_index}' | awk '$1==1{print $2}')" "3"

echo "--session renames the target"
python3 "$RESTORE" "$T/snap.json" --socket "$SOCK" --no-launch --session other >/dev/null
check "new session 'other'" "$(tm list-windows -t '=other' -F '#{window_index}' | tr '\n' ' ')" "3 7 "

echo "bad input"
python3 "$RESTORE" "$T/nope.json" --socket "$SOCK" >/dev/null 2>&1; check "missing file exit 1" "$?" "1"
echo '{"version":2}' > "$T/v2.json"
python3 "$RESTORE" "$T/v2.json" --socket "$SOCK" >/dev/null 2>&1; check "unknown version exit 1" "$?" "1"
sed "s/$A/not-a-uuid/" "$T/snap.json" > "$T/bad.json"
out=$(python3 "$RESTORE" "$T/bad.json" --socket "$SOCK" --dry-run --session fresh)
check "bad session id skipped, never typed" "$(printf '%s\n' "$out" | grep -c 'not-a-uuid')" "1"
check "…and reported, not sent" "$(printf '%s\n' "$out" | grep -c 'send-keys.*not-a-uuid')" "0"

echo "round-1 review regressions"
G="$T/gone-dir"
cat > "$T/adv.json" <<JSON
{"version":1,"saved_at":"x","host":"t","sessions":[{"name":"a:b","windows":[
 {"index":1,"name":"bad layout #{session_name}","layout":"garbage","active":true,"zoomed":false,"panes":[
   {"index":1,"id":"%1","cwd":"$T","active":true,"kind":"shell","command":"-zsh"}]},
 {"index":2,"name":"gone lead","layout":"","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%2","cwd":"$G","active":true,"kind":"lead","session_id":"eeeeeeee-1111-2222-3333-44444444444a","title":"Gone"}]},
 {"index":3,"name":"side by side","layout":"0000,200x40,0,0{49x40,0,0,1,99x40,50,0,2,49x40,150,0,3}","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%3","cwd":"$T","active":true,"kind":"shell","command":"","left":0,"top":0,"width":49,"height":40},
   {"index":2,"id":"%4","cwd":"$T","active":false,"kind":"teammate","agent":"t@s","left":50,"top":0,"width":99,"height":40},
   {"index":3,"id":"%5","cwd":"$T","active":false,"kind":"shell","command":"","left":150,"top":0,"width":49,"height":40}]}]}],"outside_tmux":[]}
JSON
out=$(python3 "$RESTORE" "$T/adv.json" --socket "$SOCK" 2>&1); rc=$?
check "exit 0 despite a bad layout" "$rc" "0"
check "colon in session name replaced" "$(tm has-session -t '=a_b' 2>/dev/null && echo yes)" "yes"
check "bad layout does not stop later windows" "$(tm list-windows -t '=a_b' -F '#{window_name}' | tail -1)" "side by side"
check "# kept literally in window name" "$(tm list-windows -t '=a_b' -F '#{window_name}' | head -1)" 'bad layout #{session_name}'
sleep 0.5
check "command starting with - typed via --" "$(tm capture-pane -p -t '=a_b:1.1' | grep -c -- '-zsh')" "1"
check "lead with a missing cwd skipped, with a manual command" "$(printf '%s\n' "$out" | grep -c "no longer exists, skipped .*claude --resume eeeeeeee")" "1"
check "dropped teammate: side-by-side kept (even-horizontal)" "$(tm list-panes -t '=a_b:3' -F '#{pane_top}' | sort -u | wc -l | tr -d ' ')" "1"
check "…at the saved window size" "$(tm display -p -t '=a_b:3' '#{window_width}x#{window_height}')" "200x40"
check "…with the first pane's saved share of the width (~25%)" "$(tm list-panes -t '=a_b:3' -F '#{pane_width}' | head -1 | awk '{print ($1 >= 45 && $1 <= 55) ? "yes" : $1}')" "yes"

echo "round-2 review regressions"
# a valid two-pane layout, taken from a real window on a scratch session
SCR=$(tm new-session -d -s scratch -x 150 -y 40 -P -F '#{pane_id}')
tm split-window -h -t "$SCR" -l 30
LAY=$(tm list-windows -t '=scratch' -F '#{window_layout}'); tm kill-session -t '=scratch'
D=dddddddd-1111-2222-3333-44444444444a; N=ffffffff-1111-2222-3333-44444444444a
: > "$CLAUDE_HOME/projects/p/$N.jsonl"   # N has a transcript; D was deleted
bash -c "exec -a node perl -e 'sleep 400' /opt/lib/node_modules/@anthropic-ai/claude-code/cli.js" & NODEPID=$!; disown
printf '{"pid":%d,"sessionId":"%s"}\n' "$NODEPID" "$N" > "$CLAUDE_HOME/sessions/$NODEPID.json"
cat > "$T/r2.json" <<JSON
{"version":1,"saved_at":"x","host":"t","sessions":[{"name":"r2","windows":[
 {"index":1,"name":"exact","layout":"$LAY","active":true,"zoomed":false,"panes":[
   {"index":1,"id":"%1","cwd":"$T","active":true,"kind":"shell","command":""},
   {"index":2,"id":"%2","cwd":"$T","active":false,"kind":"shell","command":""}]},
 {"index":2,"name":"deleted","layout":"","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%3","cwd":"$T","active":true,"kind":"lead","session_id":"$D","title":"Deleted one"}]},
 {"index":3,"name":"node claude","layout":"","active":false,"zoomed":false,"panes":[
   {"index":1,"id":"%4","cwd":"$T","active":true,"kind":"lead","session_id":"$N","title":"Via node"}]}]}],"outside_tmux":[]}
JSON
tm kill-server 2>/dev/null   # restore must start the server itself, from a "Claude" environment
out=$(CLAUDECODE=1 CLAUDE_CODE_SESSION_ID=parent-id CLAUDE_CODE_MESSAGING_TOKEN=secret python3 "$RESTORE" "$T/r2.json" --socket "$SOCK" --no-launch)
check "a valid saved layout is reproduced exactly" "$(tm list-panes -t '=r2:1' -F '#{pane_left},#{pane_top},#{pane_width}x#{pane_height}' | tr '\n' ' ')" "0,0,119x40 120,0,30x40 "
check "server env free of the restoring session's identity" "$(tm show-environment -g 2>/dev/null | grep -cE '^(CLAUDECODE|CLAUDE_CODE_SESSION_ID|CLAUDE_CODE_MESSAGING_TOKEN)=')" "0"
check "a deleted session is skipped and reported" "$(printf '%s\n' "$out" | grep -c '"Deleted one": its transcript is gone')" "1"
check "claude run via node counts as running" "$(printf '%s\n' "$out" | grep -c 'window "node claude" (r2:3): skipped, its Claude session is still running')" "1"
kill "$NODEPID" 2>/dev/null

echo "round-3 review regressions"
SAVE="$(cd "$(dirname "$RESTORE")/../../session-save/scripts" && pwd)/session-save.py"
check "GIT_EDITOR / AI_AGENT not leaked into a server restore started" "$(tm show-environment -g 2>/dev/null | grep -cE '^(GIT_EDITOR|AI_AGENT)=')" "0"
check "multi-pane window follows the client size again (window-size not pinned)" "$(tm show-options -w -t '=r2:1' window-size 2>/dev/null | wc -l | tr -d ' ')" "0"
# index drift: tmux auto-started "drift" with its own window 1; restore S1 {1:a,2:b,3:c} shifts them
tm new-session -d -s drift -n zsh -c "$T"
cat > "$T/s1.json" <<JSON
{"version":1,"saved_at":"x","host":"t","sessions":[{"name":"drift","windows":[
 {"index":1,"name":"a","layout":"","active":true,"zoomed":false,"panes":[{"index":1,"id":"%1","cwd":"$T","active":true,"kind":"shell","command":""}]},
 {"index":2,"name":"b","layout":"","active":false,"zoomed":false,"panes":[{"index":1,"id":"%2","cwd":"$T","active":true,"kind":"shell","command":""}]},
 {"index":3,"name":"c","layout":"","active":false,"zoomed":false,"panes":[{"index":1,"id":"%3","cwd":"$T","active":true,"kind":"shell","command":""}]}]}],"outside_tmux":[]}
JSON
python3 "$RESTORE" "$T/s1.json" --socket "$SOCK" --no-launch >/dev/null
mkdir -p "$T/s2"; python3 "$SAVE" --socket "$SOCK" --out-dir "$T/s2" >/dev/null
tm kill-window -t "=drift:$(tm list-windows -t '=drift' -F '#{window_index} #{window_name}' | awk '$2=="b"{print $1}')"
out=$(python3 "$RESTORE" "$T/s2/.claude-sessions.json" --socket "$SOCK" --no-launch)
check "after drift, only the closed window is rebuilt" "$(tm list-windows -t '=drift' -F '#{window_name}' | sort | tr '\n' ' ')" "a b c zsh "
check "…and the report says the others were already there" "$(printf '%s\n' "$out" | grep -c '^drift: .*already open')" "3"
# outside-tmux entries: running / deleted ones are not offered a resume command
cat > "$T/out.json" <<JSON
{"version":1,"saved_at":"x","host":"t","sessions":[],"outside_tmux":[
 {"session_id":"$R","cwd":"/tmp","title":"Runs","kind":"interactive"},
 {"session_id":"$D","cwd":"/tmp","title":"Gone","kind":"interactive"}]}
JSON
out=$(python3 "$RESTORE" "$T/out.json" --socket "$SOCK" --dry-run)
check "outside: running one not offered" "$(printf '%s\n' "$out" | grep -c 'outside tmux: Runs is already running')" "1"
check "outside: deleted one not offered" "$(printf '%s\n' "$out" | grep -c 'outside tmux: Gone: its transcript is gone')" "1"
check "outside: no resume command printed" "$(printf '%s\n' "$out" | grep -c 'claude --resume')" "0"

echo "--list"
cp "$T/snap.json" "$CLAUDE_HOME/state/session-snapshots/20261008-230000.json"
check "lists archived snapshot" "$(python3 "$RESTORE" --list | grep -c '20261008-230000.json  saved 2026-10-08T23:00:00+0100  4 window(s), 4 Claude session(s)')" "1"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; [ "$FAIL" -eq 0 ]
