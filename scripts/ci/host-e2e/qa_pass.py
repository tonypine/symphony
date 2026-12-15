#!/usr/bin/env python3
"""Checks a ticket's QA pass on a host from its events ({"events": [...]} on stdin, as
ticket_events.py prints them).

  qa_pass.py reached <part> <platform> <catalog>  QA's selection traced one pass at the head: <part>
                                                 (a client) on <platform>, with <catalog> as its
                                                 instrument, and decided to run it
  qa_pass.py step <step id> <outcome>             the QA run recorded the step with that outcome
                                                 (a step of the host run its run.dispatched says
                                                 is of kind qa)
  qa_pass.py drew <changed>                       the Gallery step kept <changed> pictures the change
                                                 changed (its evidence event)
  qa_pass.py verdict                              the ticket's QA verdict is recorded (verdict.recorded
                                                 of kind qa); prints its outcome

Exits 0 when the check holds, else 1, printing the events it read that bear on it.
"""

import json
import re
import sys

GALLERY_CAPTION = re.compile(r"^Gallery pictures the change changed \((\d+)\) or added \((\d+)\)")


def of_type(events, kind):
    return [event for event in events if event.get("type") == kind]


def reached(events, part, platform, catalog):
    wanted = [{"part": part, "platform": platform, "catalogs": [catalog]}]
    return [event for event in of_type(events, "reach.traced") if event["payload"].get("decision") == "run" and event["payload"].get("passes") == wanted]


def qa_runs(events):
    return {event["payload"]["run_id"] for event in of_type(events, "run.dispatched") if event["payload"].get("kind") == "qa"}


def step(events, step_id, outcome):
    runs = qa_runs(events)
    return [
        event
        for event in of_type(events, "step.completed")
        if event.get("run_id") in runs and event["payload"].get("step_id") == step_id and event["payload"].get("outcome") == outcome
    ]


def drew(events, changed):
    return [event for event in of_type(events, "evidence") if (found := GALLERY_CAPTION.match(event["payload"].get("caption", ""))) and int(found.group(1)) == changed]


def verdict(events):
    return [event for event in of_type(events, "verdict.recorded") if event["payload"].get("kind") == "qa"]


def main(argv, stdin=sys.stdin):
    events = json.load(stdin)["events"]
    check, args = argv[1], argv[2:]
    found = {
        "reached": lambda: reached(events, *args),
        "step": lambda: step(events, *args),
        "drew": lambda: drew(events, int(args[0])),
        "verdict": lambda: verdict(events),
    }[check]()
    if not found:
        bearing = {"reached": ["reach.traced"], "step": ["run.dispatched", "step.completed"], "drew": ["evidence"], "verdict": ["verdict.recorded"]}[check]
        json.dump([event for event in events if event.get("type") in bearing], sys.stderr, indent=1)
        return 1
    if check == "verdict":
        print(found[-1]["payload"].get("outcome"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
