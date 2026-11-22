#!/usr/bin/env bash
# Tests for bin/ai-memory. Everything runs under a fake HOME in a mktemp dir: no real
# HOME, ~/.claude, kb, org store or tmux server is touched.
# shellcheck disable=SC2034,SC2088,SC2120  # variables are read inside eval'd ok() conditions
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
AM=$here/bin/ai-memory
tmp=$(mktemp -d)
HOME=$(cd -P "$tmp" && pwd -P)
export HOME
trap 'rm -rf "$tmp"' EXIT
unset AI_MEMORY_CONFIG LEAK_TERMS LEAK_REGEXES
export CLAUDE_HOME=$HOME/.claude
export AI_MEMORY_PERSONAL=$HOME/linkparent/kb      # reached through a symlinked parent
export AI_MEMORY_DOTFILES=$HOME/.dotfiles
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=Dev GIT_AUTHOR_EMAIL=dev@example.com
export GIT_COMMITTER_NAME=Dev GIT_COMMITTER_EMAIL=dev@example.com

pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

STORE=$HOME/Acme/.ai-private
PERS=$AI_MEMORY_PERSONAL
AIP=$HOME/.config/ai-private
DOT=$HOME/.dotfiles
slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
HS=$(slug "$HOME")

run() { OUT=$("$AM" "$@" 2>&1); RC=$?; }
runin() { local in=$1; shift; OUT=$(printf '%s' "$in" | "$AM" "$@" 2>&1); RC=$?; }

reset() {
  rm -rf "$HOME/Acme" "$HOME/real" "$HOME/linkparent" "$CLAUDE_HOME" "$DOT" "$AIP" "$HOME/Developer" "$HOME/Desktop"
  mkdir -p "$STORE"/{terms,memory,kb} "$HOME/real/kb/memory" "$CLAUDE_HOME/projects" "$AIP" "$DOT"
  ln -s "$HOME/real" "$HOME/linkparent"
  printf 'acme %s\n' "$STORE" >"$AIP/orgs"
  printf '~/Acme/*\n~/Desktop/acme-specs\n' >"$STORE/paths.list"
  printf 'AcmeCorp\ni:acme.example\n' >"$STORE/terms/PRIVATE-TERMS.txt"
  printf '\\bACM-[0-9]+\\b\n' >"$STORE/terms/SENSITIVITY-REGEX.txt"
  printf 'acme.example\n' >"$STORE/terms/domains.txt"
  printf '# Acme\n\n## KB topics\n\n| Topic | File | Notes |\n|---|---|---|\n' >"$STORE/CLAUDE.md"
}
reset

# ---------------------------------------------------------------- orgs
run orgs
ok "orgs_lists_existing" '[ $RC -eq 0 ] && [ "$OUT" = "$(printf "acme\t%s" "$STORE")" ]'
printf 'acme %s\nghost %s\n' "$STORE" "$HOME/Nowhere/.ai-private" >"$AIP/orgs"
run orgs
ok "orgs_skips_missing_store" '[ "$OUT" = "$(printf "acme\t%s" "$STORE")" ]'
printf 'acme %s\n' "$STORE" >"$AIP/orgs"

# ---------------------------------------------------------------- classify
mkdir -p "$HOME/Acme/code/apps" "$HOME/Developer/foo"
run classify "$HOME/Acme/code/apps"
ok "classify_home_prefix" '[ $RC -eq 0 ] && [ "$OUT" = acme ]'
run classify "$HOME/Desktop/acme-specs/sub"
ok "classify_paths_list" '[ $RC -eq 0 ] && [ "$OUT" = acme ]'
run classify '~/Desktop/acme-specs/deeper/still'
ok "classify_tilde_paths_list" '[ $RC -eq 0 ] && [ "$OUT" = acme ]'
run classify "$(slug "$HOME/Acme/code/apps/.worktrees/gone")"
ok "classify_deleted_worktree_slug" '[ $RC -eq 0 ] && [ "$OUT" = acme ]'
run classify "${HS}-Desktop-acme-specs-simon"
ok "classify_deleted_paths_list_slug" '[ $RC -eq 0 ] && [ "$OUT" = acme ]'
run classify -nowhere-else
ok "classify_unknown" '[ $RC -eq 1 ] && [ "$OUT" = unknown ]'
run classify "$HOME/Developer/foo"
ok "classify_personal_dir" '[ $RC -eq 0 ] && [ "$OUT" = personal ]'
run classify "${HS}-Developer-foo"
ok "classify_personal_slug" '[ $RC -eq 0 ] && [ "$OUT" = personal ]'
mkdir -p "$HOME/Acme/code/my_app.v2 x"
run classify "$(slug "$HOME/Acme/code/my_app.v2 x")"
ok "classify_encodes_all_nonalnum" '[ $RC -eq 0 ] && [ "$OUT" = acme ]'
run classify "${HS}-Acme"
ok "classify_org_home_itself" '[ "$OUT" = acme ]'

# ---------------------------------------------------------------- relslug
run relslug -Users-dev--claude
a=$OUT
run relslug -home-dev--claude
ok "relslug_mac_and_linux" '[ "$a" = -claude ] && [ "$OUT" = -claude ]'
run relslug "${HS}--claude"
ok "relslug_own_home" '[ "$OUT" = -claude ]'
run relslug "$HS"
ok "relslug_home_itself" '[ "$OUT" = -home ]'
run relslug -nowhere
ok "relslug_foreign_fails" '[ $RC -eq 1 ]'

# ---------------------------------------------------------------- terms / check
printf 'one\nacme-2-dev\nsee ~/Acme/x\nACME_TOKEN\nmail ops@acme.example\nWe use Acme daily\na lowercase acme in prose\nAcmeCorpX\n' >"$tmp/imp.txt"
run check "$tmp/imp.txt"
hit() { printf '%s\n' "$OUT" | grep -q "^$tmp/imp.txt:$1 "; }
ok "terms_implicit_forms" '[ $RC -eq 1 ] && hit 2 && hit 3 && hit 4 && hit 5 && hit 6 && ! hit 1 && ! hit 7 && ! hit 8'
printf 'x\nplease ship AcmeCorp today\n' >"$tmp/c.txt"
run check "$tmp/c.txt"
ok "check_reports_file_line" '[ $RC -eq 1 ] && [ "$OUT" = "$tmp/c.txt:2 term#1" ]'
printf 'ref ACM-42 here\nACM-X no\n' >"$tmp/r.txt"
run check "$tmp/r.txt"
ok "check_regex_rule" '[ "$OUT" = "$tmp/r.txt:1 regex#1" ]'
printf 'fine\n' >"$tmp/clean.txt"
run check "$tmp/clean.txt"
ok "check_clean_exit_0" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
run terms --plain
ok "terms_plain" 'printf "%s\n" "$OUT" | grep -qxF AcmeCorp && printf "%s\n" "$OUT" | grep -qxF i:acme.example && ! printf "%s\n" "$OUT" | grep -qF ACM-'
run terms --regex
ok "terms_regex_separate" '[ "$OUT" = "\\bACM-[0-9]+\\b" ]'

# ---------------------------------------------------------------- route (link is an alias)
mk_mem() { mkdir -p "$CLAUDE_HOME/projects/$1/memory"; }
SLUG_P=$(slug "$HOME/Developer/foo")
SLUG_O=$(slug "$HOME/Acme/code/apps")
RP=$HOME/real/kb                                    # the personal store, real path
asm() { jq -r '.autoMemoryDirectory // empty' "$1/.claude/settings.local.json" 2>/dev/null; }
M=$CLAUDE_HOME/projects/$SLUG_P/memory

reset; mkdir -p "$HOME/Developer/foo" "$HOME/Acme/code/apps"
mk_mem "$SLUG_P"; mk_mem "$SLUG_O"
echo a >"$CLAUDE_HOME/projects/$SLUG_P/memory/a.md"; echo b >"$CLAUDE_HOME/projects/$SLUG_O/memory/b.md"
run route
ok "route_writes_local_settings" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Developer/foo")" = "$RP/memory/Developer-foo" ] && [ "$(asm "$HOME/Acme/code/apps")" = "$STORE/memory/Acme-code-apps" ] && [ -f "$RP/memory/Developer-foo/a.md" ] && [ -f "$STORE/memory/Acme-code-apps/b.md" ]'
ok "route_creates_no_symlinks" '[ -z "$(find "$CLAUDE_HOME" "$HOME/Developer" "$HOME/Acme/code" -type l 2>/dev/null)" ] && [ ! -e "$M" ]'
run route
ok "route_idempotent" '[ $RC -eq 0 ] && [ -z "$OUT" ] && [ "$(asm "$HOME/Developer/foo")" = "$RP/memory/Developer-foo" ]'
reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"; echo a >"$M/a.md"
run link
ok "link_is_alias_of_route" '[ $RC -eq 0 ] && [ -f "$RP/memory/Developer-foo/a.md" ] && [ "$(asm "$HOME/Developer/foo")" = "$RP/memory/Developer-foo" ]'

reset; mkdir -p "$HOME/Developer/foo/.claude"; mk_mem "$SLUG_P"
echo '{"permissions":{"allow":["Bash(ls)"]},"x":1}' >"$HOME/Developer/foo/.claude/settings.local.json"
run route
ok "route_preserves_other_local_keys" '[ $RC -eq 0 ] && [ "$(jq -c ".permissions.allow" "$HOME/Developer/foo/.claude/settings.local.json")" = "[\"Bash(ls)\"]" ] && [ "$(jq .x "$HOME/Developer/foo/.claude/settings.local.json")" = 1 ] && [ "$(asm "$HOME/Developer/foo")" = "$RP/memory/Developer-foo" ] && [ "$(ls "$CLAUDE_HOME"/ai-memory-backups/* | wc -l | tr -d " ")" -eq 1 ] && [ -z "$(find "$HOME/Developer/foo" -name "*.bak*")" ]'
echo '{bad json' >"$HOME/Developer/foo/.claude/settings.local.json"; mk_mem "$SLUG_P"
run route
ok "route_invalid_local_json_untouched" '[ $RC -eq 0 ] && [ "$(cat "$HOME/Developer/foo/.claude/settings.local.json")" = "{bad json" ] && printf "%s\n" "$OUT" | grep -qi "not valid json"'

reset; mkdir -p "$HOME/Developer/repo"; git -C "$HOME/Developer/repo" init -q; mk_mem "$(slug "$HOME/Developer/repo")"
run route
RX=$HOME/Developer/repo/.git/info/exclude
ok "route_excludes_in_git_info" '[ $RC -eq 0 ] && git -C "$HOME/Developer/repo" check-ignore -q .claude/settings.local.json && [ "$(grep -cxF ".claude/settings.local.json" "$RX")" -eq 1 ] && [ ! -e "$HOME/Developer/repo/.gitignore" ]'
run route
ok "route_exclude_idempotent" '[ -z "$OUT" ] && [ "$(grep -cxF ".claude/settings.local.json" "$RX")" -eq 1 ]'
reset; mkdir -p "$HOME/Developer/repo"; git -C "$HOME/Developer/repo" init -q; echo ".claude/" >"$HOME/Developer/repo/.gitignore"; mk_mem "$(slug "$HOME/Developer/repo")"
run route
ok "route_exclude_skipped_when_ignored" '[ $RC -eq 0 ] && ! grep -qF "settings.local.json" "$HOME/Developer/repo/.git/info/exclude"'
reset; mkdir -p "$HOME/Developer/repo"; git -C "$HOME/Developer/repo" init -q -b main; git -C "$HOME/Developer/repo" commit -q --allow-empty -m i
git -C "$HOME/Developer/repo" worktree add -q "$HOME/Developer/wt" -b wt
mk_mem "$(slug "$HOME/Developer/wt")"; echo w >"$CLAUDE_HOME/projects/$(slug "$HOME/Developer/wt")/memory/w.md"
run route
ok "route_worktree_uses_repo_root" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Developer/repo")" = "$RP/memory/Developer-repo" ] && [ ! -e "$HOME/Developer/wt/.claude/settings.local.json" ] && [ -f "$RP/memory/Developer-repo/w.md" ] && git -C "$HOME/Developer/wt" check-ignore -q .claude/settings.local.json'

reset; mkdir -p "$HOME/Developer/foo"
T=$RP/memory/Developer-foo
mk_mem "$SLUG_P"; mkdir -p "$T"
echo uniq >"$M/a.md"; echo same >"$M/b.md"; echo mine >"$M/c.md"
echo same >"$T/b.md"; echo theirs >"$T/c.md"
run route
n=$(ls "$T" | wc -l | tr -d ' ')
ok "route_moves_default_dir" '[ $RC -eq 0 ] && [ ! -e "$M" ] && [ -d "$CLAUDE_HOME/projects/$SLUG_P" ] && [ "$n" -eq 4 ] && grep -q uniq "$T/a.md" && grep -q theirs "$T/c.md" && cat "$T"/c.from-*.md | grep -q mine'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
echo "AcmeCorp runbook" >"$M/deploy.md"; echo "just notes" >"$M/ok.md"
run route
ok "route_diverts_org_file" '[ $RC -eq 0 ] && [ -f "$STORE/kb/deploy.md" ] && [ -f "$T/ok.md" ] && [ ! -e "$T/deploy.md" ] && [ ! -e "$STORE/memory/Developer-foo/deploy.md" ] && grep -qF "kb/deploy.md" "$STORE/CLAUDE.md"'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
printf -- '- [Clean](ok.md) - fine\n- [Runbook](ok.md) - AcmeCorp deploy notes\n' >"$M/MEMORY.md"; echo notes >"$M/ok.md"
run route
ok "route_diverts_index_line_not_file" '[ $RC -eq 0 ] && grep -q Clean "$T/MEMORY.md" && ! grep -q AcmeCorp "$T/MEMORY.md" && grep -q AcmeCorp "$STORE/kb/memory-index.md" && [ -f "$T/ok.md" ]'

reset; mkdir -p "$HOME/Developer/foo"
mk_mem -nowhere-x; echo keep >"$CLAUDE_HOME/projects/-nowhere-x/memory/f.md"
mk_mem "${HS}-gone-dir"; echo keep >"$CLAUDE_HOME/projects/${HS}-gone-dir/memory/f.md"
run route
ok "route_unknown_slug_untouched" '[ $RC -eq 0 ] && [ -f "$CLAUDE_HOME/projects/-nowhere-x/memory/f.md" ] && [ -f "$CLAUDE_HOME/projects/${HS}-gone-dir/memory/f.md" ] && printf "%s\n" "$OUT" | grep -q "unknown.*-nowhere-x" && printf "%s\n" "$OUT" | grep -q "unknown.*gone-dir"'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"; echo x >"$M/a.md"; echo y >"$M/b.md"; echo "AcmeCorp z" >"$M/c.md"
run route --dry-run
ok "route_dry_run" '[ $RC -eq 0 ] && [ -f "$M/a.md" ] && [ ! -e "$HOME/Developer/foo/.claude" ] && [ ! -e "$T" ] && printf "%s\n" "$OUT" | grep -qi "would route.*Developer/foo" && printf "%s\n" "$OUT" | grep -q "3 file" && printf "%s\n" "$OUT" | grep -q "1 divert" && ! printf "%s\n" "$OUT" | grep -q AcmeCorp'

reset; mk_mem "$HS"; mk_mem "${HS}--claude"
echo h >"$CLAUDE_HOME/projects/$HS/memory/h.md"; echo c >"$CLAUDE_HOME/projects/${HS}--claude/memory/c.md"
run route
ok "route_home_and_dot_claude_roots" '[ $RC -eq 0 ] && [ "$(jq -r .autoMemoryDirectory "$CLAUDE_HOME/settings.local.json")" = "$RP/memory/-home" ] && [ "$(jq -r .autoMemoryDirectory "$CLAUDE_HOME/.claude/settings.local.json")" = "$RP/memory/-claude" ] && [ -f "$RP/memory/-home/h.md" ] && [ -f "$RP/memory/-claude/c.md" ]'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
run route
v=$(asm "$HOME/Developer/foo")
ok "route_real_paths_no_symlink_parent" '[ -n "$v" ] && ! printf "%s" "$v" | grep -q linkparent && [ "$(cd -P "$v" && pwd -P)" = "$v" ] && [ -d "$v" ]'

reset; mkdir -p "$HOME/Acme/code/apps"
run route --cwd "$HOME/Acme/code/apps"
ok "route_cwd_precreates" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Acme/code/apps")" = "$STORE/memory/Acme-code-apps" ] && [ -d "$STORE/memory/Acme-code-apps" ]'
reset; mkdir -p "$HOME/Acme/code/apps"
runin "{\"cwd\":\"$HOME/Acme/code/apps\",\"hook_event_name\":\"SessionStart\"}" route --quiet --cwd-from-stdin
ok "route_cwd_from_stdin" '[ $RC -eq 0 ] && [ -z "$OUT" ] && [ "$(asm "$HOME/Acme/code/apps")" = "$STORE/memory/Acme-code-apps" ]'
reset; mkdir -p "$HOME/Developer/repo/a/b"; git -C "$HOME/Developer/repo" init -q
run route --cwd "$HOME/Developer/repo/a/b"
ok "route_cwd_subdir_uses_repo_root" '[ $RC -eq 0 ] && [ -n "$(asm "$HOME/Developer/repo")" ] && [ ! -e "$HOME/Developer/repo/a/b/.claude" ]'
reset; mkdir -p "$HOME/Acme/code" "$HOME/Acme/other"
run route
ok "route_paths_list_roots" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Acme/code")" = "$STORE/memory/Acme-code" ] && [ "$(asm "$HOME/Acme/other")" = "$STORE/memory/Acme-other" ] && [ ! -e "$HOME/Acme/.ai-private/.claude" ]'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
mkdir -p "$M/.omc"; echo s >"$M/.omc/state"; echo d >"$M/.DS_Store"; echo n >"$M/n.md"
run route
ok "route_skips_dotdirs" '[ $RC -eq 0 ] && [ -d "$M" ] && [ -f "$M/.omc/state" ] && [ -f "$M/.DS_Store" ] && [ -f "$T/n.md" ] && [ ! -e "$T/.omc" ] && printf "%s\n" "$OUT" | grep -q "remain"'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
for i in 1 2 3 4 5 6; do echo "f$i" >"$M/f$i.md"; done
( "$AM" route >/dev/null 2>&1; echo $? >"$tmp/rc1" ) &
( "$AM" route >/dev/null 2>&1; echo $? >"$tmp/rc2" ) &
wait
ok "route_concurrent_two_runs" '[ "$(cat "$tmp/rc1")" = 0 ] && [ "$(cat "$tmp/rc2")" = 0 ] && [ ! -e "$M" ] && [ "$(ls "$T" | wc -l | tr -d " ")" -eq 6 ] && [ ! -e "$CLAUDE_HOME/.ai-memory.lock" ]'
mkdir "$CLAUDE_HOME/.ai-memory.lock"; echo 999999 >"$CLAUDE_HOME/.ai-memory.lock/pid"
mk_mem "$SLUG_P"; echo z >"$M/z.md"
run route
ok "route_stale_lock_cleaned" '[ $RC -eq 0 ] && [ -f "$T/z.md" ] && [ ! -e "$CLAUDE_HOME/.ai-memory.lock" ]'

# a legacy symlinked default dir pointing at the target is removed, never recreated
reset; mkdir -p "$HOME/Developer/foo" "$T"; mkdir -p "$CLAUDE_HOME/projects/$SLUG_P"; ln -s "$T" "$M"
run route
ok "route_removes_legacy_symlink" '[ $RC -eq 0 ] && [ ! -e "$M" ] && [ ! -L "$M" ] && [ -n "$(asm "$HOME/Developer/foo")" ]'

# a root whose settings point elsewhere is left alone and reported
reset; mkdir -p "$HOME/Developer/foo/.claude" "$HOME/elsewhere"; mk_mem "$SLUG_P"; echo a >"$M/a.md"
echo "{\"autoMemoryDirectory\":\"$HOME/elsewhere\"}" >"$HOME/Developer/foo/.claude/settings.local.json"
run route
ok "route_misrouted_left_alone" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Developer/foo")" = "$HOME/elsewhere" ] && [ -f "$M/a.md" ] && printf "%s\n" "$OUT" | grep -q "misrouted"'

# Claude's 200 character slug cap (hash vectors computed with the algorithm from the 2.1.330 binary)
P1="/home/dev/Developer/$(printf 'a%.0s' $(seq 1 120))/$(printf 'b%.0s' $(seq 1 120))"
P2="/home/dev/Developer/$(printf 'zq x_%.0s' $(seq 1 60))/proj"
run slug "$P1"; s1=$OUT
run slug "$P2"; s2=$OUT
run slug "/home/dev/short"
ok "slug_cap_200_hash" '[ ${#s1} -eq 207 ] && [ "${s1#*-}" != "$s1" ] && [ "${s1##*-}" = lu6hhr ] && [ "${s2##*-}" = xz3sdo ] && [ "$OUT" = "-home-dev-short" ]'
reset; LONG=$HOME/Developer/$(printf 'a%.0s' $(seq 1 120))/$(printf 'b%.0s' $(seq 1 120)); mkdir -p "$LONG"
run slug "$LONG"; ls1=$OUT
mk_mem "$ls1"; echo l >"$CLAUDE_HOME/projects/$ls1/memory/l.md"
mk_mem "${ls1%-*}-zzzzzz"; echo l >"$CLAUDE_HOME/projects/${ls1%-*}-zzzzzz/memory/l.md"
run route
ok "route_long_slug_maps_and_bad_hash_unknown" '[ $RC -eq 0 ] && [ -n "$(asm "$LONG")" ] && [ ! -e "$CLAUDE_HOME/projects/$ls1/memory" ] && [ -f "$CLAUDE_HOME/projects/${ls1%-*}-zzzzzz/memory/l.md" ] && printf "%s\n" "$OUT" | grep -q "unknown.*zzzzzz"'

# ---------------------------------------------------------------- mirror mode (repo tracks settings.local.json)
TS='{"permissions":{"allow":["Bash(ls)"]}}'
mk_tracked() { # repo dir, settings json
  mkdir -p "$1/.claude"; printf '%s\n' "$2" >"$1/.claude/settings.local.json"
  git -C "$1" init -q 2>/dev/null; git -C "$1" add .claude/settings.local.json; git -C "$1" commit -qm init
}
A=$HOME/Acme/code/apps; TG=$STORE/memory/Acme-code-apps
reset; mkdir -p "$A"; mk_tracked "$A" "$TS"; mk_mem "$SLUG_O"
echo a >"$CLAUDE_HOME/projects/$SLUG_O/memory/a.md"
before=$(cat "$A/.claude/settings.local.json")
run route
ok "route_tracked_settings_not_written" '[ $RC -eq 0 ] && [ "$(cat "$A/.claude/settings.local.json")" = "$before" ] && [ -z "$(git -C "$A" status --porcelain)" ] && ! grep -qF "settings.local.json" "$A/.git/info/exclude" && [ ! -d "$CLAUDE_HOME/ai-memory-backups" ]'
ok "route_tracked_settings_mirrors_to_store" '[ -f "$TG/a.md" ] && [ -f "$CLAUDE_HOME/projects/$SLUG_O/memory/a.md" ] && [ ! -L "$CLAUDE_HOME/projects/$SLUG_O/memory" ] && printf "%s\n" "$OUT" | grep -qi "mirror"'
run route
ok "route_mirror_idempotent_quiet" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
# one way: store-only files stay, default dir wins on conflict, deletions never propagate
D=$CLAUDE_HOME/projects/$SLUG_O/memory
echo only-store >"$TG/s.md"; echo new-default >"$D/a.md"; echo b >"$D/b.md"
run route
ok "route_mirror_is_one_way_no_deletes" '[ "$(cat "$TG/a.md")" = new-default ] && [ -f "$TG/b.md" ] && [ "$(cat "$TG/s.md")" = only-store ] && [ ! -e "$D/s.md" ]'
rm "$D/b.md"; run route
ok "route_mirror_never_deletes_store" '[ -f "$TG/b.md" ] && [ -f "$TG/a.md" ]'
# a tracked settings file anywhere in the repo makes it a mirror root too
reset; mkdir -p "$A"; mk_tracked "$A" "{}"; git -C "$A" rm -q --cached .claude/settings.local.json; rm "$A/.claude/settings.local.json"
mkdir -p "$A/sub/.claude"; echo '{}' >"$A/sub/.claude/settings.local.json"; git -C "$A" add sub; git -C "$A" commit -qm sub
mk_mem "$SLUG_O"; echo a >"$CLAUDE_HOME/projects/$SLUG_O/memory/a.md"
run route
ok "route_tracked_nested_settings_mirrors" '[ ! -e "$A/.claude/settings.local.json" ] && [ -f "$TG/a.md" ]'
# personal root: reported, left alone, no mirror into the kb
reset; mkdir -p "$HOME/Developer/foo"; mk_tracked "$HOME/Developer/foo" "$TS"; mk_mem "$SLUG_P"; echo a >"$M/a.md"
run route
ok "route_tracked_personal_root_reported" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -qi "tracked.*Developer/foo\|Developer/foo.*tracked" && [ "$(cat "$HOME/Developer/foo/.claude/settings.local.json")" = "$TS" ] && [ -f "$M/a.md" ] && [ -z "$(find "$RP/memory" -type f 2>/dev/null)" ]'
# earlier route wrote the key into a tracked file: report, never auto-revert; --fix-tracked removes that key only
reset; mkdir -p "$A"; mk_tracked "$A" "{\"permissions\":{\"allow\":[\"Bash(ls)\"]},\"autoMemoryDirectory\":\"$TG\"}"
mk_mem "$SLUG_O"; echo a >"$CLAUDE_HOME/projects/$SLUG_O/memory/a.md"
before=$(cat "$A/.claude/settings.local.json")
run route
ok "route_tracked_modified_reported_not_reverted" '[ "$(cat "$A/.claude/settings.local.json")" = "$before" ] && printf "%s\n" "$OUT" | grep -q "tracked-settings-modified"'
run lint
ok "lint_tracked_settings_modified" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^tracked-settings-modified .*Acme/code/apps" && ! printf "%s\n" "$OUT" | grep -q "^unrouted\|^misrouted"'
run route --dry-run --fix-tracked
ok "route_fix_tracked_dry_run_no_write" '[ "$(cat "$A/.claude/settings.local.json")" = "$before" ]'
run route --fix-tracked
ok "route_fix_tracked_removes_key" '[ $RC -eq 0 ] && jq -e "has(\"autoMemoryDirectory\") | not" "$A/.claude/settings.local.json" >/dev/null && [ "$(jq -c .permissions.allow "$A/.claude/settings.local.json")" = "[\"Bash(ls)\"]" ] && [ -f "$TG/a.md" ]'
run lint
ok "lint_mirror_root_not_unrouted" '! printf "%s\n" "$OUT" | grep -q "^unrouted\|^tracked-settings" && [ -f "$CLAUDE_HOME/projects/$SLUG_O/memory/a.md" ]'

# ---------------------------------------------------------------- guard
reset
mkdir -p "$PERS/memory/x" "$DOT/claude/dot-claude/skills/x" "$CLAUDE_HOME/skills/x"
echo old >"$DOT/claude/dot-claude/skills/x/SKILL.md"
ln -s "$DOT/claude/dot-claude/skills/x/SKILL.md" "$CLAUDE_HOME/skills/x/SKILL.md"
gj() { jq -nc --arg t "$1" --arg p "$2" --arg c "$3" '{tool_name:$t,tool_input:{file_path:$p,content:$c},cwd:"/nowhere"}'; }
gw() { runin "$(gj Write "$1" "$2")" guard; }

gw "$PERS/memory/x/m.md" "deploy AcmeCorp thing"
ok "guard_blocks_org_term_in_personal" '[ $RC -eq 2 ] && printf "%s\n" "$OUT" | grep -q "looks like acme content" && printf "%s\n" "$OUT" | grep -q "$STORE/kb/" && ! printf "%s\n" "$OUT" | grep -q AcmeCorp'
ok "guard_finding_exits_2" '[ $RC -eq 2 ]'
gw "$DOT/README.md" "see ACM-77 ticket"
ok "guard_blocks_org_term_in_dotfiles" '[ $RC -eq 2 ] && printf "%s\n" "$OUT" | grep -q "regex#1"'
gw "$STORE/kb/t.md" "AcmeCorp internals"
ok "guard_allows_org_store" '[ $RC -eq 0 ]'
gw "$PERS/memory/x/m.md" "AcmeCorpX is not a term"
ok "guard_whole_word" '[ $RC -eq 0 ]'
gw "$PERS/memory/x/m.md" "nothing special"
ok "guard_allows_clean_personal" '[ $RC -eq 0 ]'
ln -s "$PERS/memory/x" "$CLAUDE_HOME/projects/lnk" 2>/dev/null; mkdir -p "$CLAUDE_HOME/projects/p1"; ln -s "$PERS/memory/x" "$CLAUDE_HOME/projects/p1/memory"
gw "$CLAUDE_HOME/projects/p1/memory/n.md" "AcmeCorp"
ok "guard_through_memory_symlink" '[ $RC -eq 2 ]'
mkdir -p "$CLAUDE_HOME/projects/p2" "$STORE/memory/-p2"; ln -s "$STORE/memory/-p2" "$CLAUDE_HOME/projects/p2/memory"
gw "$CLAUDE_HOME/projects/p2/memory/n.md" "AcmeCorp"
ok "guard_org_linked_memory_allowed" '[ $RC -eq 0 ]'
gw "$CLAUDE_HOME/skills/x/SKILL.md" "mentions AcmeCorp"
ok "guard_through_dotfiles_symlink" '[ $RC -eq 2 ]'
mkdir -p "$CLAUDE_HOME/projects/p3/memory"
gw "$CLAUDE_HOME/projects/p3/memory/n.md" "AcmeCorp"
ok "guard_unlinked_project_memory" '[ $RC -eq 2 ]'
gw "$RP/memory/x/n.md" "AcmeCorp in a routed personal target"
ok "guard_routed_personal_target_blocks" '[ $RC -eq 2 ]'
mkdir -p "$STORE/memory/Acme-code-apps"
gw "$STORE/memory/Acme-code-apps/n.md" "AcmeCorp in a routed org target"
ok "guard_routed_org_target_allowed" '[ $RC -eq 0 ]'
gw "$PERS/memory/x/acme-2-dev.md" "clean body"
ok "guard_term_in_path" '[ $RC -eq 2 ]'
# a mirror-mode org root keeps its default memory dir: org content there is not blocked
reset; mkdir -p "$A"; mk_tracked "$A" "$TS"; mk_mem "$SLUG_O"; echo a >"$CLAUDE_HOME/projects/$SLUG_O/memory/a.md"
gw "$CLAUDE_HOME/projects/$SLUG_O/memory/n.md" "AcmeCorp internals"
ok "guard_mirror_default_dir_allows_org" '[ $RC -eq 0 ]'
runin "$(jq -nc --arg c "echo AcmeCorp >> $CLAUDE_HOME/projects/$SLUG_O/memory/n.md" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/nowhere"}')" guard
ok "guard_mirror_default_dir_bash_allows_org" '[ $RC -eq 0 ]'
mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
gw "$CLAUDE_HOME/projects/$SLUG_P/memory/n.md" "AcmeCorp"
ok "guard_personal_default_dir_still_blocks" '[ $RC -eq 2 ]'
runin "$(jq -nc --arg p "$PERS/memory/x/nb.ipynb" '{tool_name:"NotebookEdit",tool_input:{notebook_path:$p,new_source:"x = \"AcmeCorp\""},cwd:"/nowhere"}')" guard
ok "guard_notebook_edit" '[ $RC -eq 2 ]'
runin "$(jq -nc --arg p "$PERS/memory/x/m.md" '{tool_name:"Edit",tool_input:{file_path:$p,old_string:"a",new_string:"now AcmeCorp"}}')" guard
a=$RC
runin "$(jq -nc --arg p "$PERS/memory/x/m.md" '{tool_name:"MultiEdit",tool_input:{file_path:$p,edits:[{old_string:"a",new_string:"fine"},{old_string:"b",new_string:"ACM-5"}]}}')" guard
ok "guard_edit_new_string" '[ $a -eq 2 ] && [ $RC -eq 2 ]'
runin "$(jq -nc --arg c "echo AcmeCorp >> $PERS/memory/x/m.md" '{tool_name:"Bash",tool_input:{command:$c}}')" guard
a=$RC
runin "$(jq -nc --arg c "cat $PERS/memory/x/m.md | grep AcmeCorp" '{tool_name:"Bash",tool_input:{command:$c}}')" guard
b=$RC
runin "$(jq -nc --arg c "echo AcmeCorp > $tmp/elsewhere.txt" '{tool_name:"Bash",tool_input:{command:$c}}')" guard
c=$RC
runin "$(jq -nc --arg c "tee $DOT/x.md <<< AcmeCorp" '{tool_name:"Bash",tool_input:{command:$c}}')" guard
d=$RC
ok "guard_bash_redirect" '[ $a -eq 2 ] && [ $b -eq 0 ] && [ $c -eq 0 ] && [ $d -eq 2 ]'
gw "$PERS/memory/x/m.md" "AcmeCorp is fine here
ai-memory: personal"
ok "guard_override_marker" '[ $RC -eq 0 ]'
gw "$PERS/memory/x/m (Host's conflicted copy 2026-11-14).md" "clean"
ok "guard_conflicted_copy" '[ $RC -eq 2 ] && printf "%s\n" "$OUT" | grep -qi conflicted'
runin '{not json' guard
ok "guard_malformed_input_allows" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -qi "malformed"'
runin '{"tool_name":"Write"}' guard
ok "guard_missing_fields_allows" '[ $RC -eq 0 ]'
rm "$AIP/orgs"
gw "$PERS/memory/x/m.md" "AcmeCorp with no orgs configured"
ok "guard_no_orgs_allows" '[ $RC -eq 0 ]'
reset

# ---------------------------------------------------------------- lint
mkdir -p "$PERS/memory/-p"
printf -- '- [One](one.md) - first\n' >"$PERS/memory/-p/MEMORY.md"; echo one >"$PERS/memory/-p/one.md"
run lint
ok "lint_clean" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
run lint --quiet
ok "lint_quiet_silent_when_clean" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
echo x >"$PERS/memory/-p/one (Host's conflicted copy 2026-11-14).md"
run lint
ok "lint_conflicted_copy" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^conflicted-copy "'
run lint --quiet
ok "lint_quiet_counts" '[ "$OUT" = "ai-memory: 2 findings, run ai-memory lint" ] || [ "$OUT" = "ai-memory: 1 findings, run ai-memory lint" ]'
rm -f "$PERS/memory/-p/"*conflicted*
printf 'l1\nAcmeCorp here\n' >"$PERS/memory/-p/t.md"; printf -- '- [One](one.md)\n- [T](t.md)\n' >"$PERS/memory/-p/MEMORY.md"
run lint
ok "lint_org_term_in_personal" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^term-hit .*t.md:2 term#1" && ! printf "%s\n" "$OUT" | grep -q AcmeCorp'
rm "$PERS/memory/-p/t.md"; printf -- '- [One](one.md)\n- [Gone](gone.md)\n' >"$PERS/memory/-p/MEMORY.md"
run lint
ok "lint_index_dangling" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^index-dangling .*gone.md"'
printf -- '- [One](one.md)\n' >"$PERS/memory/-p/MEMORY.md"; echo y >"$PERS/memory/-p/extra.md"
run lint
ok "lint_index_missing_entry" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^index-missing .*extra.md"'
rm "$PERS/memory/-p/extra.md"
mkdir -p "$DOT/claude/dot-claude/skills" "$CLAUDE_HOME/skills"
ln -s ../../.dotfiles/claude/dot-claude/skills/gone "$CLAUDE_HOME/skills/gone"
run lint
ok "lint_broken_stow_link" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^broken-link .*skills/gone"'
rm "$CLAUDE_HOME/skills/gone"
echo real >"$CLAUDE_HOME/skills/loose.md"
run lint
ok "lint_unpublished_file" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^unpublished .*skills/loose.md"'
rm "$CLAUDE_HOME/skills/loose.md"
echo '{"a":1}' >"$CLAUDE_HOME/settings.json"; echo '{"a":2}' >"$AIP/settings.rendered.json"
run lint
ok "lint_settings_drift" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^settings-drift"'
echo '{"a":2}' >"$CLAUDE_HOME/settings.json"
run lint
ok "lint_settings_in_sync" '[ $RC -eq 0 ]'
printf 'keep\nai-memory: personal\nAcmeCorp deliberately\n' >"$PERS/memory/-p/mk.md"; printf -- '- [One](one.md)\n- [M](mk.md)\n' >"$PERS/memory/-p/MEMORY.md"
run lint
ok "lint_lists_marker_files" 'printf "%s\n" "$OUT" | grep -q "^note marker .*mk.md" && ! printf "%s\n" "$OUT" | grep -q "^term-hit .*mk.md"'
rm "$PERS/memory/-p/mk.md"; printf -- '- [One](one.md)\n' >"$PERS/memory/-p/MEMORY.md"
mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
run lint
ok "lint_empty_default_dir_clean" '[ $RC -eq 0 ]'
echo n >"$M/n.md"; printf -- '- [N](n.md)\n' >"$M/MEMORY.md"
run lint
ok "lint_unrouted_default_dir" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^unrouted $SLUG_P"'
mkdir -p "$HOME/Developer/foo/.claude" "$HOME/elsewhere"
echo "{\"autoMemoryDirectory\":\"$HOME/elsewhere\"}" >"$HOME/Developer/foo/.claude/settings.local.json"
run lint
ok "lint_misrouted" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^misrouted .*Developer/foo"'
echo "{\"autoMemoryDirectory\":\"$RP/memory/Developer-foo\"}" >"$HOME/Developer/foo/.claude/settings.local.json"
rm -rf "$CLAUDE_HOME/projects/$SLUG_P/memory"
run lint
ok "lint_routed_clean" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
rm -rf "$CLAUDE_HOME/projects/$SLUG_P" "$HOME/Developer/foo"
rm "$STORE/terms/domains.txt"
run lint
ok "lint_org_missing_domains" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^org-incomplete acme domains.txt"'

# ---------------------------------------------------------------- scan
newrepo() { rm -rf "$HOME/repo"; mkdir -p "$HOME/repo"; git -C "$HOME/repo" init -q -b main; git -C "$HOME/repo" config user.email dev@example.com; git -C "$HOME/repo" config user.name Dev; }
R=$HOME/repo
reset; newrepo
echo "hello" >"$R/a.txt"; printf 'x\nAcmeCorp ships\n' >"$R/b.txt"
git -C "$R" add a.txt b.txt
run scan --staged --repo "$R"
ok "scan_staged_blocks_term" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^b.txt:2 term#1" && ! printf "%s\n" "$OUT" | grep -q "^a.txt"'
ok "scan_prints_no_matched_text" '! printf "%s\n" "$OUT" | grep -q "AcmeCorp"'
printf 'AcmeCorp\nai-memory: personal\n' >"$R/b.txt"; git -C "$R" add b.txt
run scan --staged --repo "$R"
ok "scan_ignores_override" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^b.txt:1 "'
printf 'safe\n' >"$R/b.txt"; ln -s /etc/hosts "$R/out"; ln -s a.txt "$R/in"; git -C "$R" add b.txt out in
run scan --staged --repo "$R"
ok "scan_flags_outbound_symlink" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^out:1 symlink-outside" && ! printf "%s\n" "$OUT" | grep -q "^in:"'
git -C "$R" rm -q --cached out; rm "$R/out"
run scan --staged --repo "$R"
ok "scan_staged_clean" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
git -C "$R" commit -qm base
echo "ACM-9" >"$R/path-acme-2-dev.txt"; git -C "$R" add path-acme-2-dev.txt
run scan --staged --repo "$R"
ok "scan_term_in_filename" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^path-acme-2-dev.txt:0 "'
git -C "$R" rm -q --cached path-acme-2-dev.txt; rm "$R/path-acme-2-dev.txt"

# push: two branches, each with its own leak, zero remote sha
base=$(git -C "$R" rev-parse HEAD)
git -C "$R" checkout -q -b b1; echo "AcmeCorp one" >"$R/one.txt"; git -C "$R" add one.txt; git -C "$R" commit -qm one; s1=$(git -C "$R" rev-parse HEAD)
git -C "$R" checkout -q main; git -C "$R" checkout -q -b b2; echo "ACM-2 two" >"$R/two.txt"; git -C "$R" add two.txt; git -C "$R" commit -qm two; s2=$(git -C "$R" rev-parse HEAD)
git -C "$R" checkout -q main
Z=0000000000000000000000000000000000000000
runin "$(printf 'refs/heads/b1 %s refs/heads/b1 %s\nrefs/heads/b2 %s refs/heads/b2 %s\n' "$s1" "$Z" "$s2" "$Z")" scan --push-stdin --repo "$R"
ok "scan_push_stdin_all_refs" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q ":one.txt:1 " && printf "%s\n" "$OUT" | grep -q ":two.txt:1 "'
runin "$(printf 'refs/heads/b1 %s refs/heads/b1 %s\n' "$s1" "$base")" scan --push-stdin --repo "$R"
ok "scan_push_stdin_range" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q ":one.txt:1 " && ! printf "%s\n" "$OUT" | grep -q ":two.txt"'
runin "$(printf '(delete) %s refs/heads/b1 %s\n' "$Z" "$s1")" scan --push-stdin --repo "$R"
ok "scan_push_delete_ref" '[ $RC -eq 0 ] && [ -z "$OUT" ]'
runin "$(printf 'refs/heads/main %s refs/heads/main %s\n' "$base" "$Z")" scan --push-stdin --repo "$R"
ok "scan_push_clean_branch" '[ $RC -eq 0 ]'
git -C "$R" tag -a leaktag -m "AcmeCorp release" "$base"
tg=$(git -C "$R" rev-parse leaktag)
runin "$(printf 'refs/tags/leaktag %s refs/tags/leaktag %s\n' "$tg" "$Z")" scan --push-stdin --repo "$R"
ok "scan_push_tag" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "@tag"'
runin "$(printf 'refs/heads/acme-2-dev %s refs/heads/acme-2-dev %s\n' "$base" "$base")" scan --push-stdin --repo "$R"
ok "scan_push_ref_name" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "@refs"'

newrepo; echo ok >"$R/a.txt"; git -C "$R" add a.txt; git -C "$R" commit -qm base; b=$(git -C "$R" rev-parse HEAD)
echo more >>"$R/a.txt"; git -C "$R" commit -qam "fix AcmeCorp deploy"; h=$(git -C "$R" rev-parse HEAD)
run scan --range "$b..$h" --repo "$R"
ok "scan_commit_message_term" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "@commit:" && ! printf "%s\n" "$OUT" | grep -q AcmeCorp'
echo more >>"$R/a.txt"; GIT_AUTHOR_EMAIL=bob@acme.example git -C "$R" commit -qam "plain"; h2=$(git -C "$R" rev-parse HEAD)
run scan --range "$h..$h2" --repo "$R"
ok "scan_author_email_domain" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "@commit:"'
run scan --range "$b..$b" --repo "$R"
ok "scan_empty_range_clean" '[ $RC -eq 0 ]'

newrepo; echo base >"$R/a.txt"; git -C "$R" add a.txt; git -C "$R" commit -qm c1
echo "AcmeCorp temp" >"$R/a.txt"; git -C "$R" commit -qam c2; echo clean >"$R/a.txt"; git -C "$R" commit -qam c3
run scan --all --repo "$R"
ok "scan_all_ignores_removed_history" '[ $RC -eq 0 ]'
run scan --history --repo "$R"
ok "scan_history_finds_removed_term" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q ":a.txt:1 "'
echo "ACM-3" >"$R/untracked.txt"; echo "ACM-4" >"$R/ign.txt"; echo ign.txt >"$R/.gitignore"
run scan --all --repo "$R"
ok "scan_all_untracked_not_ignored" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^untracked.txt:1 " && ! printf "%s\n" "$OUT" | grep -q "^ign.txt"'

# no orgs on the machine: LEAK_TERMS (CI) supplies the terms
newrepo; rm -f "$AIP/orgs"; echo "AcmeCorp x" >"$R/a.txt"; git -C "$R" add a.txt
run scan --staged --repo "$R"
a=$RC
OUT=$(LEAK_TERMS=$(printf 'AcmeCorp\ni:other.example') "$AM" scan --staged --repo "$R" 2>&1); RC=$?
ok "scan_leak_terms_env_without_orgs" '[ $a -eq 0 ] && [ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^a.txt:1 term#1"'

# gitleaks secret detection (skipped when gitleaks is not installed)
if command -v gitleaks >/dev/null 2>&1; then
  reset; newrepo
  tok="ghp_$(printf 'aB3dE5gH7jK9mN1pQ3sT5vW7yZ9bC1dE3fG5')"
  printf 'token=%s\n' "$tok" >"$R/s.txt"; git -C "$R" add s.txt
  run scan --staged --repo "$R"
  ok "scan_gitleaks_secret" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^s.txt:1 gitleaks/" && ! printf "%s\n" "$OUT" | grep -qF "$tok"'
  printf 'home=%s\n' "/Users/$(printf 'someone')/x" >"$R/s.txt"; git -C "$R" add s.txt
  run scan --staged --repo "$R"
  ok "scan_gitleaks_custom_rule_home_path" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^s.txt:1 gitleaks/"'
fi

# ---------------------------------------------------------------- settings
reset
mkdir -p "$DOT/claude/dot-claude"
echo '{"a":1,"p":["x"],"keep":{"k":1}}' >"$DOT/claude/dot-claude/settings.base.json"
echo '{"a":2,"p":["y"]}' >"$AIP/settings.machine.json"
run settings render
ok "settings_render_merges" '[ $RC -eq 0 ] && [ "$(jq -cS . "$CLAUDE_HOME/settings.json")" = "{\"a\":2,\"keep\":{\"k\":1},\"p\":[\"x\",\"y\"]}" ] && [ -f "$AIP/settings.rendered.json" ]'
jq '.enabledPlugins["foo@bar"]=true | .p += ["z"] | .keep.k2 = 5' "$CLAUDE_HOME/settings.json" >"$tmp/live.json"; cp "$tmp/live.json" "$CLAUDE_HOME/settings.json"
run settings absorb
ok "settings_absorb_plugin_install" '[ $RC -eq 0 ] && [ "$(jq -c ".enabledPlugins" "$AIP/settings.machine.json")" = "{\"foo@bar\":true}" ] && [ "$(jq -c ".p" "$AIP/settings.machine.json")" = "[\"y\",\"z\"]" ] && [ "$(jq -c ".keep" "$AIP/settings.machine.json")" = "{\"k2\":5}" ] && [ "$(jq .a "$AIP/settings.machine.json")" = 2 ]'
m1=$(jq -cS . "$AIP/settings.machine.json")
run settings absorb
m2=$(jq -cS . "$AIP/settings.machine.json")
run settings render
ok "settings_absorb_then_render_idempotent" '[ "$m1" = "$m2" ] && [ "$(jq -cS "(.p|=sort)" "$CLAUDE_HOME/settings.json")" = "$(jq -cS "(.p|=sort)" "$tmp/live.json")" ] && [ "$(ls "$CLAUDE_HOME"/settings.json.bak-* | wc -l | tr -d " ")" -ge 1 ]'
cp "$CLAUDE_HOME/settings.json" "$tmp/after.json"
run settings absorb
m3=$(jq -cS . "$AIP/settings.machine.json")
run settings render
ok "settings_render_stable" '[ "$m3" = "$m1" ] && [ "$(jq -cS . "$CLAUDE_HOME/settings.json")" = "$(jq -cS . "$tmp/after.json")" ]'
echo '{"a":2,"p":["y"],"extra":"AcmeCorp"}' >"$AIP/settings.machine.json"
run settings absorb --public extra
ok "settings_absorb_public_scans" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "settings.base.json" && ! printf "%s\n" "$OUT" | grep -q AcmeCorp'
echo '{"a":2,"p":["y"],"extra":"fine"}' >"$AIP/settings.machine.json"
run settings absorb --public extra
ok "settings_absorb_public_moves_key" '[ $RC -eq 0 ] && [ "$(jq -r .extra "$DOT/claude/dot-claude/settings.base.json")" = fine ] && [ "$(jq -r ".extra // \"gone\"" "$AIP/settings.machine.json")" = gone ]'

# first run: live settings.json, no previous render file, no machine file: absorb then render must keep every live key
reset
mkdir -p "$DOT/claude/dot-claude"
echo '{"a":1,"p":["x"],"keep":{"k":1}}' >"$DOT/claude/dot-claude/settings.base.json"
echo '{"a":9,"p":["x","live1"],"keep":{"k":1,"k3":[1,2]},"model":"opus","n":null,"f":false,"env":{"E":"1"}}' >"$CLAUDE_HOME/settings.json"
cp "$CLAUDE_HOME/settings.json" "$tmp/first-live.json"
run settings absorb
a_rc=$RC
run settings render
ok "settings_absorb_first_run_keeps_live" '[ $a_rc -eq 0 ] && [ $RC -eq 0 ] && [ "$(jq -cS "[.a,.model,.n,.f,.env,.keep.k3,(.p|sort)]" "$CLAUDE_HOME/settings.json")" = "$(jq -cS "[.a,.model,.n,.f,.env,.keep.k3,(.p|sort)]" "$tmp/first-live.json")" ] && [ "$(jq -c .a "$AIP/settings.machine.json")" = 9 ]'

# ---------------------------------------------------------------- session-start
reset; mkdir -p "$HOME/Acme/code/apps"
mkdir -p "$PERS/memory/-p"; echo x >"$PERS/memory/-p/lonely.md"; printf -- '- [x](x.md)\n' >"$PERS/memory/-p/MEMORY.md"
runin "{\"cwd\":\"$HOME/Acme/code/apps\"}" session-start
ok "session_start_routes_then_lints" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Acme/code/apps")" = "$STORE/memory/Acme-code-apps" ] && printf "%s\n" "$OUT" | grep -q "^ai-memory: [0-9]* findings, run ai-memory lint$"'
runin 'garbage' session-start
ok "session_start_never_fails" '[ $RC -eq 0 ]'
reset; mkdir -p "$HOME/Acme/code/apps"
runin '{}' session-start --help
ok "session_start_rejects_args" '[ $RC -eq 2 ] && [ ! -e "$HOME/Acme/code/apps/.claude" ] && [ -z "$(ls -A "$STORE/memory")" ]'
run orgs extra
ok "orgs_rejects_args" '[ $RC -eq 2 ]'
runin '{}' guard extra
ok "guard_rejects_args" '[ $RC -eq 2 ]'

# ---------------------------------------------------------------- install
INST=$here/bin/install
BASE_REAL=$(cd -P "$here" && cd ../../.. && pwd -P)/claude/dot-claude/settings.base.json
inst() { OUT=$("$INST" "$@" 2>&1); RC=$?; }
GHSTUB=$tmp/gh-stub; printf '#!/bin/sh\necho "{\\"id\\":123,\\"login\\":\\"dev\\"}"\n' >"$GHSTUB"; chmod +x "$GHSTUB"
export AI_MEMORY_GH=$GHSTUB
GHDOM=users.noreply.github.com
inst_fixture() {
  reset; rm -rf "$HOME/.config/opencode" "$HOME/.config/tmuxinator"
  mkdir -p "$STORE/config/tmuxinator" "$STORE/skills/sk1" "$STORE/commands" "$CLAUDE_HOME/skills"
  echo sh >"$STORE/config/acme.sh"; echo ssh >"$STORE/config/ssh_config"; echo lua >"$STORE/config/nvim.lua"
  echo y >"$STORE/config/tmuxinator/acme.yml"; echo s >"$STORE/skills/sk1/SKILL.md"
  echo md >"$STORE/commands/c1.md"; echo js >"$STORE/commands/c2.json"
  mkdir -p "$DOT/opencode/dot-config/opencode/command" "$HOME/.config"
  ln -s "$DOT/opencode/dot-config/opencode" "$HOME/.config/opencode"
  git -C "$DOT" init -q -b main
}
snapshot() { { find "$AIP" "$CLAUDE_HOME/skills" "$CLAUDE_HOME/commands" "$HOME/.config/tmuxinator" -type l -exec ls -l {} + 2>/dev/null; shasum "$AIP/CLAUDE.md"; } | sed "s#$tmp##g" | sort; }

inst_fixture; rm -rf "$AIP"
inst
ok "install_no_orgs" '[ $RC -eq 0 ] && [ -d "$AIP" ] && [ -f "$AIP/CLAUDE.md" ] && ! grep -q "^@" "$AIP/CLAUDE.md" && grep -q "machine-local:start" "$AIP/CLAUDE.md" && [ "$(ls -ld "$AIP" | cut -c1-10)" = drwx------ ] && printf "%s\n" "$OUT" | grep -qi "settings.base.json" && [ ! -e "$CLAUDE_HOME/settings.json" ]'

inst_fixture
inst
ok "install_links_org_skills_and_config" '[ $RC -eq 0 ] && [ "$(readlink "$CLAUDE_HOME/skills/sk1")" = "$STORE/skills/sk1" ] && [ "$(readlink "$AIP/skills/sk1")" = "$STORE/skills/sk1" ] && [ "$(readlink "$CLAUDE_HOME/commands/c1.md")" = "$STORE/commands/c1.md" ] && [ "$(readlink "$AIP/acme.sh")" = "$STORE/config/acme.sh" ] && [ "$(readlink "$AIP/ssh_config")" = "$STORE/config/ssh_config" ] && [ "$(readlink "$AIP/nvim-acme.lua")" = "$STORE/config/nvim.lua" ] && [ "$(readlink "$HOME/.config/tmuxinator/acme.yml")" = "$STORE/config/tmuxinator/acme.yml" ] && grep -qxF "@~/Acme/.ai-private/CLAUDE.md" "$AIP/CLAUDE.md"'
ok "install_opencode_json_skipped_inside_package" '[ ! -e "$DOT/opencode/dot-config/opencode/command/c2.json" ] && printf "%s\n" "$OUT" | grep -qi "opencode.*public package"'
ok "install_sets_git_config" '[ "$(git -C "$DOT" config core.hooksPath)" = .githooks ] && [ "$(git -C "$DOT" config user.email)" = "123+dev@${GHDOM}" ]'

inst_fixture; rm "$HOME/.config/opencode"; mkdir -p "$HOME/.config/opencode/command"
inst
ok "install_opencode_json_outside_package" '[ "$(readlink "$HOME/.config/opencode/command/c2.json")" = "$STORE/commands/c2.json" ]'

inst_fixture; mkdir -p "$CLAUDE_HOME/skills/sk1"; echo mine >"$CLAUDE_HOME/skills/sk1/own.md"; mkdir -p "$AIP"; echo mine >"$AIP/ssh_config"
inst
ok "install_refuses_overwrite" '[ $RC -eq 1 ] && [ ! -L "$CLAUDE_HOME/skills/sk1" ] && [ -f "$CLAUDE_HOME/skills/sk1/own.md" ] && [ "$(cat "$AIP/ssh_config")" = mine ] && printf "%s\n" "$OUT" | grep -qi "exists" && [ "$(readlink "$AIP/acme.sh")" = "$STORE/config/acme.sh" ]'

inst_fixture
inst; s1=$(snapshot); rc1=$RC
inst; s2=$(snapshot)
ok "install_idempotent" '[ $rc1 -eq 0 ] && [ $RC -eq 0 ] && [ "$s1" = "$s2" ] && [ -n "$s1" ]'

# a second org with the same destination name: first wins, no flapping
inst_fixture; mkdir -p "$HOME/Beta/.ai-private/config" "$HOME/Beta/.ai-private/terms"; echo b >"$HOME/Beta/.ai-private/config/ssh_config"; echo '# Beta' >"$HOME/Beta/.ai-private/CLAUDE.md"
printf 'acme %s\nbeta %s\n' "$STORE" "$HOME/Beta/.ai-private" >"$AIP/orgs"
inst; a=$(readlink "$AIP/ssh_config"); inst
ok "install_duplicate_dest_first_org_wins" '[ "$a" = "$STORE/config/ssh_config" ] && [ "$(readlink "$AIP/ssh_config")" = "$STORE/config/ssh_config" ] && printf "%s\n" "$OUT" | grep -qi "duplicate"'

inst_fixture
mkdir -p "$DOT/claude/dot-claude"
echo '{"a":1,"p":["x"]}' >"$DOT/claude/dot-claude/settings.base.json"
echo '{"a":2,"p":["y"]}' >"$AIP/settings.machine.json"
echo '{"a":2,"p":["x","y"]}' >"$CLAUDE_HOME/settings.json"
inst
ok "install_renders_settings" '[ $RC -eq 0 ] && [ "$(jq -cS . "$CLAUDE_HOME/settings.json")" = "{\"a\":2,\"p\":[\"x\",\"y\"]}" ] && [ "$(ls "$CLAUDE_HOME"/settings.json.bak-* | wc -l | tr -d " ")" -eq 1 ] && [ "$(ls -l "$CLAUDE_HOME"/settings.json.bak-* | cut -c1-10)" = "-rw-------" ]'
echo '{"a":2,"p":["x","y"],"enabledPlugins":{"z@m":true}}' >"$CLAUDE_HOME/settings.json"
inst
ok "install_absorbs_live_changes_before_render" '[ $RC -eq 0 ] && [ "$(jq -c .enabledPlugins "$AIP/settings.machine.json")" = "{\"z@m\":true}" ] && [ "$(jq -c .enabledPlugins "$CLAUDE_HOME/settings.json")" = "{\"z@m\":true}" ]'
echo '{broken' >"$DOT/claude/dot-claude/settings.base.json"; cp "$CLAUDE_HOME/settings.json" "$tmp/live.keep"
inst
ok "install_render_failure_keeps_live" '[ $RC -ne 0 ] && cmp -s "$CLAUDE_HOME/settings.json" "$tmp/live.keep"'
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo '{}' >"$CLAUDE_HOME/settings.json.bak-2020010100000$i"; done
echo '{"a":1,"p":["x"]}' >"$DOT/claude/dot-claude/settings.base.json"
inst
ok "install_keeps_last_10_backups" '[ "$(ls "$CLAUDE_HOME"/settings.json.bak-* | wc -l | tr -d " ")" -eq 10 ]'

inst_fixture
mkdir -p "$AIP/mcp"; echo secret >"$AIP/mcp/servers.json"; echo l >"$AIP/local.sh"; echo l >"$AIP/shell.sh"; echo l >"$AIP/nvim-local.lua"
ln -s /etc/hosts "$AIP/foreign"; mkdir -p "$AIP/skills/mine"; echo m >"$AIP/skills/mine/SKILL.md"
printf '# hand header\n\n@~/old/CLAUDE.md\n\n<!-- machine-local:start -->\n@~/Developer/browser-harness/SKILL.md\n<!-- machine-local:end -->\n' >"$AIP/CLAUDE.md"
before=$(cd "$AIP" && shasum mcp/servers.json local.sh shell.sh nvim-local.lua skills/mine/SKILL.md)
inst
after=$(cd "$AIP" && shasum mcp/servers.json local.sh shell.sh nvim-local.lua skills/mine/SKILL.md)
ok "install_preserves_unknown_entries" '[ $RC -eq 0 ] && [ "$before" = "$after" ] && [ "$(readlink "$AIP/foreign")" = /etc/hosts ] && [ -d "$AIP/skills/mine" ] && grep -qxF "@~/Developer/browser-harness/SKILL.md" "$AIP/CLAUDE.md" && ! grep -q "old/CLAUDE.md" "$AIP/CLAUDE.md" && grep -qxF "@~/Acme/.ai-private/CLAUDE.md" "$AIP/CLAUDE.md"'

inst_fixture; mkdir -p "$HOME/Acme/code/apps"; mk_mem "$SLUG_O"; echo r >"$CLAUDE_HOME/projects/$SLUG_O/memory/r.md"
inst
ok "install_runs_route_memory_moves" '[ $RC -eq 0 ] && [ -f "$STORE/memory/Acme-code-apps/r.md" ] && [ "$(asm "$HOME/Acme/code/apps")" = "$STORE/memory/Acme-code-apps" ]'

inst_fixture; git -C "$DOT" config user.email keep-me
AI_MEMORY_GH=/nonexistent/gh inst
ok "install_no_gh_skips_email" '[ $RC -eq 0 ] && [ "$(git -C "$DOT" config user.email)" = keep-me ] && printf "%s\n" "$OUT" | grep -qi "user.email"'

OUT=$(env PATH=/nonexistent /bin/bash "$INST" 2>&1); RC=$?
ok "install_requires_jq" '[ $RC -eq 2 ] && printf "%s\n" "$OUT" | grep -qi jq'

# ---------------------------------------------------------------- hooks (settings.base.json)
ok "settings_base_valid_hooks_block" '[ "$(jq -r "[.hooks.SessionStart[] | .hooks[] | select(.command | contains(\"ai-memory\") and contains(\"session-start\")) | .timeout] | first" "$BASE_REAL")" = 15 ] && jq -e "[.hooks.PreToolUse[] | select(.matcher == \"Write|Edit|MultiEdit|NotebookEdit|Bash\") | select(any(.hooks[]; (.command | contains(\"ai-memory\") and contains(\"guard\")) and .timeout == 5))] | length == 1" "$BASE_REAL" >/dev/null && jq -e ".env.CLAUDE_CODE_DISABLE_ORG_MEMORY == \"1\" and (.permissions.allow | index(\"Edit(~/.dotfiles/**)\"))" "$BASE_REAL" >/dev/null && ! grep -q "/Users/" "$BASE_REAL"'
HG=$(jq -r '[.hooks.PreToolUse[].hooks[] | select(.command | contains("ai-memory")) | select(.command | contains("guard"))][0].command' "$BASE_REAL")
HS_=$(jq -r '[.hooks.SessionStart[].hooks[] | select(.command | contains("ai-memory")) | select(.command | contains("session-start"))][0].command' "$BASE_REAL")
reset; rm -rf "$HOME/Scripts"
OUT=$(printf '{}' | sh -c "$HG" 2>&1); RC=$?; g1=$RC; o1=$OUT
OUT=$(printf '{}' | sh -c "$HS_" 2>&1); RC=$?
ok "hook_wrapper_tool_missing" '[ $g1 -eq 0 ] && printf "%s\n" "$o1" | grep -qi "ai-memory missing" && [ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -qi "ai-memory missing"'
mkdir -p "$HOME/Scripts"; ln -s "$here" "$HOME/Scripts/ai-memory"
OUT=$(gj Write "$PERS/memory/x/m.md" "deploy AcmeCorp" | sh -c "$HG" 2>&1); RC=$?
ok "hook_wrapper_runs_tool_guard" '[ $RC -eq 2 ] && printf "%s\n" "$OUT" | grep -q "looks like acme content"'
mkdir -p "$HOME/Acme/code/apps"
OUT=$(printf '{"cwd":"%s"}' "$HOME/Acme/code/apps" | sh -c "$HS_" 2>&1); RC=$?
ok "hook_wrapper_runs_session_start" '[ $RC -eq 0 ] && [ "$(asm "$HOME/Acme/code/apps")" = "$STORE/memory/Acme-code-apps" ]'
rm -rf "$HOME/Scripts"

# ---------------------------------------------------------------- usage
run bogus
ok "usage_unknown_subcommand" '[ $RC -eq 2 ]'
run
ok "usage_no_args" '[ $RC -eq 2 ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
