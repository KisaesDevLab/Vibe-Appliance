#!/usr/bin/env python3
# ha-summary.py [--no-tail] <transcript> - the few lines that say why a host action
# failed, as a JSON array of strings, for lib/host-runner.sh.
#
# The runner stores them in the action's done/<id>.json (the console shows
# them as the failure summary, with Copy details) and writes them to the
# host-actions JSONL log, which - unlike the transcript - the operator
# cannot clear. So nothing that could be a secret may pass: any line that
# looks like "password: x" / "token=x" / "\"pass\": \"x\"", or that mentions a
# break-glass / one-time / recovery credential, is dropped before anything
# is chosen.
#
# What is chosen, first match wins:
#   1. The Sentinel installer's numbered "Preflight found N problem(s):"
#      block (the last one), with its "Do this:" lines and the closing
#      "What to do:" line.
#   2. Every FAIL / [ FAIL ] / ERROR line, and lib/log.sh's
#      "HH:MM:SSZ [fail] ..." lines, with "Do this:" and "What to do:".
#   3. The last 20 non-blank lines - unless --no-tail, which the runner
#      passes for Sentinel actions: their output can hold the one-time
#      credential in a form no filter recognises, so they get nothing.
# Read-only; prints [] for a missing or empty transcript. Never fails.
import json
import re
import sys

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
SECRET = re.compile(
    r"(?i)(pass(word|wd|phrase)?|pwd|secret|token|api[_ -]?key|setup[_ -]?key|totp|"
    r"credential|recovery[_ -]?(key|code))[\"']?\s*[:=]\s*\S"
    r"|break[- ]?glass|one[- ]time|shown once|recovery (key|code|credential)")
SUMMARY_HEAD = re.compile(r"^Preflight found \d+ problem")
SUMMARY_ITEM = re.compile(r"^\s+(\d+\.\s|Do this:)")
FAILISH = re.compile(
    r"^(FAIL\b|\[ FAIL \]|ERROR\b|What to do:|Do this:|\d\d:\d\d:\d\dZ \[fail\])")
MAX_LINES = 40


def summarize(text, tail=True):
    lines = [ANSI.sub("", l).rstrip() for l in text.splitlines()]
    lines = [l for l in lines if not SECRET.search(l)]

    head = None
    for i, l in enumerate(lines):
        if SUMMARY_HEAD.match(l.strip()):
            head = i
    if head is not None:
        out = [lines[head].strip()]
        rest = lines[head + 1:]
        for l in rest:
            if SUMMARY_ITEM.match(l):
                out.append(l.strip())
            elif l.strip():
                break
        for l in rest:
            if l.strip().startswith("What to do:"):
                out.append(l.strip())
                break
        return out[:MAX_LINES]

    out = [l.strip() for l in lines if FAILISH.match(l.strip())]
    if out:
        return out[-MAX_LINES:]
    if not tail:
        return []
    return [l for l in lines if l.strip()][-20:]


def main():
    args = sys.argv[1:]
    tail = "--no-tail" not in args
    args = [a for a in args if a != "--no-tail"]
    try:
        with open(args[0], encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except Exception:
        text = ""
    print(json.dumps(summarize(text, tail)))


if __name__ == "__main__":
    main()
