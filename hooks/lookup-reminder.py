#!/usr/bin/env python3
"""Claude Code PostToolUse hook: remind the model to hand long lookups to the subagent.

After CALLS lookup calls in a row (Read, Grep, Glob, read-only Bash), or LINES lines pulled
into context, with no call to the subagent in between, it adds a one-line reminder to the
model's context and starts counting again. Edits and subagent calls end the streak.
Settings (env): SUBAGENT_CMD (default opencode-subagent), SUBAGENT_REMIND_CALLS (8),
SUBAGENT_REMIND_LINES (500).
"""
import json, os, re, sys, tempfile

CMD = os.environ.get("SUBAGENT_CMD", "opencode-subagent")
CALLS = int(os.environ.get("SUBAGENT_REMIND_CALLS", "8"))
LINES = int(os.environ.get("SUBAGENT_REMIND_LINES", "500"))
CALLS_SUB = re.compile(r"(^|[\s;&|(]|/)" + re.escape(CMD) + r"(\s|$)")
# shortcut: first command of the line only; `cd x && grep` counts, `make && grep` doesn't. Widen if streaks are missed.
READ_ONLY = re.compile(r"^\s*(cd\s+[^;&|]+&&\s*)?(cat|head|tail|sed\s+-n|grep|rg|ag|find|fd|ls|tree|wc|less|git\s+(log|show|grep|diff|blame))\b")
EDITS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}


def lines_in(v):
    if isinstance(v, str):
        return v.count("\n")
    if isinstance(v, dict):
        return sum(lines_in(x) for x in v.values())
    if isinstance(v, list):
        return sum(lines_in(x) for x in v)
    return 0


def main():
    ev = json.load(sys.stdin)
    tool, inp = ev.get("tool_name", ""), ev.get("tool_input") or {}
    sid = re.sub(r"[^A-Za-z0-9-]", "", str(ev.get("session_id", "")))[:64] or "nosession"
    path = os.path.join(tempfile.gettempdir(), f"subagent-reminder-{os.getuid()}-{sid}.json")
    try:
        with open(path) as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {"calls": 0, "lines": 0}

    cmd = inp.get("command", "") if tool == "Bash" else ""
    if tool in EDITS or CALLS_SUB.search(cmd):
        st = {"calls": 0, "lines": 0}
    elif tool in ("Read", "Grep", "Glob") or (cmd and READ_ONLY.search(cmd)):
        st["calls"] += 1
        st["lines"] += lines_in(ev.get("tool_response"))
        if st["calls"] >= CALLS or st["lines"] >= LINES:
            msg = (f"Reminder: {st['calls']} lookup calls in a row (~{st['lines']} lines pulled in) without delegating. "
                   f"If the rest of this lookup is self-contained, hand it to `{CMD} -r '<question>'` "
                   f"as your instructions describe, instead of reading more yourself.")
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": msg}}))
            st = {"calls": 0, "lines": 0}
    else:
        return

    tmp = path + f".{os.getpid()}"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, path)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # a reminder must never break the session
        print(f"lookup-reminder: {e}", file=sys.stderr)
