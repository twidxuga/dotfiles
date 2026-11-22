#!/usr/bin/env bash
# Tests for bin/switch-over and bin/rollback. Everything runs under a fake HOME in a mktemp dir with a
# fake ~/.claude and a mini copy of the `claude` stow package: the real HOME, ~/.claude and ~/.dotfiles are
# never touched. `ps` is stubbed through PATH (so a real running claude never matters).
# shellcheck disable=SC2034,SC2088,SC2120  # variables are read inside eval'd ok() conditions
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd -P "$here" && cd ../../.. && pwd -P)
SO=$here/bin/switch-over
RB=$here/bin/rollback
tmp=$(mktemp -d)
HOME=$(cd -P "$tmp" && pwd -P)
export HOME
trap 'rm -rf "$tmp"' EXIT
unset AI_MEMORY_CONFIG SWITCH_INSTALL SWITCH_TOOL SWITCH_STOW SWITCH_ARCHIVE LEAK_TERMS LEAK_REGEXES
export CLAUDE_HOME=$HOME/.claude AI_MEMORY_PERSONAL=$HOME/kb AI_MEMORY_DOTFILES=$HOME/.dotfiles
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

command -v stow >/dev/null 2>&1 || { echo "stow is required for these tests"; exit 1; }

CH=$HOME/.claude
FD=$HOME/.dotfiles
OC=$FD/opencode/dot-config/opencode
ARCH=$HOME/Archive/ai-migration-2026-11-14
GHSTUB=$tmp/gh-stub; printf '#!/bin/sh\necho "{\\"id\\":123,\\"login\\":\\"dev\\"}"\n' >"$GHSTUB"; chmod +x "$GHSTUB"
export AI_MEMORY_GH=$GHSTUB

# ps stub: prints the content of $PSOUT (a benign list by default)
mkdir -p "$tmp/bin"
printf '#!/bin/sh\ncat "%s"\n' "$tmp/psout" >"$tmp/bin/ps"; chmod +x "$tmp/bin/ps"
PATH=$tmp/bin:$PATH
export PATH
benign_ps() {
  cat >"$tmp/psout" <<'EOF'
  100 /sbin/launchd
  200 /bin/zsh -l
  300 /home/someone/Scripts/claude-supervisor/bin/attn watch
  400 vim claude.md
  500 /usr/bin/ssh claude-host
EOF
}

world() {
  rm -rf "$CH" "$FD" "$HOME/Archive" "$HOME/.config" "$HOME/kb" "$HOME/store"
  mkdir -p "$HOME/kb" "$HOME/store/skills/gl-reports" "$HOME/store/commands"
  echo store-skill >"$HOME/store/skills/gl-reports/SKILL.md"; echo store-cmd >"$HOME/store/commands/gl-reports.md"
  # mini package
  P=$FD/claude/dot-claude
  mkdir -p "$P/skills/analyze" "$P/rules" "$P/commands" "$P/scripts" "$OC/skills/terraform-x" "$OC/rules"
  cp "$root/claude/.stow-local-ignore" "$FD/claude/"
  echo '# README stays out' >"$FD/claude/README.md"
  echo 'pkg claude md' >"$P/CLAUDE.md"
  echo '{"env":{"PKGENV":"1"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo base"}]}]}}' >"$P/settings.base.json"
  echo pkg-analyze >"$P/skills/analyze/SKILL.md"
  echo tf >"$OC/skills/terraform-x/SKILL.md"; echo gl >"$OC/rules/global.md"
  ln -s ../../../opencode/dot-config/opencode/skills/terraform-x "$P/skills/terraform-x"
  ln -s ../../../opencode/dot-config/opencode/rules/global.md "$P/rules/global.md"
  echo pkg-autodev >"$P/commands/auto-dev.md"
  printf '#!/bin/sh\necho pin\n' >"$P/scripts/pin"; chmod +x "$P/scripts/pin"
  # fake live ~/.claude
  mkdir -p "$CH/skills/analyze" "$CH/skills/synced/s" "$CH/skills/.trash" "$CH/rules" "$CH/commands" "$CH/scripts" "$CH/projects/p" "$CH/.git"
  echo 'live claude md' >"$CH/CLAUDE.md"
  echo '{"model":"opus","permissions":{"allow":["Read","Write(/opt/x/*)"]},"keepme":{"a":[1,2]}}' >"$CH/settings.json"; chmod 600 "$CH/settings.json"; cp "$CH/settings.json" "$tmp/settings.orig"
  echo live-analyze >"$CH/skills/analyze/SKILL.md"
  echo synced >"$CH/skills/synced/s/SKILL.md"
  ln -s "$OC/skills/terraform-x" "$CH/skills/terraform-x"
  ln -s "$HOME/store/skills/gl-reports" "$CH/skills/gl-reports"
  ln -s "$OC/rules/global.md" "$CH/rules/global.md"
  echo live-autodev >"$CH/commands/auto-dev.md"
  ln -s "$HOME/store/commands/gl-reports.md" "$CH/commands/gl-reports.md"
  printf '#!/bin/sh\necho pin\n' >"$CH/scripts/pin"
  echo '{}' >"$CH/projects/p/x.jsonl"
  echo 'ref: refs/heads/main' >"$CH/.git/HEAD"
  benign_ps
}

snap() {
  ( cd "$CH" && command find . ! -name '*.bak-*' ! -name 'settings.json.new' | LC_ALL=C sort | while IFS= read -r f; do
      if [ -L "$f" ]; then echo "L $f -> $(readlink "$f")"
      elif [ -d "$f" ]; then echo "D $f"
      else echo "F $f $(cksum <"$f")"; fi
    done )
}
run_so() { OUT=$("$SO" "$@" 2>&1); RC=$?; }
run_rb() { OUT=$("$RB" "$@" 2>&1); RC=$?; }
state_file() { ls -1 "$ARCH"/switch-over-*.state 2>/dev/null | LC_ALL=C sort | tail -1; }

# ---------------------------------------------------------------- dry run
world; s0=$(snap)
run_so --dry-run
ok "so_dry_run_ok" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "DRY-RUN done"'
ok "so_dry_run_lists_conflicts" 'printf "%s\n" "$OUT" | grep -q "file     .claude/CLAUDE.md" && printf "%s\n" "$OUT" | grep -q "symlink  .claude/skills/terraform-x" && printf "%s\n" "$OUT" | grep -q "symlink  .claude/rules/global.md"'
ok "so_dry_run_changes_nothing" '[ "$(snap)" = "$s0" ] && [ ! -e "$ARCH" ] && [ -d "$CH/.git" ]'
ok "so_dry_run_leaves_unrelated_out_of_conflicts" '! printf "%s\n" "$OUT" | grep -q "gl-reports" && ! printf "%s\n" "$OUT" | grep -q "synced"'

# ---------------------------------------------------------------- refuse when claude is running
cat >"$tmp/psout" <<'EOF'
  100 /sbin/launchd
 4242 /home/someone/.local/bin/claude --resume abc
 4343 /home/someone/.local/share/claude/versions/2.1.330 --agent-id x@y
 4444 node /opt/lib/claude --foo
  300 /home/someone/Scripts/claude-supervisor/bin/attn watch
EOF
run_so
ok "so_refuses_when_claude_running" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "4242" && printf "%s\n" "$OUT" | grep -q "4343" && printf "%s\n" "$OUT" | grep -q "4444" && ! printf "%s\n" "$OUT" | grep -q " 300 " && printf "%s\n" "$OUT" | grep -q "refusing"'
ok "so_refusal_changes_nothing" '[ "$(snap)" = "$s0" ] && [ -z "$(state_file)" ] && ! ls "$ARCH"/*.tgz >/dev/null 2>&1'
run_so --dry-run
ok "so_dry_run_reports_running_claude" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "would refuse"'
run_so --bogus
ok "so_usage" '[ $RC -eq 2 ]'
benign_ps

# ---------------------------------------------------------------- end to end
world; s0=$(snap)
before_skills=$(ls -1 "$CH/skills" | LC_ALL=C sort)
run_so
ok "so_ok" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "switch-over complete"'
ok "so_claude_md_is_package_link" '[ -L "$CH/CLAUDE.md" ] && [ "$CH/CLAUDE.md" -ef "$FD/claude/dot-claude/CLAUDE.md" ] && [ "$(cat "$CH/CLAUDE.md")" = "pkg claude md" ]'
ok "so_settings_is_render" '[ -f "$CH/settings.json" ] && [ ! -L "$CH/settings.json" ] && [ "$(jq -S . "$CH/settings.json")" = "$(jq -S . "$HOME/.config/ai-private/settings.rendered.json")" ] && [ "$(jq -r ".model" "$CH/settings.json")" = opus ] && [ "$(jq -r ".env.PKGENV" "$CH/settings.json")" = 1 ] && [ "$(jq -c ".keepme" "$CH/settings.json")" = "{\"a\":[1,2]}" ] && jq -e ".permissions.allow | index(\"Write(/opt/x/*)\")" "$CH/settings.json" >/dev/null'
ok "so_skill_names_equal_before" '[ "$(ls -1 "$CH/skills" | LC_ALL=C sort)" = "$before_skills" ]'
ok "so_skills_stowed_file_by_file" '[ -d "$CH/skills" ] && [ ! -L "$CH/skills" ] && [ -L "$CH/skills/analyze/SKILL.md" ] && [ "$(cat "$CH/skills/analyze/SKILL.md")" = pkg-analyze ] && [ -e "$CH/skills/terraform-x/SKILL.md" ] && [ "$CH/rules/global.md" -ef "$OC/rules/global.md" ] && [ -x "$CH/scripts/pin" ]'
ok "so_package_ignores_not_stowed" '[ ! -e "$CH/README.md" ] && [ ! -e "$CH/settings.base.json" ]'
ok "so_moved_not_deleted" '[ "$(cat "$ARCH/pre-stow/.claude/CLAUDE.md")" = "live claude md" ] && [ "$(cat "$ARCH/pre-stow/.claude/skills/analyze/SKILL.md")" = live-analyze ] && [ -L "$ARCH/pre-stow/.claude/skills/terraform-x" ] && [ "$(readlink "$ARCH/pre-stow/.claude/rules/global.md")" = "$OC/rules/global.md" ] && [ "$(cat "$ARCH/pre-stow/.claude/commands/auto-dev.md")" = live-autodev ]'
ok "so_unrelated_untouched" '[ "$(readlink "$CH/skills/gl-reports")" = "$HOME/store/skills/gl-reports" ] && [ "$(readlink "$CH/commands/gl-reports.md")" = "$HOME/store/commands/gl-reports.md" ] && [ "$(cat "$CH/skills/synced/s/SKILL.md")" = synced ] && [ -f "$CH/projects/p/x.jsonl" ]'
ok "so_git_archived_last" '[ ! -e "$CH/.git" ] && [ "$(cat "$ARCH/dot-claude-history.git/HEAD")" = "ref: refs/heads/main" ]'
ok "so_tarball_and_log" 'tar -tzf "$ARCH"/dot-claude-pre-switch-*.tgz | grep -qx ".claude/settings.json" && tar -tzf "$ARCH"/dot-claude-pre-switch-*.tgz | grep -qx ".claude/.git/HEAD" && [ "$(ls -ld "$ARCH" | cut -c1-10)" = drwx------ ] && [ "$(ls -l "$ARCH"/dot-claude-pre-switch-*.tgz | cut -c1-10)" = -rw------- ] && [ -s "$ARCH"/switch-over-*.log ] && grep -q "^done=1" "$(state_file)" && grep -q "^git_moved=1" "$(state_file)" && [ -f "$ARCH"/settings.json.pre-switch-* ]'
run_so
ok "so_second_run_is_noop" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "already switched over"'
# rollback of a complete switch-over
run_rb --dry-run
ok "rb_dry_run_after_complete" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "DRY-RUN would" && [ -L "$CH/CLAUDE.md" ] && [ ! -e "$CH/.git" ]'
cat >"$tmp/psout" <<'EOF'
 4242 /home/someone/.local/bin/claude --resume abc
EOF
run_rb
ok "rb_refuses_when_claude_running" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q 4242 && [ -L "$CH/CLAUDE.md" ]'
benign_ps
run_rb
ok "rb_ok_after_complete" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "rollback complete"'
ok "rb_restores_everything" '[ "$(snap)" = "$s0" ]'
ok "rb_settings_and_git_back" '[ "$(cat "$CH/.git/HEAD")" = "ref: refs/heads/main" ] && [ "$(jq -cS . "$CH/settings.json")" = "$(jq -cS . "$tmp/settings.orig")" ] && ls "$CH"/settings.json.bak-rollback-* >/dev/null 2>&1'
run_rb
ok "rb_twice_refused" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "already rolled back"'

# ---------------------------------------------------------------- failure after stow, then rollback
world; s0=$(snap)
printf '#!/bin/sh\necho "install: injected failure" >&2\nexit 1\n' >"$tmp/install-fail"; chmod +x "$tmp/install-fail"
SWITCH_INSTALL=$tmp/install-fail run_so
ok "so_install_failure_reported" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "FAILED: install exited non-zero" && printf "%s\n" "$OUT" | grep -q "rollback" && printf "%s\n" "$OUT" | grep -q "Nothing was deleted"'
ok "so_install_failure_leaves_git" '[ -d "$CH/.git" ] && [ -L "$CH/CLAUDE.md" ] && [ ! -e "$ARCH/dot-claude-history.git" ] && ! grep -q "^done=1" "$(state_file)" && grep -q "^stowed=1" "$(state_file)"'
s1=$(snap)
run_rb --dry-run
ok "rb_dry_run_changes_nothing" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "DRY-RUN would" && [ "$(snap)" = "$s1" ] && [ -L "$ARCH/pre-stow/.claude/skills/terraform-x" ]'
run_rb
ok "rb_after_failed_install_ok" '[ $RC -eq 0 ] && printf "%s\n" "$OUT" | grep -q "rollback complete"'
ok "rb_after_failed_install_restores" '[ "$(snap)" = "$s0" ] && [ "$(cat "$CH/CLAUDE.md")" = "live claude md" ] && [ "$(readlink "$CH/skills/terraform-x")" = "$OC/skills/terraform-x" ] && [ "$(cat "$CH/skills/analyze/SKILL.md")" = live-analyze ]'
ok "rb_explicit_state_arg_missing" '"$RB" "$tmp/nope.state" >/dev/null 2>&1; [ $? -eq 1 ]'

# ---------------------------------------------------------------- verification failure keeps .git
world
printf '#!/bin/sh\nrm -rf "$HOME/.claude/skills/synced"\nexit 0\n' >"$tmp/install-bad"; chmod +x "$tmp/install-bad"
SWITCH_INSTALL=$tmp/install-bad run_so
ok "so_verify_failure_keeps_git" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "FAIL skill names differ" && printf "%s\n" "$OUT" | grep -q "verification failed" && [ -d "$CH/.git" ] && [ ! -e "$ARCH/dot-claude-history.git" ]'

# ---------------------------------------------------------------- unexpected conflict aborts before any move
world
rm -f "$CH/commands/auto-dev.md"; mkdir -p "$CH/commands/auto-dev.md"; echo x >"$CH/commands/auto-dev.md/inner"
s0=$(snap)
run_so
ok "so_directory_conflict_aborts" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -qE "REFUSE .claude/commands/auto-dev.md|unexpected conflict kind|stow -n failed" && [ "$(snap)" = "$s0" ] && [ ! -e "$ARCH/pre-stow" ] && [ -d "$CH/.git" ] && [ "$(cat "$CH/CLAUDE.md")" = "live claude md" ]'

# ---------------------------------------------------------------- pre-check problems
world
rm -rf "$FD/claude/dot-claude"
run_so
ok "so_missing_package_refuses" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "package dir"'
world
mkdir -p "$ARCH"; mkdir "$ARCH/dot-claude-history.git"
run_so
ok "so_existing_git_archive_refuses" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "already exists" && [ "$(cat "$CH/CLAUDE.md")" = "live claude md" ] && [ -d "$CH/.git" ]'
world
rm -rf "$ARCH"
run_rb
ok "rb_without_state_refuses" '[ $RC -eq 1 ] && printf "%s\n" "$OUT" | grep -q "no state file"'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
