#!/usr/bin/env bash
# Tests for kbpool. Everything runs on temporary dirs: a fake session registry, a synthetic
# claude-mem database, fake transcripts and state. Never touches ~/.claude or ~/.claude-mem.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
KB="$HERE/../scripts/kbpool"
T=$(mktemp -d "${TMPDIR:-/tmp}/kbpool-test.XXXXXX")
PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; rm -rf "$T"; }
trap cleanup EXIT

export KBPOOL_REGISTRY="$T/sessions" KBPOOL_MEMDB="$T/mem.db" KBPOOL_PROJECTS="$T/projects" \
       KBPOOL_STATE="$T/state" KBPOOL_EXCLUDE_CWD="$T/observer" KBPOOL_COOLDOWN_MIN=0
unset KBPOOL_OFF KBPOOL_DEBUG; [ -n "${KBPOOL_TEST_DEBUG:-}" ] && export KBPOOL_DEBUG=1
export CLAUDE_CODE_SESSION_ID=self-0000
mkdir -p "$KBPOOL_REGISTRY" "$KBPOOL_PROJECTS/proj" "$KBPOOL_STATE" "$T/observer"

pass=0 fail=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "FAIL: $*"; }
has()  { case "$1" in *"$2"*) ok ;; *) bad "$3 (wanted '$2')"; printf '%s\n' "$1" | sed 's/^/    | /' | head -20 ;; esac; }
hasnt(){ case "$1" in *"$2"*) bad "$3 (did not want '$2')"; printf '%s\n' "$1" | sed 's/^/    | /' | head -20 ;; *) ok ;; esac; }
empty(){ [ -z "$1" ] && ok || { bad "$2 (wanted no output)"; printf '%s\n' "$1" | sed 's/^/    | /' | head -10; }; }

lstart() { LC_ALL=C ps -o lstart= -p "$1" | sed 's/  */ /g; s/^ //; s/ $//'; }
NOWMS=$(python3 -c 'import time; print(int(time.time()*1000))')

# fake live process: spawn VAR ARGV0 sets VAR to its pid (no $(...): the child would hold the pipe open)
spawn() {
  ( exec -a "$2" sleep 600 ) </dev/null >/dev/null 2>&1 &
  PIDS+=("$!"); printf -v "$1" '%s' "$!"; disown "$!" 2>/dev/null
}
# register NAME SID PID CWD STATUS [procStart override]
register() {
  local st=${6:-$(lstart "$3")}
  printf '{"pid":%s,"sessionId":"%s","cwd":"%s","name":"%s","status":"%s","startedAt":%s,"statusUpdatedAt":%s,"procStart":"%s","kind":"interactive","tmux":"t:@1.%%1"}\n' \
    "$3" "$2" "$4" "$1" "$5" $((NOWMS-7200000)) $((NOWMS-60000)) "$st" > "$KBPOOL_REGISTRY/$3.json"
}

# ---------------------------------------------------------------- fixture: database
python3 - "$KBPOOL_MEMDB" "$NOWMS" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1]); now = int(sys.argv[2])
db.executescript("""
create table sdk_sessions (id integer primary key, content_session_id text, memory_session_id text, project text);
create table observations (id integer primary key, memory_session_id text, project text, text text, type text,
  title text, subtitle text, facts text, narrative text, concepts text, files_read text, files_modified text,
  created_at_epoch integer);
create virtual table observations_fts using fts5(title, subtitle, narrative, text, facts, concepts,
  content='observations', content_rowid='id');
create table session_summaries (id integer primary key, memory_session_id text, request text, investigated text,
  learned text, completed text, next_steps text, created_at_epoch integer);
create table user_prompts (id integer primary key, content_session_id text, prompt_number integer,
  prompt_text text, created_at_epoch integer);
""")
def sess(cs, ms): db.execute("insert into sdk_sessions(content_session_id, memory_session_id, project) values (?,?,'p')", (cs, ms))
def obs(ms, title, sub="", ago_min=10, files="[]"):
    db.execute("insert into observations(memory_session_id, project, type, title, subtitle, narrative, facts, concepts,"
               " files_modified, created_at_epoch) values (?,?,?,?,?,?,?,?,?,?)",
               (ms, "p", "discovery", title, sub, "", "", "", files, now - ago_min * 60000))
def prompt(cs, text, ago_min=5):
    db.execute("insert into user_prompts(content_session_id, prompt_number, prompt_text, created_at_epoch) values (?,?,?,?)",
               (cs, 1, text, now - ago_min * 60000))
# 40 background sessions using only everyday words: these words must not count as a domain
for i in range(40):
    sess("bg-%02d" % i, "m-bg-%02d" % i)
    obs("m-bg-%02d" % i, "Merge approval today for deploy review", "quick check of the pipeline status today")
    prompt("bg-%02d" % i, "please check the merge approval today and deploy quick")
# peer A: partner credentials work
sess("sess-aaaa", "m-a")
obs("m-a", "Marisol sandbox partner credentials created in production", "sandbox account for marisol, file on desktop")
obs("m-a", "Zanzibar ledger reconciliation mismatch found", "ledger totals differ", ago_min=60 * 24 * 5)  # old
obs("m-a", "Merge approval today for deploy review", "")
db.execute("insert into session_summaries(memory_session_id, request, completed, next_steps, created_at_epoch) values"
           " ('m-a','Create sandbox credentials for Marisol','Created and wrote the file','none',?)", (now - 600000,))
prompt("sess-aaaa", "set up the prod sandbox credentials for marisol")
prompt("sess-aaaa", "<task-notification>noise</task-notification>", ago_min=1)
# peer B: keycloak logout work
sess("sess-bbbb", "m-b")
obs("m-b", "Keycloak logout redirect storm fixed by disabling revokeRefreshToken", "logout redirected to keycloak page")
prompt("sess-bbbb", "why are users redirected to the keycloak page on logout")
db.commit()
db.execute("insert into observations_fts(observations_fts) values ('rebuild')")
db.commit()
PY

# ---------------------------------------------------------------- fixture: sessions
spawn PA claude; spawn PB claude; spawn PC claude; spawn PSELF claude
spawn PTM "claude --agent-id helper@team"; spawn POBS claude; spawn PREUSE claude
sleep 0.3
register "partner-creds" sess-aaaa "$PA" "$T/repo" busy
register "keycloak-logout" sess-bbbb "$PB" "$T/repo" idle
register "transcript-only" sess-cccc "$PC" "$T/other" idle
register "me" self-0000 "$PSELF" "$T/repo" busy
register "a-teammate" sess-tttt "$PTM" "$T/repo" busy
register "observer" sess-oooo "$POBS" "$T/observer/x" idle
register "reused-pid" sess-rrrr "$PREUSE" "$T/repo" idle "Mon Jan 1 00:00:00 2001"
printf '{"pid":999999,"sessionId":"sess-dead","cwd":"/","name":"dead","status":"idle","procStart":"x"}\n' > "$KBPOOL_REGISTRY/999999.json"
echo 'not json' > "$KBPOOL_REGISTRY/garbage.json"
# transcript for the session claude-mem knows nothing about
cat > "$KBPOOL_PROJECTS/proj/sess-cccc.jsonl" <<'J'
{"type":"user","message":{"role":"user","content":"migrate the billing cron to buildkite"},"timestamp":"TS_3H_AGO"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"x"}]},"toolUseResult":{"x":1}}
{"type":"ai-title","aiTitle":"Billing cron migration"}
J
TS=$(python3 -c 'import time; print(time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time()-3*3600)))')
sed -i.bak "s/TS_3H_AGO/$TS/" "$KBPOOL_PROJECTS/proj/sess-cccc.jsonl" && rm -f "$KBPOOL_PROJECTS/proj/sess-cccc.jsonl.bak"

"$KB" index >/dev/null

# ---------------------------------------------------------------- peers
out=$("$KB" peers)
has   "$out" "3 live peer sessions" "peers: counts only live, non-self, non-teammate, non-observer sessions"
has   "$out" "partner-creds · busy" "peers: card header"
has   "$out" "keycloak-logout" "peers: second peer"
hasnt "$out" "· me" "peers: excludes own session"
hasnt "$out" "a-teammate" "peers: excludes teammates"
hasnt "$out" "observer" "peers: excludes observer sessions"
hasnt "$out" "reused-pid" "peers: pid reused (start time differs) is not live"
hasnt "$out" "dead" "peers: dead pid is not live"
has   "$out" "asked: set up the prod sandbox credentials for marisol" "peers: last real prompt"
hasnt "$out" "task-notification" "peers: injected prompts skipped"
has   "$out" "Marisol sandbox partner credentials" "peers: recent observation"
has   "$out" "done:  Created and wrote the file" "peers: latest summary"
has   "$out" "migrate the billing cron to buildkite (3h ago)" "peers: transcript fallback prompt, UTC timestamp"
has   "$out" "title: Billing cron migration" "peers: transcript fallback title"
json=$("$KB" peers --json)
has   "$json" '"name": "partner-creds"' "peers --json"

# ---------------------------------------------------------------- show
out=$("$KB" show partner)
has   "$out" "#" "show: lists observations with ids"
has   "$out" "session sess-aaaa" "show: prints session id"
out=$("$KB" show sess-bbbb)
has   "$out" "keycloak-logout" "show: by session id prefix"
out=$("$KB" show zzz 2>&1); has "$out" "no live session matches" "show: unknown name"
register "keycloak-two" sess-bbb2 "$PC" "$T/other" idle   # temporarily two keycloak-*; reuses PC's pid file
out=$("$KB" show keycloak 2>&1); has "$out" "ambiguous" "show: ambiguous prefix"
register "transcript-only" sess-cccc "$PC" "$T/other" idle

# ---------------------------------------------------------------- who
out=$("$KB" who marisol sandbox credentials)
has   "$out" "partner-creds" "who: finds the peer with matching work"
has   "$out" "Marisol sandbox partner credentials" "who: evidence line"
hasnt "$out" "keycloak-logout" "who: unrelated peer not listed"
out=$("$KB" who merge approval today deploy)
hasnt "$out" "partner-creds ·" "who: everyday words alone match nobody"
out=$("$KB" who zanzibar ledger reconciliation)
has   "$out" "No live peer has recent work" "who: old observations outside the window"
out=$("$KB" who --all zanzibar ledger reconciliation)
has   "$out" "partner-creds" "who --all: searches whole history"
out=$(CLAUDE_CODE_SESSION_ID=sess-aaaa "$KB" who marisol sandbox credentials)
hasnt "$out" "partner-creds ·" "who: never lists the asking session"

# ---------------------------------------------------------------- focus
out=$("$KB" focus "porting the billing cron"); has "$out" "focus set" "focus: set"
out=$(CLAUDE_CODE_SESSION_ID=sess-bbbb "$KB" focus "keycloak logout loop"); has "$out" "focus set" "focus: set for peer"
out=$("$KB" peers); has "$out" "focus: keycloak logout loop" "focus: shown on peer card"
out=$("$KB" focus); has "$out" "porting the billing cron" "focus: read back"
out=$("$KB" focus --clear); has "$out" "cleared" "focus: clear"
out=$("$KB" focus); has "$out" "no focus set" "focus: cleared"

# ---------------------------------------------------------------- hook: prompt
hp() { printf '{"session_id":"self-0000","cwd":"%s","prompt":%s}' "$T/repo" "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1")" | "$KB" hook prompt; }
out=$(hp "can you create sandbox credentials for marisol on the partner api today")
has   "$out" '"hookEventName": "UserPromptSubmit"' "hook prompt: emits hook JSON"
has   "$out" 'partner-creds' "hook prompt: names the peer"
has   "$out" 'SendMessage' "hook prompt: says how to ask"
python3 -c 'import json,sys; json.loads(sys.argv[1])' "$out" && ok || bad "hook prompt: output is valid JSON"
out=$(hp "can you create sandbox credentials for marisol on the partner api today")
empty "$out" "hook prompt: repeated prompt (loop tick) is skipped"
out=$(hp "marisol needs new sandbox credentials again please")
empty "$out" "hook prompt: same observation not pushed twice"
out=$(hp "please check the merge approval today and deploy quick now")
empty "$out" "hook prompt: everyday words do not nudge"
out=$(hp "logout keycloak")
empty "$out" "hook prompt: very short prompts skipped"
out=$(hp "users get redirected to a keycloak page after logout, what is going on")
has   "$out" 'keycloak-logout' "hook prompt: second topic, second peer"
out=$(printf '{"session_id":"self-0000","cwd":"%s","prompt":"why do users get redirected to keycloak after logout again"}' "$T/observer/x" | "$KB" hook prompt)
empty "$out" "hook prompt: silent inside observer sessions"
out=$(KBPOOL_OFF=1 hp "users redirected keycloak logout loop one more time today")
empty "$out" "hook prompt: KBPOOL_OFF"
# teammate: the hook's parent chain contains --agent-id
out=$(printf '{"session_id":"self-0000","cwd":"%s","prompt":"fresh: redirected to keycloak after logout, any ideas"}' "$T/repo" \
      | ( exec -a "claude --agent-id x@y" bash -c "\"$KB\" hook prompt; true" ))
empty "$out" "hook prompt: silent inside teammates"
# stale/missing index: no inline build, builds in the background
mv "$KBPOOL_STATE/spread.json" "$KBPOOL_STATE/spread.saved"
rm -f "$KBPOOL_STATE/seen/self-0000.json"
out=$(hp "sandbox credentials for marisol, brand new question")
empty "$out" "hook prompt: no index yet means no nudge (not a slow inline build)"
for i in $(seq 1 50); do [ -f "$KBPOOL_STATE/spread.json" ] && break; sleep 0.1; done
[ -f "$KBPOOL_STATE/spread.json" ] && ok || bad "hook prompt: index rebuilt in the background"
[ ! -f "$KBPOOL_STATE/spread.lock" ] && ok || { sleep 1; [ ! -f "$KBPOOL_STATE/spread.lock" ] && ok || bad "index lock released"; }

# ---------------------------------------------------------------- hook: edit
R1="$T/repo"; git init -q "$R1"; mkdir -p "$R1/svc/src"; echo x > "$R1/svc/src/a.ts"
git -C "$R1" -c user.email=t@t -c user.name=t add . >/dev/null; git -C "$R1" -c user.email=t@t -c user.name=t commit -qm i
git -C "$R1" worktree add -q "$T/wt2" -b wt2 2>/dev/null
R3="$T/otherrepo"; git init -q "$R3"; mkdir -p "$R3/svc/src"; echo y > "$R3/svc/src/a.ts"
he() { printf '{"session_id":"%s","cwd":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1" "$T" "$2" | "$KB" hook edit; }
out=$(he self-0000 "$R1/svc/src/a.ts")
empty "$out" "hook edit: first edit, nobody else on it"
[ -s "$KBPOOL_STATE/edits/self-0000.jsonl" ] && ok || bad "hook edit: records the edit"
out=$(he sess-aaaa "$T/wt2/svc/src/a.ts")
has   "$out" "svc/src/a.ts is also being changed" "hook edit: same file in another worktree"
has   "$out" '\"me\" (busy)' "hook edit: names the other session"
has   "$out" "another worktree" "hook edit: says it is another worktree"
out=$(he sess-bbbb "$R1/svc/src/a.ts")
has   "$out" "same working tree" "hook edit: same working tree"
out=$(he sess-bbbb "$R1/svc/src/a.ts")
empty "$out" "hook edit: not repeated for the same file and peer"
out=$(he sess-cccc "$R3/svc/src/a.ts")
empty "$out" "hook edit: same relative path in an unrelated repo is not an overlap"
echo '{}' > "$R1/bun.lock"; he self-0000 "$R1/bun.lock" >/dev/null
out=$(he sess-aaaa "$R1/bun.lock")
empty "$out" "hook edit: lockfiles ignored"
out=$(he self-0000 "$T/loose.txt"); out=$(he sess-cccc "$T/loose.txt")
has   "$out" "loose.txt" "hook edit: same absolute path outside a repo"
out=$("$KB" peers)
has   "$out" "edited: svc/src/a.ts" "peers: card lists edited files"

# ---------------------------------------------------------------- hook: start, fail-open
out=$(printf '{"session_id":"self-0000","cwd":"%s"}' "$T/repo" | "$KB" hook start)
has   "$out" "3 other Claude sessions are live" "hook start: peer count"
has   "$out" "partner-creds" "hook start: names"
out=$(echo 'garbage' | KBPOOL_MEMDB="$T/nope.db" "$KB" hook prompt; echo "rc=$?")
has   "$out" "rc=0" "hook: garbage input exits 0"
hasnt "$out" "Traceback" "hook: no traceback"
out=$(printf '{"session_id":"self-0000","prompt":"sandbox credentials for marisol, a new thing entirely"}' | KBPOOL_MEMDB="$T/nope.db" "$KB" hook prompt)
empty "$out" "hook prompt: no database, no output"
out=$(printf '{"session_id":"self-0000","cwd":"/","tool_input":{"file_path":"/dev/null/x"}}' | KBPOOL_STATE=/dev/null/s "$KB" hook edit; echo "rc=$?")
has   "$out" "rc=0" "hook edit: unwritable state exits 0"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
