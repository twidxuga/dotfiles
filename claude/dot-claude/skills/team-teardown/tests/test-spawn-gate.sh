#!/usr/bin/env bash
# test-spawn-gate.sh — tests for the PreToolUse spawn gate.
set -uo pipefail
unset REAP_PS REAP_TMUX TEAM_STATE_TEAMS_DIR TEAM_RECONCILE_DIR TEAM_RECONCILE_WINDOW 2>/dev/null || true
G="$(cd "$(dirname "$0")/../scripts" && pwd)/spawn-gate.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/teams/session-dddd4444" "$TMP/marks"
cat > "$TMP/ps" <<'PS'
#!/bin/bash
echo "  301 /opt/claude --agent-id critic3@session-dddd4444 --agent-name critic3 --parent-session-id dddd4444-0000-0000-0000-00000000000a"
echo "  302 /opt/claude --agent-id eng1@session-dddd4444 --agent-name eng1 --parent-session-id dddd4444-0000-0000-0000-00000000000a"
PS
chmod +x "$TMP/ps"
cat > "$TMP/teams/session-dddd4444/config.json" <<'CFG'
{"members":[
 {"name":"critic3","agentId":"critic3@session-dddd4444","agentType":"oh-my-claudecode:critic","cwd":"/repo","isActive":false},
 {"name":"eng1","agentId":"eng1@session-dddd4444","agentType":"general-purpose","cwd":"/other","isActive":false}]}
CFG
# Ancestor-argv stubs are SCRIPT FILES, matching test-session-start.sh's convention.
# An inline "printf %s\n <argv>" does not work: expanded unquoted it yields an empty cmd.
cat > "$TMP/lead-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/bin/zsh -c echo not-a-teammate"
PS
cat > "$TMP/teammate-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/opt/claude --agent-id somelane@session-deadbeef --agent-name somelane"
PS
chmod +x "$TMP/lead-like-ps" "$TMP/teammate-like-ps"
export REAP_PS="$TMP/ps" REAP_TMUX=/nonexistent TEAM_STATE_TEAMS_DIR="$TMP/teams" TEAM_RECONCILE_DIR="$TMP/marks" TEAM_DISPATCH_SELF_PS="$TMP/lead-like-ps"
SID="dddd4444-0000-0000-0000-00000000000a"
pay(){ jq -cn --arg s "$SID" --arg n "$1" --arg t "$2" '{session_id:$s,cwd:"/repo",tool_name:"Agent",tool_input:{name:$n,subagent_type:$t,prompt:"x"}}'; }
run(){ printf '%s' "$1" | bash "$G" 2>"$TMP/err"; echo $?; }

echo "T-gate-refuse: idle teammates, no reconcile -> exit 2 naming them"
check "exit 2" "$(run "$(pay lane-b oh-my-claudecode:critic)")" "2"
check "names critic3 as reusable" "$(grep -c 'critic3.*reusable' "$TMP/err")" "1"
check "eng1 not reusable (other cwd+type)" "$(grep -c 'eng1.*reusable' "$TMP/err")" "0"
check "gives the reconcile command" "$(grep -c 'reap-teammates.sh --idle' "$TMP/err")" "1"
check "says to omit --keep when nothing reused" "$(grep -c 'omit --keep if you reused none' "$TMP/err")" "1"

echo "T-gate-fresh: marker younger than the window -> allow"
: > "$TMP/marks/$SID"
check "exit 0" "$(run "$(pay lane-b oh-my-claudecode:critic)")" "0"

echo "T-gate-kept-still-idle: marker older than the window -> refuse again"
touch -t 2020010100"00" "$TMP/marks/$SID"
check "exit 2" "$(run "$(pay lane-b oh-my-claudecode:critic)")" "2"
rm -f "$TMP/marks/$SID"

echo "T-gate-unnamed: no name -> not a teammate -> allow"
check "exit 0" "$(run "$(jq -cn --arg s "$SID" '{session_id:$s,cwd:"/repo",tool_input:{subagent_type:"Explore",prompt:"x"}}')")" "0"

echo "T-gate-isolation: isolation set -> allow"
check "exit 0" "$(run "$(jq -cn --arg s "$SID" '{session_id:$s,cwd:"/repo",tool_input:{name:"x",isolation:"worktree"}}')")" "0"

echo "T-gate-agent-id: call from a subagent -> allow"
check "exit 0" "$(run "$(jq -cn --arg s "$SID" '{session_id:$s,agent_id:"abc",cwd:"/repo",tool_input:{name:"x"}}')")" "0"

echo "T-gate-inside-teammate: gate running inside a teammate process -> allow"
check "exit 0" "$(printf '%s' "$(pay lane-b general-purpose)" | TEAM_DISPATCH_SELF_PS="$TMP/teammate-like-ps" bash "$G" 2>/dev/null; echo $?)" "0"
check "and it would have refused without the teammate check" "$(run "$(pay lane-b general-purpose)")" "2"

echo "T-gate-inside-native-teammate: ancestor argv[0] .../claude/versions/<ver> -> allow; the path as a later argument -> still refuse"
cat > "$TMP/native-teammate-ps" <<'PS'
#!/usr/bin/env bash
echo "/home/u/.local/share/claude/versions/2.1.283 --agent-id somelane@session-deadbeef --agent-name somelane --team-name session-deadbeef --agent-type Explore"
PS
cat > "$TMP/native-decoy-ps" <<'PS'
#!/usr/bin/env bash
echo "/bin/zsh -c ls /x/claude/versions/2.1.283 --agent-id somelane@session-deadbeef --agent-name somelane"
PS
chmod +x "$TMP/native-teammate-ps" "$TMP/native-decoy-ps"
check "native teammate exit 0" "$(printf '%s' "$(pay lane-b general-purpose)" | TEAM_DISPATCH_SELF_PS="$TMP/native-teammate-ps" bash "$G" 2>/dev/null; echo $?)" "0"
check "native-path decoy exit 2" "$(printf '%s' "$(pay lane-b general-purpose)" | TEAM_DISPATCH_SELF_PS="$TMP/native-decoy-ps" bash "$G" 2>/dev/null; echo $?)" "2"

echo "T-gate-no-idle: nothing idle -> allow"
sed -i.bak 's/"isActive":false/"isActive":true/g' "$TMP/teams/session-dddd4444/config.json"
check "exit 0" "$(run "$(pay lane-b general-purpose)")" "0"
mv "$TMP/teams/session-dddd4444/config.json.bak" "$TMP/teams/session-dddd4444/config.json"

echo "T-gate-malformed: any bad input -> allow, silent"
for p in 'not json' '{}' '{"session_id":"'"$SID"'"}'; do
  check "exit 0 for $p" "$(run "$p")" "0"
  check "no refusal text for $p" "$(grep -c 'Reconcile' "$TMP/err")" "0"
done

echo "T-gate-no-jq: jq missing -> allow"
mkdir -p "$TMP/bin"; for b in bash cat awk grep sed cut tr date find ps; do s=$(command -v $b) && ln -sf "$s" "$TMP/bin/$b"; done
check "exit 0" "$(printf '%s' "$(pay lane-b general-purpose)" | PATH="$TMP/bin" bash "$G" 2>/dev/null; echo $?)" "0"

echo "T-gate-stat-fails: marker present but mtime unreadable -> allow (fail open)"
mkdir -p "$TMP/failstat"
printf '#!/bin/sh\nexit 1\n' > "$TMP/failstat/stat"; chmod +x "$TMP/failstat/stat"
: > "$TMP/marks/$SID"
check "exit 0" "$(printf '%s' "$(pay lane-b general-purpose)" | PATH="$TMP/failstat:$PATH" bash "$G" 2>/dev/null; echo $?)" "0"
rm -f "$TMP/marks/$SID"

echo "T-gate-reaper-handoff: reaper --idle --yes writes the marker the gate accepts"
R="$(cd "$(dirname "$0")/../scripts" && pwd)/reap-teammates.sh"
rm -f "$TMP/marks/"*
check "refuses before reconcile" "$(run "$(pay lane-b oh-my-claudecode:critic)")" "2"
# Keep both idle teammates so nothing is selected; signal stubs anyway, so
# even a regression could not touch the real process table or tmux server.
CLAUDE_CODE_SESSION_ID="$SID" REAP_SIGNAL=true REAP_SIGNAL_TREE=true REAP_ALIVE=false \
  REAP_GRACE=0 TEAM_TEARDOWN_LOG="$TMP/t.log" \
  bash "$R" --idle --keep critic3,eng1 --yes </dev/null >/dev/null 2>&1; rc=$?
check "reaper exit 0" "$rc" "0"
check "reaper wrote the session's marker" "$([ -f "$TMP/marks/$SID" ] && echo yes || echo no)" "yes"
check "gate allows after reconcile" "$(run "$(pay lane-b oh-my-claudecode:critic)")" "0"
rm -f "$TMP/marks/"*

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; [ "$FAIL" -eq 0 ]
