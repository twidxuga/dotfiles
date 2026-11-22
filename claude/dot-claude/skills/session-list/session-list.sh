#!/usr/bin/env bash
# session-list.sh — List Claude Code sessions across all projects
# Usage: session-list.sh [project-filter] [--active] [--all] [--limit N]
set -eu

CLAUDE_DIR="${HOME}/.claude"
LIMIT=5
FILTER=""
ACTIVE_ONLY=false
SHOW_ALL=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --limit|-n) LIMIT="$2"; shift 2 ;;
    --active) ACTIVE_ONLY=true; shift ;;
    --all) SHOW_ALL=true; LIMIT=20; shift ;;
    *) FILTER="$1"; shift ;;
  esac
done

# --- Active sessions ---
echo "ACTIVE:"
for f in "${CLAUDE_DIR}/sessions/"*.json; do
  [ -f "$f" ] || continue
  jq -r '"  " + (.pid | tostring) + "  " + .sessionId[0:12] + "  " + (.name // "-") + "  " + .cwd' "$f" 2>/dev/null
done

[ "$ACTIVE_ONLY" = true ] && exit 0

# --- Recent indexed sessions ---
echo ""
echo "RECENT (last ${LIMIT}):"
{
  for idx in "${CLAUDE_DIR}/projects/"*/sessions-index.json; do
    [ -f "$idx" ] || continue
    project_name=$(basename "$(dirname "$idx")")
    [ -n "$FILTER" ] && [[ "$project_name" != *"$FILTER"* ]] && continue
    jq -r '.entries[]? | "  " + .sessionId[0:12] + "  " + (.messageCount | tostring) + "msg  " + (.modified // "?" | .[0:10]) + "  " + ((.firstPrompt // "") | gsub("[\\n\\r\\t]"; " ") | .[0:50])' "$idx" 2>/dev/null
  done
} | sort -t' ' -k5 -r | head -"$LIMIT"

# --- Global transcripts (only with --all) ---
if [ "$SHOW_ALL" = true ]; then
  echo ""
  echo "TRANSCRIPTS (last ${LIMIT}):"
  ls -t "${CLAUDE_DIR}/transcripts/"*.jsonl 2>/dev/null | head -"$LIMIT" | while read -r f; do
    fname=$(basename "$f" .jsonl)
    mod=$(stat -f "%Sm" -t "%Y-%m-%d %H:%M" "$f" 2>/dev/null || echo "?")
    lines=$(wc -l < "$f" 2>/dev/null | tr -d ' ')
    echo "  ${fname}  ${mod}  ${lines}lines"
  done
fi
