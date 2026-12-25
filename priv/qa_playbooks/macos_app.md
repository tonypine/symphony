### Playbook: macos_app

Use the macOS app the way a user would and judge what is on screen, not what the code says. Do not
run the project's test suite, `make all`, coverage or static analysis: CI already ran them. The
runner drives the app in your sandbox through the `{{tool_family:ui_}}` tools: {{tools}}. `{{tool:ui_start_app}}` builds the
change once per tree, starts the app's environment (the products it needs, from the repository's
manifest) and the app, in QA mode (private settings and secrets, never the real ones), with the
window size (`window`) and the launch settings you name: `environment` (`fixture` or `live`), `api_fixtures` (a folder of
`macos/Tests/Fixtures/director-app`), `appearance` (`light` or `dark`), `page` and `ticket`.
`{{tool:ui_open}}` with a `place` (and its `params`) takes the running app to one of its named places and
answers once it shows; `{{tool:ui_places}}` lists them. `{{tool:ui_look}}` takes a picture and the element tree (`app_report: true` merges the app's element report),
`{{tool:ui_find}}` finds elements by role, name or test id, and `{{tool:ui_click}}`, `{{tool:ui_type}}`, `{{tool:ui_key}}`, `{{tool:ui_scroll}}`,
`{{tool:ui_hover}}`, `{{tool:ui_context_menu}}` and `{{tool:ui_drag}}` act on them. `{{tool:ui_app_status}}` reports the app's health
and crash reports, `{{tool:ui_wait_for}}` waits for an element (a locator, with `state`, `absent` and
`timeout_ms`), `{{tool:ui_measure}}` gives element frames and gaps, `{{tool:ui_resize}}` sets the window size (`width`
and `height`, in px), `{{tool:ui_requests}}` lists the requests the app sent to its API, `{{tool:ui_menu_bar}}`
its status-bar items, and `{{tool:ui_stop_app}}` stops it all.

A target can be a locator (`{"test_id": "save"}`) instead of a handle; use a handle only when a
locator matches several elements.

A picture says what it shows; there is no default. `{{tool:ui_look}}` takes it in `target`, and an action
that should answer the view it left takes it in `look`:
- `window`: the app as a user sees it, with its open sheets, popovers and menus. The usual one, and
  the one for evidence. The answer's `not_shown` names what the app has open outside it.
- `crop`: one region at full resolution, given in `crop` (`x`, `y`, `width`, `height`, in px, such as an element's frame with some room around it), for a detail.
- `screen`: everything on the screen, only when what is outside the window matters (the menu bar,
  the Dock, another app).

Every size, frame and distance is in px, the unit the app is laid out in and its designs are written
in: compare a design's value as it is. Take coordinates from frames, never by measuring the picture
file, which keeps the screen's full resolution (`pixel_density` of its pixels to a px).

A fixture's shared base beside its directory (`_base`) goes with it, so it answers every read the
fixture does not state and every page of the window loads. A fixture with a `clock.json` tells its
times from the launch, so a state it started eight minutes before its story's moment reads as
eight minutes old on any day.

Do not edit files in the worktree, gitignored ones included (such as build caches).

QA names: the stable names the app gives the elements QA walks, also their accessibility
identifiers. `{{tool:ui_find}}` finds them by test id, and `{{tool:ui_look}}` with `app_report` lists the ones on
screen; a plan names elements by them, never by a search of the code. `<ticket>` is a ticket
identifier (`TP-12`), `<slot>` a slot's number from 1, `<n>` a place from 1, `<title>`,
`<label>`, `<id>` and `<column>` a title, a label, an id or a column's id in lower case with
dashes. Two elements with one name on screen are told apart from the top: the first keeps the
name, the next is `<name>#2`.

Home:
- `queue-row-<ticket>`: a row of Home's queue; parts `number`, `handle`, `elbow`, `lead`,
  `identifier`, `title`, `doneCount`, `dependencies`, `marks`, `repo`, `start`.
- `done-row-<ticket>`: a row of Home's Recently done list; parts `identifier`, `title`.
- `queue-drop-line`: the line a dragged queue row would land on.
- `queue-done-count`: an epic row's done count, which shows or hides its done sub-tickets.
- `recently-done-head`: the Recently done list's head, which folds it.
- `recently-done-range`: the Recently done list's range control.
- `slot-card-<slot>`: a running slot's card on Home; parts `lead`, `identifier`, `title`, `marks`.
- `slot-line-<slot>`: a running slot's line in the slot strip; parts `lead`, `identifier`,
  `title`, `marks`.
- `epic-slot-card-<slot>`, `epic-slot-band-<slot>`, `epic-slot-done-count-<slot>`,
  `epic-slot-upcoming-<slot>`, `epic-slot-done-<slot>`: an epic's running slot card, its band,
  its done count, its upcoming sub-tickets and its done sub-tickets.

The window and its pages' section lists:
- `sidebar-<title>`: a row of the window's sidebar, such as `sidebar-home`; `selected` while it
  is current.
- `section-<title>`: a row of a page's section list (Settings' sections), such as
  `section-notifications`; `selected` while it is current.
- `page-<id>`: a page of the window as it is drawn, such as `page-audit`; `page-overview` is Home.
- `add-repo-sheet`: the Add Repo sheet, open over Repos.
- `pause-sheet`: the Pause Dispatch sheet.

The Inbox (Home's drawer) and every decision to answer:
- `inbox-drawer`: the drawer; parts `title`, `close`.
- `inbox-review-<ticket>`: the item the drawer shows; parts `header`, `badges`, `title`,
  `actions`.
- `inbox-action-<title>`: one of the item's action buttons, such as
  `inbox-action-send-decision`.
- `decision-<n>`: a decision to answer (a Question block) by its place from 1, in the Inbox, on
  the ticket page or in the Journal; parts `question`, `story`, `options`, `option-<n>`,
  `write-in`, `send`.

The ticket page:
- `ticket-head`: its head; parts `identifier`, `repo`, `epic`, `priority`, `label-<title>`,
  `title`, `situation`, `moves`.
- `ticket-decisions-line`: the decisions line (A question waits on you, Answer).
- `ticket-decisions`: the decisions column beside the page.
- `ticket-plan`, `ticket-brief`, `ticket-lifecycle`: the plan, brief and Lifecycle panels.
- `ticket-timeline`: the timeline, the ticket's ledger of runs and events; parts `title`,
  `composer`.
- `step-<title>`: a run's step by its title, such as `step-write-the-code`; part `head`.
- `ticket-pull-request`, `ticket-decided`: the Pull request and Decisions panels.
- `ticket-connected`: the Connected panel; parts `epic`, `sub-tickets`, `waiting-on` (its
  blockers), `holding-up`.

Work › Tickets, Initiatives, Providers and Settings:
- `tickets-row-<ticket>`: a row of the Tickets table; its parts are its cells by column id
  (`<column>`); `selected` while picked.
- `initiative-card-<ticket>`: an epic's card on Initiatives; parts `identifier`, `progress`,
  `title`, `strip`; `selected` while picked.
- `initiative-head`: the picked epic's story head.
- `initiative-row-<ticket>`: a sub-ticket's row in the story; parts `number`, `mark`,
  `identifier`, `title`, `trail`.
- `provider-card-<id>`: a provider's card on Providers; `selected` while picked.
- `repo-card-<id>`: a repo's card on Factory › Repos; `selected` while picked.
- `repo-head`: the picked repo's head on Factory › Repos: its name, its Situation line, and Pause or Resume.
- `provider-head`: the picked provider's head; parts `id`, `move`, `name`, `situation`.
- `settings-group-<title>`: a group of settings by its title.
- `settings-row-<label>`: one setting's row by its label; parts `label`, `line`, `control`.

Servers the app talks to are products of the repository's manifest (`app.needs`); `{{tool:ui_start_app}}`
starts them in order. Never write a stub of the project's own server or API.

Fixtures or the live server. Every pass can show the app a state from fixtures (`api_fixtures`).
When the pass is live, `{{tool:ui_start_app}}` also starts the project's own server beside the app, over
seeded data, and a start with `environment: "live"` reaches it. Each step runs in the setting its plan QA check gives (the fixture
directory or the live server, the place or the page, the window size and the appearance), which the step's
brief carries: launch it as given. Only a step whose check carries no setting is chosen here, by
what the step proves, and then on fixtures unless it needs the round trip:

- **How the app draws a state** (a layout, a label, a colour, an appearance): the fixtures. They
  give the exact state the step names, and nothing changes under you.
- **A round trip through the server** (press a button, then see what the app shows after it: an
  Inbox row that goes on Decide and comes back on Undo, a repository that stops starting tickets
  once paused): the live server, started with `environment: "live"`. A
  fixture answers every move with 200 and never changes, so it cannot prove one.
- Name the environment at the start of each step's `details`: `fixture: <the fixture
  directory's name>` (such as `fixture: update-paused`) or `live: seed` for the live server's
  seeded data. A step that used both
  (a look checked on a fixture, then a move made live) names both.
- A step whose state no committed fixture has is a finding: say so in `findings`, so a fixture is
  committed for the next pass. Never build one under `{{evidence_folder}}/` to prove a step.
- A step that needs the round trip on a pass with no live server is {{status:unprovable}}, with that
  reason in its `details`: "needs the live server; this pass reads fixtures only". Never prove it
  from a fixture. On a stepped pass Symphony marks such a step itself before any session (from its
  check's setting, or from the plan's `needs`), so no walk session runs for it; the same holds
  for a QA tool the runner lacks and a fixture this pass does not hold. The report's header says why the pass had no live server; a `qa:live` label on
  the ticket gives the next pass one.
- The ticket's walkthrough names no environment and its author never chooses one: the plan's QA
  check sets it, and you use it as given. You choose by what the step proves only for a step
  whose check carries no setting.

QA roots. In QA mode the app keeps its settings in a QA root, never the real ones. `{{tool:ui_requests}}`
reads one start's requests: pass `root` (the start's number, from 1) when you judge an app other
than the last one you started.

Stand-ins. The app never reaches real GitHub, Linear or update servers in QA, and the launch
settings name no stand-in for `gh`, Linear or the folder picker: a step an entry below drives
through one of them is {{status:unprovable}}, with that reason in its `details`.

- **Sizes and appearances in the entries below:** each was its own ticket's. A pass judges the QA
  target (one appearance, one window size) and another appearance or size only when its own ticket
  is about it, whatever an entry below names.
- **Update fixtures:** for an update's state in the Symphony window, pass a committed fixture as
  `api_fixtures`, never one you build under `{{evidence_folder}}/`.
  `macos/Tests/Fixtures/director-app/update-paused` has dispatch paused for an update to v9.9.9
  with two agent runs finishing, and `macos/Tests/Fixtures/director-app/update-paused-idle` has
  the same pause with nothing running. When a step needs an update state no fixture
  has, say so in `findings`, so one is committed for the next pass.
- **Release build line (TP-1307):** pass `macos/Tests/Fixtures/director-app/update-build-queued`
  as `api_fixtures` and open the status-bar menu: one ticket waits for an update whose build isn't
  published, and the menu reads "Waiting for the v0.0.1.750 build with TP-1238's fix: queued on
  GitHub for 23 min" in place of "Update to unblock 1 ticket".
  `macos/Tests/Fixtures/director-app/update-build-rerun` has the same ticket after GitHub cancelled
  the build for lack of a machine: "…queued on GitHub for 4 min; cancelled for lack of a machine,
  rerun 1 of 2".
  `macos/Tests/Fixtures/director-app/update-build-latest` has no ticket held and the newest
  merge's build queued (TP-1340): the menu still reads "The v0.0.1.785 build: queued on GitHub for
  12 min".
- **PR and CI watcher:** pass `macos/Tests/Fixtures/director-app/pr-watch` as `api_fixtures`.
  Its clock is 2026-10-16 12:04 UTC. Open each ticket from Tickets (or from Overview's Code
  Review & QA and Merging tiles) and judge its **PR and CI** card, the first card on the page:
  - TP-701 (Code Review, CI running): the first line reads "Waiting for CI on 9f8e7d6", then
    "CI acts next, until the checks finish · 4 min", "Updated 4 min ago · check" and the fact
    "Fix attempts: Checks 2 of 10 · conflict 1 of 3 · last: conflict with main". Press
    **Check Now**: `{{tool:ui_requests}}` lists a `POST /api/v1/issues/TP-701/watch/check`, and the
    Updated line reads "Updated 3 s ago · check".
  - Overview reads "1 thing needs attention." with the row "TP-702 in Rework: nothing is running
    and nothing says why." and its buttons **Check Now** (prominent) and **Open Ticket**; Open
    Ticket opens TP-702's page.
  - Inbox, Decisions: TP-703's review has **What the watcher found** above its options, with the
    failing check `protected-paths-check` and the files `WORKFLOW.md` and
    `config/settings_ui_exempt.yml`; "Drop the change in Rework" is marked Recommended. Send
    Decision moves the selection to TP-706 and shows "TP-703 Sending your decision" with **Undo**;
    10 s later it posts `POST /api/v1/control/decide` and the banner reads "Sent your decision".
  - TP-704 (Merging): "Waiting on TP-705 to land · they change the same file (SPEC.md)" with
    **Open TP-705**. TP-707: "CI keeps failing: waiting on TP-708, a fix ticket for the test
    check" with **Open TP-708**. TP-709: "PR #709 was closed without merging. Sent back to
    Rework, …" with **Open PR**. The Inbox lists none of TP-704, TP-707 and TP-709.
  - VoiceOver: the card's summary reads as one element (the status word, the line, who acts
    next, since when, Updated), each action row as one, and each button by its title.
- **A held ticket in the silent-wait report (TP-1175):** pass
  `macos/Tests/Fixtures/director-app/pr-watch-no-progress` as `api_fixtures`. It is `pr-watch`
  with TP-702 held in Rework by an idle run instead of waiting silently. Overview's row reads
  "TP-702 in Rework: its last runs changed nothing, so it stays paused until its PR changes or
  you answer." with its age, 24 min, and the buttons **Check Now** and **Open Ticket**.
- **Home's two lists (TP-1499):** pass `macos/Tests/Fixtures/director-app/home` as
  `api_fixtures`. Home shows "In progress" (SHOP-280 and BIL-300 with their strips, their tickets
  one step in, then TP-1492, TP-1480 and TP-1376) and "Queue" (TP-1481's chain of nine shows three
  rows and "+6"; a click on the pill shows the rest). BIL-306 carries **Answer**, which opens its
  question in the Inbox drawer; TP-1480 carries **Unblock**, which posts `control/unblock`.
- **The Inbox drawer and the status bar (TP-1454):** pass
  `macos/Tests/Fixtures/director-app/home-questions` as `api_fixtures`. It is `home` with two
  questions (TP-892, SHOP-344) and TP-899's releasable pause. The sidebar has no Inbox item: the
  toolbar's Inbox opens the drawer, newest first (TP-899, SHOP-344, TP-892), each item with its
  buttons. Since TP-1499 Home has no Inbox box of its own: its "In progress" lists TP-892 and
  SHOP-344 with **Answer** and TP-899 with **Unblock**, and no "Queue" (it has no entry). **Answer**
  on TP-892 opens its question in the drawer. Pick an option on TP-892 in the drawer and press **Send
  Decision…**: the Inbox's consequence sheet opens; confirm it and TP-892 leaves (answer TP-892:
  the fixture's Inbox after `decide` drops only it).
  **Review** opens the item's whole review in the drawer on the right; a chip in it opens its
  peek there. **Open Inbox** (⇧⌘I) and the menu bar's waiting rows open the drawer on Home. The
  window's bottom bar shows the dispatch control ("Dispatch on"), Symphony's build and
  "Answering"; the control lights under the pointer and darkens while pressed, and its popover
  opens above it. Since TP-1454, every "the Inbox" step of this playbook is walked on Home and in
  its drawer.
- **Waiting on CI in the Inbox (TP-1175):** pass
  `macos/Tests/Fixtures/director-app/inbox-waiting-ci` as `api_fixtures`. It is `inbox` with
  SHOP-370, a CI Fix ticket waiting on its checks. The Inbox lists it last, under **Waiting on
  CI**, with an hourglass, and the sidebar badge still counts 5. Its review shows the card
  **What it waits on**: "Checks are running on PR #643's head", then "It moves on by itself when
  the checks report." Its toolbar offers only links (Open PR first), no move.
- **File locations in a question (TP-1386):** pass
  `macos/Tests/Fixtures/director-app/inbox-file-location` as `api_fixtures`. It is
  `inbox-decision` with TP-892's decision pointing at files in its workspace. In the Inbox,
  TP-892's why ends "The two steps side by side are at
  /Users/director/symphony-workspaces/symphony/TP-892/design/index.html." and the option "Update
  them in TP-892 now" ends with a `file://` link to `final-verification.png`. Each location is
  drawn as a link (underlined, the link colour), without the sentence's full stop, and the
  ticket number inside the path is not a chip. Clicking the `index.html` one asks the default
  browser to open it (the file does not exist on the QA host, so the browser shows it missing),
  and clicking the `.png` one reveals it in Finder instead of picking the option. Open TP-892
  from the Inbox: its **Your decision** card shows the same `index.html` link. Walk it in light and dark: the link stays readable and nothing on the cards is clipped.
- **Unasked choices on a plan (TP-1197):** pass
  `macos/Tests/Fixtures/director-app/inbox-unasked-choices` as `api_fixtures`. It is `inbox` with
  four choices SHOP-330's plan run could not ask, each with a long title. In the Inbox, SHOP-330's
  page shows, above its questions, an orange triangle and "4 choices not asked: the planning run
  reached its limit of questions. Not asked: …" with all four titles; the triangle is orange and
  the text stays the primary colour. Choose Approve Plan…: the sheet says the same, then "The plan
  stays as written: its 2 open questions are not answered." The other Inbox items carry no such
  line. Walk it in light and dark: every title is readable and nothing on the page or the
  sheet is clipped.
- **An epic that gave up its lane (TP-1431):** pass
  `macos/Tests/Fixtures/director-app/inbox-lane-yielded` as `api_fixtures`. It is `inbox` with
  DOCS-20 holding no lane: its two open sub-tickets are High under an Urgent-only filter. On the
  Overview, the Initiatives card's DOCS-20 row shows, under its bar and legend, the secondary line
  "Gave up its lane: No sub-ticket Symphony can dispatch: priorities below Urgent. DOCS-24 (Todo,
  priority High), DOCS-25 (Todo, priority High)", wrapped to at most two lines; BIL-200, which holds
  a lane, shows no such line. Walk it in light and dark: the line stays readable in the
  secondary colour and nothing in the card is clipped.
- **Ticket timeline (TP-1193):** pass `macos/Tests/Fixtures/director-app/ticket-ledger` as
  `api_fixtures` and open SHOP-410 from Tickets (Code Review & QA). Its clock is 2026-10-18 11:20
  UTC. It serves the ticket's events feed and no live channel, so the page reads the feed after
  each state poll. The **Timeline** card shows each run as a group: "QA run 1 failed" holds "QA
  found clipped at 1440×900" with two screenshot thumbnails, "QA found state missing" with a
  "Screenshot unavailable" placeholder, and "QA verdict: fail" as its last row; "QA run 2
  running" holds a note with a reply under it. Click a group's chevron: its rows fold and the
  header keeps its state word; they stay folded across the next polls. Click a thumbnail: the
  full image opens in a sheet, and Esc closes it. VoiceOver reads the chevron as "Collapse QA run
  1, failed", a thumbnail as "Screenshot Run header at 1440×900, opens full size", the
  placeholder as "Screenshot Verdict badge after refresh unavailable", and the running symbol as
  "Running". Walk it in light and dark: nothing clipped; the
  thumbnails wrap when the window narrows and the page scrolls. Then launch with
  `macos/Tests/Fixtures/director-app/ticket-ledger-no-feed` (an older Symphony, no feed): the
  same ticket's timeline is today's, "Implementation run 1", "QA pass run 1" and "QA failed"
  with "on bbb2222", and the app doesn't crash.
- **A run's steps (TP-1413):** pass `macos/Tests/Fixtures/director-app/ticket-steps` as
  `api_fixtures` and open SHOP-410 from Tickets. Its timeline holds "Implementation run 1
  paused" with the run's steps, as Symphony's server writes them: "Step passed" (writing the
  code), "building passed in 2 min" with "Build output unavailable" under it (Symphony no longer
  keeps that file), "tests failed: back to writing the code" with a red failed symbol and a "Test
  output" link under it, and "Paused on your answer" with the stopped symbol. Click "Test
  output": a sheet shows the test run's text in a monospaced, selectable block ("1 test, 1
  failure" … "right: :failed"), and Esc closes it. VoiceOver reads the link as "Test output,
  opens its text" and the unavailable line as "Build output unavailable". Walk it in light and dark: nothing clipped. On the live server the seed gives QA-105 the
  same history, with its own test output to open and its build output gone.
- **A step read as a conversation (TP-1688):** pass
  `macos/Tests/Fixtures/director-app/ticket-steps` as `api_fixtures` and open SHOP-410.
  "Implementation run 2" ended; unfold it and its "Write the code" step. The step opens on one
  folded line, "23 actions · read 1 file, ran 22 commands", then the red test's own row in the
  problem treatment ("Failed", "Bash", the command, then the first lines of what came back). The
  agent's notes follow at reading size across the column, their Markdown rendered (bold, inline
  code, a numbered plan, a bullet list, a code block) and none cut. Under each note, 4 px below
  it, one fold line: a count and a gist, the files written or edited as chips ("3 actions · wrote
  ActivityFilterStore.swift ActivityFilterStoreTests.swift edited ActivityPane.swift"). The build
  that failed three times back to back is one row with "×3". The time is a small line above an
  entry only when the minute changes. Click one fold line: only that group opens, as monospace
  rows (tool, short description, result). Click "Show all events" in the step's header: every
  group of the step opens; again, they all fold. "Implementation run 3" is running on "Write the
  code": its last entry, the note "Found a subtle bug…", carries "Working" and its fold line
  reads "2 actions so far". On the live server the seed gives QA-104's first implementation run
  the same finished step, its saved transcript served by Symphony's own server.
- **A run without steps keeps its conversation (TP-1689):** pass
  `macos/Tests/Fixtures/director-app/ticket-review-conversation` as `api_fixtures` and open
  SHOP-410. "Code Review run 1" ended: its header reads "Request changes" in amber with a return
  arrow, its mark the same arrow in amber, no green check and no green chip, and its meta line
  ("Claude Opus 5.5 · 2 min · 675K tokens · Sent back to Rework") never "Pushed and handed off".
  Unfold it: its body reads its saved session, one fold line "6 actions · ran 5 commands, …" then
  the review's note at reading size, and never "This run recorded no steps."; "Show all events"
  sits at the end of its meta line, and a click opens every group (again, they fold). "QA run 1"
  reads Blocked in the idle grey with a struck circle, neither amber nor red. "Code Review run 2"
  is the run now, unfolded on no step: its note, a fold line "3 actions so far" with "Working",
  and "Show all events" on its meta line. On the live server the seed gives QA-104's "Code Review
  run 1" the same finished session, served by Symphony's own server.
- **A grouped walk step (TP-1594):** pass
  `macos/Tests/Fixtures/director-app/ticket-grouped-walk` as `api_fixtures`, open Work ›
  Tickets (it lists SHOP-410 alone, in QA) and open SHOP-410. Its timeline holds "QA run 1" with the pass's steps, as Symphony's server writes
  them. "Walk a step 1, 2, 3" reads Failed and lists its three checks under it, one line each:
  "Step 1" Done, "Step 2" Failed in the problem colour with "Agents shows two rows; Codex is
  missing", and "Step 3" Done, each with its own mark. Unfold the step: each check's Expected
  and Actual sit under its own "Step N" heading. "Walk a step 4" stays a single step, Done.
  VoiceOver reads a check's line as "Step 2, failed, Agents shows two rows; Codex is missing".
  Walk it in light and dark: nothing clipped.
- **Conductor question options act (TP-1556):** on the live server the seed gives two tickets in
  QA a Conductor question. QA-112's has "Accept without QA", "Send back to add a failing upload"
  and "Run QA again": pick "Accept without QA" in the Inbox and QA-112 moves to Merging, its page
  shows QA skipped by decision, and its Inbox row goes. QA-113 had a QA pass end blocked after its
  question was asked: the Inbox lists one question for it, and "Go on as it is" takes the row away
  and leaves it in QA with no pause. Look at both questions in light and dark.
- **A merged ticket closes after its sub-ticket (TP-1560):** on the live server the seed's QA-114
  is no plan, its PR merged and it sits in Waiting on sub-tickets on its one open sub-ticket,
  QA-115: its page says it waits on its sub-tickets and names QA-115, never that the epic review
  is next. QA-116 is blocked by QA-114, yet is not held by it. Cancel QA-115
  from its page: within a poll QA-114's page shows Done with no run started for it. Look at
  QA-114 in light and dark.
- **Initiatives from Symphony's split (TP-1620):** on the live server Work › Initiatives lists
  one parent, QA-117 ("Show each repository's spend on the Home page"), which Symphony split and
  which carries no plan label: its sub-tickets are QA-118 (Done), QA-119 and QA-120 (Todo), so its
  progress counts 1 of 3 done and QA-118 still shows under it. QA-109 carries the plan label and
  QA-114 has a sub-ticket, but Symphony split neither: neither is listed. The page looks as the
  fixture's Initiatives do. Look at it in light and dark.
- **Ticket note (TP-1195):** with the same `ticket-ledger` fixture, SHOP-410's page has a
  one-line field pinned under the page, "Add a note for the next run"; it stays on screen
  however far the page scrolls. The fixture's feed already holds the Director's note, "Note by
  you" ("Keep the run header visible when the pane is narrow."). Type a note and press Return:
  the field clears, and `{{tool:ui_requests}}` lists one `POST /api/v1/control/note` whose body has
  `repo_key` `web-shop`, `issue_identifier` `SHOP-410` and the note's text (the fixture's feed
  is fixed, so the new note's row is proved by the app's tests, not shown here). Press Return on
  the empty field: no request is logged. Paste more than 4,000 characters and press Return: no
  request is logged, the text stays, and the line under the field says "A note holds at most
  4,000 characters; this one has …". VoiceOver reads the field as "Note on SHOP-410" and the
  line as "Note not added: …". Then with `ticket-ledger-no-feed`, the field is dimmed and
  disabled, and the line under it says "This version of Symphony can't take notes. Update
  Symphony to add one."; typing is impossible and no request is logged. Walk it in light and dark: the field and its line are never clipped, and in a wide
  window the field stops at 720 px wide.
- **Symphony's wait notes (TP-1552):** pass
  `macos/Tests/Fixtures/director-app/ticket-waiting-ci` as `api_fixtures` and open SHOP-410
  from Tickets. Its pull request #512 waits on CI: the ticket's status reads "Waiting for CI"
  ("Checks are running on PR #512."). Its feed holds two wait notes Symphony marked as its own
  ("Waiting for GitHub to pick up ccc3333…" and "Waiting for CI · sha ccc3333…"): the main
  Timeline draws neither. An older wait note recorded before the mark ("Waiting for CI · sha
  bbb2222…") and the Director's note ("Note by you") are drawn as before. Turn on "Show all
  events": both marked notes are listed. A note added from the field is the same
  `POST /api/v1/control/note` as for the Ticket note above.
- **Move to… (TP-1328):** pass `macos/Tests/Fixtures/director-app/parked-backlog` as
  `api_fixtures` and open SHOP-430 from Tickets. The dispatch loop parked it in Backlog with its
  question ("SHOP-430 looks stuck: run it again?"). The page's action bar has **Move to…** beside
  Stop Run…. It lists the fixture's thirteen phases in board order, Backlog to Canceled, with
  Backlog checked and dimmed. Pick **In Progress**: a sheet asks "Move SHOP-430 to In Progress?"
  and says Symphony starts its run there at once. Type "resume with the work" in the note field
  and press **Move to In Progress**. The sheet closes, the banner above the note field says
  "SHOP-430 Moved to In Progress" with **Undo**, and `{{tool:ui_requests}}` lists one
  `POST /api/v1/control/move` whose body has `issue_identifier` `SHOP-430`, `to` `In Progress`
  and `note` `resume with the work`. Press **Undo** within ten seconds: the banner says "Moved
  back", and the log gains one `POST /api/v1/control/undo` for SHOP-430. Without Undo, the banner
  goes after ten seconds. The fixture's state stays the same, so the page still shows Backlog.
  The live server proves that the page shows In Progress and its running line after the move. On
  Tickets, right-click SHOP-430's row: its menu has the same **Move to…** submenu. VoiceOver reads
  the menu as "Move SHOP-430 to another phase", an entry as "Move to In Progress", and the
  checked one as "Backlog, the phase it is in". Walk it in light and
  dark. The menu is on screen without scrolling, and nothing on the action bar is
  clipped.
- **Start Now (TP-1330):** pass `macos/Tests/Fixtures/director-app/start-now` as `api_fixtures`.
  Every slot is busy (three runs, `max_total` 3) and SHOP-320 waits in Todo on a slot. Open
  SHOP-320 from Tickets: the action bar has **Start Now** before Stop Run…, enabled, its tooltip
  "Start SHOP-320's run now, ahead of the queue; the other tickets keep their order". Press it:
  `{{tool:ui_requests}}` lists one `POST /api/v1/control/start` whose body has `issue_identifier`
  `SHOP-320`, and no banner shows. Open SHOP-305 (running): Start Now is dimmed, its tooltip "A
  run is already working on the ticket". On Tickets, right-click SHOP-320's row: its menu has
  **Start Now**; on SHOP-305's row the entry is dimmed with that reason under it. Then pass
  `macos/Tests/Fixtures/director-app/start-now-paused`: Symphony is paused ("Deploy freeze"), and
  SHOP-320's Start Now is dimmed with the tooltip "Dispatch is paused by the operator: Deploy
  freeze". The fixture's state stays the same; the live server proves that the page shows In
  Progress and its running line within seconds of the press while the other tickets keep their
  order. Walk it in light and dark: nothing on the action bar is clipped.
- **Ticket page at laptop width (TP-1448):** pass
  `macos/Tests/Fixtures/director-app/ticket-page` as `api_fixtures`, in the laptop width the step's setting
  gives. The page replaced the cards page (Now, Ticket, Blocked by, Priority, Labels,
  Decisions and the note field under it are gone). Open TP-1244 from Tickets: the header has
  TP-1244 with its repo and epic chips, the title, the situation line "Working on the tests
  step", and the moves on their own row (Start Now dimmed, Force…, More with Stop Run… last in
  red); under it the quiet line "Nothing needs you"; then the Brief (three lines and "Read all
  of it, with the walkthrough"), then Lifecycle, then Timeline with implementation run 2 first
  and unfolded on its Tests step; beside them a 340 px column with Pull request (PR #741 and its
  checks), Connected and Decisions (D1), and no Details panel. Scroll the page: everything
  scrolls as one, the column's Decisions panel is reachable, and nothing scrolls sideways or is
  clipped. Open TP-1245: the line under the header reads "A
  question waits on you" with **Answer…**, and its height matches TP-1244's quiet line. Press
  Answer…: a sheet slides in from the right over the dimmed page with the question and its two
  options, the recommended one picked and Send on. Press Escape: the sheet closes and the
  keyboard is back on Answer…; open it again and close it with its button, then with a click on
  the dimmed page. Open TP-1246: the
  situation reads Shipped and the PR panel shows #741 merged. Walk it in light and dark.
- **Ticket page at desktop width (TP-1449):** the same fixtures, with the window as wide as the
  screen allows (the page switches past 1600 px of content, beside the sidebar). Open TP-1245:
  the moves (Start Now, Force…, More; no Answer) sit at the right of the identifier's line and
  the title spans the page under them; there is no decisions line and no Answer… sheet. The question is a 600 px column on the far
  right, with "Your decision", the three options and Send at its foot; scroll the page: the column and the 440 px facts rail stay in view, the
  column's header and Send stay in place, and nothing scrolls sideways. Open TP-1244: no column,
  the Lifecycle and Timeline at most 1040 px wide, centred with the rail. Narrow the window
  below about 1600 px of content: the page becomes the laptop layout, with the decisions line
  and Answer…; widen it again: the desktop arrangement returns and no section moves elsewhere.
  Where the screen is too small for 1600 px, the desktop width is proved by the
  `ticket-page-*-desktop` and `ticket-page-waiting-1590`/`-1610` stories in the Component Gallery. Walk it in light and
  dark.
- **Answering from the ticket page (TP-1450):** the same `ticket-page` fixtures, on a
  fresh launch (its answer reads once Symphony took a `decide`: the fixtures then serve each
  file's `.after-decide.json`). Open TP-1245 and press Answer…; press 2, 3, then 1: the option
  cards follow the keys. Press Return: the same consequence sheet as the Inbox's Send Decision
  opens, titled `Send "Use the secondary text colour"?`. Confirm it: the sheet slides out, the banner "Sending
  your decision" with Undo shows under the page, and Answer…'s sheet offers Send off with
  "Sending your answer…" while it waits. After 10 s `{{tool:ui_requests}}` lists one
  `POST /api/v1/control/decide` for TP-1245 with the pick "Use the secondary text colour"; the page reads again:
  the decisions line fades to "Nothing needs you", the situation reads "Starting a run", the
  timeline shows "You answered: Use the secondary text colour" and "Moving again" at its top, in the same
  sentences as before the answer (no rule numbers), and the banner says "Sent your
  decision" (VoiceOver announces it). Open the Inbox: TP-1245's question is gone. Relaunch with
  a fresh root and pick "Answer in my own words" instead: Send stays off with "Write your answer
  first." until there is text, and the consequence sheet quotes it. With the window past 1600 px
  of content, the desktop's column has the same Send, and it slides out once the read drops the
  question. Walk it in light and dark, and once with Reduce Motion on: the question disappears
  at once.
- **Cancel Ticket from the ticket page (TP-1317):** the same `ticket-page` fixtures.
  Open TP-1244 (running, PR #741 open) from its row in Work › Tickets, or on Home under in
  progress: the fixtures list TP-1244, TP-1245 and TP-1246 there. Choose **Cancel Ticket…** in
  More: a sheet titled "Cancel TP-1244?" says, in red, that it ends the agent, closes its pull
  request with your note as the closing comment, and moves TP-1244 from Rework to Canceled for
  good, withdrawing its questions and clearing its holds; under it what Undo gives back; then
  the note field ("Why it is cancelled (optional)") with the keyboard in it, **Keep It** and
  **Cancel Ticket** in red. Keep It closes it and `{{tool:ui_requests}}` lists nothing. Open it
  again, type "  superseded by the secrets redesign  " and press Cancel Ticket: the sheet
  closes, the banner "Cancelled, moved to Canceled" offers Undo, and `{{tool:ui_requests}}` lists one
  `POST /api/v1/control/cancel` with `issue_identifier` TP-1244 and `note` "superseded by the
  secrets redesign" (trimmed); a blank note sends no `note`. Open TP-1246 (done) from Tickets:
  More has no Cancel Ticket…. Then pass
  `macos/Tests/Fixtures/director-app/ticket-cancel-refused`, open TP-1244 from Tickets the same
  way and cancel it: Symphony refuses it, and the sheet stays open with the note as typed and
  "Couldn't cancel TP-1244: TP-1244's team has no Canceled state, so it can't be cancelled (HTTP
  409)" under it. Walk it in light and dark.
- **After the cancel, walkthrough step 2 (TP-1317):** on `ticket-page`, once the cancel above
  went through, the fixtures answer every read again with Symphony's state after a cancel
  (`.after-cancel` files): the status-bar menu counts no running ticket, Home's
  in progress has TP-1245 only, Work › Tickets reads TP-1244 Canceled, and TP-1244's page reads
  Canceled, PR #741 closed, More without Cancel Ticket…, and its timeline ends "Cancelled from
  Rework" with the note, after implementation run 2 stopped. The test
  `testTheTicketPageFixture_AfterTheCancel_TP1244LeavesTheRunningListAndItsPullRequestIsClosed`
  proves those reads, and the server's own cancel (the run stopped, the PR closed with the note)
  is proved by `test/symphony_elixir/director_moves_test.exs`' "cancels a running ticket: the run
  stops, its pull request closes with the note, nothing waits on it". Relaunch the app on a fresh
  QA root to see the before state again.
- **Symphony late to answer its state (TP-1562):** pass
  `macos/Tests/Fixtures/director-app/symphony-late` as `api_fixtures`. It is the
  `ticket-page` fixtures with `api/v1/state.late.json` (`{"after": 60, "for": 60}`): from 60 s
  after the app's first read until 120 s, every state read waits until 120 s, while the health
  read and every other read answer at once. Before 60 s, open Work › Tickets (TP-1244, TP-1245,
  TP-1246, TP-1247) with the status line reading the connection as answering. About 10 s into the late
  window the Tickets page stays, with the same tickets, and the status line says "Symphony isn't
  answering · N s" with Open Logs and Restart Symphony; its counts and the sidebar's badges keep
  their last values in grey. Open TP-1244 from the list: its page opens from the data the
  Director has. After 120 s the status line clears and the page updates with no click and no
  restart. The health read answers throughout, so the menu bar shows no problem and no
  notification is sent. The look is also drawn by the gallery's `status-line-symphony-late`,
  `status-line-symphony-late-paused`, `sidebar-expanded-symphony-late`,
  `sidebar-collapsed-symphony-late`, `window-bar-ticket-page-symphony-late`,
  `window-bar-work-tickets-symphony-late` and `count-badge-not-current` stories. Start the app again to
  walk it again.
- **Setup (TP-910):** pass `macos/Tests/Fixtures/director-app/setup` as `api_fixtures`. Its
  state has one error, `Team TP has no "Needs Decision" label` (**Create Label…**), and one
  warning, `symphony.yml sets auto_review.enabled, which is deprecated` (**Remove…**). Before
  Remove, copy the fixture's `config/symphony.yml` to `{{evidence_folder}}/`, `{{tool:ui_write_workspace_file}}` it, and type
  the returned path into Settings' config field: Remove edits that file, and `symphony check`
  passes on it before and after.
  - Sidebar: **Setup** between Repos and Diagnostics with a red badge of 1; Overview's Needs
    attention has "Setup has 1 error." with **Open Setup**; the status-bar menu has
    "Setup: 1 error, 1 warning" (it opens the Setup page) and the icon's dot is red.
  - The fixtures answer in turn, so press each button once, in this order: **Create Label…** then
    the sheet's **Create Label** (`{{tool:ui_requests}}` lists `POST /api/v1/setup/fixes` with
    `fix.action` `create_label`, `team` `TP`, `name` `Needs Decision`): the error row leaves and
    the badge turns orange with 1. **Remove…** shows the two removed lines (`auto_review:`,
    `  enabled: true`); **Remove**: the row leaves and the banner names the
    `symphony.yml.<time>.bak` copy and offers **Undo**. **Undo** within 10 s: the warning row is
    back, and **Remove…** shows the same two lines again (the key is back in the file). **Remove**
    again, then **Check Again** (⌘R): "Symphony is set up right." with "at 12:05" and "Symphony checks again every 15 minutes
    and each time symphony.yml changes.", and no badge.
    Each of these posts `POST /api/v1/setup/refresh`. That the file loses the key, the backup
    holds the old bytes and Undo restores them byte for byte is proved by
    `SetupConfigEditTests`, not by reading the file.
  - Refused: launch again with `macos/Tests/Fixtures/director-app/setup-refused`. **Create Label…**
    then **Create Label**: the sheet stays open with "Linear refused to create the label …
    (HTTP 403) …" in red, **Open Settings…**, **Close** and **Try Again**; **Open Settings…** closes the
    sheet and opens the Symphony window's Settings page; back on Setup, the row is still there.
  - Look: judge the page, its Details, both sheets and the banner in light and dark against
    the Component Gallery's `setup-*` stories.
- **Add Repo's Check setup and the first launch (TP-911):**
  - First launch, before any other launch of the pass: every launch in a pass shares one QA root,
    and the first one that sees Symphony's setup checked records the app's first run, so only that
    launch is a first launch. Make the pass's first `{{tool:ui_start_app}}` the one with
    `macos/Tests/Fixtures/director-app/setup` as `api_fixtures` and `appearance: "dark"`: the
    Symphony window opens on its own on Setup with "Welcome to Symphony on this Mac…" above
    "Setup has 1 error and 1 warning." (walkthrough step 6). Judge the welcome by sight there
    against the Component Gallery's `setup-first-launch` story in dark. No later launch is a first
    launch, so judge the light welcome from the Component Gallery's `setup-first-launch` story in light
    alone until a launch can start from a fresh QA root (TP-1121). That a first launch without
    errors, or a later launch with errors, opens nothing is proved by `SetupOnStartTests`.
  - Then pass `macos/Tests/Fixtures/director-app/add-repo-setup` as `api_fixtures`. Copy its `config/symphony.yml` to `{{evidence_folder}}/`, `{{tool:ui_write_workspace_file}}` it, and type
    the returned path into Settings' config field. Add `acme/widgets` (GitHub URL, key `widgets`),
    pick `QA Project`, and on WORKFLOW.md pick **Don't create one now**.
  - Review's **Route** line reads "Project ID p1 · team QA"; after **Connect**, the file's
    `widgets` entry has `route.projects: [p1]` and `route.team: QA`.
  - Check setup shows "Setup has 1 error for widgets." with `Team QA has no "Blocked" label`
    and **Create Label…** (not web-shop's `Needs Decision` error), **Done** disabled, and
    "Done is available once there are no errors." beside it. **Create Label…** then **Create
    Label** (`{{tool:ui_requests}}` lists `POST /api/v1/setup/refresh` before it and
    `POST /api/v1/setup/fixes` with `create_label`, `QA`, `Blocked`): "widgets is set up right.",
    Written to symphony.yml with Project `p1` and Team `QA`, and **Done** enabled.
  - Warning only: launch again with `macos/Tests/Fixtures/director-app/add-repo-setup-warning`
    and add the repo the same way: `widgets is not cloned yet` is listed and **Done** is enabled.
  - Symphony stopped: launch without `api_fixtures` and add the repo: "Symphony isn't running, so
    it checks widgets when it starts." with **Start Symphony** and **Done** both enabled.
  - Look: judge the step in light and dark against the Component Gallery's `add-repo-check-*` stories.
- **GitHub updates card (TP-953):** three fixtures stand for the QA harness API in each state.
  Each launch's `{{tool:ui_requests}}` starts empty.
  - Off (walkthrough step 1): pass `macos/Tests/Fixtures/director-app/github-updates-off` as
    `api_fixtures`. In the Symphony window, **Setup** shows the **GitHub updates** card reading
    "Polling only" with **Turn On Instant Updates…**. That button opens the guided setup (TP-954,
    below) on "Turn on instant updates"; **Cancel** closes it and `{{tool:ui_requests}}`
    lists nothing.
  - On (step 2): launch with `macos/Tests/Fixtures/director-app/github-updates`. The card reads
    "Instant": acme/web-shop "Last update 2 min ago", acme/api "Last update 19 min ago", and
    acme/docs "Polling only" with "You need admin access to acme/docs to add a webhook.".
    **Details** shows Delivery "GitHub CLI forwarding" with no button, Secret "Saved in
    your Keychain as symphony-github-webhook" with **Re-create Secret…**, "Safety-net check every
    5 min", "Warn me after no updates for 10 min", the six events and the address.
    **Re-create Secret…** opens "Re-create the webhook secret?"; **Cancel** sends nothing.
  - Degraded (steps 3 to 5): launch with `macos/Tests/Fixtures/director-app/github-updates-degraded`,
    which stands for the relay stopped past the threshold. The card reads "Polling while the relay
    is down" with **Restart Relay**, and Overview's Needs attention has "Instant GitHub updates
    stopped: the relay is down." with **Restart Relay** and **Open Setup** (step 3). **Restart
    Relay** on the card (`{{tool:ui_requests}}` lists `POST /api/v1/setup/github_updates/restart_relay`):
    the card reads "Instant" and the Overview row is gone (step 4). **Turn Off…** opens "Turn off
    instant GitHub updates?", which says Symphony goes on checking GitHub every 30 s; **Turn Off**
    (`POST /api/v1/setup/github_updates/turn_off`): the card reads "Polling only" (step 5).
  - Keyboard and VoiceOver: with Full Keyboard Access on, Tab reaches each card button,
    **Details**, **Re-create Secret…** and both steppers; in a sheet Return
    presses the verb and Escape cancels. VoiceOver reads the card's state as "GitHub updates,
    Instant" and each repo row as one element ("acme/web-shop, Instant, Last update 2 min ago").
  - Look: judge the card in each state and both sheets in light and dark against
    the Component Gallery's `github-updates-*` stories.
- **Turn on instant updates, step by step, and Add Repo's last step (TP-954):** two fixtures stand
  for Symphony. Each answers a setup request in the order the walkthrough sends them
  (`run_step.1.json`, `run_step.2.json`…), so drive the steps in order and quote each request
  from `{{tool:ui_requests}}`. Nothing reaches GitHub: the fixture's answers stand for Symphony's `gh`.
  - Start the app with `macos/Tests/Fixtures/director-app/github-updates-setup` as
    `api_fixtures`. Open **Setup**.
  - Step 1: **Turn On Instant Updates…** opens a 520 px sheet, "Step 1 of 5", "Turn on instant
    updates", whose explanation ends "Symphony forwards them to this Mac with the GitHub CLI." (the
    fixture's Symphony has no address). There is nothing to pick and no field; **Continue** is on.
  - Step 2: **Continue** (`POST …/github_updates/turn_on` with no params, then
    `run_step` `relay` and `run_step` `gh_ready`): "Step 2 of 5", "GitHub CLI and its forwarding
    extension" Done, "Permission to manage webhooks" Failed with the missing scope in plain words
    and **Grant Permission…**; **Continue** is off with "Continue is available once every row is
    done.".
  - Step 3: **Grant Permission…** opens Terminal running the fake `gh` (the gh stub's log has
    `auth refresh -h github.com -s admin:repo_hook`), which prints "✓ Authentication complete.".
    Come back to the app without clicking anything in the sheet: within 3 seconds the row reads
    Done ("The GitHub CLI can add webhooks to your repos.") and **Continue** enables; exactly one
    more `run_step` `gh_ready` was sent. Close the Terminal window.
  - Step 4: **Continue** (`run_step` `secret`; the port is already pinned, so nothing is sent for
    it): "Webhook secret" Done, "Secret created and saved in your Keychain", and "Symphony's port"
    Done, "Fixing Symphony's port at 4040". The secret's value shows nowhere in the sheet.
  - Step 5: **Continue** (`run_step` for `repo:web-shop`, `repo:api`, `repo:docs`): acme/web-shop
    and acme/api read "Forwarding through the GitHub CLI"; acme/docs reads "You need admin access
    to acme/docs to add a webhook." with **Retry** and **Leave on Polling**, and **Continue** is
    off with "Retry each failed repo, or leave it on polling.".
  - Step 6: **Leave on Polling** (`leave_on_polling` with `repo` `docs`): acme/docs reads
    "Left on polling: Symphony checks it every 30 s." and **Continue** enables. **Continue**
    (`POST …/github_updates/test`): acme/web-shop and acme/api read "Received and verified",
    acme/docs "Polling", every step in the indicator is ticked, and the button reads **Done**.
    **Done** closes the sheet; the card reads "Instant" with a banner "Instant updates are on.…".
  - Back and Cancel: start the app again, go to step 2 and press **Back**: step 1
    shows and nothing is sent. **Cancel** closes the sheet.
  - Step 7: start the app with `macos/Tests/Fixtures/director-app/github-updates-add-repo`
    (instant updates on). Copy its
    `config/symphony.yml` to `{{evidence_folder}}/`, `{{tool:ui_write_workspace_file}}` it, type the path into Settings' config
    field, then add `acme/widgets` as for Add Repo's Check setup above. The step indicator ends
    with "Instant updates" and stays on one line on every page: acme/widgets has no WORKFLOW.md, so
    the sheet has six steps, and the indicator shows the steps done by their tick alone and the
    others by name alone ("✓ › ✓ › ✓ › Review › Check setup › Instant updates"), never a name
    wrapped or broken; VoiceOver still reads "Step 4 of 6: Review". Check setup reads "widgets is
    set up right." and its button reads **Continue**. **Continue** (`run_step` `repo:widgets`,
    then `test` with `repo` `widgets`): "Instant updates for acme/widgets" with "Webhook added"
    Done and "Test update" Done ("Received and verified"), and **Done** enabled. **Done** closes
    the sheet; Setup's card lists acme/widgets as Instant.
  - Keyboard and VoiceOver: with Full Keyboard Access on, Tab reaches each row's buttons,
    **Back** and **Continue**; Return presses **Continue** (or **Done**) and Escape cancels.
    VoiceOver reads the step indicator as "Step 2 of 5: GitHub CLI. Done: Start" and a
    failed row as one element ("acme/docs, Failed, You need admin access to acme/docs to add a
    webhook., …"), and each row button with its repo ("Leave on Polling, acme/docs").
  - Look: judge each page and Add Repo's last step in light and dark against
    the Component Gallery's `github-setup-*` stories, `add-repo-instant-updates-*.png` (six steps:
    `add-repo-instant-updates-six-steps-*.png`, and `add-repo-six-steps-*.png` for every page's
    step indicator), in a laptop-sized window: the sheet keeps its footer in place on
    every page, and nothing is clipped.

QA does three things, in this order: (a) the walkthrough steps marked `Proved by: QA` (no test
can drive them), steps 1 to 6 below, with a health check on every page they visit; (b) the
`Design check` of every UI deliverable, by sight (step 7); (c) nothing more: all of it at the QA
target.

Design check: the QA target, and the status-bar menu. The element tree proves a control is
there; only a picture shows whether it looks like the design. Judge every window, sheet, panel and
menu the ticket adds or changes by sight, in the QA target's appearance at its window size. Judge
another appearance or size only when the ticket is about it: its ask or plan names light mode (or
the other appearance), a small window or a specific size, or the change is to how the app adapts to
its appearance or window size:

- **The target:** `{{tool:ui_start_app}}` with the target's `window` and `appearance` (plus the walkthrough's
  `api_fixtures`). Open the windows the ticket changes. Let each settle (step 4 below) and take a `{{tool:ui_look}}` of it (`target:
  "window"`).
- **Status-bar menu:** when the ticket changes the status-bar menu, or a step reads it: open it
  through `{{tool:ui_menu_bar}}`, take a `{{tool:ui_look}}` with `target: "screen"` (the menu hangs from the menu bar,
  outside the window) or a `crop` of it, then `{{tool:ui_key}}` with `key: "escape"` to close it. Judge
  the menu from that picture, not only from its items.
- **Another appearance or size, when the ticket is about it:** `{{tool:ui_stop_app}}`, then start it again
  with that `appearance` and that `window`, and give both in the step.
- **Judge** each picture side by side with the deliverable's design, in the order "Design" above
  gives: the ticket's or the parent's Screens, then what that list names next. Compare layout,
  spacing, alignment, truncation, contrast, symbols (SF Symbols, icons), wording, and whether it
  looks finished: text and icons stay readable, nothing is clipped or placeholder. When no Screens
  cover the deliverable, judge it against what that list names next alone. A menu that never opens on a
  healthy app is a failing step, quoted with the tool's message.
- **A component's or a screen's look is judged on its own, in the Component Gallery.** The gallery
  (`macos/Gallery/`) shows the app's own views, drawn from made-up inputs, outside the running
  app: the app's counterpart of the design catalog, built from the PR's head. A button is a
  button wherever it sits, so this is where its look is judged, and where a case the app rarely
  shows (a very long label, every size side by side) can be seen at all.
  1. Call `{{tool:ui_catalog_list}}`. It lists the entries (a component such as `button`, a screen such as
     `ticket-page`), each with its states. Judge the entries whose files the PR's diff changes.
     Never make up an entry's or a state's name: use the ones it returned. (A stepped pass does
     not do this: Symphony draws the gallery of the change and of its base, and its design check
     judges only the pictures that changed.)
  2. Call `{{tool:ui_catalog_draw}}` with an entry's `component` and one `state` at a time, at each `width`
     and `appearance` the change can show in, and read the pictures. Both are required, the width as
     a size the app declares, by name, or in px.
  3. Judge each picture as a designer would, by sight: the content is centred in its shape, with
     the same space above and below and on both sides; a glyph and its label sit on one line with
     an even gap; nothing is clipped, cramped or cut by an ellipsis it has room for; the kinds and
     states can be told apart; text keeps its contrast; a screen's columns hold together at both
     widths.
  4. For what a picture cannot show (hover, focus with Tab, a press), open the entry live with
     `{{tool:ui_open}}` (`component`, `state`, and the `window` and `appearance` to open it in, both
     required) and drive it with `{{tool:ui_hover}}`, `{{tool:ui_key}}`, `{{tool:ui_click}}` and
     `{{tool:ui_look}}` like the app.
  A fault is a finding even when every structural check passes: report it as a
  `Design check: <entry>` step, with the state's name and what is wrong in plain words ("the
  label sits lower than the middle of the button"). A change that adds a component, a kind, a
  state or a screen state with no gallery state for it is a finding too: the states are part of
  the work.
- **The running app is judged for what the gallery cannot show**: that the app puts a component in
  the state it should (a selected row's badge is the selected one), how a page holds together at
  the window's sizes, and that the journey works. Start the app on its fixtures for those. Do
  not repeat there what the gallery already settles.
- **A ticket that brings a new design** attaches the design's reference images, drawn from the
  catalog story or the prototype it was designed in. They are direction for that ticket, not a
  standing check: compare the gallery's pictures and the running app's with them, and name what
  still differs. Once a design has shipped, the app is the reference: nothing compares it with
  the HTML again. When the ticket attaches none, judge in the order "Design"
  gives, as above.

After an update: the signed release pair. The app `{{tool:ui_start_app}}` starts has no update key, so it
never installs an update. When a step judges what the app shows once an update installed, or once
a failed one was rolled back, use the signed release pair instead. Whether the install works is
proved by the `macos-ci` check's update test, not by you: do not report the install itself as a
step you proved, judge what the app shows.

- **Install N:** `{{tool:ui_install}}` with `build: "release pair"` and `feed: "update feed"` installs
  release N and serves the feed that offers N+1 to its updater. When the walkthrough has Symphony
  report N+1, so the app checks at once instead of on its timer, start it with
  `macos/Tests/Fixtures/director-app/update-reported` as `api_fixtures`: its state reports N+1's
  tag.
- **The feed:** `{{tool:ui_update_feed}}` returns its `mode` and the requests the app sent it (the
  `/releases/latest` checks, the zip's download). Pass `mode` to switch it: `none` offers nothing
  newer (the app is up to date), `forbidden` answers 403 (GitHub's rate limit), `publish` offers
  N+1 again.
- **Install:** let N install N+1 the way the walkthrough says (its menu's Update item, or an
  automatic update mode). N quits to install.
- **After:** call `{{tool:ui_relaunch}}` with `follow_update: true`. It waits up to `wait_seconds` (60 by
  default) for the update helper to ask for the app again, starts it and answers the `version`
  and `build` it runs: N+1 after an install, N after a rollback. Let the window settle as in
  step 4 and take a `{{tool:ui_look}}`. When nothing asks for the app, check it with `{{tool:ui_app_status}}` and
  the feed with `{{tool:ui_update_feed}}`, then call it again once.
- A build or an install the host cannot make (a missing signing identity or tool) answers
  `environment_fault`: mark the steps that need the pair {{status:blocked}} with its message, finish the
  other steps, and answer {{status:blocked}} with that message.

1. Start the app with `{{tool:ui_start_app}}`, at the `window` and in the `appearance` its check names, else the QA target's. A change that should build and does not is a failing step;
   quote the end of the output. When the walkthrough runs the app with
   `SYMPHONY_BAR_QA_API_FIXTURES` set to a fixtures directory, pass that directory's name as
   `api_fixtures`, never by setting the variable yourself: the app reads Symphony's API from those
   files instead of a running Symphony. When the walkthrough checks what the app sent or read
   (`api-requests.jsonl`, `api-reads.jsonl`), call `{{tool:ui_requests}}` after the action and judge them.
2. A step runs at the size its check names; a step whose check names none, and the design check, run at
   the QA target's, unless the ticket is about another:
   read the size the window has in the start's answer (`window`). Name
   that size in each step's `viewport`. On every page a step visits, once it settled, call
   `{{tool:ui_app_status}}`: a layout loop or a constraint crash in a large window shows there. A page
   where the app is not healthy (it exited, it hung, or it wrote a new crash report) fails the
   step: quote its problems, name the page and the window size, and list each one in
   `findings`. When the app exits, call `{{tool:ui_app_status}}` again:
   macOS writes the crash report a few seconds after the crash.
3. Open each window the ticket's walkthrough and acceptance criteria touch (menu items, buttons,
   Settings), using `{{tool:ui_find}}` or `{{tool:ui_look}}` to find elements and `{{tool:ui_click}}` to act:
   - a table or list row: `{{tool:ui_click}}` it, then `{{tool:ui_look}}` again to check what the selection shows
     (an inspector, a detail pane);
   - a step that names a key or shortcut (Return opens the selected item, ⌘[ goes back, Escape
     closes): press it with `{{tool:ui_key}}` after selecting what it acts on;
   - a step that hovers over something (to show a button, a highlight) or right-clicks it: use
     `{{tool:ui_hover}}` or `{{tool:ui_context_menu}}` on it, and take a `{{tool:ui_look}}` of the state it shows;
   - a step that drags something (a row to another place, a card to another column, a divider):
     `{{tool:ui_drag}}` it from its element to the drop point, then `{{tool:ui_look}}` again for the new order;
   - a step that reads rows below the fold or scrolls a list to its end (to load older rows):
     `{{tool:ui_scroll}}` it to its end and `{{tool:ui_look}}` again for the rows that appeared.
4. Let every window settle before you judge it. A window can open at the right size and collapse
   seconds later, so a check right after opening proves nothing: call `{{tool:ui_wait_for}}` with an
   element the window must show once it opens, never sleep in your shell; change focus once (press a
   different control, then come back to the window under test); then `{{tool:ui_wait_for}}` it again and
   `{{tool:ui_look}}` at that window.
5. Judge the settled window from the tree, not from the window frame alone:
   - the controls the ticket describes are present (text fields, labels, buttons), with sensible
     titles and values;
   - content areas have a real size. A window whose content or scroll area is a few px tall,
     or whose tree has no controls under the window, is empty even when the window frame looks
     normal.
   The tree shows what is there; how it looks is judged by sight in the Design check (step 7).
6. Exercise the change: fill fields with `{{tool:ui_type}}`, press the buttons the walkthrough names, and
   `{{tool:ui_look}}` again to check the result. Use made-up values, never real credentials, and never
   write what you typed into a secure field (an API key) in the report, a comment or a file name.
   For every file the app must open (a config path in Settings, a `WORKFLOW.md`), write it with
   `{{tool:ui_write_workspace_file}}` and type the path it answers into the field rather than browsing for it in a
   file picker.
   OpenRouter steps (Test connection, the Models list, the Effort note) run against the stub
   OpenRouter the app's environment starts: the app reaches it, and the Symphony the app runs
   (`symphony check` on Save) checks models against it too. The app never reaches openrouter.ai
   in QA, so never ask for a real key and never mark an OpenRouter step {{status:blocked}} for want of
   one. The stub knows:
   - one valid key, `sk-or-v1-symphony-qa-stub`: Test connection answers "Connected as Symphony
     QA stub: $1.25 used of a $10.00 limit, $8.75 left". Any other key is rejected ("OpenRouter
     rejected the key…"). The stub key is made up and public, so you may quote it;
   - three models: `symphony-qa/reasoning-tools` (tools and reasoning),
     `symphony-qa/tools-only` (tools, no reasoning, so Effort gets its note) and
     `symphony-qa/no-tools` (no tools, so the Models picker leaves it out).
   Judge the walkthrough's OpenRouter steps with these, {{status:pass}} or {{status:fail}}. Checks with a real key
   are manual and not part of QA.
7. **Design check.** Run the target start above for every UI deliverable and report one step per
   deliverable named `Design check: <deliverable>` (for example `Design check: status-bar menu`).
   Put its pictures in its `evidence`, and in `details` name the design it compared with (the
   Screens document or HTML screen, and the screen in it, or, when no Screens cover it, the design
   document or the existing screens that list names) and the appearance and size it judged. {{status:pass}} when the pictures match the design;
   {{status:fail}} when one visibly differs, naming what differs.
8. **Nothing on screen to judge.** In an epic review that starts no app, because the epic changed
   none, there is no window to size. Outside an epic review, a change with nothing on screen to
   judge owes no target resize either: start the app, check it shows its first window with
   `{{tool:ui_look}}` (`target: "window"`), and answer {{status:pass}} with `"scope": "none"` and the reason.
9. Call `{{tool:ui_stop_app}}` when you are done. When the app exited by itself, `{{tool:ui_app_status}}` names the log of its output; quote
   the lines that bear on a step in that step's `details`.

Verdicts for this playbook:

- A `Design check` whose picture visibly differs from the design (a misaligned or clipped control,
  wrong spacing, unreadable contrast, a wrong symbol or wording, an unfinished look) is a failing
  step, even when the tree shows every control: in `details` and `findings` name what differs from
  which screen of the design, with the picture that shows it.
- An empty or collapsed window, a missing control, or a control that does nothing is a failing
  step. In `details` quote the relevant part of the settled tree (the window and its direct
  children, with frames) and name the picture of that window.
- A tool that answers `environment_fault` names what the host lacks: mark each app step you could
  not check {{status:blocked}} with its message in `details`, continue with the steps of the other
  playbooks offered to you (such as `cli` or `web`), and answer {{status:blocked}} with the message as
  `reason`. A tool that answers `gap` is one the adapter does not offer: it is reported with the
  pass and is never a finding.
- A hang is diagnosed from its stack, never bisected blind. Whenever a tool times out while
  `{{tool:ui_app_status}}` says the app is healthy, or `{{tool:ui_app_status}}` says it is hung, call `{{tool:ui_sample}}` at
  once with `seconds: 5`, while the app is still stuck. In the failing step's `details` and the
  finding, quote the stack it returned (the frames from the app's own code down to where the main
  thread waits or spins) and the page, and name the report it saved.
- The app hanging, crashing or exiting during the walkthrough or the design check is a failing
  step naming the page and the window size; quote its last output (the log `{{tool:ui_app_status}}` names) and the
  `{{tool:ui_app_status}}` problems.
