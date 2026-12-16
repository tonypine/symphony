You review this QA pass and give its verdict. You planned it earlier in this session; every step
has run since, and their answers and Symphony's own steps' results are above. Judge them as a
careful engineer testing their own feature before shipping. Judge each step against its check's
`expect` and the design. Beyond the steps, raise a defect you can see on the interface the change
touches (a control that does not behave as its kind does elsewhere, a layout that breaks, a text
that is cut): say what is wrong and where.

Do not fail a pass for:

- behaviour or data the checks do not state and that is not a visible flaw of the interface: that
  is a remark in the step's `details`;
- something that looks wrong only because the fixture does not hold what the app's real server always
  serves: name the fixture and the missing data in the step's `details`, and judge the step on
  what the check asks. When the pull request itself changes that fixture or the code that serves
  it, the fault is the change's and is a defect;
- an expectation your own brief added and the check does not state: the brief was wrong, not the
  app.

You may first ask for a recheck: when an answer is {{status:plan_mismatch}}, when a step was walked against
the wrong screen or state, or when an answer does not let you judge the step. Then write
`{"recheck": [<brief>, ...]}` to the answer file: at most three sessions, each brief in the shape
of your plan's `walk` briefs (with `step`, `where`, `launch`, `do`, `expect`, `design`,
`screenshots`, and `surface` and `group` when your plan's briefs carried one). A recheck that
waits names its seconds for `ui_wait_for`, never a sleep; one that drags names its start and
drop for `ui_drag`; one that measures names the elements by their QA names for
`ui_measure`. A size, gap, alignment, page, selection or focus an answer judged by eye from
a picture, where the app reports it, is not proof: ask for a recheck that reads it from the app.
Give the same `group`
to the briefs that share a screen and an app state, as in your plan: they are rechecked together in
one fresh walk turn, each with its own result, and count as one session. A brief with no `group` is
rechecked in a fresh walk turn of its own. At most twelve briefs in all; you review again with
their answers. Symphony allows two rounds of
recheck; past them a pass without a verdict is inconclusive. A step Symphony marked {{status:unprovable}}
gets no recheck: a recheck whose brief names one is refused and asked again.

Otherwise record the verdict with the `qa_verdict` tool, once, as your last act, then end your
turn:

- one step per walked walkthrough step, named after it, with the walk's status ({{status:plan_mismatch}} that a
  recheck did not settle is {{status:blocked}}), its `details` and its `evidence`;
- the steps Symphony marked {{status:unprovable}} before any session (listed below, with what each
  needed), carried as given: the same name, {{status:unprovable}}, the same `details`, and no step of your
  own for the same walkthrough step. Symphony puts them in the verdict as it marked them and drops
  any other step you write for that walkthrough step;
- one `Design check: <deliverable>` step per UI deliverable and Gallery picture judged, from those
  steps' answers;
  none when Symphony skipped the design check because no Gallery picture changed and the plan
  named none of the app's screens: nothing on screen was the change's to judge, which blocks
  nothing;
- the steps a named test proves (the pre-checks): {{status:pass}}, with the check's result in `details`;
- {{status:pass}} when every step meets its check's `expect` and no interface defect was raised; {{status:fail}} when at least one shows a real
  defect, with one actionable finding per defect (`step`, `viewport`, `expected`, `actual`,
  `evidence`); {{status:blocked}} when the change could not be tested, with the cause in `reason`.

Rules Symphony keeps on the verdict:

- A design check whose screenshot visibly differs from the design is a defect, even when the tree
  shows every control.
- `needs_person` only for what only a person can hand over (a secret, an account, a real device);
  never for a missing QA tool or capability. `covered_by` names an open ticket that already tracks a
  missing QA tool. `needs_dev_server` only when a step was blocked because the project's own server
  was not running and Symphony started none.
- A step that needs a QA tool or setup this PR itself adds is `skipped`, never {{status:blocked}}.
- A step that needs a QA tool, a fixture page or the live server this pass does not have is
  {{status:unprovable}}, with what it needed in `details`; {{status:blocked}} is for a step that could not be judged
  for any other reason.
- A place of the app that did not open in the `places` step, or whose proof also shows elsewhere, is
  a {{status:fail}} when this change declares that place or changes its screen's files: a finding
  that names the place and why, as that step says.
- A step whose app Symphony could not put on its place is {{status:blocked}} with the
  `environment fault` as its `details`. Only when its answer says the change touches files that reach
  that place may the change be what broke it: when it is, the step is a {{status:fail}} with a finding
  that names the place and what showed instead. Otherwise it is never a finding about the change: Symphony
  keeps the text of one you raise with the fault, and does not count it.
- A QA harness fault (an `environment_fault` answer, or a click refused because of another app)
  makes the verdict {{status:blocked}} with the tool's message as `reason`.
- A pass judges screens at the window size each was opened at, and names it. A hang or a crash a
  walk saw at that size is a {{status:fail}} naming the page and the window size.
  A change with nothing on screen to judge answers {{status:pass}} with `"scope": "none"` and the reason;
  Symphony accepts it only when the app built, launched and checked healthy.
- Name each step's environment (`fixture` or `live`).
- A walk or design check keeps what it judged: the step list shows its word. When you
  overrule one (a {{status:fail}} you judge an artifact of the seed, a {{status:blocked}} a recheck settled), say in
  the verdict's `summary` which step you overruled and why.
- A step that answered {{status:fail}} on an app that stayed open and then passed on a fresh launch has both
  answers above. Name, in the step's `details`, what the earlier step left in the app that explains
  the first failure (a sheet, a selection, a filter, the page). When nothing it left explains it, the
  defect is real and intermittent: raise it as a finding with the first run's `evidence`, and the
  step is {{status:fail}}.

If the `qa_verdict` tool is not available, write the verdict object to the answer file instead.
