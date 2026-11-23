#!/usr/bin/env bash
# Tests for tq. Uses throwaway config, state and git repos under a temp dir; never touches the real
# queues, config or repos.
set -u
TQ="$(cd "$(dirname "$0")/.." && pwd)/scripts/tq"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export TQ_CONFIG_DIR="$T/conf" TQ_PERSONAL_DIR="$T/personal" TQ_STATE_DIR="$T/state" TQ_POLL=0.2 TQ_REPORT_EVERY=1 TQ_WHO=tester
mkdir -p "$TQ_CONFIG_DIR" "$TQ_PERSONAL_DIR" "$T/bin"
PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
nt() { ls "$TQ_STATE_DIR/repo-tests" 2>/dev/null | grep -c 'json$'; }
waitfor() { local i; for i in $(seq 100); do eval "$1" && return 0; sleep 0.1; done; return 1; }

# repos: main repo with a linked worktree, and an unrelated repo
git init -q "$T/repo" && git -C "$T/repo" commit -q --allow-empty -m init
git -C "$T/repo" worktree add -q "$T/wt" -b wt 2>/dev/null
git init -q "$T/other"
mkdir -p "$T/repo/apps/svc"
cat > "$TQ_CONFIG_DIR/queue-test.json" <<EOF
{"queues": {"repo-tests": {"description": "test queue", "slots": 1, "repos": ["$T/repo"], "kinds": ["test", "typecheck", "git-push", "git-commit"]}}}
EOF

hook() { # hook CWD COMMAND -> prints deny|allow
  local out
  out=$(jq -nc --arg c "$2" --arg d "$1" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' | "$TQ" hook)
  if printf '%s' "$out" | grep -q '"deny"'; then echo deny; else echo allow; fi
}
expect() { # expect WANT CWD COMMAND
  local got; got=$(hook "$2" "$3")
  if [ "$got" = "$1" ]; then ok; else bad "hook($2): want $1 got $got: $3"; fi
}

R=$T/repo W=$T/wt O=$T/other
# --- hook: denied
expect deny "$R" "bun run test"
expect deny "$R/apps/svc" "bun test"
expect deny "$W" "bunx vitest run src/foo.test.ts"
expect deny "$O" "cd $R && bun run test:coverage"
expect deny "$O" "cd $W/apps/svc && timeout 3000 bunx vitest run"
expect deny "$R" "TURBO_CONCURRENCY=1 bun run typecheck"
expect deny "$R" "npx turbo run test:coverage --filter=svc"
expect deny "$R" "turbo typecheck"
expect deny "$R" "bunx tsc --noEmit -p apps/svc"
expect deny "$R" "git push origin feat/x"
expect deny "$O" "git -C $W push"
expect deny "$O" "sh -c 'cd $R && bun test'"
expect deny "$R" "bun install && bun run test 2>&1 | tail -20"
expect deny "$R" "echo start; bun run test"
expect deny "$R" "out=\$(bun run typecheck)"
expect deny "$R" "bun --cwd apps/svc test"
expect deny "$O" "bun --cwd $R/apps/svc run test"
expect deny "$R" "npm test"
expect deny "$R" "pnpm run test:unit"
expect deny "$R" "env FOO=1 nohup bunx vitest &"
expect deny "$R" "ls
bun run test"
expect deny "$R" "git -C . push --force-with-lease"
expect deny "$R" "git add -A && git commit -q -m 'fix: x'"
expect deny "$O" "git -C $W commit --amend --no-edit"
# review fixes: shell keywords, quoted substitutions, wrapper options, executors, git -C
expect deny "$R" "if true; then bun run test; fi"
expect deny "$R" "for p in a b; do bun run test; done"
expect deny "$R" "while false; do bun test; done"
expect deny "$R" "! bun test"
expect deny "$R" 'res="$(bun run test 2>&1)"; echo "$res"'
expect deny "$R" 'echo "`bun run test`"'
expect deny "$R" "nice -n 10 bun run test"
expect deny "$R" "time -p bun run test"
expect deny "$R" "caffeinate -i bun run test"
expect deny "$R" "/usr/bin/time bun run test"
expect deny "$R" "env -u FOO bun run test"
expect deny "$R" "2>/dev/null bun run test"
expect deny "$R" "npx -p typescript tsc --noEmit"
expect deny "$O" "git -c x=y -C $R push"
expect allow "$R" "git -c x=y -C $O push"
expect allow "$R" "npx tsc --version"
expect allow "$R" "echo '\$(bun run test)'"
# --- hook: allowed
expect allow "$R" "git commit --no-verify -m wip"
expect allow "$R" "git log --grep commit"
expect allow "$O" "bun run test"
expect allow "$R" "tq run repo-tests -- bun run test"
expect allow "$R" "cd $R && ~/.claude/skills/test-queue/scripts/tq run repo-tests -- bash -c 'bun test'"
expect allow "$R" "grep -rn 'bun test' ."
expect allow "$R" "rg vitest package.json"
expect allow "$R" "cat vitest.config.ts"
expect allow "$R" "bun install"
expect allow "$R" "bun run dev"
expect allow "$R" "tsc --version"
expect allow "$R" "git push --no-verify origin x"
expect allow "$R" "git status && git log --oneline -3"
expect allow "$R" "TQ_BYPASS=1 bun run test"
expect allow "$R" "echo 'unbalanced"
expect allow "$R" "cat > notes.md <<'EOF'
bun run test
git push
EOF"
expect allow "$R" "# bun run test later
git status"
expect allow "$R" "gh pr view 12 --json statusCheckRollup"
expect allow "$R" "bun run lint"
expect allow "$R" "bun run build"
expect allow "$R" "cd $O && bun run test"

# deny message carries the wrapped command and status
msg=$(jq -nc --arg c "bun run test" --arg d "$R" '{tool_input:{command:$c},cwd:$d}' | "$TQ" hook | jq -r .hookSpecificOutput.permissionDecisionReason)
case $msg in *"tq run repo-tests -- $(basename ${SHELL:-bash}) -c 'bun run test'"*"repo-tests: free"*) ok;; *) bad "deny message: $msg";; esac

# bad config does not break the hook
echo '{not json' > "$TQ_PERSONAL_DIR/broken.json"
expect deny "$R" "bun run test"
rm "$TQ_PERSONAL_DIR/broken.json"
# no config: allow everything
mv "$TQ_CONFIG_DIR/queue-test.json" "$T/q.json"
expect allow "$R" "bun run test"
mv "$T/q.json" "$TQ_CONFIG_DIR/queue-test.json"

# --- classify
"$TQ" classify -C "$R" -- "bun run test" | grep -q '^repo-tests' && ok || bad "classify"
"$TQ" classify -C "$O" -- "bun run test" >/dev/null && bad "classify other repo" || ok

# --- run: exit codes
( cd "$R" && "$TQ" run repo-tests -- sh -c 'exit 3' ); [ $? = 3 ] && ok || bad "exit code"
( cd "$R" && "$TQ" run repo-tests -- true ) && ok || bad "true"
"$TQ" run nosuch -- true 2>/dev/null; [ $? = 2 ] && ok || bad "unknown queue"

# --- run: one at a time, FIFO
LOG=$T/log; : > "$LOG"
for i in 1 2 3; do
  ( cd "$R" && "$TQ" run repo-tests -- sh -c "echo start $i >> $LOG; sleep 0.6; echo end $i >> $LOG" 2>/dev/null ) &
  waitfor "[ \$(nt) -ge $i ] || grep -q 'end $i' $LOG"
done
wait
want=$'start 1\nend 1\nstart 2\nend 2\nstart 3\nend 3'
[ "$(cat "$LOG")" = "$want" ] && ok || bad "serialised FIFO: $(tr '\n' ' ' < "$LOG")"
[ -z "$(ls "$TQ_STATE_DIR/repo-tests" 2>/dev/null | grep json)" ] && ok || bad "tickets left behind"

# --- run: slots=2 lets two overlap
cat > "$TQ_PERSONAL_DIR/two.json" <<EOF
{"queues": {"two": {"slots": 2, "repos": ["$T/repo"], "kinds": ["build"]}}}
EOF
: > "$LOG"
for i in 1 2; do ( "$TQ" run two -- sh -c "echo start $i >> $LOG; sleep 3; echo end $i >> $LOG" ) & done; wait
[ "$(head -2 "$LOG" | cut -d' ' -f1 | tr '\n' ' ')" = "start start " ] && ok || bad "slots=2: $(tr '\n' ' ' < "$LOG")"
rm "$TQ_PERSONAL_DIR/two.json"

# --- stale ticket of a dead process is pruned
mkdir -p "$TQ_STATE_DIR/repo-tests"
echo '{"pid": 999999, "pstart": "Thu Jan  1 00:00:00 1970", "cmd": "ghost", "who": "ghost", "queued": 1}' > "$TQ_STATE_DIR/repo-tests/00000000000000000001-999999.json"
start=$(date +%s)
( cd "$R" && "$TQ" run repo-tests -- true ) && ok || bad "run after stale"
[ $(( $(date +%s) - start )) -lt 5 ] && ok || bad "stale ticket blocked the queue"
[ ! -e "$TQ_STATE_DIR/repo-tests/00000000000000000001-999999.json" ] && ok || bad "stale ticket not pruned"

# --- reused pid with a different start time counts as dead
echo "{\"v\": 2, \"pid\": $$, \"pstart_c\": \"not the real start\", \"cmd\": \"ghost\", \"who\": \"ghost\", \"queued\": 1}" > "$TQ_STATE_DIR/repo-tests/00000000000000000002-$$.json"
( cd "$R" && timeout 5 "$TQ" run repo-tests -- true ) && ok || bad "reused pid blocked the queue"

# --- a pre-v2 ticket (local-locale start time) of a live process is still honoured
sleep 2.2 & OLD=$!
echo "{\"pid\": $OLD, \"pstart\": \"Mon 23 Nov 21:34:55 2026\", \"cmd\": \"old\", \"who\": \"old\", \"queued\": 1}" > "$TQ_STATE_DIR/repo-tests/00000000000000000005-$OLD.json"
s0=$(date +%s); ( cd "$R" && timeout 15 "$TQ" run repo-tests -- true ); s1=$(date +%s)
[ $((s1 - s0)) -ge 1 ] && ok || bad "pre-v2 ticket of a live process ignored"
wait $OLD 2>/dev/null
# --- new tickets carry the old-format fields so pre-v2 waiters keep honouring them
( cd "$R" && "$TQ" run repo-tests -- sleep 1.5 ) & H=$!
waitfor 'cat "$TQ_STATE_DIR"/repo-tests/*.json 2>/dev/null | grep -q pgid'
jq -e '.pstart and .pstart_c and .child and .cstart and .v == 2' "$TQ_STATE_DIR"/repo-tests/*.json >/dev/null && ok || bad "v2 ticket fields: $(cat "$TQ_STATE_DIR"/repo-tests/*.json)"
wait $H

# --- nested run of the same queue does not deadlock
( cd "$R" && timeout 10 "$TQ" run repo-tests -- "$TQ" run repo-tests -- true ) && ok || bad "nested run deadlocked"

# --- queue guessed from the command when omitted
printf '#!/bin/sh\necho fake-bun "$@" >> %s\nsleep 2\n' "$LOG" > "$T/bin/bun"; chmod +x "$T/bin/bun"
: > "$LOG"
( cd "$R" && PATH="$T/bin:$PATH" "$TQ" run -- bun run test ) &
waitfor '"$TQ" status repo-tests | grep -q running' && ok || bad "status shows the guessed run: $("$TQ" status repo-tests)"
wait
grep -q 'fake-bun run test' "$LOG" && ok || bad "guessed run did not run"
( cd "$O" && PATH="$T/bin:$PATH" "$TQ" run -- bun run test ) && ok || bad "unqueued passthrough"

# --- a waiter killed while waiting leaves no ticket; the holder is undisturbed
( cd "$R" && "$TQ" run repo-tests -- sleep 4 ) & H=$!
waitfor '[ "$(nt)" = 1 ]'
( cd "$R" && exec "$TQ" run repo-tests -- true ) 2>/dev/null & Wt=$!
waitfor '[ "$(nt)" = 2 ]' && ok || bad "waiter ticket missing"
kill -TERM $Wt; wait $Wt 2>/dev/null
waitfor '[ "$(nt)" = 1 ]' && ok || bad "killed waiter left its ticket"
wait $H && ok || bad "holder disturbed"

# --- waiting run reports its position
( cd "$R" && "$TQ" run repo-tests -- sleep 1.5 ) & H=$!
waitfor '[ "$(nt)" = 1 ]'
out=$(cd "$R" && "$TQ" run repo-tests -- true 2>&1)
case $out in *"position 1"*"your turn"*) ok;; *) bad "position report: $out";; esac
wait $H

# --- M5: tq run naming a queue that doesn't cover the command is not a free pass
cat > "$TQ_PERSONAL_DIR/other.json" <<EOF
{"queues": {"other-q": {"slots": 1, "repos": ["$T/other"], "kinds": ["test"]}}}
EOF
expect deny "$R" "tq run other-q -- bun run test"
expect allow "$O" "tq run other-q -- bun run test"
expect deny "$T" "cd $R && bun test; cd $O && bun test"
msg=$(jq -nc --arg c "cd $R && bun test; cd $O && bun test" --arg d "$T" '{tool_input:{command:$c},cwd:$d}' | "$TQ" hook | jq -r .hookSpecificOutput.permissionDecisionReason)
case $msg in *"several queues"*) ok;; *) bad "multi-queue message: $msg";; esac
rm "$TQ_PERSONAL_DIR/other.json"

# --- M1: one bad queue is skipped, the others keep working
echo '{"queues": {"bad": {"match": ["("]}, "bad2": {"slots": "two"}}}' > "$TQ_PERSONAL_DIR/bad.json"
echo '[]' > "$TQ_PERSONAL_DIR/list.json"
expect deny "$R" "bun run test"
"$TQ" status >/dev/null 2>&1 && ok || bad "status with bad config"
rm "$TQ_PERSONAL_DIR/bad.json" "$TQ_PERSONAL_DIR/list.json"

# --- H3: tickets with missing fields are pruned, not live forever
echo '{}' > "$TQ_STATE_DIR/repo-tests/00000000000000000003-0.json"
echo '{"pid": 99990, "pstart": null, "queued": 1}' > "$TQ_STATE_DIR/repo-tests/00000000000000000004-99990.json"
( cd "$R" && timeout 10 "$TQ" run repo-tests -- true ) && ok || bad "null/empty tickets wedged the queue"
[ "$(nt)" = 0 ] && ok || bad "null/empty tickets not pruned"

# --- H1: a reader in another locale/timezone does not drop the holder's ticket
( cd "$R" && LANG=en_GB.UTF-8 LC_ALL=en_GB.UTF-8 TZ=America/New_York "$TQ" run repo-tests -- sleep 3 ) & H=$!
waitfor '[ "$(nt)" = 1 ]'
LC_ALL=C TZ=Asia/Tokyo "$TQ" status repo-tests | grep -q running && ok || bad "other-locale status dropped the holder"
[ "$(nt)" = 1 ] && ok || bad "holder ticket deleted by other-locale reader"
wait $H

# --- H2: SIGTERM to the wrapper stops the whole command tree before the ticket goes
: > "$LOG"
( cd "$R" && exec "$TQ" run repo-tests -- bash -c "cd . && sleep 31.7; echo survived >> $LOG" ) & H=$!
waitfor 'cat "$TQ_STATE_DIR"/repo-tests/*.json 2>/dev/null | grep -q pgid && pgrep -f "sleep 31.7" >/dev/null'
kill -TERM $H; wait $H 2>/dev/null
sleep 0.5
pgrep -f "sleep 31.7" >/dev/null && { bad "grandchild survived SIGTERM"; pkill -f "sleep 31.7"; } || ok
# a signal that lands while the child is being started still stops it
( cd "$R" && exec "$TQ" run repo-tests -- sleep 32.3 ) & H=$!
kill -TERM $H 2>/dev/null; sleep 0.05; kill -TERM $H 2>/dev/null; wait $H 2>/dev/null
sleep 1
pgrep -f "sleep 32.3" >/dev/null && { bad "child started during a signal survived"; pkill -f "sleep 32.3"; } || ok
[ "$(nt)" = 0 ] && ok || bad "ticket left after SIGTERM"

# --- H2: wrapper SIGKILLed while its command runs: the queue stays held until the command ends
( cd "$R" && exec "$TQ" run repo-tests -- bash -c "cd . && sleep 2.5" ) & H=$!
waitfor 'cat "$TQ_STATE_DIR"/repo-tests/*.json 2>/dev/null | grep -q pgid'
kill -KILL $H; wait $H 2>/dev/null
"$TQ" status repo-tests | grep -q running && ok || bad "orphaned command no longer holds the queue"
s0=$(date +%s); ( cd "$R" && timeout 15 "$TQ" run repo-tests -- true ); s1=$(date +%s)
[ $((s1 - s0)) -ge 1 ] && ok || bad "next run did not wait for the orphaned command"

# --- run without -- names the queue
( cd "$R" && "$TQ" run repo-tests sh -c 'exit 4' ); [ $? = 4 ] && ok || bad "run QUEUE CMD without --"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
