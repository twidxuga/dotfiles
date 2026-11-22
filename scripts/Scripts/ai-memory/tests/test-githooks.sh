#!/usr/bin/env bash
# Tests for .githooks/{pre-commit,pre-push}. Builds a throwaway repo under a fake HOME that
# carries a copy of the tool and the hooks, plus a bare remote. No real HOME is touched.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/../../.." && pwd)
tmp=$(mktemp -d)
HOME=$(cd -P "$tmp" && pwd -P)
export HOME
trap 'rm -rf "$tmp"' EXIT
unset AI_MEMORY_CONFIG LEAK_REGEXES
export LEAK_TERMS=AcmeCorp
export CLAUDE_HOME=$HOME/.claude AI_MEMORY_PERSONAL=$HOME/kb AI_MEMORY_DOTFILES=$HOME/.dotfiles
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=Dev GIT_AUTHOR_EMAIL=dev@example.com
export GIT_COMMITTER_NAME=Dev GIT_COMMITTER_EMAIL=dev@example.com

pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

R=$HOME/clone REMOTE=$HOME/remote.git
git init -q --bare "$REMOTE"
git init -q -b main "$R"
mkdir -p "$R/scripts/Scripts" "$R/.githooks"
mkdir -p "$R/scripts/Scripts/ai-memory"
cp -R "$here/bin" "$here/gitleaks.toml" "$R/scripts/Scripts/ai-memory/"
cp "$root/.githooks/pre-commit" "$root/.githooks/pre-push" "$R/.githooks/"
git -C "$R" config core.hooksPath .githooks
git -C "$R" remote add origin "$REMOTE"
g() { git -C "$R" "$@"; }
printf 'clean\n' >"$R/a.txt"
g add -A >/dev/null
g commit -qm base 2>/dev/null; ok "clean commit passes" '[ $? -eq 0 ]'
g push -q origin main 2>/dev/null; ok "clean push passes" '[ $? -eq 0 ]'

# staged term fails the commit
printf 'we work at AcmeCorp\n' >"$R/b.txt"; g add b.txt
OUT=$(g commit -qm leak 2>&1); RC=$?
ok "staged term fails commit" '[ $RC -ne 0 ]'
ok "finding is file:line" 'printf "%s" "$OUT" | grep -q "b.txt:1"'
ok "term value not echoed" '! printf "%s" "$OUT" | grep -q AcmeCorp'

# --no-verify commit stopped by pre-push
g commit -qn -m leak 2>/dev/null
OUT=$(g push origin main 2>&1); RC=$?
ok "pre-push blocks --no-verify commit" '[ $RC -ne 0 ]'
ok "remote untouched" '[ "$(git -C "$REMOTE" rev-parse main)" = "$(g rev-parse HEAD~1)" ]'

# two branches: the clean one first, the leaking one second; both are scanned
g reset -q --hard HEAD~1
g checkout -q -b clean1; printf 'x\n' >"$R/c.txt"; g add c.txt; g commit -qm c
g checkout -q -b leak1 main; printf 'AcmeCorp\n' >"$R/d.txt"; g add d.txt; g commit -qn -m d 2>/dev/null
OUT=$(g push origin clean1 leak1 2>&1); RC=$?
ok "multi-branch push blocked" '[ $RC -ne 0 ]'
ok "leak in second branch found" 'printf "%s" "$OUT" | grep -q "d.txt:1"'
ok "nothing pushed" '! git -C "$REMOTE" rev-parse -q --verify refs/heads/clean1 >/dev/null'
OUT=$(g push origin leak1:main 2>&1); RC=$?
ok "leak to existing branch blocked" '[ $RC -ne 0 ]'

# clean branch pushes; deletion and tag pushes behave
g push -q origin clean1 2>/dev/null; ok "clean branch push passes" '[ $? -eq 0 ]'
g push -q origin :clean1 2>/dev/null; ok "deletion push passes" '[ $? -eq 0 ]'
g tag -a v1 -m rel main; g push -q origin v1 2>/dev/null; ok "clean tag push passes" '[ $? -eq 0 ]'
g tag -a v2 -m "AcmeCorp release" main
OUT=$(g push origin v2 2>&1); RC=$?
ok "tag with leaking message blocked" '[ $RC -ne 0 ]'

# fail closed when the tool is missing
mv "$R/scripts/Scripts/ai-memory/bin/ai-memory" "$R/scripts/Scripts/ai-memory/bin/ai-memory.off"
g checkout -q main; printf 'y\n' >"$R/e.txt"; g add e.txt
g commit -qm e 2>/dev/null; ok "pre-commit fails closed without tool" '[ $? -ne 0 ]'
OUT=$(printf 'refs/heads/main %s refs/heads/main %s\n' "$(g rev-parse HEAD)" "$(printf '%040d' 0)" | (cd "$R" && .githooks/pre-push origin x) 2>&1); RC=$?
ok "pre-push fails closed without tool" '[ $RC -ne 0 ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
