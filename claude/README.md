# Claude Code config (stow package)

Public, behaviour-only configuration for Claude Code. This file is stow-ignored.

## Second-laptop runbook
1. Get the repo.
   - Existing clone: `git -C ~/.dotfiles pull`.
   - After a history rewrite: delete the old clone and re-clone. Never pull old history onto it.
2. Stow: `stow -d ~/.dotfiles --dotfiles --no-folding -t ~ claude scripts`. `~/Scripts` may already be a folded link into the repo; that is fine.
3. `~/Scripts/ai-memory/bin/install` before any commit. It sets the git hooks, renders settings and links the machine-local pieces.
4. `~/Scripts/claude-supervisor/bin/install`.
5. `ai-memory lint` and fix whatever it reports.

Optional: copy `~/.config/ai-private/mcp/*` across by hand if you use those MCP servers (they hold secrets and are not in the repo).

Machines with no orgs get the public config and personal memory only.

## How it works
- **Tiers.** Public config lives here and is stowed file by file into `~/.claude`. Personal memory lives in the Dropbox kb. Each org has a local store repo (`<org home>/.ai-private`) that never syncs.
- **Route.** `ai-memory route` (run at SessionStart) points each project's auto memory at the right place through `autoMemoryDirectory` in its `.claude/settings.local.json`: the org store for org projects, the kb otherwise. Repos that track that file are mirrored instead.
- **Guard.** A PreToolUse hook refuses writes of org terms outside that org's store. `ai-memory: personal` in a file marks it as not org content.
- **Gate.** `pre-commit` and `pre-push` hooks run `ai-memory scan`, and CI runs the same check, so org terms cannot reach the public repo.
- The rules are in `opencode/dot-config/opencode/rules/memory.md`, shared with OpenCode.
