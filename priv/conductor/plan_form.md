The form of a plan:

{
  "reason": "<what changed and why, at most 1000 characters>",
  "shape": "single" or "split",
  "layers": ["<a layer name: screen, gallery, api, logic, config, tests, tooling, docs>", ...] or [],
  "summary": "<for a person: what will be built, at most 600 characters>",
  "text": "<the plan for the agents, labelled sections, at most 20000 characters, which is about 2800 words: aim for 2500>",
  "parts": ["<the id of a part of the `map` the change touches>", ...],
  "checks": [
    {"id": "<a check that stands>", "type": "<its type>", <and only the fields you change>},
    {"kind": "outcome" or "evidence", "statement": "<at most 600 characters>", "type": "test"},
    {"kind": "outcome" or "evidence", "statement": "<what is gone>", "type": "removed",
     "search": "<one line of text, searched as written>", "path": "<optional: the repo-relative path to search under>"},
    {"kind": "outcome" or "evidence", "statement": "<the screen and its design>", "type": "design_match",
     "story": "<optional Gallery story id>",
     "setting": <optional: as a qa_step's, the window and the appearance the screen is judged in>},
    {"kind": "outcome" or "evidence", "statement": "<what is checked>", "type": "qa_step",
     "needs": "<the app state it needs>", "action": "<what the person does>", "expect": "<what they see>", "size": "normal" or "wide",
     "setting": {"source": "fixture" or "live", "fixture": "<only with fixture: the repo-relative fixture directory>", "place": {"name": "<one of the client's `places`>", "params": {"<param>": "<value>"}} (left out for a client with no `places`),
                 "window": {"width": <whole px, 320 to 8192>, "height": <whole px, 320 to 8192>}, "appearance": "light" or "dark"},
     "walked_on": [{"path": "<repo-relative path of a seed or fixture file or directory>", "holds": "present" or "added"}],
     "part": "<the client of the repository's map it drives>", "platform": "<one of that client's platforms>"}
  ],
  "limits": [{"statement": "<what cannot be proved before the delivery>", "because": "<the delivery that makes it so>"}],
  "size": {"tokens": <whole number>, "runs": <whole number>}
}

A `test` check is for something the list below names. A `qa_step` covers appearance: a `test` check
about appearance is wrong, and a `qa_step` that needs a condition none of QA's tools makes, such as a
slow or failing network, is one too: a test that makes the condition proves it. The `map`'s `qa_tools`
lists QA's tools on each platform.

{{what_gets_tested}}

`parts` is read when the facts hold a `map`. The plan keeps the `parts` the facts show on it when
you leave them out; when they show none, the plan was written before plans named them, and you name
them. It keeps its `limits` the same way; `[]` says there are none. A `setting` is always given
whole, on a check you keep too. A new check names its `window` and its `appearance`, for neither has a default: take the size
from the `window_sizes` its client's part lists on the `map` (its `minimum`, or the first one listed
when it declares no `minimum`, unless the check is about another), and the appearance from that part's `appearances`. A client that lists no
`appearances` takes none, and a phone takes no `window`. Its `source` is `live`, what the app's own
server holds, unless its client's part lists `fixture_folders`: then it may be `fixture`, a folder
in one of them the app is started on. A new QA check gives its
`setting` and its `walked_on`, in the shapes above (a repo-relative path is never absolute and holds
no `~`, `./` or `..`), and, when the plan names `parts` of the repository's map, the client it
drives (`part`) and the `platform`, or Symphony refuses the plan. Its `place` is where the walk
starts: one of the `places` its client's part lists on the `map`, with its `params`
(`{"name": "ticket", "params": {"id": "SHOP-410"}}`). The walk starts with the app on it,
so the `action` says no way to it. A screen the change itself adds has no place yet: name the place
it is reached from. For a client that lists no `places`, leave `place` out: the walk starts on the
app's first page, and the `action` says the way from there.
