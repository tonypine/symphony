#!/usr/bin/env python3
"""Prints every event of a ticket as one JSON document, {"events": [...]}, oldest first.

The events API answers a page at a time (50 by default, at most 200): a run's later events (its
pull request, its handoff) are past the first page. This reads page after page from `since=0`
until a page comes back empty.

Usage: ticket_events.py <events URL, e.g. http://127.0.0.1:4777/api/v1/repos/greet/tickets/GR-1/events>
"""

import json
import sys
import urllib.request


def read(url):
    with urllib.request.urlopen(url, timeout=10) as response:
        return json.load(response)


def all_events(url, fetch=read):
    events, since = [], 0
    while True:
        page = fetch(f"{url}?since={since}&limit=200")
        batch = page.get("events") or []
        if not batch:
            return events
        events.extend(batch)
        since = page.get("next_since") or batch[-1]["seq"]


if __name__ == "__main__":
    json.dump({"events": all_events(sys.argv[1])}, sys.stdout)
