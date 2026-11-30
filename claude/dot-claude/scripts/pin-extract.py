#!/usr/bin/env python3
"""Print the Nth-latest turn of a Claude Code transcript as markdown.

usage: pin-extract.py TRANSCRIPT.jsonl [N]   (N=0 latest turn, 1 the one before, ...)

A "turn" starts at a real user prompt (origin.kind == "human", or a <command-name>
slash-command entry) and runs until the next one. The output holds the prompt
itself and everything after it, in order: Claude's text, thinking, tool calls and
their results, and other messages that arrived mid-turn (task notifications,
teammate messages). Each message gets its own heading and a horizontal rule
between messages. Hook injections and other attachments are left out. Turns
started by /pin and turns with no assistant output (e.g. /model) are skipped.
Only the active branch (parentUuid chain from the last entry) is used, so
/rewind'ed branches are ignored. The chain is followed across compactions (a
compact_boundary's logicalParentUuid), so a turn that triggered an auto-compact is
still found; the compaction summary itself is left out.
"""
import json
import re
import sys
from datetime import datetime

MAX_INPUT_LINES = 20     # tool-call input shown per call
MAX_RESULT_LINES = 30    # tool output shown per call


def load(path):
    entries = []
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            try:
                entries.append(json.loads(line))
            except json.JSONDecodeError:
                pass  # partial last line while the session is writing
    return entries


def active_branch(entries):
    by_uuid = {e["uuid"]: e for e in entries if e.get("uuid")}
    chained = [e for e in entries if e.get("uuid") and e.get("type") in ("user", "assistant")]
    if not chained:
        return []
    seen, chain, cur = set(), [], chained[-1]
    while cur and cur["uuid"] not in seen:
        seen.add(cur["uuid"])
        chain.append(cur)
        # a compact_boundary starts a new chain; logicalParentUuid links it to the old one
        cur = by_uuid.get(cur.get("parentUuid") or cur.get("logicalParentUuid"))
    chain.reverse()
    return [e for e in chain if not e.get("isSidechain")]


def prompt_kind(e):
    """None if not a turn boundary; else 'pin' or 'prompt'."""
    if e.get("type") != "user":
        return None
    content = e.get("message", {}).get("content")
    if isinstance(content, str) and content.lstrip().startswith("<command-name>"):
        name = content.split("<command-name>", 1)[1].split("</command-name>", 1)[0].strip()
        return "pin" if name in ("/pin", "pin") else "prompt"
    if (e.get("origin") or {}).get("kind") == "human":
        if isinstance(content, str) and content.strip() == "/pin":
            return "pin"
        return "prompt"
    return None


def text_of(content):
    """Plain text of a message content (string or list of blocks)."""
    if isinstance(content, str):
        return content
    parts = []
    for b in content or []:
        if isinstance(b, dict):
            if b.get("type") == "text":
                parts.append(b.get("text", ""))
            elif b.get("type") == "image":
                parts.append("[image]")
        elif isinstance(b, str):
            parts.append(b)
    return "\n".join(parts)


def clean_prompt(s):
    s = re.sub(r"<system-reminder>.*?</system-reminder>", "", s, flags=re.S)
    m = re.search(r"<command-name>(.*?)</command-name>", s, flags=re.S)
    if m:
        args = re.search(r"<command-args>(.*?)</command-args>", s, flags=re.S)
        return (m.group(1).strip() + " " + (args.group(1).strip() if args else "")).strip()
    return s.strip()


def clip(s, n):
    lines = s.rstrip("\n").split("\n")
    if len(lines) <= n:
        return s.rstrip("\n")
    return "\n".join(lines[:n]) + f"\n… ({len(lines) - n} more lines)"


def fence(s, lang=""):
    longest = max((len(m) for m in re.findall(r"`+", s)), default=0)
    f = "`" * max(3, longest + 1)
    return f"{f}{lang}\n{s}\n{f}"


def tool_call(b):
    name, inp = b.get("name", "tool"), b.get("input") or {}
    if name == "Bash":
        title = inp.get("description") or ""
        body = fence(clip(inp.get("command", ""), MAX_INPUT_LINES), "bash")
    elif "file_path" in inp and name in ("Read", "Write", "Edit", "NotebookEdit"):
        title = f"`{inp['file_path']}`"
        extra = {k: v for k, v in inp.items() if k != "file_path"}
        body = fence(clip(json.dumps(extra, indent=2, ensure_ascii=False), MAX_INPUT_LINES), "json") if extra else ""
    elif name == "Agent":
        title = (inp.get("name") or "") + (" — " if inp.get("name") else "") + (inp.get("description") or "")
        body = fence(clip(inp.get("prompt", ""), MAX_INPUT_LINES))
    else:
        title = ""
        body = fence(clip(json.dumps(inp, indent=2, ensure_ascii=False), MAX_INPUT_LINES), "json")
    head = f"🔧 Tool call: {name}" + (f" — {title}" if title else "")
    return head, body


def tool_result(b):
    out = text_of(b.get("content")).strip() or "(no output)"
    head = "❌ Tool error" if b.get("is_error") else "📤 Tool result"
    return head, fence(clip(out, MAX_RESULT_LINES))


def hhmm(ts):
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone().strftime("%H:%M")
    except ValueError:
        return ""


def turns(chain):
    out, cur = [], None
    for e in chain:
        ts = e.get("timestamp", "")
        kind = prompt_kind(e)
        if kind:
            cur = {"kind": kind, "msgs": [("🧑 You", ts, clean_prompt(text_of(e["message"].get("content"))))], "answered": False}
            out.append(cur)
            continue
        if cur is None:
            continue
        content = e.get("message", {}).get("content")
        if e.get("type") == "assistant":
            for b in content or []:
                if not isinstance(b, dict):
                    continue
                t = b.get("type")
                if t == "text" and b.get("text", "").strip():
                    cur["msgs"].append(("🤖 Claude", ts, b["text"].strip()))
                elif t == "thinking" and b.get("thinking", "").strip():
                    quoted = "\n".join("> " + l for l in b["thinking"].strip().split("\n"))
                    cur["msgs"].append(("💭 Thinking", ts, quoted))
                elif t == "tool_use":
                    head, body = tool_call(b)
                    cur["msgs"].append((head, ts, body))
                else:
                    continue
                cur["answered"] = True
        elif e.get("type") == "user":
            if isinstance(content, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
                for b in content:
                    if isinstance(b, dict) and b.get("type") == "tool_result":
                        head, body = tool_result(b)
                        cur["msgs"].append((head, ts, body))
            elif not e.get("isMeta") and not e.get("isCompactSummary"):
                s = clean_prompt(text_of(content))
                if s:
                    cur["msgs"].append(("📨 Message", ts, fence(clip(s, MAX_RESULT_LINES))))
    return [t for t in out if t["kind"] != "pin" and t["answered"]]


def render(turn):
    parts = []
    for head, ts, body in turn["msgs"]:
        when = hhmm(ts)
        parts.append(f"## {head}" + (f"  ·  {when}" if when else "") + "\n\n" + body)
    return "\n\n---\n\n".join(parts)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    n = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    ts = turns(active_branch(load(sys.argv[1])))
    if n >= len(ts):
        sys.exit(f"no turn #{n} (transcript has {len(ts)} answered turns)")
    print(render(ts[-1 - n]))


if __name__ == "__main__":
    main()
