#!/usr/bin/env python3
"""Checks the scripted model's requests log (model-requests.jsonl, one JSON record per request).

  model_requests.py refused <log> <reply>  the request answered with <reply> carries a tool error
                                           whose text says a permission denied it (the deny rule)
  model_requests.py landed <log> <reply>   the request answered with <reply> carries a tool result
                                           that is no error
  model_requests.py answered <log> <text> <reply>
                                           the conversation answered from the script known by <text>
                                           reached <reply>, and no tool it called was refused
  model_requests.py clean <log>            no request failed in the scripted model (an "error"
                                           record: a tool input named {{cwd}} with no working
                                           directory known)

Exits 0 when the check holds, else 1 and prints the records it read.
"""

import json
import re
import sys

DENIED = re.compile(r"permission", re.IGNORECASE)


def records(path):
    with open(path) as log:
        return [json.loads(line) for line in log if line.strip()]


def at_reply(entries, reply):
    return [entry for entry in entries if entry.get("reply") == reply]


def refused(entries, reply):
    """A tool error the permission rules gave: the text names a permission and a denial."""
    return any(
        entry.get("last_tool_error") is True
        and DENIED.search(entry.get("last_tool_result") or "")
        and "denied" in (entry.get("last_tool_result") or "").lower()
        for entry in at_reply(entries, reply)
    )


def landed(entries, reply):
    return any(entry.get("last_tool_error") is False for entry in at_reply(entries, reply))


def answered(entries, text, reply):
    own = [entry for entry in entries if entry.get("script") == text]
    return bool(at_reply(own, reply)) and not any(entry.get("last_tool_error") for entry in own)


def clean(entries):
    return not any("error" in entry for entry in entries)


def main(argv):
    check, path = argv[1], argv[2]
    entries = records(path)
    held = {"refused": lambda: refused(entries, int(argv[3])), "landed": lambda: landed(entries, int(argv[3])),
            "answered": lambda: answered(entries, argv[3], int(argv[4])), "clean": lambda: clean(entries)}[check]()
    if not held:
        json.dump(entries, sys.stderr, indent=1)
    return 0 if held else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
