#!/usr/bin/env bash
# test-team-state.sh — tests for the sourced team-state.sh library.
set -uo pipefail
unset REAP_PS REAP_TMUX TEAM_STATE_TEAMS_DIR 2>/dev/null || true
LIB="$(cd "$(dirname "$0")/../scripts" && pwd)/team-state.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/ps" <<'PS'
#!/bin/bash
cat <<'ROWS'
  101 /opt/claude --agent-id work1@session-aaaa1111 --agent-name work1 --parent-session-id aaaa1111-0000-0000-0000-00000000000a
  102 /opt/claude --agent-id idle1@session-aaaa1111 --agent-name idle1 --parent-session-id aaaa1111-0000-0000-0000-00000000000a
  103 grep -- --agent-id idle1@session-aaaa1111 --agent-name idle1
ROWS
PS
chmod +x "$TMP/ps"
export REAP_PS="$TMP/ps" REAP_TMUX=/nonexistent-tmux TEAM_STATE_TEAMS_DIR="$TMP/teams"
mkdir -p "$TMP/teams/session-aaaa1111"
cat > "$TMP/teams/session-aaaa1111/config.json" <<'CFG'
{"leadAgentId":"team-lead@session-aaaa1111","members":[
 {"name":"team-lead","agentId":"team-lead@session-aaaa1111","agentType":"team-lead","cwd":"/r"},
 {"name":"work1","agentId":"work1@session-aaaa1111","agentType":"general-purpose","cwd":"/r","isActive":true},
 {"name":"idle1","agentId":"idle1@session-aaaa1111","agentType":"Explore","cwd":"/r","isActive":false},
 {"name":"gone1","agentId":"gone1@session-aaaa1111","agentType":"general-purpose","cwd":"/r","isActive":false},
 {"name":"nostart","agentId":"nostart@session-aaaa1111","agentType":"general-purpose","cwd":"/r"},
 {"name":"crashed","agentId":"crashed@session-aaaa1111","agentType":"general-purpose","cwd":"/r","isActive":true}]}
CFG
. "$LIB"

echo "ts_scan: anchored processes only (grep line excluded)"
check "scan count" "$(ts_scan | wc -l | tr -d ' ')" "2"

echo "ts_resolve_team_dir: direct hit"
check "direct" "$(ts_resolve_team_dir aaaa1111)" "$TMP/teams/session-aaaa1111"

echo "ts_classify: each state"
out="$(ts_classify "$TMP/teams/session-aaaa1111")"
st(){ printf '%s\n' "$out" | awk -F'\t' -v n="$1" '$1==n{print $4}'; }
check "working"       "$(st work1)"   "working"
check "idle"          "$(st idle1)"   "idle"
check "finished"      "$(st gone1)"   "finished"
check "never-started" "$(st nostart)" "never-started"
check "died-midwork"  "$(st crashed)" "died-midwork"
check "lead excluded" "$(printf '%s\n' "$out" | awk -F'\t' '$1=="team-lead"' | wc -l | tr -d ' ')" "0"
check "idle carries type+cwd" "$(printf '%s\n' "$out" | awk -F'\t' '$1=="idle1"{print $2"|"$3}')" "Explore|/r"

echo "ts_resolve_team_dir: resumed session found via live psid"
mv "$TMP/teams/session-aaaa1111" "$TMP/teams/session-bbbb2222"
sed -i.bak 's/@session-aaaa1111/@session-bbbb2222/g' "$TMP/ps"
check "via psid" "$(ts_resolve_team_dir aaaa1111)" "$TMP/teams/session-bbbb2222"

echo "ts_resolve_team_dir: a stale session-<sid8> dir from before a resume must not shadow the live team"
mkdir -p "$TMP/teams/session-aaaa1111"
cat > "$TMP/teams/session-aaaa1111/config.json" <<'CFG'
{"leadAgentId":"team-lead@session-aaaa1111","members":[
 {"name":"team-lead","agentId":"team-lead@session-aaaa1111","agentType":"team-lead","cwd":"/r"},
 {"name":"old1","agentId":"old1@session-aaaa1111","agentType":"Explore","cwd":"/r","isActive":false}]}
CFG
check "live team wins over stale direct dir" "$(ts_resolve_team_dir aaaa1111)" "$TMP/teams/session-bbbb2222"
check "idle teammate visible through the resolved dir" "$(ts_classify "$(ts_resolve_team_dir aaaa1111)" | awk -F'\t' '$4=="idle"{print $1}')" "idle1"

echo "ts_resolve_team_dir: no live teammates at all -> direct dir still used"
printf '#!/bin/bash\n:\n' > "$TMP/ps-empty"; chmod +x "$TMP/ps-empty"
check "direct dir fallback" "$(REAP_PS="$TMP/ps-empty" ts_resolve_team_dir aaaa1111)" "$TMP/teams/session-aaaa1111"
rm -rf "$TMP/teams/session-aaaa1111"

echo "ts_scan: native-installer argv[0] (.../claude/versions/<ver>) is anchored; the path as a later argument is not"
cat > "$TMP/ps-native" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  201 /home/u/.local/share/claude/versions/2.1.283 --agent-id native1@session-cccc3333 --agent-name native1 --team-name session-cccc3333 --agent-color blue --parent-session-id cccc3333-0000-0000-0000-00000000000a --agent-type Explore --dangerously-skip-permissions --model haiku
  202 /bin/zsh -c ls /x/claude/versions/2.1.283 --agent-id victim@session-cccc3333 --agent-name victim
  203 rg --agent-id victim@session-cccc3333 --agent-name victim /x/claude/versions/2
  204 /x/claude/versions/2.1.283/evil --agent-id victim@session-cccc3333 --agent-name victim
  205 /x/claude/versions/ --agent-id victim@session-cccc3333 --agent-name victim
ROWS
PS
chmod +x "$TMP/ps-native"
native_scan="$(REAP_PS="$TMP/ps-native" ts_scan)"
check "native scan count" "$(printf '%s\n' "$native_scan" | grep -c .)" "1"
check "native row parsed" "$(printf '%s\n' "$native_scan" | awk -F'\t' '{print $1"|"$2"|"$3}')" "native1|cccc3333|cccc3333-0000-0000-0000-00000000000a"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; [ "$FAIL" -eq 0 ]
