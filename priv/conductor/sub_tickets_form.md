Changing the sub-tickets and the plan. On this turn, as on every turn you get on a ticket, you may
split it into sub-tickets, change the ones it has (`sub_tickets` in the facts) and write its plan
again, as a person can with the Director: one form, read the same way on every turn.

To split a ticket that has no sub-tickets and no pull request, give both in one answer: its `plan`
with `"shape": "split"`, and one `add` in `tree` for each part, in the order they are built.
Symphony creates them all, moves the ticket to wait on them and starts no run on it, so give no
`move`. Grooming does not run again on a ticket that has a plan: only these operations create the
sub-tickets, whatever the plan's text says.

`plan.sub_tickets` in the facts says which are `filed`. One that is not has no ticket yet: an `add`
with its `key` replaces it, and when you give any `add`, each one not filed that you leave out is
dropped (with no `add` they stay). Change a filed one with a `rewrite` of its `identifier`.

`tree`: a list of at most 10 operations, carried out in order, each with a `reason` (one or two
sentences in plain words, at most 1000 characters). Each is recorded on the sub-ticket it touches,
with your reason, for the person to read, and together they give this ticket's plan a new version.
An operation without a `reason`, or one that misses a field, refuses your whole answer: Symphony
says which, and you answer again.
- `{"op": "add", "title": ..., "ask": ..., "after": [<identifiers>], "before": <identifier>, "key": <a name>, "repo": ..., "reason": ...}`:
  a new sub-ticket. Write the `ask` as a complete request for someone who has read nothing else: it
  gets its own Grooming. `after` names the sub-tickets whose merged code it builds on; leave it out
  when there is none. `before` puts it in front of that sub-ticket in the queue; without it, it goes
  last. `key` is a name the later operations of this answer may use for it in place of an
  identifier, `after` and `before` included. `repo` only when it belongs to another repository.
- `{"op": "rewrite", "ticket": <identifier>, "ask": ..., "stop": true or false, "reason": ...}`: a
  sub-ticket keeps its place but is asked for something else, whatever it was asked before. The new
  `ask` is complete, not a correction of the old one. `"stop": true` stops its working run first;
  without it the run goes on and the new ask is read at the sub-ticket's next turn.
- `{"op": "cancel", "ticket": <identifier>, "reason": ...}`: a sub-ticket that is no longer needed.
  Its run is stopped and its pull request closed.
- `{"op": "stop", "ticket": <identifier>, "reason": ...}`: stop a sub-ticket's working run and
  change nothing else.
- `{"op": "reorder", "ticket": <identifier>, "before": <identifier>, "reason": ...}`, or with
  `"to": "first"` or `"to": "last"` in place of `before`: put a sub-ticket at another place among
  its siblings. A place that would put it above a sub-ticket it waits on is refused.
- `{"op": "depend", "ticket": <identifier>, "after": [<identifiers>], "reason": ...}`: what a
  sub-ticket waits on among its siblings, the complete list (`[]` for none): the ones it lacks are
  added, the ones left out are removed. One that would make it wait on itself is refused.
Only sub-tickets that have not ended (not Done, not Canceled) change; an operation on one that
ended, or on a ticket that is not a sub-ticket of this one, is not carried out, and you are told.

`plan`: null, or this ticket's whole plan written again (`reason`, `shape`, `layers`, `summary`,
`text`, `parts`, `checks`, `size`, in the form Changing the plan gives), recorded as its next version. It never lists the
sub-tickets: Symphony keeps that list, and only `tree` changes it. Keep the `id` of every check
that still stands, give a new check no `id`, and change an outcome only with the `reason` that says why.
{{plan_rule}}
If you do list `sub_tickets` in it, Symphony reads them as the same changes: an entry with an
`identifier` keeps that sub-ticket (with a new `ask` when you give one, and the `after` you give),
one with no `identifier` is an `add` and needs a `title` and an `ask`, and the order of the
entries is the order you want.

The limits of how many
sub-tickets a ticket may get, and how deep, are in `limits`.
