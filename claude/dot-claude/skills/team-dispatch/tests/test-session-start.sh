#!/usr/bin/env bash
set -uo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)/session-start.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }

# Sanitize inherited env. Hazards, all real, not hypothetical:
#   1. An inherited TEAM_DISPATCH_NO_RECONCILE=1 silently disables the
#      reconcile-guard checks below, turning a real 20/20 into 19/1.
#   2. This suite may itself be executing inside a real teammate process
#      (e.g. a lead dispatched it to run tests) -- session-start.sh's new
#      self_is_teammate() check walks the REAL ancestor chain by default,
#      which would then correctly, but unhelpfully, detect every plain
#      invocation below as "self is teammate" and short-circuit it. Default
#      every invocation in this file to a lead-like ancestor unless a test
#      explicitly asks for teammate-like.
#   3. session-start.sh's only protection against reconciling the REAL
#      process table is the `REAPER="${REAPER:-...}"` indirection every test
#      below relies on -- the sibling session-end.sh already uses a bare
#      assignment, so that drift is real. REAP_PS/REAP_SIGNAL/
#      REAP_SIGNAL_TREE/REAP_ALIVE are stubbed here too, unconditionally, so
#      that IF session-start.sh were ever tightened the same way, a
#      REAPER-stub bypass failing silently would still hit a fake, harmless
#      process table and no-op signals -- never the real machine.
unset TEAM_DISPATCH_NO_RECONCILE REAP_GRACE
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/lead-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/bin/zsh -c echo not-a-teammate"
PS
cat > "$TMP/teammate-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/opt/claude --agent-id somelane@session-deadbeef --agent-name somelane"
PS
cat > "$TMP/decoy-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/usr/bin/some-other-tool --agent-id decoy@session-deadbeef"
PS
cat > "$TMP/spacepath-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/Applications/Claude Code/claude --agent-id spacepath@session-deadbeef --agent-name spacepath --team-name session-deadbeef"
PS
cat > "$TMP/interpreter-like-ps" <<'PS'
#!/usr/bin/env bash
echo "node /opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js --agent-id interp@session-deadbeef --agent-name interp --team-name session-deadbeef"
PS
cat > "$TMP/grep-inspector-ps" <<'PS'
#!/usr/bin/env bash
echo "grep -- --agent-id victim@session-deadbeef --agent-name victim"
PS
cat > "$TMP/pkill-inspector-ps" <<'PS'
#!/usr/bin/env bash
echo "pkill -f --agent-id victim@session-deadbeef --agent-name victim"
PS
cat > "$TMP/zsh-inspector-ps" <<'PS'
#!/usr/bin/env bash
echo "/bin/zsh -c grep --agent-id victim@session-deadbeef --agent-name victim ~/.claude"
PS
cat > "$TMP/rg-inspector-ps" <<'PS'
#!/usr/bin/env bash
echo "rg --agent-id victim@session-deadbeef --agent-name victim ~/.claude"
PS
cat > "$TMP/ps-none" <<'PS'
#!/usr/bin/env bash
true
PS
chmod +x "$TMP/lead-like-ps" "$TMP/teammate-like-ps" "$TMP/decoy-like-ps" \
         "$TMP/spacepath-like-ps" "$TMP/interpreter-like-ps" \
         "$TMP/grep-inspector-ps" "$TMP/pkill-inspector-ps" \
         "$TMP/zsh-inspector-ps" "$TMP/rg-inspector-ps" "$TMP/ps-none"
export TEAM_DISPATCH_SELF_PS="$TMP/lead-like-ps"
export REAP_PS="$TMP/ps-none"
export REAP_SIGNAL=true
export REAP_SIGNAL_TREE=true
export REAP_ALIVE=true

payload='{"session_id":"abc12345-1111-2222-3333-44444444444a","hook_event_name":"SessionStart","source":"startup"}'

echo "session-start: default TEAM_DISPATCH_SELF_PS uses -ww so GNU procps never truncates the command column"
# Same truncation class as reap-teammates.sh's REAP_PS (Task 8): without
# -ww, a long enough ancestor argv can be cut before --agent-id ever
# appears, and self_is_teammate then reports false for a real teammate.
check "TEAM_DISPATCH_SELF_PS default contains -ww" \
  "$(grep -E '^TEAM_DISPATCH_SELF_PS="\$\{TEAM_DISPATCH_SELF_PS:-ps -ww -o command=\}"$' "$S" >/dev/null && echo yes || echo no)" "yes"

# --- Base contract (brief, 7 checks) --------------------------------------
# TEAM_DISPATCH_NO_RECONCILE=1 throughout this block: the reconcile path is
# covered separately below, with a stubbed reaper, so it never runs the real
# reap-teammates.sh against this machine's real process table.
out=$(printf '%s' "$payload" | TEAM_DISPATCH_NO_RECONCILE=1 bash "$S"); rc=$?

check "exit 0"        "$rc" "0"
check "valid json"    "$(printf '%s' "$out" | jq -e . >/dev/null 2>&1 && echo yes)" "yes"
check "event name"    "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" "SessionStart"
ctx=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')
check "mentions dispatch" "$(printf '%s' "$ctx" | grep -ci 'team-dispatch')" "1"
check "mentions reuse-before-spawn" "$(printf '%s' "$ctx" | grep -ci 'reuse idle teammates')" "1"
check "broadened trigger: two or more independent parts" "$(printf '%s' "$ctx" | grep -ci 'two or more parts that can proceed independently')" "1"
check "says named teammates" "$(printf '%s' "$ctx" | grep -c 'named teammates (Agent with name)')" "1"
check "subagents only for one-shot lookups" "$(printf '%s' "$ctx" | grep -c 'unnamed subagents only for one-shot lookups')" "1"
check "asks for a stated lanes-or-inline decision" "$(printf '%s' "$ctx" | grep -c 'Lanes: .* or Inline: <reason>')" "1"
check "no tear-down-when-done wording" "$(printf '%s' "$ctx" | grep -ci 'before reporting work complete')" "0"
lines=$(printf '%s\n' "$ctx" | wc -l | tr -d ' ')
[ "$lines" -le 8 ] && ok "policy is short ($lines lines)" || bad "policy is short" "got $lines lines, want <=8"

echo "session-start: never fails the hook"
printf 'not json' | TEAM_DISPATCH_NO_RECONCILE=1 bash "$S" >/dev/null 2>&1
check "exit 0 on bad payload" "$?" "0"

# --- Ledger guard on the reconcile -----------------------------------------
# These never let session-start.sh invoke the real reap-teammates.sh: REAPER
# is redirected to a harmless stub that only leaves a marker file, so a
# "reconcile attempted" scenario cannot touch this machine's real teammates
# even if the guard is wrong. (TMP was already created above, alongside the
# self-teammate ps stubs -- reused here rather than re-created.)
STUB_REAPER="$TMP/stub-reaper.sh"
cat > "$STUB_REAPER" <<'SH'
#!/usr/bin/env bash
: > "$MARKER"
SH
chmod +x "$STUB_REAPER"

echo "session-start: no live lead in the ledger -> reconcile is skipped"
EMPTY_LEDGER="$TMP/ledger-empty"; mkdir -p "$EMPTY_LEDGER"
MARKER1="$TMP/marker-1"; rm -f "$MARKER1"
out=$(printf '%s' "$payload" | REAP_SESSIONS_DIR="$EMPTY_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER1" bash "$S")
rc=$?
check "exit 0 (no live lead)" "$rc" "0"
[ ! -e "$MARKER1" ] && ok "reaper not invoked" || bad "reaper not invoked" "marker file exists"
check "policy still emitted (no live lead)" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" "SessionStart"

echo "session-start: ledger populated but every entry is dead/unparseable -> reconcile is skipped"
DEAD_LEDGER="$TMP/ledger-dead"; mkdir -p "$DEAD_LEDGER"
( exit 0 ) & DEADPID=$!
wait "$DEADPID" 2>/dev/null || true   # reaped: kill -0 on $DEADPID now reliably fails, not a zombie
printf '{"sessionId":"22222222-2222-2222-2222-22222222222a","pid":%d}\n' "$DEADPID" > "$DEAD_LEDGER/dead.json"
printf 'not valid json at all\n' > "$DEAD_LEDGER/garbage.json"
MARKER4="$TMP/marker-4"; rm -f "$MARKER4"
out=$(printf '%s' "$payload" | REAP_SESSIONS_DIR="$DEAD_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER4" bash "$S")
rc=$?
check "exit 0 (dead/unparseable ledger)" "$rc" "0"
[ ! -e "$MARKER4" ] && ok "reaper not invoked (dead/unparseable ledger)" || bad "reaper not invoked (dead/unparseable ledger)" "marker file exists"
check "policy still emitted (dead/unparseable ledger)" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" "SessionStart"

echo "session-start: a live lead in the ledger -> reconcile is attempted"
LIVE_LEDGER="$TMP/ledger-live"; mkdir -p "$LIVE_LEDGER"
printf '{"sessionId":"11111111-1111-1111-1111-11111111111a","pid":%d}\n' "$$" > "$LIVE_LEDGER/lead.json"
MARKER2="$TMP/marker-2"; rm -f "$MARKER2"
out=$(printf '%s' "$payload" | REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER2" bash "$S")
rc=$?
check "exit 0 (live lead)" "$rc" "0"
[ -e "$MARKER2" ] && ok "reaper invoked" || bad "reaper invoked" "marker file missing"
check "policy still emitted (live lead)" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" "SessionStart"

echo "session-start: jq missing on PATH -> guard fails closed, no reconcile, policy still emitted"
NOJQ="$TMP/nojq"; mkdir -p "$NOJQ"
for tool in bash cat awk sed grep tr wc mktemp rm dirname cut kill ps; do
  path="$(command -v "$tool" 2>/dev/null)" || continue
  ln -sf "$path" "$NOJQ/$tool"
done
MARKER3="$TMP/marker-3"; rm -f "$MARKER3"
out=$(printf '%s' "$payload" | PATH="$NOJQ" REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER3" bash "$S")
rc=$?
check "exit 0 (no jq)" "$rc" "0"
[ ! -e "$MARKER3" ] && ok "reaper not invoked without jq" || bad "reaper not invoked without jq" "marker file exists"
ctx3=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "policy still mentions dispatch (no jq)" "$(printf '%s' "$ctx3" | grep -ci 'team-dispatch')" "1"
check "policy still mentions reuse-before-spawn (no jq)" "$(printf '%s' "$ctx3" | grep -ci 'reuse idle teammates')" "1"

echo "session-start: teammate-like argv -> no reconcile, no policy"
# LIVE_LEDGER (from above) has a live lead, which would normally trigger the
# reconcile -- proving self_is_teammate() short-circuits BEFORE the guard is
# ever consulted, not merely that it happens to agree with it here.
MARKER5="$TMP/marker-5"; rm -f "$MARKER5"
out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/teammate-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER5" bash "$S")
rc=$?
check "exit 0 (teammate-like)" "$rc" "0"
check "valid json (teammate-like)" "$(printf '%s' "$out" | jq -e . >/dev/null 2>&1 && echo yes)" "yes"
[ ! -e "$MARKER5" ] && ok "reaper not invoked (teammate-like)" || bad "reaper not invoked (teammate-like)" "marker file exists"
ctx5=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "no policy text (teammate-like)" "${ctx5:-}" ""

echo "session-start: lead-like argv -> both reconcile and policy"
MARKER6="$TMP/marker-6"; rm -f "$MARKER6"
out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/lead-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER6" bash "$S")
rc=$?
check "exit 0 (lead-like)" "$rc" "0"
[ -e "$MARKER6" ] && ok "reaper invoked (lead-like)" || bad "reaper invoked (lead-like)" "marker file missing"
ctx6=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "mentions dispatch (lead-like)" "$(printf '%s' "$ctx6" | grep -ci 'team-dispatch')" "1"
check "mentions reuse-before-spawn (lead-like)" "$(printf '%s' "$ctx6" | grep -ci 'reuse idle teammates')" "1"

echo "session-start: teammate-like argv short-circuit traces why on stderr"
err7="$TMP/err-7"
printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/teammate-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$TMP/marker-7" \
      bash "$S" >/dev/null 2>"$err7"
check "stderr names self_is_teammate short-circuit" \
  "$(grep -q 'self_is_teammate matched --agent-id' "$err7" && echo yes || echo no)" "yes"

echo "session-start: decoy binary embedding --agent-id alone (no claude anchor, no claude reference before the token) is NOT self -> both reconcile and policy"
# Same live ledger as the lead-like case above -- proves the anchor, not
# merely the presence of the substring, is what self_is_teammate now keys
# on. Before the fix this fixture's bare '--agent-id' substring match on a
# non-claude binary would have false-positived exactly like teammate-like-ps.
MARKER8="$TMP/marker-8"; rm -f "$MARKER8"
out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/decoy-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER8" bash "$S")
rc=$?
check "exit 0 (decoy binary)" "$rc" "0"
[ -e "$MARKER8" ] && ok "reaper invoked (decoy binary is not self)" || bad "reaper invoked (decoy binary is not self)" "marker file missing"
ctx8=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "mentions dispatch (decoy binary)" "$(printf '%s' "$ctx8" | grep -ci 'team-dispatch')" "1"
check "mentions reuse-before-spawn (decoy binary)" "$(printf '%s' "$ctx8" | grep -ci 'reuse idle teammates')" "1"

echo "session-start: space-in-install-path ancestor (claude anchor misses, but claude-prefix anchor catches it) IS self -> no reconcile, no policy"
# The claude-binary anchor splits argv[0] early on a space in the install
# path ("/Applications/Claude Code/claude" -> bin="/Applications/Claude"),
# missing a genuine teammate. The claude-prefix anchor (text before
# --agent-id contains "/claude ") must still catch it.
MARKER9="$TMP/marker-9"; rm -f "$MARKER9"
out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/spacepath-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER9" bash "$S")
rc=$?
check "exit 0 (space-in-path)" "$rc" "0"
[ ! -e "$MARKER9" ] && ok "reaper not invoked (space-in-path is self)" || bad "reaper not invoked (space-in-path is self)" "marker file exists"
ctx9=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "no policy text (space-in-path)" "${ctx9:-}" ""

echo "session-start: interpreter-argv ancestor (node running cli.js -- claude anchor misses, but claude-prefix anchor catches it) IS self -> no reconcile, no policy"
# An npm/node install runs "node .../cli.js --agent-id ...": argv[0] is the
# interpreter, never "claude" at all. The claude-prefix anchor (text before
# --agent-id contains "claude-code/") must still catch it.
MARKER10="$TMP/marker-10"; rm -f "$MARKER10"
out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/interpreter-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER10" bash "$S")
rc=$?
check "exit 0 (interpreter argv)" "$rc" "0"
[ ! -e "$MARKER10" ] && ok "reaper not invoked (interpreter argv is self)" || bad "reaper not invoked (interpreter argv is self)" "marker file exists"
ctx10=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "no policy text (interpreter argv)" "${ctx10:-}" ""

echo "session-start: an ancestor merely QUOTING a teammate's --agent-id/--agent-name while inspecting it is NOT self -> both reconcile and policy"
# The rejected flag-shape fallback (require --agent-name/--team-name
# alongside --agent-id) would have false-positived on all four shapes below
# -- each carries both flags -- exactly when someone is debugging a runaway
# team from inside a hook-firing shell. The claude-prefix anchor excludes
# all four: none has a claude reference in the text BEFORE --agent-id (the
# trailing ~/.claude on the zsh/rg rows is AFTER the token).
for kind in grep pkill zsh rg; do
  MARKERI="$TMP/marker-inspector-$kind"; rm -f "$MARKERI"
  out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/${kind}-inspector-ps" \
        REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKERI" bash "$S")
  rc=$?
  check "exit 0 ($kind-inspector)" "$rc" "0"
  [ -e "$MARKERI" ] && ok "reaper invoked ($kind-inspector is not self)" || bad "reaper invoked ($kind-inspector is not self)" "marker file missing"
  ctxi=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
  check "mentions dispatch ($kind-inspector)" "$(printf '%s' "$ctxi" | grep -ci 'team-dispatch')" "1"
done

echo "session-start: native-installer ancestor (argv[0] .../claude/versions/<ver>) IS self -> no reconcile, no policy"
# The native installer execs ~/.local/share/claude/versions/<ver> directly:
# argv[0] neither ends in /claude nor leaves "claude " / "claude-code/"
# before --agent-id, so only the versions-path anchor recognises it.
cat > "$TMP/native-like-ps" <<'PS'
#!/usr/bin/env bash
echo "/home/u/.local/share/claude/versions/2.1.283 --agent-id native@session-deadbeef --agent-name native --team-name session-deadbeef --agent-type Explore --model haiku"
PS
cat > "$TMP/zshnative-inspector-ps" <<'PS'
#!/usr/bin/env bash
echo "/bin/zsh -c ls /x/claude/versions/2.1.283 --agent-id victim@session-deadbeef --agent-name victim"
PS
cat > "$TMP/rgnative-inspector-ps" <<'PS'
#!/usr/bin/env bash
echo "rg --agent-id victim@session-deadbeef --agent-name victim /x/claude/versions/2"
PS
chmod +x "$TMP/native-like-ps" "$TMP/zshnative-inspector-ps" "$TMP/rgnative-inspector-ps"
MARKER11="$TMP/marker-11"; rm -f "$MARKER11"
out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/native-like-ps" \
      REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKER11" bash "$S")
rc=$?
check "exit 0 (native installer)" "$rc" "0"
[ ! -e "$MARKER11" ] && ok "reaper not invoked (native installer is self)" || bad "reaper not invoked (native installer is self)" "marker file exists"
ctx11=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
check "no policy text (native installer)" "${ctx11:-}" ""

echo "session-start: an ancestor carrying .../claude/versions/<ver> only as a LATER argument is NOT self -> both reconcile and policy"
for kind in zshnative rgnative; do
  MARKERI="$TMP/marker-inspector-$kind"; rm -f "$MARKERI"
  out=$(printf '%s' "$payload" | TEAM_DISPATCH_SELF_PS="$TMP/${kind}-inspector-ps" \
        REAP_SESSIONS_DIR="$LIVE_LEDGER" REAPER="$STUB_REAPER" MARKER="$MARKERI" bash "$S")
  rc=$?
  check "exit 0 ($kind-inspector)" "$rc" "0"
  [ -e "$MARKERI" ] && ok "reaper invoked ($kind-inspector is not self)" || bad "reaper invoked ($kind-inspector is not self)" "marker file missing"
  ctxi=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
  check "mentions dispatch ($kind-inspector)" "$(printf '%s' "$ctxi" | grep -ci 'team-dispatch')" "1"
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
