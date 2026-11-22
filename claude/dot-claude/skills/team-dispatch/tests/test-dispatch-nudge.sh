#!/usr/bin/env bash
set -uo pipefail
N="$(cd "$(dirname "$0")/../scripts" && pwd)/dispatch-nudge.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }
P='{"session_id":"eeee5555-0000","prompt":"hi"}'
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
printf '#!/usr/bin/env bash\necho "/bin/zsh -c echo not-a-teammate"\n' > "$TMP/lead-like-ps"
printf '#!/usr/bin/env bash\necho "/opt/claude --agent-id somelane@session-deadbeef --agent-name somelane"\n' > "$TMP/teammate-like-ps"
chmod +x "$TMP/lead-like-ps" "$TMP/teammate-like-ps"

out=$(printf '%s' "$P" | TEAM_DISPATCH_SELF_PS="$TMP/lead-like-ps" bash "$N")
check "valid json" "$(printf '%s' "$out" | jq -r .hookSpecificOutput.hookEventName)" "UserPromptSubmit"
ctx="$(printf '%s' "$out" | jq -r .hookSpecificOutput.additionalContext)"
check "exactly one line" "$(printf '%s\n' "$ctx" | wc -l | tr -d ' ')" "1"
check "names team-dispatch" "$(printf '%s' "$ctx" | grep -c 'team-dispatch')" "1"
check "says reuse before spawning" "$(printf '%s' "$ctx" | grep -ci 'reuse')" "1"
check "broadened trigger: two or more independent parts" "$(printf '%s' "$ctx" | grep -ci 'two or more')" "1"
check "says named teammates" "$(printf '%s' "$ctx" | grep -c 'named teammates (Agent with name)')" "1"
check "subagents only for one-shot lookups" "$(printf '%s' "$ctx" | grep -c 'unnamed subagents only for one-shot lookups')" "1"
check "asks for a stated lanes-or-inline decision" "$(printf '%s' "$ctx" | grep -c 'Lanes: .* or Inline: <reason>')" "1"

out=$(printf '%s' "$P" | TEAM_DISPATCH_SELF_PS="$TMP/teammate-like-ps" bash "$N")
check "silent inside a teammate" "$out" ""

printf '#!/usr/bin/env bash\necho "/home/u/.local/share/claude/versions/2.1.283 --agent-id somelane@session-deadbeef --agent-name somelane --team-name session-deadbeef"\n' > "$TMP/native-teammate-ps"
printf '#!/usr/bin/env bash\necho "/bin/zsh -c ls /x/claude/versions/2.1.283 --agent-id somelane@session-deadbeef --agent-name somelane"\n' > "$TMP/native-decoy-ps"
chmod +x "$TMP/native-teammate-ps" "$TMP/native-decoy-ps"
out=$(printf '%s' "$P" | TEAM_DISPATCH_SELF_PS="$TMP/native-teammate-ps" bash "$N")
check "silent inside a native-installer teammate" "$out" ""
out=$(printf '%s' "$P" | TEAM_DISPATCH_SELF_PS="$TMP/native-decoy-ps" bash "$N")
check "not silent when the native path is only a later argument" "$(printf '%s' "$out" | jq -r .hookSpecificOutput.hookEventName)" "UserPromptSubmit"

printf 'not json' | bash "$N" >/dev/null 2>&1; check "exit 0 on malformed input" "$?" "0"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; [ "$FAIL" -eq 0 ]
