#!/usr/bin/env bash
# Tests for bin/ai-memory. Everything runs under a fake HOME in a mktemp dir: no real
# HOME, ~/.claude, kb, org store or tmux server is touched.
# shellcheck disable=SC2034,SC2088  # variables are read inside eval'd ok() conditions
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

# ---------------------------------------------------------------- link
mk_mem() { mkdir -p "$CLAUDE_HOME/projects/$1/memory"; }
SLUG_P=$(slug "$HOME/Developer/foo")
SLUG_O=$(slug "$HOME/Acme/code/apps")

reset; mkdir -p "$HOME/Developer/foo" "$HOME/Acme/code/apps"
mk_mem "$SLUG_P"; mk_mem "$SLUG_O"
run link
ok "link_creates_symlink" '[ $RC -eq 0 ] && [ -L "$CLAUDE_HOME/projects/$SLUG_P/memory" ] && [ -d "$PERS/memory/Developer-foo" ] && [ "$(cd -P "$CLAUDE_HOME/projects/$SLUG_P/memory" && pwd -P)" = "$(cd -P "$PERS/memory/Developer-foo" && pwd -P)" ] && [ -L "$CLAUDE_HOME/projects/$SLUG_O/memory" ] && [ -d "$STORE/memory/Acme-code-apps" ]'
run link
ok "link_idempotent" '[ $RC -eq 0 ] && [ -z "$OUT" ] && [ -L "$CLAUDE_HOME/projects/$SLUG_P/memory" ]'

reset; mkdir -p "$HOME/Developer/foo"
M=$CLAUDE_HOME/projects/$SLUG_P/memory; T=$PERS/memory/Developer-foo
mk_mem "$SLUG_P"; mkdir -p "$T"
echo uniq >"$M/a.md"; echo same >"$M/b.md"; echo mine >"$M/c.md"
echo same >"$T/b.md"; echo theirs >"$T/c.md"
run link
n=$(ls "$T" | wc -l | tr -d ' ')
ok "link_merges_existing_dir" '[ $RC -eq 0 ] && [ -L "$M" ] && [ "$n" -eq 4 ] && grep -q uniq "$T/a.md" && grep -q theirs "$T/c.md" && cat "$T"/c.from-*.md | grep -q mine'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
echo "AcmeCorp runbook" >"$M/deploy.md"; echo "just notes" >"$M/ok.md"
run link
ok "link_diverts_org_file" '[ $RC -eq 0 ] && [ -f "$STORE/kb/deploy.md" ] && [ -f "$T/ok.md" ] && [ ! -e "$T/deploy.md" ] && [ ! -e "$STORE/memory/Developer-foo/deploy.md" ] && grep -qF "kb/deploy.md" "$STORE/CLAUDE.md"'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
printf -- '- [Clean](ok.md) - fine\n- [Runbook](ok.md) - AcmeCorp deploy notes\n' >"$M/MEMORY.md"; echo notes >"$M/ok.md"
run link
ok "link_diverts_index_line_not_file" '[ $RC -eq 0 ] && grep -q Clean "$T/MEMORY.md" && ! grep -q AcmeCorp "$T/MEMORY.md" && grep -q AcmeCorp "$STORE/kb/memory-index.md" && [ -f "$T/ok.md" ]'

reset; mkdir -p "$HOME/Developer/foo"
mk_mem -nowhere-x; echo keep >"$CLAUDE_HOME/projects/-nowhere-x/memory/f.md"
run link
ok "link_unknown_slug_untouched" '[ $RC -eq 0 ] && [ ! -L "$CLAUDE_HOME/projects/-nowhere-x/memory" ] && [ -f "$CLAUDE_HOME/projects/-nowhere-x/memory/f.md" ] && printf "%s\n" "$OUT" | grep -q "unknown.*-nowhere-x"'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"; echo x >"$M/a.md"
run link --dry-run
ok "link_dry_run" '[ $RC -eq 0 ] && [ ! -L "$M" ] && [ -f "$M/a.md" ] && [ ! -e "$T" ] && printf "%s\n" "$OUT" | grep -qi would'

reset
mk_mem -Users-dev--claude; mk_mem -home-dev--claude; echo m >"$CLAUDE_HOME/projects/-home-dev--claude/memory/x.md"
run link
ok "link_linux_home_shares_dirs" '[ $RC -eq 0 ] && [ -L "$CLAUDE_HOME/projects/-Users-dev--claude/memory" ] && [ -L "$CLAUDE_HOME/projects/-home-dev--claude/memory" ] && [ -f "$CLAUDE_HOME/projects/-Users-dev--claude/memory/x.md" ] && [ -f "$PERS/memory/-claude/x.md" ]'

reset; mkdir -p "$HOME/Acme/code/apps"
run link --cwd "$HOME/Acme/code/apps"
ok "link_cwd_precreates" '[ $RC -eq 0 ] && [ -L "$CLAUDE_HOME/projects/$SLUG_O/memory" ] && [ -d "$STORE/memory/Acme-code-apps" ]'

reset; mkdir -p "$HOME/Acme/code/apps"
runin "{\"cwd\":\"$HOME/Acme/code/apps\",\"hook_event_name\":\"SessionStart\"}" link --quiet --cwd-from-stdin
ok "link_cwd_from_stdin" '[ $RC -eq 0 ] && [ -z "$OUT" ] && [ -L "$CLAUDE_HOME/projects/$SLUG_O/memory" ]'

reset; mkdir -p "$HOME/Developer/repo/a/b"; git -C "$HOME/Developer/repo" init -q
run link --cwd "$HOME/Developer/repo/a/b"
ok "link_cwd_subdir_uses_repo_root" '[ $RC -eq 0 ] && [ -L "$CLAUDE_HOME/projects/$(slug "$HOME/Developer/repo")/memory" ] && [ ! -e "$CLAUDE_HOME/projects/$(slug "$HOME/Developer/repo/a/b")" ]'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
mkdir -p "$M/.omc"; echo s >"$M/.omc/state"; echo d >"$M/.DS_Store"; echo n >"$M/n.md"
run link
ok "link_skips_dotdirs" '[ $RC -eq 0 ] && [ ! -L "$M" ] && [ -f "$M/.omc/state" ] && [ -f "$M/.DS_Store" ] && [ -f "$T/n.md" ] && [ ! -e "$T/.omc" ] && printf "%s\n" "$OUT" | grep -q "not linked"'

reset; mkdir -p "$HOME/Developer/foo"; mk_mem "$SLUG_P"
for i in 1 2 3 4 5 6; do echo "f$i" >"$M/f$i.md"; done
( "$AM" link >/dev/null 2>&1; echo $? >"$tmp/rc1" ) &
( "$AM" link >/dev/null 2>&1; echo $? >"$tmp/rc2" ) &
wait
ok "link_concurrent_two_runs" '[ "$(cat "$tmp/rc1")" = 0 ] && [ "$(cat "$tmp/rc2")" = 0 ] && [ -L "$M" ] && [ "$(ls "$T" | wc -l | tr -d " ")" -eq 6 ] && [ ! -e "$CLAUDE_HOME/.ai-memory.lock" ]'
mkdir "$CLAUDE_HOME/.ai-memory.lock"; echo 999999 >"$CLAUDE_HOME/.ai-memory.lock/pid"
rm -f "$M"; mk_mem "$SLUG_P"; echo z >"$M/z.md"
run link
ok "link_stale_lock_cleaned" '[ $RC -eq 0 ] && [ -L "$M" ] && [ ! -e "$CLAUDE_HOME/.ai-memory.lock" ]'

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
gw "$PERS/memory/x/acme-2-dev.md" "clean body"
ok "guard_term_in_path" '[ $RC -eq 2 ]'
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
ok "lint_unlinked_memory_dir" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^unlinked $SLUG_P"'
rm -rf "$CLAUDE_HOME/projects/$SLUG_P/memory"; mkdir -p "$PERS/memory/-other"; ln -s "$PERS/memory/-other" "$CLAUDE_HOME/projects/$SLUG_P/memory"
run lint
ok "lint_wrong_link" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "^wrong-link $SLUG_P"'
rm -rf "$CLAUDE_HOME/projects/$SLUG_P"; rmdir "$PERS/memory/-other"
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

# ---------------------------------------------------------------- session-start
reset; mkdir -p "$HOME/Acme/code/apps"
mkdir -p "$PERS/memory/-p"; echo x >"$PERS/memory/-p/lonely.md"; printf -- '- [x](x.md)\n' >"$PERS/memory/-p/MEMORY.md"
runin "{\"cwd\":\"$HOME/Acme/code/apps\"}" session-start
ok "session_start_links_then_lints" '[ $RC -eq 0 ] && [ -L "$CLAUDE_HOME/projects/$SLUG_O/memory" ] && printf "%s\n" "$OUT" | grep -q "^ai-memory: [0-9]* findings, run ai-memory lint$"'
runin 'garbage' session-start
ok "session_start_never_fails" '[ $RC -eq 0 ]'

# ---------------------------------------------------------------- usage
run bogus
ok "usage_unknown_subcommand" '[ $RC -eq 2 ]'
run
ok "usage_no_args" '[ $RC -eq 2 ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
