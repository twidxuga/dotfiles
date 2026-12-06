#!/usr/bin/env bash
# Tests for kbpool. Everything runs on temporary dirs: a fake session registry, fake
# transcripts, a fake prompt history and temp state. Never touches ~/.claude.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
KB="$HERE/../scripts/kbpool"
T=$(mktemp -d "${TMPDIR:-/tmp}/kbpool-test.XXXXXX")
PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; rm -rf "$T"; }
trap cleanup EXIT

export KBPOOL_REGISTRY="$T/sessions" KBPOOL_PROJECTS="$T/projects" KBPOOL_HISTORY="$T/history.jsonl" \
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

# ---------------------------------------------------------------- fixture: history and transcripts
# transcript writer: lines of "kind|minutes ago|text" (kind u = prompt, a = reply, t = ai title,
# c = custom title, n = injected notification, m = teammate message, r = tool result)
python3 - "$T" "$NOWMS" <<'PY'
import json, sys, time
T, now = sys.argv[1], int(sys.argv[2])
def ts(ago_min): return time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime((now - ago_min * 60000) / 1000))
def line(kind, ago, text):
    if kind == "u": return {"type": "user", "message": {"role": "user", "content": text}, "timestamp": ts(ago)}
    if kind == "a": return {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}, "timestamp": ts(ago)}
    if kind == "t": return {"type": "ai-title", "aiTitle": text}
    if kind == "c": return {"type": "custom-title", "customTitle": text}
    if kind == "n": return {"type": "user", "message": {"role": "user", "content": "<task-notification>%s</task-notification>" % text}, "timestamp": ts(ago)}
    if kind == "m": return {"type": "user", "message": {"role": "user", "content": "Another Claude session sent a message: <teammate-message>%s</teammate-message>" % text}, "timestamp": ts(ago)}
    if kind == "r": return {"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "content": text}]}, "toolUseResult": {"x": 1}, "timestamp": ts(ago)}
def transcript(sid, rows):
    with open("%s/projects/proj/%s.jsonl" % (T, sid), "w") as f:
        for r in rows: f.write(json.dumps(line(*r)) + "\n")
# prompt history: 40 background sessions using only everyday words, plus the peers' own prompts
with open(T + "/history.jsonl", "w") as f:
    for i in range(40):
        f.write(json.dumps({"display": "please check the merge approval today and deploy quick pipeline status",
                            "sessionId": "bg-%02d" % i, "timestamp": now - 3600000}) + "\n")
    for sid, text in (("sess-aaaa", "set up the prod sandbox credentials for marisol"),
                      ("sess-bbbb", "why are users redirected to the keycloak page on logout"),
                      ("sess-cccc", "migrate the billing cron to buildkite")):
        f.write(json.dumps({"display": text, "sessionId": sid, "timestamp": now - 600000}) + "\n")
# peer A: partner credentials work; an old item outside the 48h window
transcript("sess-aaaa", [
    ("u", 60 * 24 * 5, "look into the zanzibar ledger reconciliation mismatch"),
    ("a", 60 * 24 * 5, "Zanzibar ledger reconciliation: the ledger totals differ by one refund."),
    ("u", 30, "set up the prod sandbox credentials for marisol"),
    ("r", 29, "tool output"),
    ("a", 20, "Created the Marisol sandbox partner credentials in production and wrote the file to the desktop."),
    ("n", 1, "noise"),
    ("m", 1, "hello from a teammate"),
])
# peer B: keycloak logout work, with a custom title
transcript("sess-bbbb", [
    ("u", 50, "why are users redirected to the keycloak page on logout"),
    ("a", 40, "Keycloak logout redirect storm: fixed by disabling revokeRefreshToken on the client."),
    ("c", 39, "Keycloak logout redirect"),
])
# peer C: owns billing by its role; recent work is unrelated
transcript("sess-cccc", [
    ("u", 180, "migrate the billing cron to buildkite"),
    ("t", 179, "Billing cron migration"),
    ("u", 10, "what is the status now"),
    ("a", 9, "Nothing new: both watches are quiet."),
])
PY

# ---------------------------------------------------------------- fixture: sessions
spawn PA claude; spawn PB claude; spawn PC claude; spawn PSELF claude
spawn PTM "claude --agent-id helper@team"; spawn POBS claude; spawn PREUSE claude
sleep 0.3
register "partner-creds" sess-aaaa "$PA" "$T/repo" busy
register "keycloak-logout" sess-bbbb "$PB" "$T/repo" idle
register "cron-owner" sess-cccc "$PC" "$T/other" idle
register "me" self-0000 "$PSELF" "$T/repo" busy
register "a-teammate" sess-tttt "$PTM" "$T/repo" busy
register "observer" sess-oooo "$POBS" "$T/observer/x" idle
register "reused-pid" sess-rrrr "$PREUSE" "$T/repo" idle "Mon Jan 1 00:00:00 2001"
printf '{"pid":999999,"sessionId":"sess-dead","cwd":"/","name":"dead","status":"idle","procStart":"x"}\n' > "$KBPOOL_REGISTRY/999999.json"
echo 'not json' > "$KBPOOL_REGISTRY/garbage.json"

out=$("$KB" index); has "$out" "from 43 sessions' prompts" "index: built from the prompt history"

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
has   "$out" "asked: set up the prod sandbox credentials for marisol (30m ago)" "peers: last real prompt, UTC timestamp"
has   "$out" "said:  Created the Marisol sandbox partner credentials" "peers: last reply"
hasnt "$out" "task-notification" "peers: injected notifications skipped"
hasnt "$out" "hello from a teammate" "peers: teammate messages are not prompts"
has   "$out" "role:  look into the zanzibar ledger" "peers: role is the first prompt"
has   "$out" "title: Keycloak logout redirect" "peers: custom title"
has   "$out" "title: Billing cron migration" "peers: ai title"
json=$("$KB" peers --json)
has   "$json" '"name": "partner-creds"' "peers --json"
has   "$json" '"role": "migrate the billing cron to buildkite"' "peers --json: role"

# ---------------------------------------------------------------- digest: incremental, reset on rewrite
printf '%s\n' '{"type":"user","message":{"role":"user","content":"rotate the marisol credentials again"},"timestamp":"'"$(python3 -c 'import time; print(time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()))')"'"}' \
  >> "$KBPOOL_PROJECTS/proj/sess-aaaa.jsonl"
out=$("$KB" show partner)
has   "$out" "asked: rotate the marisol credentials again" "digest: appended lines picked up"
has   "$out" "set up the prod sandbox credentials for marisol" "digest: earlier items kept"
has   "$out" "session sess-aaaa" "show: prints session id"
cp "$KBPOOL_PROJECTS/proj/sess-cccc.jsonl" "$T/c.bak"
printf '%s\n' '{"type":"user","message":{"role":"user","content":"brand new start"},"timestamp":"2026-01-01T00:00:00.000Z"}' > "$KBPOOL_PROJECTS/proj/sess-cccc.jsonl"
out=$("$KB" show cron-owner); has "$out" "brand new start" "digest: a rewritten (shorter) transcript is re-read"
cp "$T/c.bak" "$KBPOOL_PROJECTS/proj/sess-cccc.jsonl"
out=$("$KB" show sess-bbbb); has "$out" "keycloak-logout" "show: by session id prefix"
out=$("$KB" show zzz 2>&1); has "$out" "no live session matches" "show: unknown name"
hasnt "$out" "Not running" "show: unknown name has no ended session either"
# an ended session (transcript with a custom title, no live registry entry)
printf '%s\n' '{"type":"user","message":{"role":"user","content":"fix the switching bugs"},"cwd":"/work/apps","timestamp":"2026-12-01T10:00:00.000Z"}' \
  '{"type":"custom-title","customTitle":"old-owner"}' > "$KBPOOL_PROJECTS/proj/sess-ended.jsonl"
out=$("$KB" show old-owner 2>&1); rc=$?
has   "$out" "Not running: only live sessions can be asked" "show: ended session is reported as not running"
has   "$out" "session sess-ended" "show: ended session's id for resuming"
has   "$out" "/work/apps" "show: ended session's directory"
[ $rc = 1 ] && ok || bad "show: ended session exits 1"
out=$("$KB" show partner 2>&1); hasnt "$out" "Not running" "show: live session is not reported as ended"
register "keycloak-two" sess-bbb2 "$PC" "$T/other" idle   # temporarily two keycloak-*; reuses PC's pid file
out=$("$KB" show keycloak 2>&1); has "$out" "ambiguous" "show: ambiguous prefix"
register "cron-owner" sess-cccc "$PC" "$T/other" idle

# ---------------------------------------------------------------- who
out=$("$KB" who marisol sandbox credentials)
has   "$out" "partner-creds" "who: finds the peer with matching work"
has   "$out" "Marisol sandbox partner credentials" "who: evidence snippet"
hasnt "$out" "keycloak-logout ·" "who: unrelated peer not listed"
out=$("$KB" who merge approval today deploy pipeline)
hasnt "$out" "partner-creds ·" "who: everyday words alone match nobody"
out=$("$KB" who zanzibar ledger reconciliation)
hasnt "$out" 'said: "Zanzibar' "who: old items outside the window"
out=$("$KB" who --all zanzibar ledger reconciliation)
has   "$out" 'Zanzibar ledger reconciliation' "who --all: searches the whole digest"
out=$("$KB" who billing cron)
has   "$out" "cron-owner" "who: finds the owner by its role and title"
has   "$out" "owns: name/title/role mention" "who: says it matched the role"
out=$("$KB" who what is cron-owner doing on the move)
has   "$out" "your text names this session" "who: name mentioned"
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
out=$(KBPOOL_COOLDOWN_MIN=45 hp "marisol needs new sandbox credentials again please")
empty "$out" "hook prompt: the same peer is not pushed again within the cooldown"
out=$(hp "please check the merge approval today and deploy quick now")
empty "$out" "hook prompt: everyday words do not nudge"
out=$(hp "logout keycloak")
empty "$out" "hook prompt: very short prompts skipped"
out=$(hp "users get redirected to a keycloak page after logout, what is going on")
has   "$out" 'keycloak-logout' "hook prompt: second topic, second peer"
out=$(hp "the billing cron needs to move off the old runner, can you plan it")
has   "$out" 'cron-owner' "hook prompt: the session that owns it by role"
has   "$out" 'its name/role mention' "hook prompt: says why"
out=$(hp "please ask keycloak-logout what it found about the redirects")
has   "$out" 'your prompt names this session' "hook prompt: a session named in the prompt"
out=$(hp "<task-notification>keycloak logout redirect finished</task-notification> with more words")
empty "$out" "hook prompt: injected notifications are not prompts"
out=$(printf '{"session_id":"self-0000","cwd":"%s","prompt":"why do users get redirected to keycloak after logout again"}' "$T/observer/x" | "$KB" hook prompt)
empty "$out" "hook prompt: silent inside observer sessions"
out=$(KBPOOL_OFF=1 hp "users redirected keycloak logout loop one more time today")
empty "$out" "hook prompt: KBPOOL_OFF"
# teammate: the hook's parent chain contains --agent-id
out=$(printf '{"session_id":"self-0000","cwd":"%s","prompt":"fresh: redirected to keycloak after logout, any ideas"}' "$T/repo" \
      | ( exec -a "claude --agent-id x@y" bash -c "\"$KB\" hook prompt; true" ))
empty "$out" "hook prompt: silent inside teammates"
# missing index: built inline from the history (it is small)
rm -f "$KBPOOL_STATE/spread.json" "$KBPOOL_STATE/seen/self-0000.json"
out=$(hp "sandbox credentials for marisol, brand new question")
has   "$out" "partner-creds" "hook prompt: missing index is rebuilt inline"
[ -f "$KBPOOL_STATE/spread.json" ] && ok || bad "hook prompt: index saved"
out=$(printf '{"session_id":"self-0000","prompt":"sandbox credentials for marisol, a new thing entirely"}' | KBPOOL_HISTORY="$T/nope" KBPOOL_STATE="$T/state2" "$KB" hook prompt)
empty "$out" "hook prompt: no prompt history, no output"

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
has   "$out" 'cron-owner' "hook start: names"
has   "$out" 'cron-owner\" (idle): Billing cron migration; lately: what is the status now' "hook start: title and last ask per session"
has   "$out" 'partner-creds\" (busy): look into the zanzibar ledger reconciliation mismatch; lately: rotate the marisol' "hook start: role when there is no title"
has   "$out" 'ask it first with SendMessage' "hook start: says to ask the owner"
out=$(echo 'garbage' | "$KB" hook prompt; echo "rc=$?")
has   "$out" "rc=0" "hook: garbage input exits 0"
hasnt "$out" "Traceback" "hook: no traceback"
out=$(printf '{"session_id":"self-0000","cwd":"/","tool_input":{"file_path":"/dev/null/x"}}' | KBPOOL_STATE=/dev/null/s "$KB" hook edit; echo "rc=$?")
has   "$out" "rc=0" "hook edit: unwritable state exits 0"
out=$(printf '{"session_id":"self-0000","cwd":"/","prompt":"sandbox credentials for marisol and the keycloak logout"}' | KBPOOL_STATE=/dev/null/s "$KB" hook prompt; echo "rc=$?")
has   "$out" "rc=0" "hook prompt: unwritable state exits 0"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
