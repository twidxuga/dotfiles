---
name: evolve
description: Self-improvement loop for opencode configuration. Analyzes session history, queues candidate learnings, lints them, promotes high-confidence rules, and tracks rule effectiveness via Reflexion-style feedback. Use when you want the agent setup to learn from accumulated experience.
---

# Evolve Skill v2 — Configuration Self-Improvement with Feedback Loop

You are running the **evolve loop**: a structured capture → queue → lint → promote → measure pipeline that improves the opencode agent configuration based on real session data.

This is v2. The big differences from v1:
1. Candidates go to a **queue** first; promotion is a separate, evidence-gated step
2. **Sensitivity classification** uses a maintained term list + regex pack (not hardcoded grep)
3. **Reflexion feedback loop**: every promoted rule gets a `rule_id` and we measure whether the symptom recurs
4. **Detection beyond keywords**: tool-failure mining, repeated-question detection, runtime-discovery extraction
5. **Better scoring**: includes reversibility, effort, and blast radius
6. **Routed logs**: org findings to the org store, personal findings to the kb, never to the public tree

## CRITICAL: Public vs Private File Routing

`~/.config/opencode/` is published to a **public GitHub repository**. NEVER write content there that names the user's employer, internal hostnames, AWS profiles, internal repo paths, internal namespaces, or any other private detail.

**Two private tiers, neither is ever pushed:**
- **Personal kb** at `~/Documents/QuickAccess/kb/ai-agents/` (Dropbox-synced): personal facts only.
- **Org stores**, one local git repo per org, found with `ai-memory orgs` (`<name><TAB><store>`): anything naming an employer or client, its people, customers, infra or repos goes to `<store>/kb/<topic>.md`.

Behaviour rules (how the agent should work, naming nothing private) stay in the public tree.

### Preflight (STOP, never fail open)

Run this before every other step, in every mode:

```bash
if [ -f ~/.config/ai-private/orgs ]; then
  command -v ai-memory >/dev/null 2>&1 || [ -x ~/Scripts/ai-memory/bin/ai-memory ] || { echo "STOP: ai-memory unavailable"; exit 1; }
  [ -n "$(ai-memory terms --plain 2>/dev/null)" ] || { echo "STOP: ai-memory returned no terms"; exit 1; }
fi
```

(Use `~/Scripts/ai-memory/bin/ai-memory` when it is not on `PATH`.) On a machine that has `~/.config/ai-private/orgs`, if `ai-memory` is missing or `ai-memory terms --plain` returns nothing, **STOP and report to the user**. Do not fall back to a built-in term list, do not continue with the classifier skipped, and do not write anything. A machine without that file has no orgs; there the classifier has no terms to apply and every finding that names a person, employer or host is treated as unknown (default-private, personal kb).

### Sensitivity Classifier (apply to EVERY finding AND its evidence)

Run all THREE checks before deciding public vs private:

1. **Term match** — grep proposed content against the output of `ai-memory terms --plain` (case-insensitive substring). Any hit → org store.
2. **Regex match** — grep proposed content against the output of `ai-memory terms --regex`. Any hit → org store.
3. **Provenance check** — if the source session referenced any private file, or any session read pulled content from an org store, `~/Documents/QuickAccess/` or internal repo paths, the finding is sensitive **by association**, even if the proposed text looks generic.

Destination once private: org facts → `<store>/kb/<topic>.md` (store from `ai-memory orgs`; when unsure which org, or unsure whether it is org content, use the org store); personal facts → the personal kb. After writing, run `ai-memory check <file>` on every file written; any finding means the content is in the wrong tier, so fix it before finishing.

**Default-private** when any uncertainty remains. Move to public only when all three checks pass AND the content describes generic tools/CLIs/Anthropic/Slack/MCP behaviour with no inferred internal context.

The term lists live in each org store's `terms/` and are merged by `ai-memory`; `/evolve` adds new terms to the right store's `terms/PRIVATE-TERMS.txt` when it discovers them.

## What You Are Improving

### Public files (in `~/.config/opencode/`, published)
| File | Purpose | When to update |
|------|---------|----------------|
| `AGENTS.md` | Global system prompt | Generic stack patterns, workflow preferences |
| `rules/global.md` | Always-active rules | Generic anti-patterns, generic CLI rules |
| `rules/terraform.md` | Terraform rules | Generic HCL patterns |
| `opencode.json` | Core config | Model, watcher, generic agents, permission policies |
| `oh-my-openagent.json` | Agent framework | Generic concurrency/timeout tuning |
| `commands/*.json` | Slash commands | Generic reusable workflows |
| `skills/*/SKILL.md` | Agent skills | Generic skill instructions |
| `agent/*.md` | Agent definitions | Generic specialist prompts |

### Personal files (in `~/Documents/QuickAccess/kb/ai-agents/`, off-repo)
| File | Purpose |
|------|---------|
| `AGENTS.md` | Personal TOC |
| `EVOLUTION_LOG.md` | Evolve history for personal findings |
| `QUICKACCESS-INDEX.md` | Index of `~/Documents/QuickAccess/` (personal rows) |
| `QUEUE.jsonl` | Personal candidate learnings awaiting promotion (one event per line) |
| `evolve-runs/` | Run manifests |

### Org files (in `<store>/kb/`, store from `ai-memory orgs`, off-repo, local git)
| File | Purpose |
|------|---------|
| `<topic>.md` | Org facts; add a row to the topic table in `<store>/CLAUDE.md` |
| `rules-<topic>.md` | Internal org rules (e.g. Terraform) |
| `EVOLUTION_LOG.org.md` | Evolve history for org findings |
| `QUEUE.org.jsonl` | Org candidate learnings |
| `RULES-INDEX.jsonl` | Per-rule telemetry: created/cited/recurred/validated/demoted |
| `quickaccess-index.org.md` | Org rows of the QuickAccess index |
| `../terms/PRIVATE-TERMS.txt`, `../terms/SENSITIVITY-REGEX.txt` | Term list and regex pack feeding `ai-memory terms` |

---

## Phase 0 — Regression Check (run FIRST on every `/evolve`)

Before doing anything else, scan public files for any sensitive strings that may have leaked since last run:

Run the Preflight first (it STOPS when `ai-memory` is unavailable or returns no terms). Then:

```bash
# 0a. Terms (case-insensitive substring) and 0b. regexes, over the public files.
# `ai-memory terms` already drops comments and blank lines.
FILES=$(ls ~/.config/opencode/AGENTS.md ~/.config/opencode/rules/*.md \
  ~/.config/opencode/skills/evolve/SKILL.md ~/.config/opencode/commands/*.json \
  ~/.config/opencode/command/*.md ~/.config/opencode/agent/*.md \
  ~/.config/opencode/opencode.json ~/.config/opencode/oh-my-openagent.json 2>/dev/null)
ai-memory terms --plain | grep -inFf /dev/stdin $FILES 2>/dev/null
ai-memory terms --regex | grep -nEf /dev/stdin $FILES 2>/dev/null
# 0c. The gate itself
ai-memory scan --all --repo ~/.dotfiles
```

If anything matches: **report to user and STOP**. Resolution choices:
- Move the line to the org store (`<store>/kb/`) and replace it with a pointer
- Accept and add the term to an allowlist (rare)
- Strip the line entirely

Never auto-fix regressions — user decides.

---

## Phase 1 — Session Analysis (parallel)

Run 1a-1d in PARALLEL; they're independent.

### 1a. Recent sessions
```
session_list(limit=20, from_date="<2 weeks ago>")
```
Read each session with >4 messages:
```
session_read(session_id="...", include_todos=true)
```

### 1b. Keyword pattern search
```
session_search(query="don't", limit=20)        # corrections
session_search(query="no, ", limit=20)         # corrections
session_search(query="wrong", limit=20)
session_search(query="instead", limit=20)
session_search(query="actually", limit=20)
session_search(query="never", limit=20)
session_search(query="always", limit=20)
session_search(query="remember", limit=20)
session_search(query="fail", limit=20)         # NEW v2: tool-failure mining
session_search(query="timeout", limit=20)      # NEW v2
session_search(query="error", limit=30)
```

### 1c. opencode-mem memories
```bash
for db in ~/.opencode-mem/data/projects/project_*_shard_0.db; do
  sqlite3 "$db" "SELECT content, created_at FROM memories ORDER BY created_at DESC LIMIT 30;"
done
```

### 1d. Beyond-keyword detection (NEW in v2)

Look for these patterns in the session transcripts you read in 1a:
- **Tool-failure clusters**: same tool failed 3+ times in one session → tool-usage rule gap or agent prompt issue
- **Repeated identical questions across sessions**: agent re-discovered the same thing → missing context in AGENTS.md
- **Runtime discoveries**: agent had to `grep` / `read` to find something basic (file path, config name) → candidate for AGENTS.md
- **Oracle misuse**: oracle was called for a trivial task, or NOT called for a hard one → oracle-invocation rule
- **Model-selection mistakes**: expensive model used for trivial work, or vice versa
- **Overfitting signals**: a rule from a previous evolve was cited but contradicted by the user → demote candidate

---

## Phase 2 — Pattern Classification

For each finding, decide:

### A. Category (extended in v2)

| Category | Signal |
|----------|--------|
| `correction` | User said no/don't/wrong/actually |
| `friction` | Same task done manually 3+ times |
| `missing-context` | Agent had to discover at runtime; same question across sessions |
| `config-bug` | Something broke due to config |
| `missing-agent` | Task needed specialist that doesn't exist |
| `outdated-rule` | Rule contradicts actual practice |
| `outdated-context` | Codebase moved on; rule references nonexistent files |
| `skill-gap` | Skill instructions wrong or incomplete |
| `pattern` | Recurring workflow → command candidate |
| `tool-failure-pattern` | Same tool fails repeatedly → tool-usage rule |
| `model-selection-mistake` | Wrong model tier picked |
| `oracle-mis-invocation` | Oracle over- or under-used |
| `overfitting` | Existing rule too narrow/specific |
| `privacy-leak` | Sensitive content found in public files |

### B. Sensitivity (run all 3 checks from the top of this skill)
`public` | `private` | `unknown` (default-private)

### C. Source provenance
Record source session IDs and a short evidence quote (≤200 chars).

---

## Phase 3 — Scoring v2

For each finding, score five dimensions (1-5):
- **Impact** — how much does this improve future sessions?
- **Confidence** — how certain is this the right change?
- **Reversibility** — how easy to undo if wrong? (5 = trivial, 1 = breaks many things)
- **Risk** — likelihood of breaking something else (5 = high, 1 = none)
- **Effort** — implementation cost (5 = many file changes, 1 = one-line)
- **BlastRadius** — how many things this affects (5 = global, 1 = isolated)

**Value = (Impact × Confidence × Reversibility) / (Risk × Effort × BlastRadius)**

Decision matrix:
| Value | Action |
|-------|--------|
| `> 4` | **Apply now** (auto-write to public/private file) |
| `> 1` | **Queue** in `QUEUE.jsonl` for next-run review |
| `<= 1` | Skip — log as "skipped" with reason |

Special cases:
- Any `privacy-leak` category → **apply now** regardless of score (privacy is urgent)
- Any `outdated-rule` or `outdated-context` → **queue**, never auto-delete
- Any `overfitting` → **queue** with proposed rewrite

---

## Phase 4 — Apply or Queue

### Auto-apply category (score > 4, low blast-radius)

| Change type | Auto-apply? |
|-------------|-------------|
| Additive rule (new bullet in existing section) | ✅ Yes |
| New log entry | ✅ Yes |
| `QUICKACCESS-INDEX.md` row addition | ✅ Yes |
| `watcher.ignore` addition | ✅ Yes |
| Append to an org-store topic file (`<store>/kb/*.md`) or a personal kb file | ✅ Yes |
| New `terms/PRIVATE-TERMS.txt` entry in an org store | ✅ Yes |
| `QUEUE.jsonl` append | ✅ Yes |

### Approval-required category (always queue with notification)

| Change type | Why approval |
|-------------|--------------|
| Delete or rewrite any existing rule | Reversibility risk |
| `opencode.json` structural change (plugin, mcp, provider) | Global blast radius |
| Model/provider switch | Cost implications |
| New slash command | New surface area |
| New skill or new agent file | New behaviour |
| Any change with sensitivity=unknown | Privacy risk |
| Any `overfitting` rewrite | Could break workflow that depends on current rule |

### Diff-before-write rule
Always print the diff (old vs new) before writing. For org-store and kb files, the diff is shown in the run log.

### Writing a rule (with rule_id tracking)

When writing a new rule to `rules/*.md` (public) or to a kb / org-store file:
1. Generate `rule_id` = `r` + 6 random hex chars (e.g. `r3a7f1c`)
2. Add an HTML-comment with the rule_id at the end of the line: `<!-- rule:r3a7f1c -->`
   - Example: `- Never set temperature on extended-thinking agents <!-- rule:r3a7f1c -->`
3. Append a `created` event to the `RULES-INDEX.jsonl` of the tier the rule was written to (`<store>/kb/RULES-INDEX.jsonl` for org rules; the kb's for personal ones; public rules are tracked in the store of the org whose session produced them, or the kb):
```json
{"ts":"2026-05-15T20:00:00Z","rule_id":"r3a7f1c","event":"created","source_session_id":"ses_xxx","file":"~/.config/opencode/rules/global.md","line":99,"evidence_quote":"...","category":"correction"}
```

### Queueing a candidate

Append one line to `<store>/kb/QUEUE.org.jsonl` (org candidates) or `~/Documents/QuickAccess/kb/ai-agents/QUEUE.jsonl` (personal candidates):
```json
{"id":"q3a7f1c","ts":"2026-05-15T20:00:00Z","source_session_ids":["ses_xxx"],"evidence_quote":"...","category":"correction","summary":"...","confidence":3,"recurrence_count":1,"sensitivity":"private","proposed_target_file":"<store>/kb/<topic>.md","status":"pending","notes":"score 1.8 < apply threshold; recheck next run"}
```

---

## Phase 5 — Routed Log

Append ONE entry per run, per tier that has findings. **Never write an evolve log into the public `~/.config/opencode/` tree** (no `EVOLUTION_LOG.md` there).

- **Personal findings** → `~/Documents/QuickAccess/kb/ai-agents/EVOLUTION_LOG.md`
- **Org findings** → `<store>/kb/EVOLUTION_LOG.org.md` (store from `ai-memory orgs`)
- Run `ai-memory check` on the file afterwards. A hit in the personal log means that `##` section belongs in the org log.

Each log uses this top-level structure:

```markdown
## YYYY-MM-DD — Evolution Run [v2]

### Sessions Analysed
- N sessions; date range; brief patterns

### Applied (Public rules)
- `rules/global.md` rule:r3a7f1c → "<summary>" (Value=4.5)

### Applied (Private — kb or org store)
- `kb/ai-agents/auth.md` rule:r5b8d2e → "<summary>" (Value=6.0)

### Queued
- q3a7f1c "<summary>" Value=1.8 → recheck if recurrence ≥ 3

### Validated rules (recurrence dropped after promotion)
- r5b8d2e: 4 prior recurrences → 0 in last 2 weeks → marked validated

### Demoted rules (no impact / contradicted)
- r9f4a1c: rule cited 0 times, symptom still recurring → demoted to QUEUE

### Skipped (low value)
- "<finding>" Value=0.6 reason: blast-radius too high

### Privacy regressions (Phase 0)
- None [or: list with action taken]

### Next focus
- Watch for: ...
```

---

## Phase 6 — Index + Telemetry Maintenance

### 6a. RULES-INDEX feedback loop (Reflexion)

For every existing `rule_id` from previous runs:
1. Search session transcripts for the rule's symptom (evidence quote from the `created` event)
2. Count recurrences in sessions AFTER the `created` timestamp
3. Search session transcripts for the rule itself being cited (the agent quoting / following it)
4. Update events:
   - `validated` if symptom recurrence dropped to ≤1 in the last N sessions AND citations > 0
   - `cited` if rule was followed (with session ID)
   - `recurrence_detected` if symptom recurred despite rule existing
   - `stale` if symptom hasn't recurred in 6+ months AND rule never cited
   - `demoted` if recurred 3+ times despite rule (move back to QUEUE with notes)

### 6b. QUICKACCESS-INDEX.md (incremental)

Don't rebuild from scratch. Rows whose summary names an org (`ai-memory check` flags them) go to `<store>/kb/quickaccess-index.org.md`; the rest stay in `QUICKACCESS-INDEX.md`. Cache mtime+size per file in a sidecar `~/Documents/QuickAccess/kb/ai-agents/.qa-index-cache.json` keyed by absolute path with `{mtime, size, summary}` per entry.

For each file in `~/Documents/QuickAccess/`:
- If mtime+size unchanged → skip
- If new → read first 3 lines, generate one-line summary, add row, update cache
- If missing → mark as "removed (verify with user)" in index, do NOT delete entry

Cache example schema (one entry per file, keyed by path):
```
{"<file-path>": {"mtime": "...", "size": 12345, "summary": "..."}}
```

Full rebuild monthly (record date in `QUICKACCESS-INDEX.md`).

### 6c. Term list maintenance (`<store>/terms/PRIVATE-TERMS.txt`)

If Phase 0 caught a sensitive string that ISN'T in `ai-memory terms --plain`:

- **Normal mode**: auto-add if the string matches an existing regex from `ai-memory terms --regex` (clearly sensitive); otherwise propose to user and wait for confirmation.
- **`--dry-run` mode**: never write. Print the candidate term, the matching regex (if any), and the proposed action. Output goes to the dry-run summary at end of run, not silently dropped.

---

## Modes / Arguments

| `$ARGUMENTS` | Behaviour |
|--------------|-----------|
| (empty) | Full pipeline: Phase 0 → 6 |
| `--dry-run` | Run all phases; print diffs; write nothing |
| `--promote` | Skip Phase 1-3; review QUEUE; promote items with `recurrence_count ≥ 3` or `confidence ≥ 4` |
| `--reject <id>` | Mark queue entry `id` as `status:rejected` |
| `--focus=rules` | Only update rules files |
| `--focus=agents` | Only update AGENTS.md (public + private topic files) |
| `--focus=skills` | Only update skills |
| `--focus=commands` | Only update commands |
| `--focus=opencode` | Only analyse opencode.json |
| `--focus=index` | Only run Phase 6b (incremental index) |
| `--focus=privacy` | Only run Phase 0 |
| `--review-queue` | List queued items + their stats; no writes |
| `--validate-rules` | Only run Phase 6a (Reflexion loop); no new findings |
| `--rebuild-index` | Force full QUICKACCESS-INDEX rebuild |
| `--since=YYYY-MM-DD` | Limit Phase 1 to sessions after this date |
| `--session=<id>` | Only analyse one session |

These ARE valid stop points. Don't continue past them.

---

## Safety Constraints

- **Never commit** changes to git
- **Never delete** existing rules without explicit user approval (demote/queue instead)
- **Never delete or rename** files under `~/Documents/QuickAccess/`
- **Never modify** `opencode.json`, `opencode-mem.jsonc`, or `oh-my-openagent.json` without showing full diff
- **Never touch** `plugin` array or `mcp` block in `opencode.json` without explicit user approval
- **Never write company-identifying content into `~/.config/opencode/`** — org content goes to `<store>/kb/`, personal content to the kb
- **STOP, never fail open**, when `ai-memory` is unavailable or returns no terms on a machine with `~/.config/ai-private/orgs`
- **Always** read the file before editing
- **Always** show the diff
- **Stop and ask** on contradictions between sessions

## Verbose vs structured output

End-of-run: produce BOTH
- Long markdown summary (for human) → appended to the routed log(s)
- Compact JSON manifest (for diffing/automation) → `~/Documents/QuickAccess/kb/ai-agents/evolve-runs/<date>.json` (org runs: `<store>/kb/evolve-runs/<date>.json`) with: `{run_id, ts, mode, findings, applied, queued, skipped, validated, demoted, sensitivity_counts}`
