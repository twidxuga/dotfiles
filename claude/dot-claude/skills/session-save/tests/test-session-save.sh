#!/usr/bin/env bash
# test-session-save.sh — session-save against a private tmux server (-L) and a
# fake CLAUDE_HOME. Never touches the real tmux server or ~/.claude.
set -uo pipefail
SAVE="$(cd "$(dirname "$0")/../scripts" && pwd)/session-save.py"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }
SOCK="sstest-$$"; T="$(mktemp -d)"; OPID=""
cleanup(){ tmux -L "$SOCK" kill-server 2>/dev/null; [ -n "$OPID" ] && kill "$OPID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
export CLAUDE_HOME="$T/home" SHELL=/bin/sh
mkdir -p "$CLAUDE_HOME/sessions" "$CLAUDE_HOME/projects/p" "$T/out" "$T/a b"
tm(){ tmux -L "$SOCK" "$@"; }
# fake processes: perl ignores the extra arguments that make them look the part
FAKE="perl -e 'sleep 300'"
reg(){ printf '{"pid":%s,"sessionId":"%s","cwd":"%s","tmux":"%s","kind":"interactive"}\n' "$1" "$2" "$3" "$4" > "$CLAUDE_HOME/sessions/$5.json"; }
SID=11111111-2222-3333-4444-55555555555a

# session "my sess": window 1 = lead pane (claude runs IN the pane) + a shell with a
# background job and a foreground job; window 2 "it's" = a teammate and a pin pane
# a fake claude: argv[0] "claude", as ps shows the real binary
CLAUDE_FAKE="bash -c 'exec -a claude sleep 300'"
tm new-session -d -s "my sess" -n lead -c "$T/a b" -x 160 -y 40 "$CLAUDE_FAKE"
LP=$(tm list-panes -t "=my sess" -F '#{pane_id}' | head -1)
LPID=$(tm list-panes -t "=my sess" -F '#{pane_pid}' | head -1)
SP=$(tm split-window -h -t "$LP" -c "$T" -P -F '#{pane_id}')
tm send-keys -t "$SP" "$FAKE bg-job &" Enter "$FAKE fg-job" Enter
PP=$(tm split-window -t "$SP" -c "$T" -P -F '#{pane_id}')
tm send-keys -t "$PP" "$FAKE left | $FAKE right" Enter
tm new-window -t "=my sess:" -n "it's" -c "$T" "$FAKE -- --agent-id fake1@session-0000"
tm split-window -t "=my sess:it's" -c "$T" "$FAKE /tmp/claude-pin/x.ansi"
# a dead pane kept by remain-on-exit (a finished teammate): tmux reports no pid
tm set-option -w -t "=my sess:it's" remain-on-exit on
tm split-window -t "=my sess:it's" -c "$T" "true"
# a grouped session sharing all of "my sess"'s windows; names with '.' and ':'
tm new-session -d -s grp -t "my sess"
tm new-session -d -s "dot.name" -c "$T"
tm new-session -d -s "col:on" -c "$T"
sleep 1
reg "$LPID" "$SID" "$T/a b" "my sess:@1.$LP" lead
printf '{"type":"ai-title","aiTitle":"Old"}\n{"type":"custom-title","customTitle":"My \\"quoted\\" title"}\n' > "$CLAUDE_HOME/projects/p/$SID.jsonl"
# noise: a dead entry; malformed entries; a live claude that only inherited TMUX_PANE
# (its process is not in the pane) -> outside tmux, and must not displace the lead
printf '{"pid":999999,"sessionId":"dead","tmux":"x:@1.%%1"}\n' > "$CLAUDE_HOME/sessions/999999.json"
echo '[1,2]' > "$CLAUDE_HOME/sessions/list.json"
printf '{"pid":%d}\n' "$$" > "$CLAUDE_HOME/sessions/nosid.json"
bash -c 'exec -a claude sleep 400' & OPID=$!; disown
reg "$OPID" 66666666-2222-3333-4444-55555555555a /tmp "my sess:@1.$LP" stray
# a live pid that is not claude (reused after a crash): neither a lead nor outside tmux
reg "$$" 77777777-2222-3333-4444-55555555555a /tmp "x:@1.%99" reused

echo "save"
out=$(python3 "$SAVE" --socket "$SOCK" --out-dir "$T/out" --keep 2 2>&1); rc=$?
check "exit 0 (dot/colon names, malformed registry entries)" "$rc" "0"
J="$T/out/.claude-sessions.json"
jqv(){ python3 -c "import json,sys;d=json.load(open('$J'));s={x['name']:x for x in d['sessions']};print($1)" 2>&1; }
check "sessions; grouped duplicate dropped" "$(jqv "sorted(s)")" "['col:on', 'dot.name', 'my sess']"
check "two windows in my sess" "$(jqv "len(s['my sess']['windows'])")" "2"
check "lead and shells" "$(jqv "[p['kind'] for p in s['my sess']['windows'][0]['panes']]")" "['lead', 'shell', 'shell']"
check "a pipeline is recorded whole" "$(jqv "s['my sess']['windows'][0]['panes'][2]['command']")" "perl -e sleep 300 left | perl -e sleep 300 right"
check "one lead in total" "$(grep -c '"kind": "lead"' "$J")" "1"
check "lead id" "$(jqv "s['my sess']['windows'][0]['panes'][0]['session_id']")" "$SID"
check "custom title beats ai title" "$(jqv "s['my sess']['windows'][0]['panes'][0]['title']")" 'My "quoted" title'
check "lead cwd with space" "$(jqv "s['my sess']['windows'][0]['panes'][0]['cwd']")" "$T/a b"
check "foreground job recorded, not the background one" "$(jqv "s['my sess']['windows'][0]['panes'][1]['command']")" "perl -e sleep 300 fg-job"
check "pane geometry recorded" "$(jqv "[p['top'] for p in s['my sess']['windows'][0]['panes']][:2]")" "[0, 0]"
check "pane size recorded" "$(jqv "all(p['width'] > 0 and p['height'] > 0 for p in s['my sess']['windows'][0]['panes'])")" "True"
check "window name with quote" "$(jqv "s['my sess']['windows'][1]['name']")" "it's"
check "teammate and pin classified" "$(jqv "sorted(p['kind'] for p in s['my sess']['windows'][1]['panes'])")" "['dead', 'pin', 'teammate']"
check "idle shell has empty command" "$(jqv "repr(s['dot.name']['windows'][0]['panes'][0]['command'])")" "''"
check "stray claude listed outside tmux" "$(jqv "[o['session_id'][:8] for o in d['outside_tmux']]")" "['66666666']"
check "txt written" "$(grep -c 'CLAUDE LEAD' "$T/out/.claude-sessions.txt")" "1"
check "title line per Claude session" "$(printf '%s\n' "$out" | grep -c '^  my sess:1 "lead": My "quoted" title$')" "1"
check "summary line" "$(printf '%s\n' "$out" | tail -1)" "3 tmux session(s), 4 window(s): 1 Claude lead(s), 4 shell(s); skipped 1 teammate(s), 1 pin pane(s), 1 dead pane(s); 1 Claude session(s) outside tmux"
check "--out-dir keeps the archive beside it" "$(ls "$T/out/session-snapshots"/*.json | wc -l | tr -d ' ')" "1"
check "real archive untouched" "$(ls "$CLAUDE_HOME/state" 2>/dev/null | wc -l | tr -d ' ')" "0"

echo "window identity (@restore_key)"
K1=$(jqv "s['my sess']['windows'][0]['key']")
check "each window gets a key" "$(jqv "all(w['key'] for x in d['sessions'] for w in x['windows'])")" "True"
check "the key is set on the tmux window" "$(tm show-options -wv -t '=my sess:lead' @restore_key)" "$K1"
python3 "$SAVE" --socket "$SOCK" --out-dir "$T/out" >/dev/null
check "a later save keeps the same key" "$(jqv "s['my sess']['windows'][0]['key']")" "$K1"

echo "archive rotation keeps the newest N"
python3 "$SAVE" --socket "$SOCK" --out-dir "$T/out" --keep 2 >/dev/null
python3 "$SAVE" --socket "$SOCK" --out-dir "$T/out" --keep 2 >/dev/null
check "2 json kept (sub-second saves do not collide)" "$(ls "$T/out/session-snapshots"/*.json | wc -l | tr -d ' ')" "2"
check "2 txt kept" "$(ls "$T/out/session-snapshots"/*.txt | wc -l | tr -d ' ')" "2"
python3 "$SAVE" --socket "$SOCK" --out-dir "$T/out" --keep 0 >/dev/null
check "--keep 0 still keeps the newest" "$(ls "$T/out/session-snapshots"/*.json | wc -l | tr -d ' ')" "1"
check "no temp files left" "$(ls -a "$T/out" | grep -c session-save-)" "0"

echo "bad environment"
python3 "$SAVE" --socket "nosuch-$$" --out-dir "$T/out" --archive-dir "$T/arch2" >/dev/null 2>&1; rc=$?
check "no tmux server: exit 1" "$rc" "1"
check "no tmux server: writes nothing" "$(ls "$T/arch2" 2>/dev/null | wc -l | tr -d ' ')" "0"
err=$(python3 "$SAVE" --socket "$SOCK" --out-dir "$T/missing" 2>&1); rc=$?
check "missing out-dir: exit 1, no traceback" "$rc:$(printf '%s' "$err" | grep -c Traceback)" "1:0"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; [ "$FAIL" -eq 0 ]
