# Write a UI adapter

A UI adapter lets Symphony's QA tools drive one platform's apps. The tools (`ui_open`, `ui_look`,
`ui_find`, `ui_click`, …) are the same on every platform; an adapter turns them into one driver's
calls. Adding or replacing an adapter changes only its folder here and its line in `registry.yml`.
If it needs a change anywhere else, that is a defect in the interface: say so, don't work around it.

The design is `2026-12-07.02-qa-tools-design.md`; the protocol is
[`priv/ui_driver/protocol.schema.json`](../priv/ui_driver/protocol.schema.json).

## Name

`<platform>-<tool>`, lower case: `web-playwright`, `macos-appium`, `android-appium`. The same string
is the folder, the manifest's `ui.adapter`, the key in `registry.yml`, the image
`ghcr.io/tonypine/symphony-ui-adapter-<name>` and the CI job `ui adapters (<platform>: <tool>)`.

## Start from the template

```bash
cp -R adapters/_template adapters/<platform>-<tool>
```

The folder holds:

| File | What it is |
|---|---|
| `bin/adapter` | The executable Symphony starts. It speaks the protocol on stdin and stdout: JSON-RPC 2.0, one object per line. Pictures and reports are files it writes under `$UI_EVIDENCE_DIR`, named by a path relative to it. The host agent keeps the end of its stderr, which says how it ended ("How a relayed adapter ended"). |
| `bin/end-app` | For an adapter that leaves something its processes' end does not: an app in an emulator, which stays, or a setting it changed (the Mac's appearance). Once the session has ended, however it did, the host agent runs it with the session's target as its one argument and the environment `bin/adapter` had: it ends the app or puts the setting back, asks the platform whether that is so, and prints `{"closed": true}` or `{"closed": false, "detail": "<what still runs, or is not as it was>"}`. A platform that does not answer is a non-zero exit with why on stderr, never `closed`. A macOS host runs it at its agent's start too, for a pass whose agent died. |
| `bin/adapter.mjs` | The program `bin/adapter` runs (`entry` in `registry.yml`). |
| `package.json`, `package-lock.json` | The adapter's packages, every version pinned, the driver's included (Playwright with its browser build, the Appium server with its driver). |
| `capabilities.json` | What the adapter can do (`priv/ui_driver/capabilities.schema.json`). |
| `conformance.json` | Its fixture hookup: the `target` the conformance fixture app starts from, the `views` `home` and `other`, its `places` `home` and `other` (as the manifest declares places), its `unsaid` (test ids of controls whose click changes the screen and not the tree or the report), and its `choices` (each a `control` that holds a choice and the value it `shows`, with the `clicks` that choose another and the value it shows `then`). Optional: `failing_link` (a browser's link out of the app to a page that does not load: the `link`'s test id, and its `url`); `long_page` (a page longer than the window: its `location`, and the test id of the text at its `end`); `optional_fields` (elements of the home view, each its locator as `element` and what it `says` of `url`, `opens_new_tab` and `placeholder`, nothing when it has none); for an adapter that declares `ui_open.request`, an `open_request` the app takes and a `missing_request` it refuses; the `build` its `ui_install` installs (an artifact in `target.builds`), the `catalog_entry` (`component`, `state`) its catalog opens and draws and the test id that entry shows (`catalog_shows`), the test id of a button the app builds again at each click (`rebuilt`), what a click `opens` (a `menu` and a `modal` dialog), a `request` the app makes once started (`method`, `path`), a `move` it makes once started (`method`, `path` and the `body` `ui_requests` must list it with), the `update` its update flow runs (the `build` of release N, the `feed` build of N+1, the versions `from` and `to`, and the test ids of the app's `check` button, its `status` text and its `version` text), `window_pads`, a target per QaFixture window pad (`scroll`, `key`, `drag`, `appearance`), and, for a web adapter, the home view's `files` (the test ids of a file `input`, an optional `picker` button that opens the file picker, an optional `drop` zone and the text that `shows` the files given), `dialog` (the button that `opens` a confirm dialog, which once accepted opens an alert, and the text that `shows` the confirm's answer), `select` (its `target`, an `option`'s label and that option's `value`) `tab_link` (a link that opens the `other` view in a new tab) and `motion` (the text that reads `Motion: reduced` or `Motion: full`). |

Change `adapter` in `capabilities.json` and `name` in `package.json` to the new name, then add its line
to `registry.yml`.

## What the adapter gets

- Of Symphony's environment, only `PATH`, `HOME`, `TMPDIR`, `LANG`, `LC_*` and `UI_EVIDENCE_DIR`. No
  token or secret ever reaches it; it needs none.
- `SYMPHONY_UI_SESSION`, the session's mark. When the session ends the host ends every process that
  carries it, so leave it in the environment of what you start (a browser, a driver's server), also in a
  process group or session of its own. Take it out of what must outlive the session (the emulator and its
  adb server).
- `start {target}`: the product's `ui.target` (`base_url`, `bundle_id`, `app_package`, …). On the web,
  `target.test_id_attribute` (default `data-testid`) is the attribute `find {test_id}` reads.
- `target.builds`: each of the product's `app.builds` with an artifact, by name, its absolute path
  in the run's workspace. `install {build}` installs that artifact once Symphony has built it.
- `target.app_path`: the artifact of the build the product's `ui.target.build` names, the app the
  session starts.
- `target.executable`: the program the target runs, inside its app's bundle, when it is launched
  from another product's bundle (a gallery carried inside the app's, such as `Contents/Helpers/Gallery`): `macos-appium` refuses a process whose executable is not that program, so the target is
  never mistaken for the app whose bundle id it shares.
- `target.qa_root`: the folder a QA-mode launch of the app writes its own reports in, when the
  product has one: the variable the app reads its path from (`env`), its element report
  (`element_report`, `{pid}` filled in) and its request logs (`request_logs`). The adapter sets that
  variable to a folder of its own at each start, reads the report for `look {app_report}` and the
  logs for `requests`, and with no `qa_root` sets nothing and answers both `gap`. An adapter never
  carries one product's names: every name the app reads or writes comes in the target.
- `target.update`: the variables the app's own updater reads (`feed_url_env`, `relaunch_env`).
  `install {build, feed}` serves the `feed` build to that updater from a feed of the adapter's own,
  whose mode `update_feed` switches (`publish`, `none`, `forbidden`) and whose requests it lists;
  `relaunch {follow_update}` waits for the update helper's relaunch, checks the app it names is the
  product's, and starts and drives it.
- `target.catalog`: the catalog the product draws (`kind`, `launch_arguments` with `{component}` and
  `{state}`, `{width}`, `{height}` and `{appearance}` for the adapter to fill, `draw_arguments` with `{list}`, the file of
  entries its program draws in one run), for `open {component, state, window, appearance}`, `catalog_list` and
  `catalog_draw`, which draws its whole list in one run and answers each entry's pictures or its
  error (the schema's `catalog` says what the program reads and answers). Launch arguments with `{request}`
  are those of a gallery that stays open: the adapter starts it once, names each entry in the file at that
  path and waits for the gallery's answer, so no entry starts it again. `catalog_list` and `catalog_draw`
  take a `target` of their own when no app is started: the built program at its `app_path` answers. An entry's size and
  appearance are always the call's: launch arguments that take neither `{appearance}` nor `{request}` are refused, so a
  gallery never picks its own; so are draw arguments that take no `{list}`. On
  the catalog's own product when it names one (`catalog.product`). A catalog in a browser has a `url_template`,
  the address of one entry with `{component}`, `{state}` and, when the page takes its appearance there,
  `{appearance}`. For a Storybook (`kind: storybook`) the web adapter reads the entries from its `index.json`,
  and answers once the story drew; Storybook's own error is the entry's error. `catalog_list` may give an entry
  its `sources_sha256`, one SHA-256 of all it is drawn from: the QA gallery step draws no entry that has the same one in
  the change's gallery and in its base's. Leave it out when any part of it can't be told.
- Every call is bounded by Symphony, at 30 s. The adapter answers each one, once, in order. A call
  that loops (an edge scroll, a reveal, a wait for a menu) starts no native call once
  `CALL_BUDGET_MS` (`lib/protocol.mjs`, the schema's `call_budget_ms`) has passed and answers what
  it reached; no round sleeps a fixed time, each waits on what it reads.

## What it answers

- Elements in the protocol's element model: a role from the closed list (mapped from the platform's,
  ARIA as the reference), name, test id, text, value, states, frame in layout px, and a handle. Where the
  platform says them in the same call, also `url` (where a link goes, the file an image shows),
  `opens_new_tab` and `placeholder`; an element without one leaves the field out. Only a browser says a
  link's `url`: neither WebDriverAgentMac's nor UiAutomator2's elements hold it.
- Layout px only: every coordinate, frame, size and distance on the wire is in the px the app is laid
  out in (protocol.schema.json, units): a Mac's point, a CSS px, Android's dp. They are counted from one
  corner, the screen's, or the window's on a headless browser: a frame one call answers is another's crop as
  it is. A crop below a web page's fold is taken there, with nothing scrolled; a point outside the window,
  where no mouse can be, is `not_shown`. Density is stated
  apart: a look's picture keeps the screen's full resolution, `pixel_density` says how many of the
  screen's pixels one px takes, and `picture_size` is the file's own. Only when the
  look asks for one (`preview`), and its picture is over 1568 pixels a side, the answer's `preview` may
  name a second file of the same frame at one pixel a px: the one the agent is shown. A crop's look may ask
  for a `least_pixel_density` above the screen's, for a detail of a few px to be read: a platform that can
  draw the region at that density does, never stretching the picture it has, and any other answers its
  picture as it is. A driver that works in the
  screen's pixels converts at its wire and nowhere else (android-appium's `lib/layout_px.mjs`).
- A picture shows its `target`, always given: `window` (the app's window, with the sheets, popovers
  and menus open on it), `crop` (the region in `crop`, at full resolution) or `screen` (everything).
  `frame` is the region of the screen it shows, and `not_shown` lists what the app has open that a
  window's picture leaves out. A platform that cannot tell the window from the screen declares
  `ui_look.window` `limited`, and one with no screen around it `ui_look.screen` `unsupported`: never
  answer another picture than the one asked for without saying so. The web waits up to 3 seconds for the
  images in the window to load before its picture: a page loads one marked lazy only once it is scrolled near. A
  `catalog_draw` waits for every image of the entry's page, which it pictures whole.
- An element's states say whether it is in view (`visible`) or shown and scrolled out of it (`out_of_view`), where the
  platform tells that from hidden: web and macOS by what cuts it off, a scroll area or something that does not scroll;
  Android only says it is not displayed, so an element says neither. A wait takes both as shown. A control the web
  draws nowhere, a radio or a checkbox drawn as its label, says what its label is, since that is where it is clicked.
- A page the app shows inside another (an iframe) is part of it: `look` gives its elements under the iframe, a `group`
  named by its title, a find looks in it, and every frame counts from the window's corner, at the size it is drawn.
  A handle or a point in it is acted on and scrolled as any other. One whose iframe is not shown is left out.
- `current` is `aria-current` alone (a navigation's link to the open page): web-playwright says it, and the other
  platforms, which have nothing like it, never do. What a native app marks as picked is `selected`.
- `x` and `y` are a position everywhere but in a scroll's `by` and `moved`, its distances.
- A scroll with no `target` scrolls the page: a web page as a whole or, where the page itself does not
  scroll (every native app, a web app laid out to the window), the scroll area at the middle of the window.
- A key by one set of names on every platform (protocol.schema.json, `key_name`), or one character.
  Symphony reads whatever the agent wrote into them; the adapter's `lib/keys.mjs` translates each to the
  platform's own, and refuses the ones it has no key for. A character it has no key for is entered as text instead (`é`), and
  refused only with a modifier other than shift.
- An action reaches the element as it is now. An app that builds a row again gives it a new element
  in the platform's eyes: a handle whose element was built again is resolved anew, or answers
  `stale`, and a new find or look never answers a handle bound to the element that is gone.
- An action answers once the platform answered it, and never before: a refusal that comes late is the
  call's error, with its reason. An action that gets no answer in time is a `timeout`.
- A handle is good for as long as its element is in the app, as far as the platform can tell the
  element itself. The web can: a page keeps its elements, so a handle is good until its element is
  removed or another page takes the page's place, and a change of the address that keeps the page
  (`history.pushState`, a hash) ends none. macOS and Android can't: a handle stands for a place in the
  page source, or for an id UiAutomator2 may find again by its query, and either may be another element in
  another view. There every handle ends when the app is started or launched again and when a location, a
  place or a catalog entry is opened, on Android also after a back and a change of the device or the appearance. A
  handle that ended answers `stale`; so does, everywhere, one whose element left the view (a closed
  menu's item, a removed row), never the element that took its place. `not_found` is a locator
  nothing matches, never a handle; the runner then answers `ui_find` with an empty list, and refuses
  an action's target or a wait.
- `find` describes at most the first 20 elements its query matched (`FIND_LIMIT` in
  `lib/protocol.mjs`), with `more: true` when others matched too: ask the platform for no more
  than that where its query can stop early, and read their attributes with its bulk call where it
  has one.
- `find`'s `text` is contained in the element's text, white space collapsed and case ignored; the elements whose
  whole text it is come first, then the shorter text before the longer (android-appium orders so among the ones
  UiAutomator2 answered). With `whole_text_only` it is the whole text, case-sensitive: Symphony asks so for a
  place's proof and steps, and first for an action's target. A text no element has is then looked for in the
  names, in the platform's order: the elements whose whole name it is, else those whose name contains it. A row, a
  field and a dialog have a name and no text, and whoever reads their words on the screen asks for them as a
  text. Not beside a `name`, nor with `whole_text_only`. A name and a test id are always the whole one.
- `start` answers the `appearance` the app opened in, the one it was given or the platform's own: the
  runner puts the app back in it when another product of the pass, or an earlier step, changed it.
- An app that keeps its light and dark in its page's local storage, as its manifest says, is not switched by the
  platform's: `start` gets what the storage holds before the first page loads (the target's `local_storage`) and
  `appearance` what the mode asked for is there (its own `local_storage`, null for a key to remove). The adapter
  stores exactly that, loads the page again and answers what the storage held before (`stored_before`); which
  appearance that was is Symphony's to say, never the adapter's.
- A click, a typing or a key answers `changed` when the adapter knows whether the screen changed after it, and leaves
  it out when it cannot: never a guess. `lib/screen_change.mjs` tells it, the same file (with `lib/png.mjs`) in every
  adapter: `false` only when the screen's picture is the one before, to the byte, once a change has had its time to
  show; `true` when the app's structure changed and the picture with it, or when the pictures differ where nothing
  moves by itself. A tree alone cannot tell: it holds no unnamed control, drawn content or native menu.
- A key answers `focused`, the element that has the keyboard focus after it (null: none has), when the platform says
  so at no cost of its own; an adapter that would have to read the whole screen for it leaves it out.
- A browser's click, typing or key that takes the tab to another page, or on its way to one, answers that `page`, and
  `open` the page it took the tab to, once it has loaded (one the server answers with an error is open too, its
  `http_status` saying so; only what shows no page of the server's is `not_found`), or with `back` landed on (protocol.schema.json, page): its `url` and `title`, `outside_app`, the
  `error` of one that failed to load, `loading` while it still does. `status` answers the page the tab shows, which a wait in vain says too. An app has no
  page and leaves it out.
- The `value` of a control that holds a choice (a select, a pop-up button, a segmented control, a radio
  group, a slider, a stepper) is what it has chosen, wherever the platform tells it.
- `status` answers the app's `report` when the app writes one: its page, and what else it says of itself.
- `open` with `request` (declared as `ui_open.request`) is for an app that reads a request file
  (`target.qa_root.open_request`): write it with an id, wait for the answer to that id, and answer the
  app's refusal (`not_found`) as `not_found`, and its own failure to show it (`error`) as `not_shown`,
  each with its words. The app takes each request once, moving the file away
  before it reads it, and gives up with its own reason before the adapter does; the adapter clears the
  file at every launch, a relaunch and an update's among them.
- Errors from the closed list only: `stale`, `not_found`, `timeout`, `gap`, `environment_fault`,
  `app_crashed`, `not_shown`, `invalid_params`, `adapter_fault`. The driver's own error text goes in
  `data.detail`, never as a type or a code.
- An element an action is for that is hidden, disabled or covered by another is answered at once where the platform
  tells it, as `not_shown` with what covers it and what to do, never waited on until a `timeout`.
  What the platform itself gives the element's click to is no cover: a web control's own `<label>`, drawn over it
  or in its place, takes the click for it.
- A missing OS permission grant answers `environment_fault` with `data.grant` naming it (and is listed
  in `requires` as `<what>-grant`). It never hangs, loops or fails a test.

## Places are not the adapter's

An app's named places (the manifest's `ui.<platform>.places`) are opened, proved and listed by
Symphony's shared code (`SymphonyElixir.UiDriver.PlaceOpening`) over the methods above: `open`,
`find`, the actions and `status`. An adapter never hears of a place, so a new one has them all. The
nearest names told when nothing matches are found there too (`SymphonyElixir.UiDriver.NearestNames`).

## Capabilities

Declare every tool and variant: `supported`, `limited` with the `limit`, or `unsupported` with the
`reason`. The core tools must be `supported`. A tool declared `unsupported` answers `gap` with its
reason. Declare only what the conformance suite proves; never guess.

A supported tool whose native query is slower than the protocol expects (a broad `ui_find` must
answer within a sixth of a call's bound) declares `max_ms`, the longest one call takes on the
fixture's slowest view, and `limit`, why: `{"status": "supported", "max_ms": 300000, "limit": "..."}`.
It is listed among the gaps, and the conformance suite holds the adapter to that bound instead.

`requires` lists what the host must have to run the adapter, each with a version or `true`
(`{"node": "22"}`). Placement skips a host that lacks one. Host tools such as Xcode or the Android
SDK belong here, never inside the adapter.

## Prove it

The conformance suite runs the same cases against every adapter: the core verbs, each group, then
the error semantics. Start the platform's fixture app, then run the suite:

```bash
node test/ui_adapters/fixtures/web/server.mjs &          # the web fixture, on 127.0.0.1:4173
(cd adapters/<name> && npm ci)
mix ui_adapters.conformance <name>
```

The suite proves the adapter behind the protocol. To prove what an agent reads, run every QA tool on a
product of this repository's manifest, through a QA run's MCP session, with right and wrong arguments
(`test/support/ui_tools_exercise.exs`). Each call prints its time, the start of its answer and its
pictures' size, and the summary names each failure and each tool or variant not called:

```bash
mix ui_adapters.conformance macos-appium --product mac-app --adapters-directory <adapters>
```

To prove the places a product declares, with no agent (each opened from another one with its params'
examples, its proof read on screen, a proof that also holds elsewhere refused):

```bash
mix ui_places.check web-playwright --product fixture
mix ui_places.check macos-appium --product mac-app --places home,ticket --adapters-directory <adapters>
mix ui_places.check macos-appium --product mac-app --base origin/main   # those the change reaches
```

The template passes `hello` and fails on the core verbs: the suite catches an empty adapter. The
adapter is done when the whole suite passes.

Besides the groups, each tool an old QA driver's tool retired into (`priv/ui_driver/tool_mapping.json`)
has its own case (`tool ui_install`, `tool ui_update_feed`, `tool ui_requests`, `tool ui_catalog_list`,
`tool ui_catalog_draw`, `tool ui_open.catalog`, `tool ui_look.window`, `tool ui_look.screen`, `tool ui_look.crop`, `tool ui_scroll.edge`,
`tool ui_scroll.lines`, `tool ui_drag`, `tool ui_upload`, `tool ui_upload.downloads`, `tool ui_dialog`,
`tool ui_select`, `tool ui_tabs`, `tool ui_open.back`, `tool ui_appearance.reduced_motion`) that checks what the tool does, not only its answer's shape;
`tool_cases` in `priv/ui_driver/xcuitest_mapping.json` names the old tools each one proves.
`tool ui_update_feed` runs the whole update flow: install N with the feed of N+1, an up-to-date check
(`none`), a refused one (`forbidden`, 403), then an update the app installs itself and the relaunch it
asks for, followed to N+1. The old QA
driver's XCUITest cases are conformance cases too, one each (`test/support/ui_adapter_window_checks.exs`), on the fixture's
`window_pads`; `priv/ui_driver/xcuitest_mapping.json` maps each XCUITest case to its conformance case.

`macos-appium`'s fixture is QaFixture's conformance pad (`macos/UITests/QaFixture/ConformancePad.swift`,
`qa-fixture://home` and `qa-fixture://other`; a gallery with `--entries`, `--open <component>
--variation <state> --appearance <light|dark>` and `--shot-list <file>`, which draws a list of entries in one run; its element report and API requests under the QA root its
target's `qa_root` names; its own updater,
`FixtureUpdater.swift`), with its window pads, built, copied to `/tmp/symphony-qa-fixture` as the
build `ui_install` installs, its release pair made by `test/ui_adapters/fixtures/macos/release-pair.sh`, and registered with Launch Services on a Mac
provisioned by `scripts/qa-vm/provision.sh --appium-mac2` (WebDriverAgentMac at
`/opt/symphony/wda-mac/<version>` signed with the host's own certificate, Automation Mode without a
password, the Accessibility and Screen Recording grants), on
the desktop it holds for the suite (`ui-adapters-ci.yml` shows the steps). The adapter keeps its
logs under `$UI_EVIDENCE_DIR/adapter-logs/<started at>-*/`: `stage.log` (where `start` got to),
`xcodebuild.log` and WebDriverAgentMac's result bundle (the runner's own output), `appium.log`, and
the test run it gave WebDriverAgentMac, with the port it listens on. A `start` that times out in
the suite prints their last lines; CI uploads them when the job fails. They are kept on every run,
since a fault's diagnosis reads them, and Appium's log never holds what was typed: its log filters
(`appium-log-filters.json`, as `android-appium`'s, plus `macos: keys`' keys) write `**SECURE**` in
its place.

`android-appium`'s fixture is a small app built without Gradle
(`test/ui_adapters/fixtures/android/build.sh`, package `com.tonypine.symphony.qafixture`,
`qa-fixture://home` and `qa-fixture://other`), installed on an emulator booted first with
`node adapters/android-appium/bin/emulator.mjs boot` and `install <apk>`, and copied to
`/tmp/symphony-qa-fixture/qa-fixture.apk`, the build `ui_install` installs and the target's `app_path`
each case starts from. A session uninstalls at close only the packages it installed that the emulator
did not hold when it started, so the fixture installed first outlives every case. The suite needs KVM, so it
runs only in CI (`ui adapters (android: appium)`), never on a laptop or a host. The adapter keeps
its own logs only when asked to: when `$UI_EVIDENCE_DIR/adapter-logs` is there as it starts, which
the conformance suite makes and a QA run on a product never does. It then keeps them under
`$UI_EVIDENCE_DIR/adapter-logs/<started at>-*/`: `appium.log`, and at close `logcat.log`, the
device's last warnings and errors (the app's and UiAutomator2's crashes and ANRs), or why adb could
not read them. Asked or not, Appium's log never holds what was typed: its log filters
(`appium-log-filters.json`, Appium's `--log-filters`) write `**SECURE**` in place of the
text sent to an element and the keys pressed.

## A desktop adapter on a host

An adapter that drives a desktop (`requires.desktop`) runs on a macOS host as that desktop's user,
`symphony-desktop`, in a long-lived desktop session (`host_agent/internal/desktop`): refused while
anyone else is at the console, holding the desktop lock for the QA pass (`pass_id`, shared by the
pass's sessions) until its last session closes, crashes or the run stops. When the pass takes the
desktop and again before it gives it back, every `symphony-desktop` process outside its login session
(an executable outside the system's folders, by the path the kernel ran it from, never its argv[0],
which a process sets itself; the agent's own process is never one) is ended, TERM then KILL: an app the adapter opened
through Launch Services is not in the adapter's process group, and must not live on into the next
ticket's home. A launchd job the desktop user did not have when the pass took the desktop is unloaded
first, its plist in the user's `Library/LaunchAgents` removed: it would start its app again. One that was
there at the take is left, and so is every one when the take's record is lost. While
something will not end, the desktop is given to no one and not offered to placement, and the host's
status and its report name it. While the pass holds the
desktop, `symphony-desktop` holds the sandbox's home, as it does for a desktop job, so the adapter
reads the builds the run made there (`ui_install`); the home is closed again when the pass's last
session ends. What it writes under
`UI_EVIDENCE_DIR` stays on the host, under `/var/db/symphony-ui-evidence/<ticket>/<pass>` (root's,
0711, the pass's folder the adapter's user's alone), and the runner reads it back through the relay
(`GET /run/ui-session/evidence`). The agent refuses the session, naming the folder and its mode, when
the adapter's user cannot pass through a folder above its own: the adapter would die on its first
write. The host offers each OS grant provisioning recorded as given in
`/var/db/symphony-desktop-grants.json` as a capability (`accessibility-grant`), so placement sends the
run only where its adapter's grants are. A grant provisioning could not read (the TCC database
behind SIP) is recorded as unknown and not offered; once given by hand in System Settings, it is
recorded with `scripts/qa-vm/provision.sh --record-grant <grant> <host>`, and a later
provisioning run that can't read the database keeps it.

## How a relayed adapter ended

The host agent keeps the last 8 KiB of a relayed adapter's stderr. When the adapter ends the session
itself (it exits, closes its stdout, or its stdin refuses a request), the agent writes one more line
after its last: the `$/ended` notification (`priv/ui_driver/protocol.schema.json`, `ended`), params
`{status, stderr, input_ended}`: how its process ended, that stderr, and whether its input had ended
before it did (an agent older than `input_ended` leaves it out). The runner's session answers the
calls the stream's end fails with them, so an adapter that dies at its start is "the adapter ended
before it answered hello: the adapter exited with status 1: Error: EACCES: ...; its input was still
open", never a bare "the adapter closed its stream". The agent logs every session's end with the
same, and each relay direction's copy error.

Every adapter says on its stderr when its input ends (the shared `lib/protocol.mjs`), so one that
exits after that says why. An adapter serves until its input ends: one whose input was still open
when it ended was ended by something else.

`web-playwright` also keeps a log, `adapter.log` in `$UI_EVIDENCE_DIR`: one line per request (its
method, id, outcome or error code and duration, never its params, typed text, URLs or what a page
holds) and its lifecycle (started, browser launched and exited, input ended, exiting with its status).
The runner adds its last lines to the `adapter_gone` detail (`SymphonyElixir.Runner.UiSessions`,
read from the sandbox, or back from the host for an adapter run outside it), and keeps it on the
ticket as a file of the QA pass when the pass ends, with the run's secrets taken out, so it stays
after the sandbox is gone; a log that cannot be read back leaves a note saying why.

On a Linux host the agent runs the adapter in the ticket's container with `docker exec -i ...
setsid -w`: runc starts an exec's process as a session leader, so `setsid` forks, and without `-w`
its parent ended the exec at once; Docker then closed the exec's streams, and the adapter's stdin,
two seconds later.

## An emulator adapter on a host

`android-appium` (`requires: {"android-emulator": true}`) needs no desktop: it runs in the run's
sandbox as the sandbox's user, and boots the sandbox's own emulator there, kept warm for the
sandbox's life (`$HOME/.symphony-android`; on a Mac, for its session's life), on its own ports and
its own adb server. It finds the
Android SDK from `adb` on `PATH` and uses the one system image installed under it; nothing is
downloaded.

Two tickets' emulators never meet. An adb server attaches every emulator it finds on the loopback's
ports 5555 to 5585, so isolation comes from the loopback, not the ports. On Linux each sandbox is a
container with a loopback of its own. On a Mac every sandbox user shares one loopback, so a Mac
runs one Android session at a time. A session marks its sandbox once its adapter has started (a
failed launch leaves no mark); while it lives, another ticket's session is refused and the host
offers no `android-emulator`. When the session ends (closed, its adapter exited, or its relay
ended), the agent stops that sandbox user's emulator and clears the mark, so `hvf` is offered again
and the same ticket's next Android run qualifies. On Linux, where the emulator stays, the pass's end has
the app ended and asked for on the device (`bin/end-app`). At start, before its first report, the agent
clears every mark no live session holds or whose sandbox user is gone, so a restart or a removal
that failed halfway never leaves the Mac blocked (`host_agent/internal/sandbox/macuser/emulator.go`).

A Linux host offers `android-emulator: kvm` only when its sandboxes can use it: the run image of its
architecture carries the emulator (amd64; arm64's is skipped while sdkmanager's linux-aarch64
emulator is unverified) and `/dev/kvm` is read-write for its group or for everyone (the Docker
driver gives each sandbox the device and its group). Why it offers none is logged. A Mac offers
`hvf` when the Hypervisor framework is there and the SDK is provisioned at
`/opt/symphony/android-sdk`. A run of an Android product tries, in order: a Windows host's Linux VM
(Hyper-V), an OrbStack Linux VM, then a Mac (`RepoManifest.placement/2`,
`RemoteRuns.Placement.pick_in_order/3`). With hosts but no emulator it is held as "No host with
android-emulator"; with no host taking runs at all, as `no_host`. The screen's density is the
emulator's (`wm density` over 160), which `lib/layout_px.mjs` converts with.

## Ship it

- CI: add a job `ui adapters (<platform>: <tool>)` to `.github/workflows/ui-adapters-ci.yml`, filtered
  on the adapter's folder, the protocol and the conformance suite. The `ui-adapters-ci` gate counts it.
  It tests the adapter alone, on its fixture app: a product's places are the product's own check (the Mac
  app's run in `macos-checks.yml`).
- Build: `scripts/build-adapter.sh <name> <platform>` packs the folder, its packages installed, per
  tree hash. The release workflow publishes it as `ghcr.io/tonypine/symphony-ui-adapter-<name>:<tree>`.
