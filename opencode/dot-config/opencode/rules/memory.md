# Memory Rules

## Tiers
| Tier | Where | Syncs to |
|---|---|---|
| Public config (behaviour only) | `~/.dotfiles` (stowed into `~/.claude`, `~/.config/opencode`, `~/Scripts`) | GitHub, public |
| Personal memory | the Dropbox kb `~/Library/CloudStorage/Dropbox/QuickAccess/kb/ai-agents` | your laptops |
| Org memory and config | one local git repo per org, `<org home>/.ai-private` (the "store") | nowhere |

## Route by content
- Anything naming an employer or client, its people, customers, infra or repos belongs to that org's store, wherever the session runs. Find it with `ai-memory orgs` and `ai-memory classify <dir>`.
  - In that org's project, auto memory already lands in the store: `ai-memory route` sets `autoMemoryDirectory` in the project's `.claude/settings.local.json`. Repos that track that file use mirror mode: the default dir stays live and is copied to the store.
  - Elsewhere, write `<store>/kb/<topic>.md` and add a row to `<store>/CLAUDE.md`.
  - Plans and specs go to `<store>/docs/` or the kb, never a `docs/` in the cwd.
- When unsure, use the org store.
- Public files hold behaviour and config only: no org, client, people, infra or repo facts.
- Routing happens at SessionStart. A first session in a new project writes to the default `~/.claude/projects/<slug>/memory` until the next SessionStart moves it.

## Memory format
- One fact per file, with frontmatter `name`, `description`, `metadata.type`.
- Update an existing file before creating one; keep `MEMORY.md` in step (one line per file); link with `[[name]]`.
- A `*conflicted copy*` file: merge it into the original by hand, then delete the copy.
- A note that routes work to a named session ("session X owns Y") goes stale when that session ends. Before acting on one, check the session is live (`kbpool show X`); if it ended, tell the user and update the note.

## Guard and the personal marker
- The Claude Code `guard` hook refuses a write that matches an org term outside that org's store. The message names the org and where to write instead.
- If the content is not org content, add the line `ai-memory: personal` to the file (or command) and retry. `scan` ignores files with the marker; do not use it to dodge a real org fact.
- OpenCode has no guard: run `ai-memory check FILE` before writing to the kb or `~/.dotfiles`; findings are `file:line rule`.

## Lint
A SessionStart line `ai-memory: N findings, run ai-memory lint` means run `ai-memory lint` and fix each finding (unrouted dir, conflicted copy, index mismatch, settings drift, incomplete org). Also run it after bulk edits.

## Adding an org
1. Create `<org home>/.ai-private` with `CLAUDE.md`, `kb/`, `memory/`, `docs/`, `config/`, `terms/`; `git init`.
2. Add `terms/PRIVATE-TERMS.txt` (literals), `terms/SENSITIVITY-REGEX.txt` (regexes), `terms/domains.txt`, and `paths.list` (project globs).
3. Add the line `<name> <store path>` to `~/.config/ai-private/orgs`.
4. Run `~/Scripts/ai-memory/bin/install`.
