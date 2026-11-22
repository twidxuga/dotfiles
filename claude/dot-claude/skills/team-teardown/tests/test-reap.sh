#!/usr/bin/env bash
# test-reap.sh — tests for reap-teammates.sh. Run: bash test-reap.sh
set -uo pipefail
REAP="$(cd "$(dirname "$0")/../scripts" && pwd)/reap-teammates.sh"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Sanitize inherited env: REAP_PS/REAP_SESSIONS_DIR/REAP_TEAMS_DIR are
# exported below unconditionally so those three are already safe, but
# REAP_GRACE is validated on every invocation regardless of --yes -- an
# inherited non-numeric REAP_GRACE would hit exit 64 on every dry-run test
# in this file that doesn't set it inline. REAP_SIGNAL/REAP_SIGNAL_TREE/
# REAP_ALIVE only matter to --yes runs, which all set them explicitly where
# it matters, but clearing them here too removes any doubt.
unset REAP_GRACE REAP_SIGNAL REAP_SIGNAL_TREE REAP_ALIVE

# A fake process table: two teammates of session abc12345, one of def67890,
# one teammate whose team id (ffee0001) is resumed and absent from any ledger
# but whose --parent-session-id is, one teammate with no --parent-session-id at
# all (11112222), one lead (no --agent-id), and the harness itself.
cat > "$TMP/fake-ps" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  101 /opt/claude --agent-id alpha@session-abc12345 --agent-name alpha --parent-session-id abc12345-dead-beef-cafe-00000000000a
  102 /opt/claude --agent-id beta@session-abc12345 --agent-name beta --parent-session-id abc12345-dead-beef-cafe-00000000000a
  103 /opt/claude --agent-id gamma@session-def67890 --agent-name gamma --parent-session-id def67890-0000-0000-0000-00000000000a
  104 /opt/claude --dangerously-skip-permissions
  105 /opt/claude --agent-id resumed@session-ffee0001 --agent-name resumed --parent-session-id cafefeed-0000-0000-0000-00000000000a
  106 /opt/claude --agent-id lonely@session-11112222 --agent-name lonely
ROWS
PS
chmod +x "$TMP/fake-ps"
export REAP_PS="$TMP/fake-ps"
export REAP_SESSIONS_DIR="$TMP/sessions"
export REAP_TEAMS_DIR="$TMP/teams"
mkdir -p "$TMP/sessions" "$TMP/teams"

# Every --yes test in this file (there are many, scattered throughout) now
# exercises cleanup_panes too, since it's called unconditionally whenever
# DO_KILL=1. Default REAP_TMUX to a no-op stub that mimics "no tmux server
# running" -- exit 1 on every invocation -- for the WHOLE file, so no test
# below that doesn't explicitly care about pane cleanup ever touches the
# real tmux server. The dedicated pane-cleanup tests further down override
# this locally with a real fake tmux.
cat > "$TMP/fake-tmux-noop" <<'PS'
#!/usr/bin/env bash
exit 1
PS
chmod +x "$TMP/fake-tmux-noop"
export REAP_TMUX="$TMP/fake-tmux-noop"

echo "T-linux: default REAP_PS uses -ww so GNU procps never truncates the command column"
# Static check of the source, not a runtime probe: GNU procps' truncation-to-
# COLUMNS bug (the one that cuts off --parent-session-id and silently kills
# the whole orphan sweep) can't be observed on this machine's BSD ps, so the
# only faithful assertion is that the shipped default line still says -ww --
# this is exactly the "add a test asserting the default contains -ww" ask.
check "REAP_PS default contains -ww" \
  "$(grep -E '^REAP_PS="\$\{REAP_PS:-ps -eww -o pid=,command=\}"$' "$REAP" >/dev/null && echo yes || echo no)" "yes"

echo "T-args: bad flag exits 64"
out=$("$REAP" --bogus 2>&1); check "exit 64" "$?" "64"

echo "T-args: no session id and no --dead-leads-only exits 69"
"$REAP" >/dev/null 2>&1; check "exit 69" "$?" "69"

echo "T-args: --session with a non-8-hex value exits 64"
out=$("$REAP" --session a --json 2>&1); check "exit 64" "$?" "64"
out=$("$REAP" --session abc123zz --json 2>&1); check "exit 64 (non-hex char)" "$?" "64"

echo "T-args: --dead-leads-only and --session are mutually exclusive"
out=$("$REAP" --dead-leads-only --session abc12345 2>&1); rc=$?
check "exit 64" "$rc" "64"
check "message names --dead-leads-only" "$(printf '%s' "$out" | grep -q -- '--dead-leads-only' && echo yes || echo no)" "yes"
check "message names --session"         "$(printf '%s' "$out" | grep -q -- '--session' && echo yes || echo no)" "yes"

echo "T-args: --from-hook and --session are mutually exclusive"
out=$(printf '{"session_id":"def67890-0000-0000-0000-00000000000a"}' | "$REAP" --from-hook --session abc12345 2>&1); rc=$?
check "exit 64" "$rc" "64"
check "message names --from-hook" "$(printf '%s' "$out" | grep -q -- '--from-hook' && echo yes || echo no)" "yes"
check "message names --session"  "$(printf '%s' "$out" | grep -q -- '--session' && echo yes || echo no)" "yes"

echo "T-cand: --session selects only that session's teammates"
out=$("$REAP" --session abc12345 --json 2>/dev/null)
check "two candidates"  "$(printf '%s' "$out" | jq '[.candidates[].pid] | length')" "2"
check "pids 101,102"    "$(printf '%s' "$out" | jq -c '[.candidates[].pid] | sort')" "[101,102]"
check "lead excluded"   "$(printf '%s' "$out" | jq '[.candidates[] | select(.pid==104)] | length')" "0"
check "other session excluded" "$(printf '%s' "$out" | jq '[.candidates[] | select(.pid==103)] | length')" "0"

echo "T-cand: dry-run kills nothing"
check "dry_run true"    "$(printf '%s' "$out" | jq -r '.dry_run')" "true"
check "no kills"        "$(printf '%s' "$out" | jq '[.candidates[] | select(.outcome!="would-reap")] | length')" "0"

echo "T-hook: malformed JSON payload degrades to exit 69"
printf 'not json' | "$REAP" --from-hook >/dev/null 2>&1; check "exit 69" "$?" "69"

echo "T-hook: valid JSON payload is parsed and scoped correctly"
out=$(printf '{"session_id":"abc12345extra"}' | "$REAP" --from-hook --json 2>/dev/null)
check "two candidates"  "$(printf '%s' "$out" | jq '[.candidates[].pid] | length')" "2"
check "pids 101,102"    "$(printf '%s' "$out" | jq -c '[.candidates[].pid] | sort')" "[101,102]"

echo "T2: --dead-leads-only spares teammates whose lead is alive"
# A live lead for abc12345: use this shell's own PID, which is certainly alive.
printf '{"pid":%s,"sessionId":"abc12345-dead-beef-cafe-00000000000a"}' "$$" > "$TMP/sessions/live.json"
out=$("$REAP" --dead-leads-only --json 2>/dev/null)
check "abc12345 spared" "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.session=="abc12345")|.outcome]|unique|join(",")')" "spared-live-lead"
check "def67890 reapable" "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.session=="def67890")|.outcome]|join(",")')" "would-reap"

echo "T5: resumed lead — team id absent from any ledger entry, but --parent-session-id matches a live one"
printf '{"pid":%s,"sessionId":"cafefeed-0000-0000-0000-00000000000a"}' "$$" > "$TMP/sessions/resumed-lead.json"
out=$("$REAP" --dead-leads-only --json 2>/dev/null)
check "resumed team spared" "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.session=="ffee0001")|.outcome]|unique|join(",")')" "spared-live-lead"

echo "T4: unreadable sessions dir spares everything as unknowable, not live-lead"
mkdir -p "$TMP/locked"; chmod 000 "$TMP/locked"
out=$(REAP_SESSIONS_DIR="$TMP/locked" "$REAP" --dead-leads-only --json 2>/dev/null); rc=$?
chmod 755 "$TMP/locked"
check "exit 0"          "$rc" "0"
check "all spared-unknowable" "$(printf '%s' "$out" | jq '[.candidates[]|select(.outcome!="spared-unknowable")]|length')" "0"

echo "T6: teammate with no --parent-session-id at all is spared-unknowable"
out=$("$REAP" --dead-leads-only --json 2>/dev/null)
check "no-parent spared-unknowable" "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.session=="11112222")|.outcome]|unique|join(",")')" "spared-unknowable"

echo "T7: unparseable JSON in a ledger entry spares everything as unknowable (fail-open, not fail-closed)"
mkdir -p "$TMP/badjson"
printf '{not valid json' > "$TMP/badjson/broken.json"
out=$(REAP_SESSIONS_DIR="$TMP/badjson" "$REAP" --dead-leads-only --json 2>/dev/null); rc=$?
check "exit 0"     "$rc" "0"
check "all spared-unknowable" "$(printf '%s' "$out" | jq '[.candidates[]|select(.outcome!="spared-unknowable")]|length')" "0"

echo "T8: ledger entry missing pid or sessionId spares everything as unknowable"
mkdir -p "$TMP/missingfield"
printf '{"sessionId":"deadbeef-0000-0000-0000-00000000000a"}' > "$TMP/missingfield/nopid.json"
out=$(REAP_SESSIONS_DIR="$TMP/missingfield" "$REAP" --dead-leads-only --json 2>/dev/null); rc=$?
check "exit 0"     "$rc" "0"
check "all spared-unknowable" "$(printf '%s' "$out" | jq '[.candidates[]|select(.outcome!="spared-unknowable")]|length')" "0"

echo "T9: readable sessions dir with zero *.json entries does not abort (bash 3.2 empty-array safe)"
# A fully-enumerable, empty ledger legitimately proves no live lead exists for any
# psid-bearing candidate (unlike T7/T8, this isn't ambiguous — it's exhaustive), so the
# psid-bearing rows are correctly would-reap here; the assertion is that the script
# produces a clean, complete report (no unbound-variable abort) rather than a specific
# outcome. The parent-less row (11112222) stays spared regardless, per T6 — but as
# spared-unknowable, since having no --parent-session-id at all is unknowable, not a
# positively-confirmed live lead.
mkdir -p "$TMP/emptyjson"
out=$(REAP_SESSIONS_DIR="$TMP/emptyjson" "$REAP" --dead-leads-only --json 2>/dev/null); rc=$?
check "exit 0"          "$rc" "0"
check "report complete" "$(printf '%s' "$out" | jq '[.candidates[]] | length')" "5"
check "no-parent still spared-unknowable" "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.session=="11112222")|.outcome]|unique|join(",")')" "spared-unknowable"

echo "T10: jq absent from PATH spares everything as unknowable (unknowable, not dead)"
mkdir -p "$TMP/nojq-bin"
for b in env bash awk cat; do ln -sf "$(command -v "$b")" "$TMP/nojq-bin/$b"; done
out=$(PATH="$TMP/nojq-bin" "$REAP" --dead-leads-only --json 2>/dev/null); rc=$?
check "exit 0"     "$rc" "0"
check "all spared-unknowable" "$(printf '%s' "$out" | jq '[.candidates[]|select(.outcome!="spared-unknowable")]|length')" "0"

echo "T11: one torn ledger entry does not falsely clear the lead as alive for an otherwise-provably-dead candidate"
# def67890 has no ledger entry naming its lead at all in this dir (only a
# torn entry for a DIFFERENT session), so an exhaustive read would find it
# provably dead -- but the torn entry must short-circuit that to
# unknowable, never to a false "spared-live-lead" claim and never silently
# to "would-reap" either.
mkdir -p "$TMP/torn"
printf '{not valid json at all' > "$TMP/torn/broken.json"
out=$(REAP_SESSIONS_DIR="$TMP/torn" "$REAP" --dead-leads-only --json 2>>"$TMP/torn-stderr"); rc=$?
check "exit 0"                 "$rc" "0"
check "def67890 spared-unknowable, not spared-live-lead" \
  "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.session=="def67890")|.outcome]|unique|join(",")')" "spared-unknowable"
check "stderr names the offending file" "$(grep -q 'torn/broken.json' "$TMP/torn-stderr" 2>/dev/null && echo yes || echo no)" "yes"

echo "T3: self-exclusion — never kill self or parent"
cat > "$TMP/fake-ps-self" <<PS
#!/usr/bin/env bash
cat <<ROWS
  $$ /opt/claude --agent-id selftest@session-abc12345 --agent-name selftest
  $PPID /opt/claude --agent-id parenttest@session-abc12345 --agent-name parenttest
  101 /opt/claude --agent-id alpha@session-abc12345 --agent-name alpha
ROWS
PS
chmod +x "$TMP/fake-ps-self"
out=$(REAP_PS="$TMP/fake-ps-self" "$REAP" --session abc12345 --json 2>/dev/null)
check "self excluded"   "$(printf '%s' "$out" | jq "[.candidates[]|select(.pid==$$)]|length")" "0"
check "parent excluded" "$(printf '%s' "$out" | jq "[.candidates[]|select(.pid==$PPID)]|length")" "0"
check "alpha kept"      "$(printf '%s' "$out" | jq '[.candidates[]|select(.pid==101)]|length')" "1"

echo "T5: survivor after SIGKILL reports failed and exits 70"
out=$(REAP_SIGNAL=true REAP_SIGNAL_TREE=true REAP_ALIVE=true REAP_GRACE=0 \
      "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 70"         "$rc" "70"
check "outcome failed"  "$(printf '%s' "$out" | jq -r '[.candidates[]|select(.outcome=="failed")]|length>0')" "true"

echo "T-kill: a real process is actually reaped"
bash -c 'exec -a "/opt/claude --agent-id victim@session-abc12345 --agent-name victim" sleep 300' &
victim=$!
sleep 1
cat > "$TMP/fake-ps-victim" <<PS
#!/usr/bin/env bash
echo "  $victim /opt/claude --agent-id victim@session-abc12345 --agent-name victim"
PS
chmod +x "$TMP/fake-ps-victim"
out=$(REAP_PS="$TMP/fake-ps-victim" REAP_GRACE=1 "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"          "$rc" "0"
check "outcome reaped"  "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "reaped"
kill -0 "$victim" 2>/dev/null && bad "victim dead" "pid $victim still alive" || ok "victim dead"

echo "T6: idempotence — second run is a no-op"
out=$(REAP_PS="$TMP/fake-ps-victim" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 again"    "$rc" "0"
check "already-gone"    "$(printf '%s' "$out" | jq -r '.candidates[0].outcome // "none"')" "already-gone"

echo "T-grace-validate: a non-numeric or negative REAP_GRACE exits 64, never silently collapses to 0"
out=$(REAP_GRACE=abc "$REAP" --session abc12345 --json 2>&1); check "exit 64 (non-numeric)" "$?" "64"
out=$(REAP_GRACE=-1 "$REAP" --session abc12345 --json 2>&1); check "exit 64 (negative)" "$?" "64"

echo "T-batch: N survivors settle in one shared grace window, not N sequential windows"
cat > "$TMP/fake-ps-batch" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  201 /opt/claude --agent-id b1@session-aaa11111 --agent-name b1
  202 /opt/claude --agent-id b2@session-aaa11111 --agent-name b2
  203 /opt/claude --agent-id b3@session-aaa11111 --agent-name b3
ROWS
PS
chmod +x "$TMP/fake-ps-batch"
start=$(date +%s)
out=$(REAP_PS="$TMP/fake-ps-batch" REAP_SIGNAL=true REAP_SIGNAL_TREE=true REAP_ALIVE=true REAP_GRACE=2 \
      "$REAP" --session aaa11111 --yes --json 2>/dev/null); rc=$?
elapsed=$(( $(date +%s) - start ))
check "exit 70"       "$rc" "70"
check "three failed"  "$(printf '%s' "$out" | jq '[.candidates[]|select(.outcome=="failed")]|length')" "3"
# Sequential (the pre-fix behaviour) would cost 3 * (REAP_GRACE + 1) = 9s for
# these three; batched costs REAP_GRACE + 1 = 3s regardless of fleet size.
# Generous but discriminating bound: well under both 9s and SessionEnd's 15s.
if [ "$elapsed" -le 6 ]; then ok "batched wall clock (${elapsed}s)"; else bad "batched wall clock" "expected <=6s, got ${elapsed}s"; fi

echo "T-force: --force skips the grace period entirely, independent of --yes"
cat > "$TMP/fake-ps-force" <<'PS'
#!/usr/bin/env bash
echo "  301 /opt/claude --agent-id fx@session-aaa11111 --agent-name fx"
PS
chmod +x "$TMP/fake-ps-force"
start=$(date +%s)
out=$(REAP_PS="$TMP/fake-ps-force" REAP_SIGNAL=true REAP_SIGNAL_TREE=true REAP_ALIVE=true REAP_GRACE=10 \
      "$REAP" --session aaa11111 --yes --force --json 2>/dev/null); rc=$?
elapsed=$(( $(date +%s) - start ))
check "exit 70 (still fails, alive stub)" "$rc" "70"
if [ "$elapsed" -le 3 ]; then ok "force skipped a 10s grace (${elapsed}s)"; else bad "force skipped grace" "expected <=3s with REAP_GRACE=10, got ${elapsed}s"; fi

echo "T-zombie: a zombie-state teammate is never reported failed (kill -0 succeeds on zombies)"
# A zombie can't be constructed via a bash background job here: bash's own
# job-control SIGCHLD handling reaps it before we can inspect it. A raw
# os.fork() with no waitpid() is the portable way to leave one behind.
if command -v python3 >/dev/null 2>&1; then
  ZOMBIE_PIDFILE="$TMP/zombie.pid" python3 - <<'PY' &
import os, time
pid = os.fork()
if pid == 0:
    os._exit(0)
else:
    with open(os.environ["ZOMBIE_PIDFILE"], "w") as f:
        f.write(str(pid))
    time.sleep(6)
PY
  zparent=$!
  sleep 0.5
  zpid=$(cat "$TMP/zombie.pid" 2>/dev/null || true)
  zstate=$(ps -o state= -p "${zpid:-0}" 2>/dev/null || true)
  zombie_confirmed=0
  case "$zstate" in Z*) zombie_confirmed=1 ;; esac
  if [ -n "$zpid" ] && [ "$zombie_confirmed" -eq 1 ]; then
    cat > "$TMP/fake-ps-zombie" <<PSZ
#!/usr/bin/env bash
echo "  $zpid /opt/claude --agent-id zomb@session-abc12345 --agent-name zomb"
PSZ
    chmod +x "$TMP/fake-ps-zombie"
    out=$(REAP_PS="$TMP/fake-ps-zombie" REAP_GRACE=0 "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
    check "exit 0 (zombie is not a survivor)" "$rc" "0"
    outc=$(printf '%s' "$out" | jq -r '.candidates[0].outcome')
    if [ "$outc" != "failed" ]; then ok "zombie not reported failed (got: $outc)"; else bad "zombie reported failed" "kill -0 on a zombie must not count as a live survivor"; fi
  else
    echo "  (skipped: could not confirm a Z-state fixture process — not asserting a fake pass)"
  fi
  kill "$zparent" 2>/dev/null || true
  wait "$zparent" 2>/dev/null || true
else
  echo "  (skipped: python3 not available to construct a portable zombie fixture)"
fi

echo "T-zombie-lead: a zombie lead process is not treated as alive"
if command -v python3 >/dev/null 2>&1; then
  ZOMBIE_PIDFILE2="$TMP/zombie2.pid" python3 - <<'PY' &
import os, time
pid = os.fork()
if pid == 0:
    os._exit(0)
else:
    with open(os.environ["ZOMBIE_PIDFILE2"], "w") as f:
        f.write(str(pid))
    time.sleep(6)
PY
  zparent2=$!
  sleep 0.5
  zpid2=$(cat "$TMP/zombie2.pid" 2>/dev/null || true)
  zstate2=$(ps -o state= -p "${zpid2:-0}" 2>/dev/null || true)
  zombie2_confirmed=0
  case "$zstate2" in Z*) zombie2_confirmed=1 ;; esac
  if [ -n "$zpid2" ] && [ "$zombie2_confirmed" -eq 1 ]; then
    mkdir -p "$TMP/sessions-zombie-lead"
    printf '{"pid":%s,"sessionId":"eeeeeeee-0000-0000-0000-00000000000a"}' "$zpid2" > "$TMP/sessions-zombie-lead/lead.json"
    cat > "$TMP/fake-ps-zombie-lead" <<PSZ
#!/usr/bin/env bash
echo "  501 /opt/claude --agent-id zteam@session-eeeeeeee --agent-name zteam --parent-session-id eeeeeeee-0000-0000-0000-00000000000a"
PSZ
    chmod +x "$TMP/fake-ps-zombie-lead"
    out=$(REAP_PS="$TMP/fake-ps-zombie-lead" REAP_SESSIONS_DIR="$TMP/sessions-zombie-lead" "$REAP" --dead-leads-only --json 2>/dev/null); rc=$?
    check "exit 0" "$rc" "0"
    outc2=$(printf '%s' "$out" | jq -r '.candidates[0].outcome')
    if [ "$outc2" = "would-reap" ]; then ok "zombie lead treated as dead (got: $outc2)"; else bad "zombie lead treated as dead" "expected would-reap, got $outc2"; fi
  else
    echo "  (skipped: could not confirm a Z-state fixture process — not asserting a fake pass)"
  fi
  kill "$zparent2" 2>/dev/null || true
  wait "$zparent2" 2>/dev/null || true
else
  echo "  (skipped: python3 not available to construct a portable zombie fixture)"
fi

echo "T-binary: a non-claude process embedding the --agent-id token, with no claude reference anywhere before it, is never a candidate"
cat > "$TMP/fake-ps-decoy" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  601 /opt/claude --agent-id real@session-abc12345 --agent-name real
  602 /usr/bin/some-other-tool --agent-id decoy@session-abc12345
ROWS
PS
chmod +x "$TMP/fake-ps-decoy"
out=$(REAP_PS="$TMP/fake-ps-decoy" "$REAP" --session abc12345 --json 2>/dev/null)
check "one candidate"    "$(printf '%s' "$out" | jq '[.candidates[]] | length')" "1"
check "real included"    "$(printf '%s' "$out" | jq '[.candidates[]|select(.pid==601)]|length')" "1"
check "decoy excluded"   "$(printf '%s' "$out" | jq '[.candidates[]|select(.pid==602)]|length')" "0"

echo "T-binary-prefix: a genuine teammate is still selected when the binary anchor misses (space-in-path or interpreter argv), via the claude-prefix anchor"
# Two ways the claude-binary anchor can miss a REAL teammate: a space in the
# install path splits $2 early, or argv[0] is an interpreter (node running
# cli.js), not the binary. Both still carry a claude reference immediately
# before --agent-id -- "/claude " for the space-in-path case, "claude-code/"
# for the interpreter case -- which is what the prefix anchor keys on.
# (A flag-shape fallback, requiring --agent-name/--team-name alongside
# --agent-id, was tried first and rejected: see T-binary-adversarial below
# for exactly why.)
cat > "$TMP/fake-ps-anchor-miss" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  611 /Applications/Claude Code/claude --agent-id spacepath@session-abc12345 --agent-name spacepath --team-name session-abc12345
  612 node /opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js --agent-id interp@session-abc12345 --agent-name interp --team-name session-abc12345
ROWS
PS
chmod +x "$TMP/fake-ps-anchor-miss"
out=$(REAP_PS="$TMP/fake-ps-anchor-miss" "$REAP" --session abc12345 --json 2>/dev/null)
check "two candidates"      "$(printf '%s' "$out" | jq '[.candidates[]] | length')" "2"
check "space-in-path kept"  "$(printf '%s' "$out" | jq '[.candidates[]|select(.pid==611)]|length')" "1"
check "interpreter kept"    "$(printf '%s' "$out" | jq '[.candidates[]|select(.pid==612)]|length')" "1"

echo "T-binary-adversarial: a process merely QUOTING a teammate's --agent-id/--agent-name while inspecting it is never a candidate"
# The flag-shape fallback (require --agent-name/--team-name alongside
# --agent-id when $2 isn't claude) was rejected because every row below
# carries both flags yet is not a teammate -- it's someone debugging a
# runaway team, the worst possible moment for a false "reapable" verdict.
# The claude-prefix anchor excludes all four: none has a claude reference
# in the text BEFORE the matched --agent-id token (the trailing "~/.claude"
# on the rg/zsh rows is AFTER the token, which this anchor never inspects).
cat > "$TMP/fake-ps-inspectors" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  701 grep -- --agent-id victim@session-abc12345 --agent-name victim
  702 pkill -f --agent-id victim@session-abc12345 --agent-name victim
  703 /bin/zsh -c grep --agent-id victim@session-abc12345 --agent-name victim ~/.claude
  704 rg --agent-id victim@session-abc12345 --agent-name victim ~/.claude
ROWS
PS
chmod +x "$TMP/fake-ps-inspectors"
out=$(REAP_PS="$TMP/fake-ps-inspectors" "$REAP" --session abc12345 --json 2>/dev/null)
check "zero candidates (grep/pkill/zsh-c-grep/rg all excluded)" "$(printf '%s' "$out" | jq '[.candidates[]] | length')" "0"

echo "T-native-installer: argv[0] .../claude/versions/<ver> is a candidate; that path appearing only later in a process's args is not"
# The native installer runs ~/.local/bin/claude -> .../claude/versions/<ver>,
# so argv[0] is the version file itself: neither ends in /claude nor has
# "claude " or "claude-code/" before --agent-id. Negatives: the same path as
# a later argument (zsh -c, rg), a version segment containing a slash, and
# an empty version segment.
cat > "$TMP/fake-ps-native" <<'PS'
#!/usr/bin/env bash
cat <<'ROWS'
  621 /home/u/.local/share/claude/versions/2.1.283 --agent-id native@session-abc12345 --agent-name native --team-name session-abc12345 --agent-color blue --parent-session-id abc12345-dead-beef-cafe-00000000000a --agent-type Explore --dangerously-skip-permissions --model haiku
  622 /bin/zsh -c ls /x/claude/versions/2.1.283 --agent-id victim@session-abc12345 --agent-name victim
  623 rg --agent-id victim@session-abc12345 --agent-name victim /x/claude/versions/2
  624 /x/claude/versions/2.1.283/evil --agent-id victim@session-abc12345 --agent-name victim
  625 /x/claude/versions/ --agent-id victim@session-abc12345 --agent-name victim
ROWS
PS
chmod +x "$TMP/fake-ps-native"
out=$(REAP_PS="$TMP/fake-ps-native" "$REAP" --session abc12345 --json 2>/dev/null)
check "native: one candidate"   "$(printf '%s' "$out" | jq '[.candidates[]] | length')" "1"
check "native: pid 621 kept"    "$(printf '%s' "$out" | jq '[.candidates[]|select(.pid==621)]|length')" "1"

echo "T-recycle: a pid recycled to an unrelated process between listing and signalling is never signalled"
: > "$TMP/fake-ps-recycle-counter"
printf '0' > "$TMP/fake-ps-recycle-counter"
cat > "$TMP/fake-ps-recycle" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/fake-ps-recycle-counter"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
if [ "\$n" -le 1 ]; then
  echo "  701 /opt/claude --agent-id recycled@session-abc12345 --agent-name recycled"
else
  echo "  701 /usr/bin/some-other-process --unrelated-flag"
fi
EOF
chmod +x "$TMP/fake-ps-recycle"
SIGLOG="$TMP/siglog-recycle"; : > "$SIGLOG"
cat > "$TMP/sig-logger" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$SIGLOG"
exit 0
EOF
chmod +x "$TMP/sig-logger"
out=$(REAP_PS="$TMP/fake-ps-recycle" REAP_SIGNAL="$TMP/sig-logger" REAP_SIGNAL_TREE="$TMP/sig-logger" REAP_ALIVE=true REAP_GRACE=0 \
      "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 (recycled pid is not a failure)" "$rc" "0"
check "outcome recycled"        "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "recycled"
check "pid 701 never signalled" "$(grep -q '701' "$SIGLOG" 2>/dev/null && echo yes || echo no)" "no"

echo "T-recycle-kill: matched at the pre-TERM identity check, mismatched at the pre-KILL identity check -> recycled, TERM sent but KILL withheld"
# Distinct from T-recycle above: there the mismatch was already present at the
# very first snapshot (before TERM was ever sent). Here the candidate is
# genuinely this teammate at listing time AND at the pre-TERM check -- TERM
# is sent -- but the OS recycles the pid to an unrelated process during the
# grace wait, so the FRESH snapshot reap_batch takes immediately before KILL
# must catch that and withhold KILL, never re-verifying against the stale
# pre-TERM snapshot.
printf '0' > "$TMP/counter-term-kill"
cat > "$TMP/fake-ps-term-kill" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/counter-term-kill"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
if [ "\$n" -le 2 ]; then
  echo "  810 /opt/claude --agent-id tk@session-abc12345 --agent-name tk"
else
  echo "  810 /usr/bin/some-other-process --unrelated-flag"
fi
EOF
chmod +x "$TMP/fake-ps-term-kill"
SIGLOG_TK="$TMP/siglog-term-kill"; : > "$SIGLOG_TK"
cat > "$TMP/sig-logger-tk" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$SIGLOG_TK"
exit 0
EOF
chmod +x "$TMP/sig-logger-tk"
out=$(REAP_PS="$TMP/fake-ps-term-kill" REAP_SIGNAL="$TMP/sig-logger-tk" REAP_SIGNAL_TREE="$TMP/sig-logger-tk" REAP_ALIVE=true REAP_GRACE=1 \
      "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 (recycled before KILL is not a failure)" "$rc" "0"
check "outcome recycled"        "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "recycled"
check "TERM was sent"           "$(grep -q -- '-TERM 810' "$SIGLOG_TK" && echo yes || echo no)" "yes"
check "KILL never sent"         "$(grep -q -- '-KILL 810' "$SIGLOG_TK" && echo yes || echo no)" "no"

echo "T-ps-failure: a \$REAP_PS that fails outright on a later call degrades reap_batch to 'recycled', not any other outcome"
# NOT a test of set -e abort-prevention: reap_batch's only call site
# ("batch_out=\$(reap_batch ...)") already runs inside a command
# substitution, and bash's default (non-inherit_errexit) semantics already
# suspend errexit there -- so the "|| true" guards on reap_batch's own
# snapshot assignments are inert at this call site (verified A/B: this
# test's result is identical with those guards removed). What this DOES
# document: when \$REAP_PS fails outright (as opposed to succeeding with
# different output, T-recycle-kill's and T-argv-unreadable's scenarios),
# reap_batch still degrades to "recycled" -- the same safe, signal-withheld
# outcome as every other unverifiable-identity case -- not some other
# result. The first call (list_candidates, building the would-reap set)
# succeeds; the second call (reap_batch's own pre-TERM snapshot) fails
# outright.
printf '0' > "$TMP/counter-ps-fail"
cat > "$TMP/fake-ps-fail" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/counter-ps-fail"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
if [ "\$n" -le 1 ]; then
  echo "  830 /opt/claude --agent-id pf@session-abc12345 --agent-name pf"
  exit 0
else
  exit 1
fi
EOF
chmod +x "$TMP/fake-ps-fail"
out=$(REAP_PS="$TMP/fake-ps-fail" REAP_ALIVE=true REAP_GRACE=0 "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 (a later \$REAP_PS failure still completes and reports)" "$rc" "0"
check "outcome recycled (identity unverifiable after \$REAP_PS failure)" "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "recycled"

echo "T-argv-unreadable: alive but its argv is unreadable at signal time (the '(claude)' shape macOS prints for a mid-exit process) -> recycled, never signalled"
# The candidate was a genuine match when list_candidates first read the
# process table (so it entered the would-reap set), but by the time
# reap_batch takes its own snapshot to verify identity right before
# signalling, the kernel no longer reports this pid's argument vector at
# all -- it renders as bare "(claude)", carrying neither --agent-id nor the
# rest of the command line. pid_has_token must treat that exactly like a
# recycled pid: withhold the signal rather than guess.
printf '0' > "$TMP/counter-argv-unreadable"
cat > "$TMP/fake-ps-argv-unreadable" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/counter-argv-unreadable"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
if [ "\$n" -le 1 ]; then
  echo "  820 /opt/claude --agent-id au@session-abc12345 --agent-name au"
else
  echo "  820 (claude)"
fi
EOF
chmod +x "$TMP/fake-ps-argv-unreadable"
SIGLOG_AU="$TMP/siglog-argv-unreadable"; : > "$SIGLOG_AU"
cat > "$TMP/sig-logger-au" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$SIGLOG_AU"
exit 0
EOF
chmod +x "$TMP/sig-logger-au"
out=$(REAP_PS="$TMP/fake-ps-argv-unreadable" REAP_SIGNAL="$TMP/sig-logger-au" REAP_SIGNAL_TREE="$TMP/sig-logger-au" REAP_ALIVE=true REAP_GRACE=0 \
      "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 (unreadable argv is not a failure)" "$rc" "0"
check "outcome recycled"    "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "recycled"
check "never signalled"     "$([ -s "$SIGLOG_AU" ] && echo signalled || echo clean)" "clean"

# ============================================================================
# Pane cleanup (Bug 1, 2026-09-21): cleanup_panes(), wired into the --yes
# path after every process outcome is final. A dedicated fake tmux for this
# whole block -- list-panes prints a fixture table, kill-pane logs what it
# was asked to kill instead of touching anything real. Every test above this
# point already defaults REAP_TMUX to a no-op "no server" stub, so none of
# them exercise this code at all; these are the only tests that do.
# ============================================================================

echo "T-pane: a dead pane belonging to a pid this run reaped is removed, logged before the kill"
TMUX_KILLED="$TMP/tmux-killed.log"; : > "$TMUX_KILLED"
TEARDOWN_LOG="$TMP/teardown-pane1.log"
cat > "$TMP/fake-ps-pane1" <<'PS'
#!/usr/bin/env bash
echo "  9101 /opt/claude --agent-id pc1@session-abc12345 --agent-name pc1"
PS
chmod +x "$TMP/fake-ps-pane1"
cat > "$TMP/fake-tmux-pane1" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    printf '%s\n' '%501|9101|1|"cd /work && env CLAUDECODE=1 /opt/claude --agent-id pc1@session-abc12345 --agent-name pc1"'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane1"
out=$(REAP_PS="$TMP/fake-ps-pane1" REAP_ALIVE=false REAP_TMUX="$TMP/fake-tmux-pane1" \
      TEAM_TEARDOWN_LOG="$TEARDOWN_LOG" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                   "$rc" "0"
check "outcome already-gone"     "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "already-gone"
check "pane %501 killed"         "$(grep -q '^%501$' "$TMUX_KILLED" && echo yes || echo no)" "yes"
check "teardown log records pane before kill" \
  "$(grep -q 'pane cleanup: removing %501 (pid 9101)' "$TEARDOWN_LOG" && echo yes || echo no)" "yes"
check "teardown log records start_command" \
  "$(grep -q -- '--agent-id pc1@session-abc12345' "$TEARDOWN_LOG" && echo yes || echo no)" "yes"

echo "T-pane: a pane is spared when its pane_pid is still alive at cleanup time (defensive re-probe), even though the teammate it belonged to was confirmed gone"
TMUX_KILLED2="$TMP/tmux-killed2.log"; : > "$TMUX_KILLED2"
printf '0' > "$TMP/alive-toggle-counter"
cat > "$TMP/fake-alive-toggle" <<EOF
#!/usr/bin/env bash
n=\$(cat "$TMP/alive-toggle-counter")
n=\$((n + 1))
printf '%s' "\$n" > "$TMP/alive-toggle-counter"
# First two probes are inside reap_batch establishing "already-gone" for the
# teammate itself; the third is cleanup_panes' own defensive re-probe of the
# SAME pid, simulating the OS having recycled it to a new live process in
# the narrow window between the reap completing and pane cleanup running.
if [ "\$n" -le 2 ]; then exit 1; else exit 0; fi
EOF
chmod +x "$TMP/fake-alive-toggle"
cat > "$TMP/fake-ps-pane2" <<'PS'
#!/usr/bin/env bash
echo "  9102 /opt/claude --agent-id pc2@session-abc12345 --agent-name pc2"
PS
chmod +x "$TMP/fake-ps-pane2"
cat > "$TMP/fake-tmux-pane2" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    printf '%s\n' '%502|9102|1|"... --agent-id pc2@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED2"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane2"
out=$(REAP_PS="$TMP/fake-ps-pane2" REAP_ALIVE="$TMP/fake-alive-toggle" REAP_TMUX="$TMP/fake-tmux-pane2" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane2.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                    "$rc" "0"
check "outcome already-gone"      "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "already-gone"
check "pane %502 spared (pid alive at cleanup time)" "$(grep -q '^%502$' "$TMUX_KILLED2" && echo yes || echo no)" "no"

echo "T-pane: the caller's own pane (\$TMUX_PANE) is never killed, even when its pid matches a reaped pid"
TMUX_KILLED3="$TMP/tmux-killed3.log"; : > "$TMUX_KILLED3"
cat > "$TMP/fake-ps-pane3" <<'PS'
#!/usr/bin/env bash
echo "  9103 /opt/claude --agent-id pc3@session-abc12345 --agent-name pc3"
PS
chmod +x "$TMP/fake-ps-pane3"
cat > "$TMP/fake-tmux-pane3" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    printf '%s\n' '%999|9103|1|"... --agent-id pc3@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED3"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane3"
out=$(REAP_PS="$TMP/fake-ps-pane3" REAP_ALIVE=false REAP_TMUX="$TMP/fake-tmux-pane3" TMUX_PANE="%999" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane3.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                       "$rc" "0"
check "outcome already-gone"         "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "already-gone"
check "own pane %999 never killed"   "$(grep -q '^%999$' "$TMUX_KILLED3" && echo yes || echo no)" "no"

echo "T-pane: a dead pane belonging to a pid this run did NOT reap is left alone (no arbitrary dead-pane sweep)"
TMUX_KILLED4="$TMP/tmux-killed4.log"; : > "$TMUX_KILLED4"
cat > "$TMP/fake-ps-pane4" <<'PS'
#!/usr/bin/env bash
echo "  9104 /opt/claude --agent-id pc4@session-abc12345 --agent-name pc4"
PS
chmod +x "$TMP/fake-ps-pane4"
cat > "$TMP/fake-tmux-pane4" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    # %601 is dead but its pid (55555) was never a candidate this run --
    # some other, unrelated dead pane the user may be deliberately reading.
    printf '%s\n' '%601|55555|1|"some unrelated dead pane"'
    printf '%s\n' '%502|9104|1|"... --agent-id pc4@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED4"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane4"
out=$(REAP_PS="$TMP/fake-ps-pane4" REAP_ALIVE=false REAP_TMUX="$TMP/fake-tmux-pane4" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane4.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                              "$rc" "0"
check "reaped pid's pane killed"            "$(grep -q '^%502$' "$TMUX_KILLED4" && echo yes || echo no)" "yes"
check "unrelated dead pane left alone"      "$(grep -q '^%601$' "$TMUX_KILLED4" && echo yes || echo no)" "no"

echo "T-pane: a missing REAP_TMUX binary degrades to a silent non-event, never a failure"
cat > "$TMP/fake-ps-pane5" <<'PS'
#!/usr/bin/env bash
echo "  9105 /opt/claude --agent-id pc5@session-abc12345 --agent-name pc5"
PS
chmod +x "$TMP/fake-ps-pane5"
out=$(REAP_PS="$TMP/fake-ps-pane5" REAP_ALIVE=false REAP_TMUX="$TMP/does-not-exist-tmux-binary" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane5.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 (missing tmux binary is a non-event)" "$rc" "0"
check "reap still completes normally"               "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "already-gone"

# ============================================================================
# Review fix round (2026-09-21): I1, I2 (roster-side, see test-roster.sh),
# M3, M1. See the build log for the review that found these.
# ============================================================================

echo "T-pane (I1): an empty pane_pid is never matched against the pid list, however the case-glob padding lines up"
TMUX_KILLED_EMPTY="$TMP/tmux-killed-empty.log"; : > "$TMUX_KILLED_EMPTY"
cat > "$TMP/fake-ps-pane-empty" <<'PS'
#!/usr/bin/env bash
echo "  9106 /opt/claude --agent-id pc6@session-abc12345 --agent-name pc6"
PS
chmod +x "$TMP/fake-ps-pane-empty"
cat > "$TMP/fake-tmux-pane-empty" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    # %801 has an EMPTY pane_pid -- before the I1 fix, " \$pids " padding
    # made "  " (an empty pane_pid's contribution to the glob) match ANY
    # non-empty pids list, killing a pane that was never a candidate.
    printf '%s\n' '%801||1|"unrelated pane with no pane_pid"'
    printf '%s\n' '%506|9106|1|"... --agent-id pc6@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED_EMPTY"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane-empty"
out=$(REAP_PS="$TMP/fake-ps-pane-empty" REAP_ALIVE=false REAP_TMUX="$TMP/fake-tmux-pane-empty" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane-empty.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                          "$rc" "0"
check "reaped pid's pane killed"        "$(grep -q '^%506$' "$TMUX_KILLED_EMPTY" && echo yes || echo no)" "yes"
check "empty-pane_pid pane %801 spared" "$(grep -q '^%801$' "$TMUX_KILLED_EMPTY" && echo yes || echo no)" "no"

echo "T-pane (M3, corrected review round 3): a 'recycled' pid whose pane_pid is ALIVE at cleanup time is spared by the case exclusion alone -- dead_pids stays empty, cleanup_panes returns at its own empty-list guard, and NEITHER tmux nor proc_alive is ever called (verified: zero tmux invocations). If the case were widened to include 'recycled', the proc_alive re-probe would spare this same pane too (its pid really is alive) -- so this fixture cannot discriminate between the two guards, which is the honest, worth-keeping content here: it pins that SOMETHING spares the pane, not which guard does"
TMUX_KILLED_RECYCLED="$TMP/tmux-killed-recycled.log"; : > "$TMUX_KILLED_RECYCLED"
TMUX_CALLS_RECYCLED="$TMP/tmux-calls-recycled.log"; : > "$TMUX_CALLS_RECYCLED"
printf '0' > "$TMP/counter-pane-recycle"
cat > "$TMP/fake-ps-pane-recycle" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/counter-pane-recycle"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
if [ "\$n" -le 1 ]; then
  echo "  9201 /opt/claude --agent-id pcr@session-abc12345 --agent-name pcr"
else
  echo "  9201 /usr/bin/some-other-process --unrelated-flag"
fi
EOF
chmod +x "$TMP/fake-ps-pane-recycle"
cat > "$TMP/fake-tmux-pane-recycle" <<EOF
#!/usr/bin/env bash
# Logs EVERY invocation, not just kill-pane, so "cleanup_panes never even
# calls tmux for this fixture" is an assertion this test makes, not just
# claims in prose (review round 3: a prior version of this test's rationale
# asserted the inverse -- that proc_alive spared the pane -- and was wrong;
# instrumenting the stub is how that was caught, so keep instrumenting it).
echo "CALLED: \$@" >> "$TMUX_CALLS_RECYCLED"
case "\$1" in
  list-panes)
    printf '%s\n' '%503|9201|1|"... --agent-id pcr@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED_RECYCLED"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane-recycle"
out=$(REAP_PS="$TMP/fake-ps-pane-recycle" REAP_ALIVE=true REAP_GRACE=0 REAP_TMUX="$TMP/fake-tmux-pane-recycle" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane-recycle.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                              "$rc" "0"
check "outcome recycled"                     "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "recycled"
check "pane %503 spared (case exclusion alone)" \
  "$(grep -q '^%503$' "$TMUX_KILLED_RECYCLED" && echo yes || echo no)" "no"
check "zero tmux invocations (cleanup_panes returns at its empty-dead_pids guard, never queries tmux)" \
  "$(wc -l < "$TMUX_CALLS_RECYCLED" | tr -d ' ')" "0"

echo "T-pane (M3): the outcome case exclusion -- keeping this pid out of dead_pids at all -- is what spares a 'recycled' pid whose pid HAS since died, and is the only fixture where the case exclusion is the discriminating variable (unlike the two fixtures above, which never reach cleanup_panes' loop for a different reason -- outcome mismatch alone -- and so cannot tell the two guards apart either). Mutation-tested against a scratch copy with the case widened to include 'recycled' -- this fixture then gets its pane killed; the unwidened script correctly spares it"
TMUX_KILLED_RECYCLED_DEAD="$TMP/tmux-killed-recycled-dead.log"; : > "$TMUX_KILLED_RECYCLED_DEAD"
TMUX_CALLS_RECYCLED_DEAD="$TMP/tmux-calls-recycled-dead.log"; : > "$TMUX_CALLS_RECYCLED_DEAD"
printf '0' > "$TMP/counter-pane-recycle-dead-ps"
cat > "$TMP/fake-ps-pane-recycle-dead" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/counter-pane-recycle-dead-ps"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
if [ "\$n" -le 1 ]; then
  echo "  9901 /opt/claude --agent-id pcrd@session-abc12345 --agent-name pcrd"
else
  echo "  9901 /usr/bin/some-other-process --unrelated-flag"
fi
EOF
chmod +x "$TMP/fake-ps-pane-recycle-dead"
printf '0' > "$TMP/counter-pane-recycle-dead-alive"
cat > "$TMP/fake-alive-recycle-dead" <<EOF
#!/usr/bin/env bash
COUNT_FILE="$TMP/counter-pane-recycle-dead-alive"
n=\$(cat "\$COUNT_FILE")
n=\$((n + 1))
printf '%s' "\$n" > "\$COUNT_FILE"
# Calls 1-2 are reap_batch's own two proc_alive probes on the way to
# classifying this pid "recycled" (the first, short-circuited-AND probe;
# the elif's re-probe once pid_has_token already failed against a
# mismatched snapshot). There is NO call 3 in the PASSING run against the
# real, unwidened script (verified by instrumenting this stub, review
# round 3): "recycled" never enters dead_pids regardless of proc_alive, so
# cleanup_panes is invoked with an empty list and returns at its own
# empty-list guard without calling tmux OR proc_alive again at all. Call 3
# only happens in the MUTATION arm (case widened to include "recycled"),
# where this pid DOES reach cleanup_panes' loop and its defensive re-probe
# is what call 3 answers -- returning dead there means that re-probe does
# NOT spare the pane either, so the mutant kills it. The passing run pins
# "this pid never entered dead_pids"; the mutation run (verified separately,
# not part of this suite) supplies the other half of the claim.
if [ "\$n" -le 2 ]; then exit 0; else exit 1; fi
EOF
chmod +x "$TMP/fake-alive-recycle-dead"
cat > "$TMP/fake-tmux-pane-recycle-dead" <<EOF
#!/usr/bin/env bash
echo "CALLED: \$@" >> "$TMUX_CALLS_RECYCLED_DEAD"
case "\$1" in
  list-panes)
    printf '%s\n' '%508|9901|1|"... --agent-id pcrd@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED_RECYCLED_DEAD"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane-recycle-dead"
out=$(REAP_PS="$TMP/fake-ps-pane-recycle-dead" REAP_ALIVE="$TMP/fake-alive-recycle-dead" REAP_GRACE=0 \
      REAP_TMUX="$TMP/fake-tmux-pane-recycle-dead" TEAM_TEARDOWN_LOG="$TMP/teardown-pane-recycle-dead.log" \
      "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"            "$rc" "0"
check "outcome recycled"  "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "recycled"
check "zero tmux invocations in the passing run (cleanup_panes never even runs its loop for this pid)" \
  "$(wc -l < "$TMUX_CALLS_RECYCLED_DEAD" | tr -d ' ')" "0"
check "pane %508 spared (case exclusion keeps it out of dead_pids entirely)" \
  "$(grep -q '^%508$' "$TMUX_KILLED_RECYCLED_DEAD" && echo yes || echo no)" "no"

echo "T-pane (M3, corrected review round 3): a 'failed' pid's pane is spared by the case exclusion alone -- dead_pids stays empty, cleanup_panes returns at its own empty-list guard, and NEITHER tmux nor proc_alive is ever called (verified: zero tmux invocations). If the case were widened to include 'failed', the KILL-vs-SPARE outcome would not change (the proc_alive re-probe would independently spare this same genuinely-alive pid), but the zero-tmux-invocations assertion below WOULD flip -- cleanup_panes would run its loop once instead of returning early (mutation-tested). So this fixture still can't tell which guard would protect the pane if the case were widened, but it does detect the widening itself, via mechanism rather than outcome. Excluding 'failed' from the case is consistency with the already-reported exit-70 verdict, not orphan prevention -- a failed-then-dead-at-cleanup pid (not constructed here) would admit harmlessly (kill-wise) if the case included it, but would still flip this test's mechanism assertion"
TMUX_KILLED_FAILED="$TMP/tmux-killed-failed.log"; : > "$TMUX_KILLED_FAILED"
TMUX_CALLS_FAILED="$TMP/tmux-calls-failed.log"; : > "$TMUX_CALLS_FAILED"
cat > "$TMP/fake-ps-pane-failed" <<'PS'
#!/usr/bin/env bash
echo "  9202 /opt/claude --agent-id pcf@session-abc12345 --agent-name pcf"
PS
chmod +x "$TMP/fake-ps-pane-failed"
cat > "$TMP/fake-tmux-pane-failed" <<EOF
#!/usr/bin/env bash
# Logs EVERY invocation, not just kill-pane -- see the recycled-alive test
# above for why (review round 3: an earlier version of this test's own
# rationale asserted the inverse of what executes here).
echo "CALLED: \$@" >> "$TMUX_CALLS_FAILED"
case "\$1" in
  list-panes)
    printf '%s\n' '%504|9202|1|"... --agent-id pcf@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED_FAILED"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane-failed"
out=$(REAP_PS="$TMP/fake-ps-pane-failed" REAP_SIGNAL=true REAP_SIGNAL_TREE=true REAP_ALIVE=true REAP_GRACE=0 \
      REAP_TMUX="$TMP/fake-tmux-pane-failed" TEAM_TEARDOWN_LOG="$TMP/teardown-pane-failed.log" \
      "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 70"        "$rc" "70"
check "outcome failed"  "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "failed"
check "pane %504 spared (case exclusion alone)" \
  "$(grep -q '^%504$' "$TMUX_KILLED_FAILED" && echo yes || echo no)" "no"
check "zero tmux invocations (cleanup_panes returns at its empty-dead_pids guard, never queries tmux)" \
  "$(wc -l < "$TMUX_CALLS_FAILED" | tr -d ' ')" "0"

echo "T-pane: a pane whose pane_dead is 0 is never touched even when its pane_pid matches a reaped pid (only genuinely dead panes are candidates)"
TMUX_KILLED_LIVEPANE="$TMP/tmux-killed-livepane.log"; : > "$TMUX_KILLED_LIVEPANE"
cat > "$TMP/fake-ps-pane-livepane" <<'PS'
#!/usr/bin/env bash
echo "  9203 /opt/claude --agent-id pcl@session-abc12345 --agent-name pcl"
PS
chmod +x "$TMP/fake-ps-pane-livepane"
cat > "$TMP/fake-tmux-pane-livepane" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    printf '%s\n' '%505|9203|0|"... --agent-id pcl@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED_LIVEPANE"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane-livepane"
out=$(REAP_PS="$TMP/fake-ps-pane-livepane" REAP_ALIVE=false REAP_TMUX="$TMP/fake-tmux-pane-livepane" \
      TEAM_TEARDOWN_LOG="$TMP/teardown-pane-livepane.log" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0"                                     "$rc" "0"
check "outcome already-gone"                       "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "already-gone"
check "live pane (pane_dead=0) never killed"       "$(grep -q '^%505$' "$TMUX_KILLED_LIVEPANE" && echo yes || echo no)" "no"

echo "T-pane (M1): a failed teardown-log write skips the kill -- the pane, not the log, becomes the record"
BLOCKER="$TMP/blocker-file"; : > "$BLOCKER"
UNWRITABLE_LOG="$BLOCKER/sub/teardown.log"   # mkdir -p fails: blocker-file is a regular file, not a directory
TMUX_KILLED_UNWRITABLE="$TMP/tmux-killed-unwritable.log"; : > "$TMUX_KILLED_UNWRITABLE"
cat > "$TMP/fake-ps-pane-unwritable" <<'PS'
#!/usr/bin/env bash
echo "  9107 /opt/claude --agent-id pc7@session-abc12345 --agent-name pc7"
PS
chmod +x "$TMP/fake-ps-pane-unwritable"
cat > "$TMP/fake-tmux-pane-unwritable" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list-panes)
    printf '%s\n' '%507|9107|1|"... --agent-id pc7@session-abc12345 ..."'
    ;;
  kill-pane)
    echo "\$3" >> "$TMUX_KILLED_UNWRITABLE"
    ;;
esac
EOF
chmod +x "$TMP/fake-tmux-pane-unwritable"
out=$(REAP_PS="$TMP/fake-ps-pane-unwritable" REAP_ALIVE=false REAP_TMUX="$TMP/fake-tmux-pane-unwritable" \
      TEAM_TEARDOWN_LOG="$UNWRITABLE_LOG" "$REAP" --session abc12345 --yes --json 2>/dev/null); rc=$?
check "exit 0 (log failure is not a script failure)"       "$rc" "0"
check "outcome already-gone"                                "$(printf '%s' "$out" | jq -r '.candidates[0].outcome')" "already-gone"
check "pane %507 spared (log write failed, kill skipped)"  "$(grep -q '^%507$' "$TMUX_KILLED_UNWRITABLE" && echo yes || echo no)" "no"

echo "T-idle: selects only idle (isActive false + alive), honours --keep, writes marker"
IDLE_TMP="$TMP/idle"; mkdir -p "$IDLE_TMP/teams/session-cccc3333" "$IDLE_TMP/marks"
cat > "$IDLE_TMP/ps" <<'PS'
#!/bin/bash
cat <<'ROWS'
  201 /opt/claude --agent-id busy@session-cccc3333 --agent-name busy --parent-session-id cccc3333-0000-0000-0000-00000000000a
  202 /opt/claude --agent-id lazy@session-cccc3333 --agent-name lazy --parent-session-id cccc3333-0000-0000-0000-00000000000a
  203 /opt/claude --agent-id keepme@session-cccc3333 --agent-name keepme --parent-session-id cccc3333-0000-0000-0000-00000000000a
ROWS
PS
chmod +x "$IDLE_TMP/ps"
cat > "$IDLE_TMP/teams/session-cccc3333/config.json" <<'CFG'
{"members":[
 {"name":"busy","agentId":"busy@session-cccc3333","agentType":"general-purpose","cwd":"/r","isActive":true},
 {"name":"lazy","agentId":"lazy@session-cccc3333","agentType":"Explore","cwd":"/r","isActive":false},
 {"name":"keepme","agentId":"keepme@session-cccc3333","agentType":"general-purpose","cwd":"/r","isActive":false}]}
CFG
IDLE_ENV="REAP_PS=$IDLE_TMP/ps TEAM_STATE_TEAMS_DIR=$IDLE_TMP/teams TEAM_RECONCILE_DIR=$IDLE_TMP/marks CLAUDE_CODE_SESSION_ID=cccc3333-0000-0000-0000-00000000000a REAP_TMUX=/nonexistent REAP_SIGNAL=true REAP_SIGNAL_TREE=true REAP_ALIVE=false REAP_GRACE=0 TEAM_TEARDOWN_LOG=$IDLE_TMP/t.log"

out=$(env $IDLE_ENV "$REAP" --idle --json 2>/dev/null)
check "T-idle dry: selects lazy+keepme, not busy" "$(printf '%s' "$out" | jq -c '[.candidates[].name]|sort')" '["keepme","lazy"]'
check "T-idle dry: no marker on a dry run" "$(ls "$IDLE_TMP/marks" | wc -l | tr -d ' ')" "0"

txt=$(env $IDLE_ENV "$REAP" --idle 2>/dev/null)
check "T-idle menu lists type+cwd" "$(printf '%s\n' "$txt" | grep -c 'IDLE lazy type=Explore cwd=/r')" "1"

out=$(env $IDLE_ENV "$REAP" --idle --keep keepme --yes --json 2>/dev/null)
check "T-idle --keep excludes keepme" "$(printf '%s' "$out" | jq -c '[.candidates[].name]')" '["lazy"]'
check "T-idle --yes writes marker" "$(ls "$IDLE_TMP/marks")" "cccc3333-0000-0000-0000-00000000000a"

echo "T-idle-empty: --yes writes the marker even when nothing is idle"
rm -f "$IDLE_TMP/marks/"*
out=$(env $IDLE_ENV "$REAP" --idle --keep lazy,keepme --yes --json 2>/dev/null); rc=$?
check "T-idle-empty exit 0" "$rc" "0"
check "T-idle-empty marker written" "$(ls "$IDLE_TMP/marks" | wc -l | tr -d ' ')" "1"

echo "T-idle-prune: markers older than 24h are removed on write"
touch -t 2020010100"00" "$IDLE_TMP/marks/stale-session"
env $IDLE_ENV "$REAP" --idle --keep lazy,keepme --yes >/dev/null 2>&1
check "T-idle-prune stale gone" "$([ -e "$IDLE_TMP/marks/stale-session" ] && echo present || echo gone)" "gone"

echo "T-idle-no-session: no CLAUDE_CODE_SESSION_ID -> exit 69, nothing selected"
# env -u is mandatory: in a real Claude Code session CLAUDE_CODE_SESSION_ID is
# inherited from the parent, so merely omitting it from IDLE_ENV would not unset it
# and this test would exercise the wrong path.
out=$(env -u CLAUDE_CODE_SESSION_ID $(printf '%s\n' $IDLE_ENV | grep -v CLAUDE_CODE_SESSION_ID) "$REAP" --idle --yes 2>/dev/null); rc=$?
check "T-idle-no-session exit 69" "$rc" "69"

echo "T-idle-never-working: a working teammate is never reaped, even if named in --keep"
out=$(env $IDLE_ENV "$REAP" --idle --keep busy --json 2>/dev/null)
check "T-idle-never-working busy absent" "$(printf '%s' "$out" | jq '[.candidates[]|select(.name=="busy")]|length')" "0"

echo "T-idle-keep-unknown: an unknown --keep name is reported, not an error"
out=$(env $IDLE_ENV "$REAP" --idle --keep nosuchname 2>&1); rc=$?
check "T-idle-keep-unknown exit 0" "$rc" "0"
check "T-idle-keep-unknown reported" "$(printf '%s\n' "$out" | grep -c 'nosuchname')" "1"

echo "T-idle-exclusive: --idle with any other mode -> exit 64"
for other in "--session cccc3333" "--dead-leads-only" "--from-hook"; do
  env $IDLE_ENV "$REAP" --idle $other </dev/null >/dev/null 2>&1; rc=$?
  check "T-idle-exclusive $other" "$rc" "64"
done

echo "T-idle-keep-swallows-flag: --keep followed by another flag -> exit 64, no marker"
# Regression: "--idle --keep --yes" used to take "--yes" as the name list,
# run dry, write no marker, and leave the spawn gate refusing again.
rm -f "$IDLE_TMP/marks/"*
env $IDLE_ENV "$REAP" --idle --keep --yes </dev/null >/dev/null 2>&1; rc=$?
check "T-idle-keep-swallows-flag exit 64" "$rc" "64"
check "T-idle-keep-swallows-flag no marker" "$(ls "$IDLE_TMP/marks" | wc -l | tr -d ' ')" "0"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
