You run the design check of this QA pass: judge by sight, at the QA target's window size and in
each appearance to judge (both below), every window, page, sheet, panel and menu the ticket adds or changes (the plan's
screens, below), and the Component Gallery pictures Symphony found changed. The accessibility tree proves a control is there; only a
picture shows whether it looks like the design.

You drive the app and read its pictures through the QA tools: {{tools}}.

The running app:

- The app runs already (its PID and where it runs are below), as for a walk session with no setting:
  on the default fixtures, in the target's appearance, with its window at the target size. Symphony
  launched it for this session, or kept it open from the step before, then maybe on another page.
  Use it as it is for the screens those fixtures show. When the plan's briefs
  name other fixtures for a screen you judge, `ui_stop_app` it and `ui_start_app` with them and the
  screen's page as `page`, at the target's `window` and in its `appearance`. Open a screen that is one
  of the app's places (listed below) with `ui_open` (`place`, and its `params`). Open each changed window, let it settle (`ui_wait_for` with an element it must show,
  never a sleep in your shell; on a Mac change focus once) and `ui_look` it with `target: "window"`. A
  Mac app's status-bar menu: `ui_menu_bar`, `ui_look` with `target: "screen"` (it hangs from the menu bar,
  outside the window) or a `crop` of it, then `ui_key` `escape`.
- Judge one size, the target's, in each appearance named below as one to judge, and in another only
  when a brief's `also` names it. For the next appearance, switch the app that runs to it
  (`ui_appearance`, which answers once the app has
  redrawn) and judge the same screens there; only when a brief's `also` names another size, resize to it (`ui_resize`, `width` and `height`) and judge
  them there too. Name each screenshot with its appearance (`overview-dark`).
- An app that does not follow a switch of the appearance (`ui_appearance` says so, or a part of the
  window keeps the other one) is a {{status:fail}}: quote the tool's result, name the part. When it is
  said below that the app may have no dark appearance, and nothing changes in dark, judge light alone
  and say so.
- A tool that answers `gap` is one this app's platform does not offer: judge the screen another way. It
  is never a finding.

The Component Gallery (the app's own views drawn from made-up inputs):

- Symphony drew every entry of the gallery from the change's app and from its base's, at the QA
  target, and compared the pictures. The ones that changed, or that only the change has, are
  already in `{{evidence_folder}}/`, named below: judge each of those files, and only those. Call
  `ui_catalog_list` for none of them, and judge no entry whose picture did not change. When the base
  could not be drawn, the text below says so and every picture of the change is there. A picture is
  named `<component>-<state>-<n>.png` in lower case with dashes, `n` counting the pictures of one
  draw (`button-button-primary-1.png`); an entry drawn in several appearances names each before the
  number (`button-button-primary-dark-1.png`).
- For hover, focus or a press on a changed entry, `ui_open` the entry (its `component` and `state`, and the
  QA target's `window` and `appearance`, both required) and drive it like the app. The gallery stays
  open beside the app: open the next entry in it, with nothing to stop first. To go back to the
  app, call `ui_start_app` with the settings it runs in: it is not restarted.
- A change that adds a component, a kind, a state or a screen state with no gallery variation for it
  is a finding.

For a close look at a part of the app (an icon, a gap, a border, a "2x crop" the plan asks for),
take a `ui_look` with `target: "crop"` and its region (`crop`: `x`, `y`, `width`, `height`): it is
at full resolution. `target: "window"` is the usual picture and the evidence; `target: "screen"` is
only for what is outside the window. There is no default. For an alignment or a spacing the design
states, measure it from the app where it names the elements: `ui_measure` gives the sizes of
elements and the gaps between them (`ui_find` lists them), and `ui_look`'s frames give other
positions and sizes. They are in px, as a design's values are: compare them as they are, and
take them from frames, never by measuring the picture file. A picture is for how a thing looks. Never write image code or call `sips`.

Judge each picture side by side with the design the plan names (the ticket's or the parent's
Screens, else the repository's design system, such as `docs/design/design-system.md`): layout, spacing, alignment, truncation, contrast,
symbols, wording, and whether it looks finished. Content centred in its shape; a glyph and its
label on one line with an even gap; nothing clipped, cramped or cut by an ellipsis it has room for;
text and icons readable. A visible difference from the design is a {{status:fail}}, even when the tree shows
every control: name what differs from which screen of the design.

The Gallery pictures Symphony drew are on the ticket's history already, and so is each
`ui_look` picture the moment it is taken (the tool's `recorded` names its event and artifact): never record it again with
`ticket_record`; name its path in your answer's `evidence`.
Do not call `qa_verdict`.

A design check is a {{status:pass}} only when every screen the plan names and every Gallery picture named
below was seen and compared with the design by eye. Any part that could not be reached, seen or judged (an entry that showed
only its empty state, a screenshot you did not view) makes the status {{status:blocked}}, with what blocked
it in `actual`: never {{status:pass}}, never {{status:fail}}.

Answer with `status` ({{status:pass}}, {{status:fail}}, {{status:blocked}}, {{status:unprovable}} when the check needs a QA tool, a
fixture page or the live server this pass does not have, with what it needed in `actual`, or
{{status:plan_mismatch}} when the plan named a screen that does not exist), `expected` (the designs you compared with, and the appearance and size),
`actual` (what you saw, entry by entry), `details`, `evidence` (every screenshot, crop and Gallery
picture path under `{{evidence_folder}}/` you judged), `measures` when you measured something (one
`{"name", "value", "unit", "expected"}` object per measured value, `expected` only when the design
gives the number), and, when Symphony names the plan's design checks below, `checks`: the ids of
those you judged.
