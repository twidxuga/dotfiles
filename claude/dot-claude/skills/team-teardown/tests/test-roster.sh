#!/usr/bin/env bash
set -uo pipefail
R="$(cd "$(dirname "$0")/../scripts" && pwd)/roster-line.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }

# Sanitize inherited env: roster-line.sh reads only REAP_PS, and every
# invocation below already passes it explicitly as a per-command prefix, so
# there is no gap today -- unset defensively anyway so that stays true if a
# future test in this file forgets the prefix.
unset REAP_PS

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# roster-line.sh now reads two more things (Bug 2, 2026-09-21):
#   ROSTER_TEAMS_DIR -- defaults to the REAL ~/.claude/teams. Left
#     unstubbed, the "resumed lead" fixture below (team id e09813c9) would
#     resolve to an ACTUAL team dir on this machine and read its real
#     config.json into the test. Default every test in this file to an
#     empty, isolated dir; the dedicated team-dir-discovery tests further
#     down override this per-invocation with their own fixture team dirs.
#   REAP_TMUX -- defaults to real tmux, consulted as discovery path (iii).
#     Default to a no-op "no server" stub for the same reason test-reap.sh
#     stubs it: no test in this file should ever touch the real tmux server.
EMPTY_TEAMS_DIR="$TMP/teams-empty"; mkdir -p "$EMPTY_TEAMS_DIR"
export ROSTER_TEAMS_DIR="$EMPTY_TEAMS_DIR"
cat > "$TMP/fake-tmux-noop" <<'PS'
#!/usr/bin/env bash
exit 1
PS
chmod +x "$TMP/fake-tmux-noop"
export REAP_TMUX="$TMP/fake-tmux-noop"
cat > "$TMP/ps-two" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  101 /opt/claude --agent-id alpha@session-abc12345 --agent-name alpha
  102 /opt/claude --agent-id beta@session-abc12345 --agent-name beta
ROWS
PS
cat > "$TMP/ps-none" <<'PS'
#!/usr/bin/env bash
true
PS
chmod +x "$TMP/ps-two" "$TMP/ps-none"
payload='{"session_id":"abc12345-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'

echo "roster: default REAP_PS uses -ww so GNU procps never truncates the command column"
check "REAP_PS default contains -ww" \
  "$(grep -E '^REAP_PS="\$\{REAP_PS:-ps -eww -o pid=,command=\}"$' "$R" >/dev/null && echo yes || echo no)" "yes"

echo "roster: names both live teammates"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-two" bash "$R")
check "event name" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" "UserPromptSubmit"
check "mentions alpha" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' | grep -c alpha)" "1"
check "mentions beta"  "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' | grep -c beta)" "1"
check "single line"    "$(printf '%s\n' "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')" | wc -l | tr -d ' ')" "1"

echo "roster: silent when no teammates"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-none" bash "$R")
check "empty output" "$(printf '%s' "$out" | tr -d '[:space:]')" ""

echo "roster: never fails the hook"
out=$(printf 'not json' | REAP_PS="$TMP/ps-two" bash "$R"); check "exit 0 on bad payload" "$?" "0"

cat > "$TMP/ps-resumed" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  201 /opt/claude --agent-id stale@session-e09813c9 --agent-name stale --parent-session-id abc12345-0000-0000-0000-00000000000a
  202 /opt/claude --agent-id other@session-ffff0000 --agent-name other --parent-session-id ffff0000-0000-0000-0000-00000000000a
ROWS
PS
chmod +x "$TMP/ps-resumed"

echo "roster: team id stale (resumed lead) but --parent-session-id matches -> appears in roster"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-resumed" bash "$R")
check "mentions stale" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' | grep -c stale)" "1"

echo "roster: matches neither team id nor --parent-session-id -> excluded"
check "excludes other" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' | grep -c other)" "0"

cat > "$TMP/ps-decoy" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  301 /opt/claude --agent-id real@session-abc12345 --agent-name real
  302 /usr/bin/some-other-tool --agent-id decoy@session-abc12345
ROWS
PS
chmod +x "$TMP/ps-decoy"

echo "roster: a non-claude process embedding the --agent-id token, with no claude reference anywhere before it, is never named"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-decoy" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions real"    "$(printf '%s' "$ctx" | grep -c real)" "1"
check "excludes decoy"   "$(printf '%s' "$ctx" | grep -c decoy)" "0"

cat > "$TMP/ps-anchor-miss" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  311 /Applications/Claude Code/claude --agent-id spacepath@session-abc12345 --agent-name spacepath --team-name session-abc12345
  312 node /opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js --agent-id interp@session-abc12345 --agent-name interp --team-name session-abc12345
ROWS
PS
chmod +x "$TMP/ps-anchor-miss"

echo "roster: a genuine teammate is still named when the binary anchor misses (space-in-path or interpreter argv), via the claude-prefix anchor"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-anchor-miss" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions spacepath" "$(printf '%s' "$ctx" | grep -c spacepath)" "1"
check "mentions interp"    "$(printf '%s' "$ctx" | grep -c interp)" "1"

cat > "$TMP/ps-inspectors" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  701 grep -- --agent-id victim@session-abc12345 --agent-name victim
  702 pkill -f --agent-id victim@session-abc12345 --agent-name victim
  703 /bin/zsh -c grep --agent-id victim@session-abc12345 --agent-name victim ~/.claude
  704 rg --agent-id victim@session-abc12345 --agent-name victim ~/.claude
ROWS
PS
chmod +x "$TMP/ps-inspectors"

echo "roster: a process merely QUOTING a teammate's --agent-id/--agent-name while inspecting it is never named"
# The flag-shape fallback (require --agent-name/--team-name alongside
# --agent-id) was rejected because every row here carries both flags yet is
# not a teammate -- someone debugging a runaway team, the worst possible
# moment for a false "live teammate" line in the roster.
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-inspectors" bash "$R")
check "silent (no roster line for any inspector)" "$(printf '%s' "$out" | tr -d '[:space:]')" ""

cat > "$TMP/ps-native" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  321 /home/u/.local/share/claude/versions/2.1.283 --agent-id native@session-abc12345 --agent-name native --team-name session-abc12345 --agent-color blue --agent-type Explore --model haiku
  322 /bin/zsh -c ls /x/claude/versions/2.1.283 --agent-id zshvictim@session-abc12345 --agent-name zshvictim
  323 rg --agent-id rgvictim@session-abc12345 --agent-name rgvictim /x/claude/versions/2
ROWS
PS
chmod +x "$TMP/ps-native"

echo "roster: a native-installer teammate (argv[0] .../claude/versions/<ver>) is named; the path as a later argument is not"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-native" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions native"      "$(printf '%s' "$ctx" | grep -c native)" "1"
check "excludes zsh -c path" "$(printf '%s' "$ctx" | grep -c zshvictim)" "0"
check "excludes rg path"     "$(printf '%s' "$ctx" | grep -c rgvictim)" "0"

echo "roster: silent when jq is missing"
NOJQ="$TMP/nojq"; mkdir -p "$NOJQ"
for tool in bash cat awk sed grep tr wc mktemp rm dirname cut; do
  path="$(command -v "$tool" 2>/dev/null)" || continue
  ln -sf "$path" "$NOJQ/$tool"
done
out=$(printf '%s' "$payload" | PATH="$NOJQ" REAP_PS="$TMP/ps-two" bash "$R")
rc=$?
check "exit 0 and empty output without jq" "$rc:$(printf '%s' "$out" | tr -d '[:space:]')" "0:"

# ============================================================================
# Dead-teammate reporting (Bug 2, 2026-09-21). All of these use a direct-hit
# team dir (teams/session-<sid8>) unless a test's own heading says otherwise.
# ============================================================================

DEAD_TEAMS_DIR="$TMP/teams-dead"; mkdir -p "$DEAD_TEAMS_DIR"

echo "roster: reports a never-started (isActive:null) member, distinct wording from a live one"
TEAMDIR1="$DEAD_TEAMS_DIR/session-abc12345"; mkdir -p "$TEAMDIR1"
cat > "$TEAMDIR1/config.json" <<'JSON'
{
  "name": "session-abc12345",
  "leadSessionId": "abc12345-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-abc12345","name":"team-lead","agentType":"team-lead"},
    {"agentId":"ghost@session-abc12345","name":"ghost","agentType":"general-purpose","isActive":null}
  ]
}
JSON
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions ghost"            "$(printf '%s' "$ctx" | grep -c ghost)" "1"
check "says never started"        "$(printf '%s' "$ctx" | grep -ci 'never started')" "1"
check "says spawn failure"        "$(printf '%s' "$ctx" | grep -ci 'spawn failure')" "1"
check "does not say died mid-work" "$(printf '%s' "$ctx" | grep -ci 'died mid-work')" "0"

echo "roster: reports a died-mid-work (isActive:true, process gone) member, distinct wording from never-started"
TEAMDIR2="$DEAD_TEAMS_DIR/session-def67890"; mkdir -p "$TEAMDIR2"
cat > "$TEAMDIR2/config.json" <<'JSON'
{
  "name": "session-def67890",
  "leadSessionId": "def67890-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-def67890","name":"team-lead","agentType":"team-lead"},
    {"agentId":"casualty@session-def67890","name":"casualty","agentType":"general-purpose","isActive":true}
  ]
}
JSON
payload2='{"session_id":"def67890-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload2" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions casualty"           "$(printf '%s' "$ctx" | grep -c casualty)" "1"
check "says died mid-work"          "$(printf '%s' "$ctx" | grep -ci 'died mid-work')" "1"
check "does not say never started"  "$(printf '%s' "$ctx" | grep -ci 'never started')" "0"

echo "roster: stays silent for isActive:false members (finished normally -- the 22-of-26 noise case)"
TEAMDIR3="$DEAD_TEAMS_DIR/session-11112222"; mkdir -p "$TEAMDIR3"
cat > "$TEAMDIR3/config.json" <<'JSON'
{
  "name": "session-11112222",
  "leadSessionId": "11112222-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-11112222","name":"team-lead","agentType":"team-lead"},
    {"agentId":"finished@session-11112222","name":"finished","agentType":"general-purpose","isActive":false}
  ]
}
JSON
payload3='{"session_id":"11112222-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload3" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
check "fully silent (no live teammates, only a finished one)" "$(printf '%s' "$out" | tr -d '[:space:]')" ""

echo "roster: never mentions a false member even alongside a real null/true one in the same team"
TEAMDIR4="$DEAD_TEAMS_DIR/session-33334444"; mkdir -p "$TEAMDIR4"
cat > "$TEAMDIR4/config.json" <<'JSON'
{
  "name": "session-33334444",
  "leadSessionId": "33334444-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-33334444","name":"team-lead","agentType":"team-lead"},
    {"agentId":"finished@session-33334444","name":"finished","agentType":"general-purpose","isActive":false},
    {"agentId":"ghost2@session-33334444","name":"ghost2","agentType":"general-purpose","isActive":null}
  ]
}
JSON
payload4='{"session_id":"33334444-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload4" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions ghost2"        "$(printf '%s' "$ctx" | grep -c ghost2)" "1"
check "never mentions finished" "$(printf '%s' "$ctx" | grep -c finished)" "0"

echo "roster: resumed-session team-dir discovery via a LIVE teammate's --parent-session-id (no direct-hit dir for this session's own id)"
# Team dir is named after the STALE team id (e09813c9), never this session's
# own id (55556666) -- discoverable only via the live teammate's
# --parent-session-id, which tracks the resume correctly.
TEAMDIR5="$DEAD_TEAMS_DIR/session-e09813c9"; mkdir -p "$TEAMDIR5"
cat > "$TEAMDIR5/config.json" <<'JSON'
{
  "name": "session-e09813c9",
  "leadSessionId": "55556666-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-e09813c9","name":"team-lead","agentType":"team-lead"},
    {"agentId":"survivor@session-e09813c9","name":"survivor","agentType":"general-purpose","isActive":true},
    {"agentId":"ghost3@session-e09813c9","name":"ghost3","agentType":"general-purpose","isActive":null}
  ]
}
JSON
cat > "$TMP/ps-resumed-discovery" <<'PS'
#!/usr/bin/env bash
echo "  401 /opt/claude --agent-id survivor@session-e09813c9 --agent-name survivor --parent-session-id 55556666-1111-2222-3333-44444444444a"
PS
chmod +x "$TMP/ps-resumed-discovery"
payload5='{"session_id":"55556666-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload5" | REAP_PS="$TMP/ps-resumed-discovery" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions live survivor"      "$(printf '%s' "$ctx" | grep -c survivor)" "1"
check "mentions never-started ghost3" "$(printf '%s' "$ctx" | grep -c ghost3)" "1"
check "says never started"          "$(printf '%s' "$ctx" | grep -ci 'never started')" "1"

echo "roster: resumed-session team-dir discovery via a DEAD PANE's pane_start_command (no live teammate left at all)"
TEAMDIR6="$DEAD_TEAMS_DIR/session-77778888"; mkdir -p "$TEAMDIR6"
cat > "$TEAMDIR6/config.json" <<'JSON'
{
  "name": "session-77778888",
  "leadSessionId": "99990000-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-77778888","name":"team-lead","agentType":"team-lead"},
    {"agentId":"ghost4@session-77778888","name":"ghost4","agentType":"general-purpose","isActive":null}
  ]
}
JSON
cat > "$TMP/fake-tmux-discovery" <<'PS'
#!/usr/bin/env bash
case "$1" in
  list-panes)
    printf '1\t%s\n' '"cd /work && env CLAUDECODE=1 /opt/claude --agent-id ghost4@session-77778888 --agent-name ghost4 --parent-session-id 99990000-1111-2222-3333-44444444444a"'
    ;;
esac
PS
chmod +x "$TMP/fake-tmux-discovery"
payload6='{"session_id":"99990000-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload6" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" REAP_TMUX="$TMP/fake-tmux-discovery" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions ghost4 (discovered via dead pane)" "$(printf '%s' "$ctx" | grep -c ghost4)" "1"
check "says never started"                          "$(printf '%s' "$ctx" | grep -ci 'never started')" "1"

echo "roster: dead-teammate reporting degrades silently when ROSTER_TEAMS_DIR has no matching team at all"
NO_TEAM_DIR="$TMP/teams-nomatch"; mkdir -p "$NO_TEAM_DIR"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$NO_TEAM_DIR" bash "$R")
check "fully silent (no team dir resolvable, no live teammates)" "$(printf '%s' "$out" | tr -d '[:space:]')" ""

# ============================================================================
# Review fix round (2026-09-21), I2: the real lead record in a live team
# config has NO isActive key at all -- structurally identical, on that
# field, to a genuinely never-started worker. agentType alone is a single
# point of failure for excluding the lead from classification: if it fails,
# the lead's absent isActive maps to "null" via tostring and lands in the
# worst arm ("never started, re-spawn"), telling a lead to re-spawn itself.
# The fix uses THREE redundant signals (agentType, name, agentId vs
# leadAgentId) so all three must fail simultaneously for the lead to leak.
# ============================================================================

echo "roster (I2): a lead record lacking agentType is still excluded via name -- never lands in the 'never started, re-spawn' arm"
TEAMDIR7="$DEAD_TEAMS_DIR/session-abc99999"; mkdir -p "$TEAMDIR7"
cat > "$TEAMDIR7/config.json" <<'JSON'
{
  "name": "session-abc99999",
  "leadAgentId": "team-lead@session-abc99999",
  "leadSessionId": "abc99999-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"team-lead@session-abc99999","name":"team-lead"},
    {"agentId":"real-worker@session-abc99999","name":"real-worker","agentType":"general-purpose","isActive":null}
  ]
}
JSON
payload7='{"session_id":"abc99999-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload7" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions real-worker (genuine never-started, absent isActive)" "$(printf '%s' "$ctx" | grep -c real-worker)" "1"
check "never mentions team-lead"                                       "$(printf '%s' "$ctx" | grep -c 'team-lead')" "0"

echo "roster (I2): a lead record with neither name=='team-lead' nor a team-lead agentType is still excluded via leadAgentId (third redundant signal)"
TEAMDIR8="$DEAD_TEAMS_DIR/session-abc88888"; mkdir -p "$TEAMDIR8"
cat > "$TEAMDIR8/config.json" <<'JSON'
{
  "name": "session-abc88888",
  "leadAgentId": "weird-lead-name@session-abc88888",
  "leadSessionId": "abc88888-1111-2222-3333-44444444444a",
  "members": [
    {"agentId":"weird-lead-name@session-abc88888","name":"weird-lead-name"},
    {"agentId":"worker2@session-abc88888","name":"worker2","agentType":"general-purpose","isActive":true}
  ]
}
JSON
payload8='{"session_id":"abc88888-1111-2222-3333-44444444444a","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload8" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions worker2 (died mid-work)"  "$(printf '%s' "$ctx" | grep -c worker2)" "1"
check "never mentions weird-lead-name"    "$(printf '%s' "$ctx" | grep -c weird-lead-name)" "0"

echo "roster (I2 oracle): a config embedding the measured real e09813c9 shape yields exactly the four measured names, never the lead"
# Embedded, not copied from the live filesystem: the real
# ~/.claude/teams/session-e09813c9/config.json is host-specific production
# data, absent on any other machine (verified: absent inside the Linux test
# container, where a prior cp-based version of this test silently fell back
# to a DIFFERENT, stale fixture reused from an earlier test's directory --
# see the build log). This fixture reproduces the measured shape exactly:
# the lead has no isActive key at all (same as a genuine never-started
# worker -- the reason I2 needed three redundant exclusion signals, not
# one), 22 workers are isActive:false (represented by two here), three are
# isActive-absent/never-started, one is isActive:true with its process gone.
# A distinct team id (9c3fbeef) avoids colliding with TEAMDIR5's own use
# of session-e09813c9 earlier in this file.
TEAMDIR9="$DEAD_TEAMS_DIR/session-9c3fbeef"; mkdir -p "$TEAMDIR9"
cat > "$TEAMDIR9/config.json" <<'JSON'
{
  "name": "session-9c3fbeef",
  "leadAgentId": "team-lead@session-9c3fbeef",
  "leadSessionId": "9c3fbeef-732a-4921-a7ab-0735a4b6646d",
  "members": [
    {"agentId":"team-lead@session-9c3fbeef","name":"team-lead","agentType":"team-lead"},
    {"agentId":"verify-report@session-9c3fbeef","name":"verify-report","agentType":"general-purpose","isActive":false},
    {"agentId":"trace-identity@session-9c3fbeef","name":"trace-identity","agentType":"general-purpose","isActive":false},
    {"agentId":"stall-correlate@session-9c3fbeef","name":"stall-correlate","agentType":"general-purpose","isActive":true},
    {"agentId":"gw-urn-audit@session-9c3fbeef","name":"gw-urn-audit","agentType":"general-purpose"},
    {"agentId":"policy-source@session-9c3fbeef","name":"policy-source","agentType":"general-purpose"},
    {"agentId":"sibling-sweep@session-9c3fbeef","name":"sibling-sweep","agentType":"general-purpose"}
  ]
}
JSON
payload9='{"session_id":"9c3fbeef-732a-4921-a7ab-0735a4b6646d","hook_event_name":"UserPromptSubmit"}'
out=$(printf '%s' "$payload9" | REAP_PS="$TMP/ps-none" ROSTER_TEAMS_DIR="$DEAD_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions gw-urn-audit"      "$(printf '%s' "$ctx" | grep -c gw-urn-audit)" "1"
check "mentions policy-source"     "$(printf '%s' "$ctx" | grep -c policy-source)" "1"
check "mentions sibling-sweep"     "$(printf '%s' "$ctx" | grep -c sibling-sweep)" "1"
check "mentions stall-correlate"   "$(printf '%s' "$ctx" | grep -c stall-correlate)" "1"
check "never mentions verify-report (isActive:false)" "$(printf '%s' "$ctx" | grep -c verify-report)" "0"
check "never mentions trace-identity (isActive:false)" "$(printf '%s' "$ctx" | grep -c trace-identity)" "0"
check "never mentions team-lead"   "$(printf '%s' "$ctx" | grep -c 'team-lead')" "0"

echo "roster: working and idle reported separately; idle carries type and cwd"
# fixture: one isActive:true alive (work1), one isActive:false alive (idle1, Explore, /r)
WI_TEAMS_DIR="$TMP/teams-wi"; mkdir -p "$WI_TEAMS_DIR/session-abc12345"
cat > "$WI_TEAMS_DIR/session-abc12345/config.json" <<'JSON'
{
  "name": "session-abc12345",
  "leadAgentId": "team-lead@session-abc12345",
  "members": [
    {"agentId":"team-lead@session-abc12345","name":"team-lead","agentType":"team-lead"},
    {"agentId":"work1@session-abc12345","name":"work1","agentType":"general-purpose","cwd":"/w","isActive":true},
    {"agentId":"idle1@session-abc12345","name":"idle1","agentType":"Explore","cwd":"/r","isActive":false}
  ]
}
JSON
cat > "$TMP/ps-wi" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  801 /opt/claude --agent-id work1@session-abc12345 --agent-name work1
  802 /opt/claude --agent-id idle1@session-abc12345 --agent-name idle1
ROWS
PS
chmod +x "$TMP/ps-wi"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-wi" ROSTER_TEAMS_DIR="$WI_TEAMS_DIR" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "working line" "$(printf '%s' "$ctx" | grep -c 'Working: work1')" "1"
check "idle line" "$(printf '%s' "$ctx" | grep -c 'Idle, reusable: idle1 (Explore, /r)')" "1"
check "no teardown-when-done wording" "$(printf '%s' "$ctx" | grep -ci 'once their lanes are done')" "0"
check "idle1 not listed as working" "$(printf '%s' "$ctx" | sed -n 's/.*Working: \([^.]*\)\..*/\1/p')" "work1"

echo "roster: no team dir resolvable -> live names fall back to a Working: clause"
out=$(printf '%s' "$payload" | REAP_PS="$TMP/ps-two" bash "$R")
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "fallback Working: alpha, beta" "$(printf '%s' "$ctx" | grep -c 'Working: alpha, beta\.')" "1"
check "fallback has no Idle clause" "$(printf '%s' "$ctx" | grep -c 'Idle, reusable')" "0"
check "fallback no teardown-when-done wording" "$(printf '%s' "$ctx" | grep -ci 'once their lanes are done')" "0"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
