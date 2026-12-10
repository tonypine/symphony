# Linear webhooks

Linear can push every ticket change to Symphony through one workspace webhook, the way GitHub
already pushes pull request changes ([github-webhooks.md](github-webhooks.md)). The settings live
under `linear.webhooks` in `symphony.yml` ([configuration.md](configuration.md#linear)):

```yaml
linear:
  webhooks:
    enabled: false
    secret: $SYMPHONY_LINEAR_WEBHOOK_SECRET
```

Symphony receives the deliveries at `POST /api/v1/linear/webhook`, files a ticket it has not seen
from its `Issue` delivery and counts each one (see [What arrived](#what-arrived)). A delivery about
a ticket Symphony already holds changes nothing: Linear is only for creating tickets, and a filed
ticket changes through Symphony only. A delivery that files a ticket asks for a cycle of its repo at
once (see [What a delivery triggers](#what-a-delivery-triggers)).

## How a delivery is verified

Symphony accepts a delivery only when both hold:

- **It is Linear's.** The `Linear-Signature` header is the hex HMAC-SHA256 of the raw request body,
  keyed with the webhook's signing secret. Symphony computes it over the bytes it received, before
  decoding them, and compares the two in constant time.
- **It is fresh.** The body's `webhookTimestamp`, the milliseconds since the epoch at which Linear
  sent it, is within sixty seconds of Symphony's clock, so a captured delivery can't be replayed
  later.

A refused delivery names why: `missing_secret` (no `secret` set, or its variable unset), then
`missing_signature` (no `Linear-Signature` header), `bad_signature` (the header doesn't match), and
`stale_timestamp` (older or newer than sixty seconds, or no readable `webhookTimestamp`), checked in
that order. `SymphonyElixir.Linear.Webhook.verify/3` makes the check.

`enabled: true` with no `secret` is refused when `symphony.yml` loads (`symphony check` names
`linear.webhooks.secret`). A `$ENV` reference to an unset variable loads, so a missing variable
never stops Symphony from starting, and every delivery is then refused as `missing_secret`.

## Create the webhook

Symphony listens on `127.0.0.1`; Linear's deliveries reach it at Symphony's address, the public
HTTPS name chosen in the app's Settings › Symphony (a Tailscale Funnel name or a Cloudflare tunnel
name such as `https://symphony.example.com`). The address serves `/api/v1/linear/webhook`, as it
serves GitHub's path.

1. Give Symphony an address in Settings › Symphony, if it has none yet.
2. In Linear, open **Settings → API → Webhooks** (a workspace admin can) and create a webhook for the
   workspace. Point its URL at the address with that path, such as
   `https://symphony.example.com/api/v1/linear/webhook`, and pick the data changes to send (issues
   at least). When the address changes later, Symphony moves the webhook to the new one
   (`SymphonyElixir.Linear.WebhookAddress`).
3. Copy the signing secret Linear shows for the webhook into `SYMPHONY_LINEAR_WEBHOOK_SECRET` in the
   environment Symphony runs with. Never write the value into `symphony.yml`.
4. Turn the webhook on in `symphony.yml`:

   ```yaml
   linear:
     webhooks:
       enabled: true
       secret: $SYMPHONY_LINEAR_WEBHOOK_SECRET
   ```

   Run `symphony check`: it prints `Config OK` once the settings load. In the macOS app, Settings →
   Linear webhooks has the same switch and the secret's variable (or the secret, typed in a secure
   field), and Save runs the check first.

## What arrived

`POST /api/v1/linear/webhook` answers `404` while `enabled` is off, `401` for a delivery that fails
the check above (logged with its reason only, never its payload), and `200` for an accepted one:
Linear counts any other status as a failed delivery, retries it after one minute, one hour and
six hours, and may turn the webhook off after repeated failures.
An accepted delivery makes no Linear request, except the by-id read that files a new ticket (below).
Within the request, and bounded to two seconds (well
under the five Linear waits for the answer), Symphony looks at it
(`SymphonyElixir.TicketObservation.observe_delivery/2`). Linear is only for creating tickets: once
Symphony has filed a ticket, its record changes through Symphony only.

- An `Issue` create or update about a ticket Symphony already holds a record of is `unchanged`:
  nothing is written, whatever it carries (a state, labels, priority, assignee, parent, title or
  description), no event is recorded, nothing is announced and no poll is asked for.
- An `Issue` create or update about a ticket Symphony has not seen is filed under the one repo whose
  poll would return it (`SymphonyElixir.Routing.PollScope`): each repo's team, projects (by name,
  id, or the slug the delivery's project URL ends in), labels and assignee, else the tracker's,
  compared with the delivery as the poll's Linear filter compares them. Its record is written from
  a by-id read of the ticket, since a delivery carries no sub-issues, with `observed_from: webhook`,
  and its observation is `updated`. It is filed as the poll files a new issue: under a
  Symphony-issued id and the repo's next identifier (`SY-12`), with the issue's id, key and URL as
  its `linear` reference; a poll that reads the same issue at the same moment finds that ticket and
  files no second one. A new ticket no repo's poll would return, or several would, or
  one whose scope its delivery can't settle (such as `assignee: me` before a poll learned whose key
  it is, or a team named by its id), or one the by-id read doesn't return, is `unrouted`: nothing is
  written, and the ticket waits for the next poll.
  A ticket Symphony created itself (a sub-ticket or a fix ticket) is filed when the create answers,
  so its creation's delivery finds it held and reads nothing. The observation runs under the
  `linear_webhook` caller in the Linear audit.
- An `Issue` remove, a `Comment` delivery and any other delivery are only counted, with no
  observation: removing a filed ticket in Linear changes nothing in Symphony (cancel it from the
  Director), and Linear's comments are never read back into a ticket.

A store refusal, a failed by-id read, a crash or a timeout is logged and counted as `error`; the
delivery is still answered `200`.

Every delivery, rejected ones included, is also written to the audit log as a
`linear_webhook_delivery` record: its `webhook_type`, `action`, ticket (`issue_id`,
`issue_identifier`, `filed`: an `Issue` delivery's own, another type's such as a `Comment`'s the
issue it belongs to, `data.issueId` or `data.issue`; `filed` when Symphony held a record of that
ticket before the delivery was observed, read from its record for every type, so a delivery that
files a new ticket is ingest), and what Symphony did with it as `outcome`: `acted_on` (`updated`),
`unchanged` (`error`), `dropped` (`unchanged`, `unrouted`, or a delivery not observed) or `rejected`
(a `401` or `404`, with the reason as `detail` and nothing of the unverified payload). Unlike the
counts below, these survive a restart; `GET /api/v1/audit?type=linear_webhook_delivery` lists them
and `GET /api/v1/audit/linear/summary` counts them by outcome.

### What a delivery triggers

A delivery that files a new ticket (`updated`) asks the orchestrator for a cycle of the ticket's
repo at once (`SymphonyElixir.Orchestrator.request_refresh/3`), so a new ticket dispatches within
seconds instead of at the next timed poll. `unchanged`, `unrouted`, `error`, a removal, a `Comment`
and any other delivery ask for nothing.

`GET /api/v1/state` shows the counts under `linear_webhooks`:

```json
"linear_webhooks": {
  "enabled": true,
  "secret_configured": true,
  "total": 12,
  "rejected": 1,
  "last_at": "2026-10-29T07:40:02Z",
  "last_type": "Issue",
  "last_action": "update",
  "last_rejected_at": "2026-10-29T07:31:10Z",
  "last_rejected_reason": "bad_signature",
  "counts": [{"type": "Issue", "action": "update", "count": 10}, {"type": "Comment", "action": "create", "count": 2}],
  "rejected_reasons": [{"reason": "bad_signature", "count": 1}],
  "observations": {"updated": 2, "unchanged": 8, "unrouted": 0, "error": 0},
  "recent": [{"type": "Issue", "action": "update", "identifier": "TP-7", "observation": "unchanged", "received_at": "2026-10-29T07:40:02Z"}]
}
```

The macOS app's Setup page reads this block from the state it already polls: its Linear webhooks
line says off, on with no deliveries yet, how many arrived and how long ago the last one came, or,
in the warning colour, how many were refused and why the last one was. Against a Symphony without
the block it says the feature is not available.

`recent` holds the last ten accepted deliveries, newest first, each with its `observation` (null
when it wasn't observed); a delivery without a `type` or an `action` counts as `unknown`.
`observations` counts each observation.

The counts live in memory and start again from zero when Symphony restarts.
