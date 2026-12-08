defmodule SymphonyElixir.QaDriver do
  @moduledoc """
  Host-side driver behind the QA `qa_*` tools for the `macos_app` playbook.

  The QA agent runs sandboxed and cannot build Swift, launch GUI apps or read the
  screen, so Symphony does those few things for it, one driver per QA pass, on
  the QA host (`:worker_host`, `auto_review.worker_host`): a QA VM reached over
  SSH, never the Symphony host (see "QA host" below). Every tool argument is
  checked here before anything runs:

  - `qa_build` builds nothing in the pass: it takes the app Symphony built on the
    QA host for the tree the worktree's `HEAD` holds (the QA pre-build,
    `SymphonyElixir.QaBuild`), and says so (`prebuilt: true`). A build still queued
    or running is waited for, and one nobody asked for (the head moved after
    dispatch) is asked for first; meanwhile the driver calls `:heartbeat`, so the
    run's stall check sees it working. A build that failed is the tool's result,
    one that could not run is `qa_build_unavailable`, and a stored app gone from
    the QA host is built once more. The pass's first `qa_build` of a commit tries
    once more a build that could not run before (`ask_again: true`), whoever
    started the pass, so an old record never fails it untried. It refuses a worktree with edits outside
    `qa-evidence/` and the folders Symphony itself creates there (see
    `SymphonyElixir.AgentEnv.owned_dirs/0`), gitignored files included: none may
    exist before the first `qa_build`, and after one none may appear or change;
  - a successful `qa_build` copies the stored `.app`, which must be a real `.app`
    directory, into the pass's run directory on the QA host;
  - `qa_launch_app` starts only that copy, only while the worktree is as the
    last build left it. The app always
    gets `SYMPHONY_BAR_QA_ROOT` pointing at the run directory, so it never
    touches real settings or secrets, and `SYMPHONY_QA_OPENROUTER_URL` pointing
    at this pass's `SymphonyElixir.OpenRouter.Stub`, so its OpenRouter flows
    never need a real key (see "OpenRouter stub" below). With `api_fixtures`,
    a directory in the PR checkout (see
    `SymphonyElixir.QaDriver.Checks.read_fixture_dir/4`: regular files only, at
    most 5 MB), the launch copies its checked files as a tar into a fresh
    `api-fixtures-<n>/` in the run directory and sets
    `SYMPHONY_BAR_QA_API_FIXTURES` to that copy, so the app reads Symphony's
    local API from those JSON files; the shared base beside the directory
    (`_base`), which answers every read the fixture does not state, goes into
    the copy under `_base/`;
  - `qa_quit_app`, `qa_screenshot`, `qa_ax_tree`, `qa_ax_press`,
    `qa_ax_set_value`, `qa_ax_select`, `qa_click`, `qa_hover`,
    `qa_context_menu`, `qa_drag`, `qa_scroll`, `qa_key` and `qa_resize_window` accept only a PID this driver launched and that is still
    running; `qa_check_app` also reports on one that has exited, and
    `qa_wait_check` waits up to 120 seconds inside Symphony (`:sleep`), then
    answers as `qa_check_app`, so no QA session sleeps in its own shell;
  - `qa_drag` makes a real drag between two targets (an element path or a
    point each), as a mouse does: button down at the start, a held pause,
    moves in steps, button up at the end, through the HID tap, after the same
    checks as `qa_click` at both ends;
  - `qa_elements`, `qa_scroll_to` and `qa_measure_elements` read the element report a QA-mode
    app writes in its QA root (`elements/<pid>.json`, see `SymphonyElixir.QaDriver.Elements`):
    `qa_elements` lists the named elements on screen with the frames of their parts, the app's
    state (the page shown, the ticket open, the selected and focused elements) and the naming
    scheme; `qa_scroll_to` scrolls with the helper, as `qa_scroll` does, until the app reports a
    named element wholly shown; `qa_measure_elements` gives the distance and the alignment between two
    named elements or parts from their reported frames, not from a picture. `qa_check_app` and
    `qa_wait_check` add the app's state from the same report (`app_state`). An app without the
    report (a release build, or one from before it) answers `qa_elements_missing`;
  - `qa_crop` and `qa_measure` work on a picture already in `qa-evidence/`, on
    this host, without the QA host or any tool (`SymphonyElixir.QaDriver.Picture`):
    a crop enlarged as a new evidence picture, and distances, edges and their
    alignment in points;
  - `qa_ax_select` selects a table or outline row (which answers no AXPress)
    through `AXSelectedRows` or `AXSelected`; `qa_click` clicks an element's
    frame centre only when the app's window is on screen there and the
    accessibility hit test finds the app under it (the window list decides when
    the hit test has no answer), so a window that lets clicks through never
    counts as covering, and `qa_key` presses a named key with modifiers in the app's focused window.
    `qa_click` moves the real pointer to the element or point first (SwiftUI
    buttons and links check where it is when the mouse goes up), clicks through
    the HID tap as a mouse does once the app is the active app (else
    `not_frontmost`, naming the active app), and presses an element with
    `AXPress` when the click changed nothing; `qa_hover` moves the pointer
    over an element or point and waits for the app to settle, and
    `qa_context_menu` right-clicks one and lists the menu that opens.
    `qa_scroll` posts scroll-wheel events in the scroll area at an element or
    point, by a `dx`/`dy` delta or to an `edge`, as a trackpad does: a SwiftUI
    list answers no key that scrolls it. They pass the same checks as
    `qa_click` before the pointer moves.
    The helper posts their key events, right clicks and scrolls to the app's
    PID alone (a scroll the app took no part of is posted again where the
    pointer is, over the app's own window);
  - screenshots land in `qa-evidence/` under the worktree, always as new files:
    a name that already exists, symlinks included, is refused rather than
    followed or replaced;
  - `qa_put_file` hands the app a fixture file the agent wrote (a test
    `symphony.yml`, a `WORKFLOW.md`). It reads only a regular file of at most
    1 MB that resolves inside the worktree or the pass's `$TMPDIR` (`:tmp_dir`),
    and refuses a symlink, a file with other hard links, and a file swapped
    between the check and the read. It copies the checked bytes into the run
    directory's `files/` on the QA host and returns that path there;
  - `qa_put_checkout` hands the app a git checkout: a `git bundle` the agent
    made, read with the same checks as `qa_put_file`, is cloned (without hooks)
    into the run directory's `checkouts/<name>` on the QA host, and its
    `origin` is set to the `https://github.com/<owner>/<repo>` URL the agent
    names. Nothing is fetched from GitHub;
  - `qa_open_status_menu` opens a launched app's status-bar menu on screen and
    returns its window, for `qa_screenshot`. Pressing the status item through
    Accessibility blocks until the menu closes, so the driver asks the app
    instead: it writes `status-menu/open-<pid>` under the app's QA root, which
    the app (in QA mode only) takes away before opening the menu as a click
    would, then waits for the menu's window (the pop-up menu layer, 101) in the
    helper's window list. A menu that does not open in time takes the request
    back and fails with `qa_status_menu_not_opened`;
  - `qa_sample` runs `/usr/bin/sample <pid> <seconds> -mayDie -file <path>` on
    the QA host against a running app this driver launched, for 1 to 10
    seconds, copies the report into `qa-evidence/<name>.txt` (a new file, as a
    screenshot) and returns the main thread's heaviest path in its call graph.
    A PID the pass did not launch, an app that exited, and a process `sample`
    cannot find all answer `qa_no_app`;
  - `qa_api_requests` returns the requests the apps of one QA root (its `root`,
    by default the last launch's) logged there and no call returned yet: the
    moves (POST, DELETE) from `api-requests.jsonl` and the reads (GET) from
    `api-reads.jsonl`, each with its `at` time, `method` and `path`, oldest
    first. `method` and `path` narrow the list, and the requests they leave out
    are kept for a later call; at most the last 500 that match are returned,
    `dropped` counting the rest. It takes the logs away, so the next call returns
    only newer ones. The QA root is on the QA VM, so the agent cannot read the
    logs itself.

  QA roots: every launch shares the pass's first QA root (root 1, `app-root/` in
  the run directory on the QA host), so what a
  launch saved is there for the next one. `qa_launch_app` with `fresh_root: true`
  makes a new, empty root instead (`qa-root-<n>/` beside the first, numbered from
  2) for a step that needs the app's first run, a reset of its settings, or a
  state no earlier launch touched; with `root: <n>` it reuses a root the pass
  already has and refuses any other, naming the pass's roots. Each launch returns
  its root's number, gets the same API fixtures, stand-ins and `launch_env`, and
  keeps its root: `qa_open_status_menu` writes into it, `qa_check_app` names it,
  and a release pair's app is relaunched in it. A fresh root stays once it exists,
  even when its app then fails to start, so numbers are never reused.

  Release pair: `qa_build_release_pair` builds release N of the app and its
  update N+1, signed with the QA host's test signing identity, into the run
  directory; `qa_launch_app` with `release_pair: true` starts
  a fresh copy of N with the pair's update feed beside it; `qa_relaunched_app`
  starts the app N's update helper asks for after an install or a rollback; and
  `qa_update_feed` reads and switches the feed. See
  `SymphonyElixir.QaDriver.ReleasePair`. When the driver stops it also stops the
  feed and any process whose command line names the run directory.

  Appearance: `qa_launch_app`'s `appearance`, `light` or `dark` (the playbook's QA target
  appearance, `dark` by default, when the call names none), sets
  `SYMPHONY_BAR_QA_APPEARANCE`, which Symphony's own app reads, and injects the
  appearance library (`priv/qa_driver/symphony-qa-appearance.m`, built in the
  run directory on the QA host) with `DYLD_INSERT_LIBRARIES`: it reads the same
  variable and sets any AppKit app's appearance as the app finishes launching,
  so the app draws in that appearance whatever the host's. AppKit reads the
  system appearance from the global defaults only, so a launch argument such as
  `-AppleInterfaceStyle Dark` cannot do it; a light launch still passes
  `-NSRequiresAquaSystemAppearance YES`, which AppKit does read from the
  arguments. The host's own appearance is never switched: a pass that dies would
  leave it switched for the next one, and switching it needs Apple Events.

  Environment: while the pass's `live` server runs (`start_dev_server/3`),
  `qa_launch_app` gives the app its control URL and token, so the app's moves
  reach that server; `environment: "fixture"` launches it without them, on its
  state fixtures, and `environment: "live"` without a live server is refused
  (`qa_live_server_missing`).

  Opening page: `qa_launch_app`'s `page` (a page of Symphony.app's window, by its name or
  title, `SymphonyElixir.QaDriver.Pages`) sets `SYMPHONY_BAR_QA_OPEN_VIEW`, and `ticket` (an
  identifier) sets `SYMPHONY_BAR_QA_OPEN_TICKET`: the app opens its window there at launch, the
  ticket's page over the page when both are given, and the launch result names them (`page`,
  `ticket`). A page the window lacks is refused (`qa_unknown_page`, naming the pages it has).

  App stand-ins: besides `api_fixtures`, `qa_launch_app` takes five optional
  arguments that point the app at stand-ins instead of real services, all only
  in QA mode:

  - `gh_stub_port` (one of the pass's host ports) sets `SYMPHONY_BAR_GH` to
    Symphony's own fake `gh` script, written into the run directory's `bin/`,
    and `SYMPHONY_QA_GH_URL` to `http://localhost:<port>`. The fake sends each
    call's arguments to the agent's server there (`argc` and one `arg` form
    field per argument, in order) and prints its answer: a 200 on stdout with
    exit status 0, anything else on stderr with exit status 1. The script is
    Symphony's, so the app never runs code the agent wrote;
  - `linear_stub_port` sets `SYMPHONY_QA_LINEAR_URL` to
    `http://localhost:<port>/graphql`, where the Add Repo sheet sends its
    Linear queries;
  - `open_panel_dir` (a path `qa_put_checkout` returned in this pass) sets
    `SYMPHONY_BAR_QA_OPEN_PANEL_DIR`, the folder the app's folder picker opens
    in, so the agent can choose that checkout with the panel's Choose button;
  - `update_feed_port` (one of the pass's host ports) sets `SYMPHONY_BAR_UPDATE_URL`
    to `http://localhost:<port>/releases/latest`, the release feed the app's
    update checks read instead of GitHub's;
  - `update_check_interval_seconds` (a positive integer) sets
    `SYMPHONY_BAR_UPDATE_CHECK_INTERVAL`, the seconds between the app's
    background update checks.

  Screenshots and accessibility calls run in Symphony's Swift helper, compiled
  into the pass's run directory on the QA host, under the Screen Recording and
  Accessibility grants on the QA host's `sshd-keygen-wrapper`. Without them the
  tools fail with `qa_permission_missing` and tell the agent to mark the app
  steps `blocked`, finish the other playbooks' steps and answer `blocked`.

  The driver's private directory on this host (the canary, and staging for what
  it copies to and from the QA host) is a `0700` directory under Symphony's
  state root, outside every path the agent sandbox may write.

  Window sizes: `qa_resize_window` without a size sets an app's window to the
  playbook's QA target size (`window_width`×`window_height`, 2560×1440 pt by
  default, `SymphonyElixir.PlaybookSettings`), or the screen's usable area when
  that is smaller, where QA runs the walkthrough, its screenshots and the design
  check, and the driver remembers the size it reached (`target_resize/1`); a
  `width` and `height` set another size, for a ticket about one. `qa_check_app`
  then says whether the app still runs, answers an accessibility request within
  10 seconds, and has left no new `~/Library/Logs/DiagnosticReports/<executable>*`
  crash report (listed on the QA host at launch and again at each check), naming
  the page the agent passes and that window size in each problem. A target resize
  on a screen under the target size marks the pass limited, which
  `SymphonyElixir.QaAgent` reports as `blocked`. A `pass` with no target resize at
  all (`target_resize/1` is `nil`) is `inconclusive` (an epic review reports it
  `blocked`, unless it launched no app, `launched_app?/1`), unless the pass
  answered `scope: none`: then `app_check/1` says whether it built, launched and
  checked the app, which is the whole check of such a pass.

  OpenRouter stub: the first `qa_launch_app` starts a
  `SymphonyElixir.OpenRouter.Stub` in this BEAM, on `127.0.0.1`, and every app
  of the pass gets its URL. The app, and the Symphony it runs, use it only in QA
  mode (`SymphonyElixir.OpenRouter.base_url/1`).

  Host ports: the driver picks three free ports on this host's loopback for the
  pass (`host_ports/1`, `QA_HOST_PORTS` in the QA agent's prompt and
  environment; the pre-build runs outside the pass and gets none). The agent serves the app's stubs and proxies on `127.0.0.1` at
  those ports, and the app reaches them at `http://localhost:<port>`.

  When the driver stops (the QA pass ends or crashes) it quits every app it
  launched, stops the stub, closes the host-port tunnel and removes its private
  directory and the run directory.

  QA host: the build, the app and the helper run on the QA host through
  `SymphonyElixir.QaDriver.Remote`, never on the Symphony host, where PR code
  would run with the operator's access. Without a `:worker_host` every tool
  fails with `qa_worker_missing`, which names the QA VM setup, and nothing is
  built or launched. A QA host that is this Mac under another name (same
  `IOPlatformUUID`, see `SymphonyElixir.QaDriver.Machine`) is refused at start
  with `qa_worker_same_machine`.
  The worktree checks stay on the Symphony host; `qa_build` copies the stored
  bundle into the run directory's `builds/` and launches it from that copy. The agent
  cannot write on the QA host, so the copy is not checked again before launch. Screenshots are
  captured there and copied back into `qa-evidence/`, and `qa_put_file` and
  `api_fixtures` copy fixtures there (`api_fixtures` as a tar of the checked
  files), because the app cannot read the Symphony host's files. Each
  app's SSH session forwards a random loopback port on the QA host back to the
  stub (`ssh -R`), and the app gets that port's URL. At start the driver also
  opens one SSH session that forwards each host port from the QA host's
  loopback to the same port here (`SymphonyElixir.QaDriver.Remote.tunnel/3`),
  so `localhost` means the same service on both machines: an app on the bridged
  QA VM cannot reach this host's NAT address, and macOS asks a person before an
  app connects to a LAN address, while loopback needs no permission. A forward
  the QA host refuses is retried on fresh ports; a tunnel that still cannot open
  makes `host_ports/1` return the reason, and the QA pass is `blocked` with it.
  A tunnel that closes during the pass is reopened at the next `qa_launch_app`,
  which fails with `qa_host_tunnel_failed` when it cannot. A QA host that can reach
  the operator's credentials or holds push credentials is refused at start,
  and every tool then fails with `qa_worker_unsafe`.

  Next, the driver looks for each executable the playbook `requires` with `command -v`, in the
  shell and environment the build gets (over SSH on the QA host). `host_check/1` returns the
  ones missing, and the QA pass is `blocked` before the agent starts: the QA host needs
  provisioning (`scripts/qa-vm/provision.sh`), which is not the project's defect.

  Component Gallery: `qa_gallery` and `qa_gallery_open` show the second program in
  Symphony.app's bundle (`SymphonyElixir.QaDriver.Gallery`): the first lists its entries,
  or draws one entry into `qa-evidence/` without a window; the second launches the build on the
  gallery's fixture folder, where the app starts the gallery in its place, open on one entry. Both
  fail with `qa_gallery_missing` on a bundle without it. `gallery_changes/1`, which no agent
  calls, is the stepped pass's Gallery step: the pictures the change changed, drawn and compared
  with its base's.

  Dev server: `start_dev_server/3` runs the project's `verification.dev_server`
  on the QA host, beside the app (`SymphonyElixir.QaDriver.DevServer`), and the
  driver stops it when it stops, after the apps and before the run directory
  goes. One pass at a time runs a server on a QA host's port: the driver takes
  the port's lease first (`SymphonyElixir.QaDriver.DevServerLease`), waiting
  while another pass's driver holds it, and gives it back once its own server
  stopped. Every `qa_launch_app` also gives the app the playbook's `launch_env`
  after Symphony's own variables (`SymphonyElixir.PlaybookSettings`),
  and refuses a name Symphony sets itself, then the running server's own
  `launch_env` (a `live` server's control URL and token).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{AgentEnv, OpenRouter, PathSafety, QaBuild, Workspace}
  alias SymphonyElixir.PlaybookSettings
  alias SymphonyElixir.QaDriver.{Checks, Cursor, DevServer, DevServerLease, Elements, Gallery, Machine, Pages, Picture}
  alias SymphonyElixir.QaDriver.{ReleasePair, Remote, SafeHost}

  @evidence_dir "qa-evidence"
  @qa_root_env "SYMPHONY_BAR_QA_ROOT"
  @api_fixtures_env "SYMPHONY_BAR_QA_API_FIXTURES"
  @api_fixtures_base "_base"
  @appearance_env "SYMPHONY_BAR_QA_APPEARANCE"
  @open_view_env "SYMPHONY_BAR_QA_OPEN_VIEW"
  @open_ticket_env "SYMPHONY_BAR_QA_OPEN_TICKET"
  @appearances ~w(light dark)
  # AppKit reads this default from the launch arguments too. There is none for dark: the
  # appearance library does both.
  @appearance_args %{"light" => ["-NSRequiresAquaSystemAppearance", "YES"]}
  # The window layer of a pop-up menu (`kCGPopUpMenuWindowLevel`), where the
  # status item's menu opens.
  @menu_layer 101
  # How many times, and how many ms apart, `qa_open_status_menu` looks for the menu.
  @status_menu_poll {40, 250}
  # The app logs each move (POST, DELETE) it sends its API here, under its QA root,
  # and each read (GET) beside it.
  @api_requests_log "api-requests.jsonl"
  @api_reads_log "api-reads.jsonl"
  @max_api_requests 500
  # The QA host's loopback ports an app's SSH session may forward to the stub,
  # and the ports the release pair's feed may listen on there.
  @stub_remote_ports 20_000..59_999
  @host_port_count 3
  @tunnel_attempts 3
  # Two Symphony releases and a release build of the app.
  @default_release_pair_timeout_ms 1_800_000
  # How many ms apart `qa_relaunched_app` looks for the update helper's request.
  @relaunch_poll_ms 1_000
  @default_relaunch_wait_s 60
  # How many times, and how many ms apart, the driver asks a starting feed for its mode.
  @feed_poll {50, 100}
  @feed_attempts 3
  @helper_timeout_ms 30_000
  # Prints each executable `command -v` cannot find, then a line that says the check ran.
  @tool_check_script ~S(for tool in "$@"; do command -v "$tool" >/dev/null 2>&1 || printf 'symphony-qa-missing-tool:%s\n' "$tool"; done; printf 'symphony-qa-tools:checked\n')
  @screenshot_timeout_ms 15_000
  # `qa_sample`: `/usr/bin/sample` on the QA host, for 1 to 10 seconds (3 by
  # default), plus the time it takes to symbolicate and write its report.
  @sample_command "/usr/bin/sample"
  @max_sample_seconds 10
  @default_sample_seconds 3
  @sample_overhead_ms 60_000
  @max_sample_frames 200
  @output_limit 8_000
  @app_output_limit 16_000
  @tree_bytes_limit 100_000
  @max_running_apps 3
  @max_screenshots 8
  @value_limit 10_000
  @press_actions ~w(AXPress AXRaise AXShowMenu AXConfirm AXCancel AXIncrement AXDecrement AXPick)
  # The keys `qa_key` presses: named keys, then single characters the helper
  # maps to US-layout key codes.
  @named_keys ~w(return enter tab space escape delete forward_delete up down left right home end page_up page_down)
  @character_keys String.graphemes("abcdefghijklmnopqrstuvwxyz0123456789[],./;'-=`\\")
  @modifiers ~w(command shift option control)
  @element_path ~r/\A\d{1,4}(\.\d{1,4}){0,63}\z/
  # Screen coordinates `qa_hover` and `qa_context_menu` take, in points; a
  # display left of or above the main one has negative ones.
  @max_coordinate 32_768
  @scroll_edges ~w(top bottom left right)
  # The largest delta `qa_scroll` takes per unit; an edge scroll covers any length.
  @max_scroll %{"pixel" => 20_000, "line" => 2_000}
  # `qa_drag`: how long the button is held at the start before the pointer moves, and in how many
  # moves the pointer goes from the start to the end.
  @default_drag_hold_ms 150
  @max_drag_hold_ms 5_000
  @default_drag_steps 30
  @max_drag_steps 200
  # `qa_wait_check` waits up to two minutes inside Symphony, so no session sleeps in its shell.
  @max_wait_seconds 120

  # Clones the bundle `$2` into `$1/checkouts/$3` without hooks (the empty
  # template and `core.hooksPath` keep the operator's out too) and points
  # `origin` at `$4`. The bundle is removed either way.
  @checkout_script """
  dest="$1/checkouts/$3"
  if [ -e "$dest" ] || [ -L "$dest" ]; then rm -f "$2"; echo "$dest already exists; pass another remote_name"; exit 3; fi
  mkdir -p "$1/checkouts" || exit 1
  if ! GIT_TERMINAL_PROMPT=0 git -c core.hooksPath=/dev/null clone --quiet --template= -- "$2" "$dest" 2>&1; then rm -rf "$dest"; rm -f "$2"; exit 1; fi
  rm -f "$2"
  git -C "$dest" remote set-url origin "$4" || exit 1
  printf 'symphony-qa-checkout:%s\\n' "$dest"
  """

  # Writes Symphony's fake `gh` (`$2`) to `$1/bin/gh`.
  @install_gh_script """
  mkdir -p "$1/bin" && printf '%s' "$2" > "$1/bin/gh.part" && chmod 700 "$1/bin/gh.part" && mv -f "$1/bin/gh.part" "$1/bin/gh" || exit 1
  printf 'symphony-qa-gh:%s\\n' "$1/bin/gh"
  """

  # Symphony's fake `gh` for the app: it hands each call to the QA agent's gh
  # stub and prints the answer.
  @fake_gh """
  #!/bin/sh
  # Symphony's QA stand-in for the GitHub CLI. It sends its arguments to the QA
  # agent's gh stub at $SYMPHONY_QA_GH_URL as form fields (argc, then one arg per
  # argument, in order) and prints the answer: a 200 on stdout with exit status 0,
  # anything else on stderr with exit status 1.
  url=${SYMPHONY_QA_GH_URL:-}
  if [ -z "$url" ]; then echo "gh (Symphony QA stand-in): SYMPHONY_QA_GH_URL is not set" >&2; exit 1; fi
  n=$#
  for arg do set -- "$@" --data-urlencode "arg=$arg"; done
  shift "$n"
  out=$(mktemp "${TMPDIR:-/tmp}/symphony-qa-gh.XXXXXX") || exit 1
  code=$(curl -sS --max-time 30 -o "$out" -w '%{http_code}' -d "argc=$n" "$@" "$url") || code=000
  if [ "$code" = 200 ]; then cat "$out"; status=0
  elif [ "$code" = 000 ]; then echo "gh (Symphony QA stand-in): couldn't reach the gh stub at $url" >&2; status=1
  else cat "$out" >&2; status=1; fi
  rm -f "$out"
  exit "$status"
  """

  @github_url ~r{\Ahttps://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?\z}
  @checkout_timeout_ms 60_000

  # Asks the app with PID `$2` to open its status-bar menu: an empty
  # `status-menu/open-<pid>` under its QA root (`$1`), which the app takes away.
  @status_menu_script """
  mkdir -p "$1/status-menu" && : > "$1/status-menu/open-$2"
  """

  # Lists the crash reports named after the app (`$1`, its executable) in the
  # user's DiagnosticReports, one name per line. No folder means no reports.
  @crash_reports_script """
  cd "$HOME/Library/Logs/DiagnosticReports" 2>/dev/null || exit 0
  for report in "$1"[-_.]*; do if [ -f "$report" ]; then printf '%s\\n' "$report"; fi; done
  """

  # Checks and copies the bundle on a QA host: `$1` build dir, `$2` app path,
  # `$3` destination. The bundle must be a real `.app` directory inside the build
  # dir; prints the copied executable.
  @remote_bundle_script """
  case "$2" in *.app) ;; *) echo "not an .app bundle"; exit 1 ;; esac
  bundle="$1/$2"
  if [ ! -d "$bundle" ] || [ -L "$bundle" ]; then echo "$2 is not a directory; run qa_build and check its output"; exit 1; fi
  case "$(cd "$bundle" && pwd -P)/" in "$(cd "$1" && pwd -P)/"*) ;; *) echo "$2 resolves outside the build directory"; exit 1 ;; esac
  name=$(plutil -extract CFBundleExecutable raw -o - "$bundle/Contents/Info.plist") || exit 1
  case "$name" in ""|.|..|*/*) echo "invalid CFBundleExecutable"; exit 1 ;; esac
  mkdir -p "$3" && cp -R "$bundle" "$3/" || exit 1
  executable="$3/${bundle##*/}/Contents/MacOS/$name"
  if [ ! -f "$executable" ]; then echo "$executable is missing"; exit 1; fi
  printf 'symphony-qa-app:%s\\n' "$executable"
  """

  @tools ~w(qa_build qa_launch_app qa_quit_app qa_screenshot qa_ax_tree qa_ax_press qa_ax_set_value qa_ax_select qa_click qa_key) ++
           ~w(qa_hover qa_context_menu qa_scroll qa_resize_window qa_check_app qa_put_file qa_put_checkout qa_api_requests qa_open_status_menu) ++
           ~w(qa_sample qa_build_release_pair qa_relaunched_app qa_update_feed qa_gallery qa_gallery_open) ++
           ~w(qa_drag qa_crop qa_measure qa_wait_check qa_elements qa_scroll_to qa_measure_elements)

  # The QA host's OS boundary: `SymphonyElixir.QaDriver.Remote.host/1`, unless a test overrides it.
  @type host :: %{
          required(:cmd) => (String.t(), [String.t()], keyword() -> {:ok, {String.t(), integer()}} | {:error, term()}),
          required(:launch) => (String.t(), keyword() -> {:ok, port(), pos_integer()} | {:error, term()}),
          required(:kill) => (pos_integer() -> :ok),
          # The helper and the appearance library take the pass's run directory.
          required(:helper) => (String.t() -> helper_result()),
          required(:call_helper) => (Path.t(), [String.t()], keyword() -> cmd_result()),
          required(:read) => (Path.t() -> {:ok, binary()} | {:error, term()}),
          required(:appearance_library) => (String.t() -> helper_result()),
          required(:prepare) => (Path.t(), Path.t() -> {:ok, String.t()} | {:error, {atom(), String.t()}}),
          required(:ship) => (Path.t(), String.t() -> :ok | {:error, String.t()}),
          required(:put) => (Path.t(), String.t(), String.t() -> {:ok, String.t()} | {:error, String.t()}),
          required(:tunnel) => ([pos_integer()] -> {:ok, port()} | {:error, {:port_taken | :failed, String.t()}}),
          # The QA host's desktop lock, shared with the host agent's desktop jobs.
          optional(:hold_desktop) => (-> {:ok, port()} | {:error, String.t()}),
          required(:cleanup) => (String.t() -> :ok)
        }
  @type helper_result :: {:ok, Path.t()} | {:error, term()}
  @type cmd_result :: {:ok, {String.t(), integer()}} | {:error, term()}
  @type tool_error :: {:qa_tool, String.t(), String.t()}
  @type host_check_error :: {:qa_host_missing_tool, [String.t()]} | {:qa_host_tool_check_failed, String.t()}

  @doc "The `qa_*` tool names this driver serves."
  @spec tools() :: [String.t()]
  def tools, do: @tools

  @typedoc "What the driver gives the app it launches in QA mode, by the names it uses."
  @type app_contract :: %{
          qa_root_env: String.t(),
          api_fixtures_env: String.t(),
          appearance_env: String.t(),
          appearances: [String.t()],
          api_requests_log: String.t(),
          api_reads_log: String.t(),
          elements_folder: String.t(),
          cursor_folder: String.t()
        }

  @doc """
  The QA-mode contract the driver keeps with the app: the variable naming the QA root (where
  `qa_api_requests` reads `api_requests_log`, the moves, and `api_reads_log`, the reads), the
  one naming the read-only copy of the `api_fixtures` directory, the appearance variable
  with its values, the folder under the QA root the app writes its element report into
  (`elements_folder`, `<pid>.json` in it, which `qa_elements` reads), and the one it writes its
  cursor report into (`cursor_folder`, `<pid>.json` in it, which `qa_hover` reads).
  `SymphonyElixir.QaModeContract` renders it into agent prompts.
  """
  @spec app_contract() :: app_contract()
  def app_contract do
    %{
      qa_root_env: @qa_root_env,
      api_fixtures_env: @api_fixtures_env,
      appearance_env: @appearance_env,
      appearances: @appearances,
      api_requests_log: @api_requests_log,
      api_reads_log: @api_reads_log,
      elements_folder: Elements.folder(),
      cursor_folder: Cursor.folder()
    }
  end

  @doc """
  Starts a driver for one QA pass.

  Options: `:worktree` (required), `:playbook` (the selected `macos_app` playbook
  with `build`, `app` and optional `build_timeout_ms`), `:tmp_dir` (the pass's
  `$TMPDIR`, where `qa_put_file` may read besides the worktree), `:worker_host`
  (the SSH host QA runs on; without one every tool fails with
  `qa_worker_missing`), `:log_context` (the issue's
  `issue_id=… issue_identifier=…` for the driver's logs), `:host` (overrides for the QA host's OS boundary, see
  `t:host/0`), `:local_uuid` (reads this host's `IOPlatformUUID`, default
  `SymphonyElixir.QaDriver.Machine.local_uuid/0`), `:git` (a `fn args, cwd -> {output, status}`) and
  `:start_stub` (a `fn -> {:ok, pid, port} | {:error, reason}` that starts the
  OpenRouter stub, default `SymphonyElixir.OpenRouter.Stub.start_link/0`) and
  `:status_menu_poll` (`{attempts, interval_ms}` for `qa_open_status_menu`,
  default `{40, 250}`), `:dev_server_lease` (the lease manager
  `start_dev_server/3` asks, default `SymphonyElixir.QaDriver.DevServerLease`) and `:qa_build`
  (where `qa_build` takes what Symphony built for the pass, default `SymphonyElixir.QaBuild`),
  `:ticket` (`%{identifier, issue_id}` of the pass's ticket, which the build is asked for) and
  `:heartbeat` (called while `qa_build` waits for the build).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The pass's resize to the QA target: the screen, its usable area and the window
  size of the last `qa_resize_window` to the target size, the size it `needed`,
  and whether that screen limited it (`limited: true` when the screen is under
  the target size). `nil` when no window was resized to the target or there is
  no driver.
  """
  @spec target_resize(pid() | nil) :: map() | nil
  def target_resize(nil), do: nil

  def target_resize(driver) when is_pid(driver) do
    GenServer.call(driver, :target_resize)
  catch
    :exit, _reason -> nil
  end

  @doc """
  Whether the pass launched an app with `qa_launch_app`, even one that has quit since.
  `false` when there is no driver.
  """
  @spec launched_app?(pid() | nil) :: boolean()
  def launched_app?(nil), do: false

  def launched_app?(driver) when is_pid(driver) do
    GenServer.call(driver, :launched_app?)
  catch
    :exit, _reason -> false
  end

  @doc """
  The PIDs of the apps the pass launched and has not quit with `qa_quit_app`, running or not, for
  the stepped pass's quit step (`SymphonyElixir.QaAgent.Steps`). None when there is no driver.
  """
  @spec launched_pids(pid() | nil) :: [pos_integer()]
  def launched_pids(nil), do: []

  def launched_pids(driver) when is_pid(driver) do
    GenServer.call(driver, :launched_pids)
  catch
    :exit, _reason -> []
  end

  @doc """
  The Component Gallery pictures the change changed, for the stepped pass's Gallery step
  (`SymphonyElixir.QaAgent.Steps`), with no agent: the gallery of the app the last `qa_build`
  produced and the gallery of its base's app (the merge-base of `HEAD` with the base branch, whose
  build Symphony stores like any other, `SymphonyElixir.QaBuild`) each draw every entry in one run,
  at the QA target (its appearance, and its window's width for a screen), and the pictures are
  compared by their pixels (`SymphonyElixir.QaDriver.Gallery.compare/3`). The changed and new
  ones are copied into `qa-evidence/`.

  It answers the base commit, the target's `appearance` and `width`, the file names `changed`,
  `new`, `removed` and `same`, and `files`: the paths under `qa-evidence/` of the pictures to
  judge. A base whose stored app is gone from the QA host is built once more, as the pass's own
  build is. A base with no build (or no usable app once built again), a gallery that failed, or a
  picture that could not be read is an error, never every entry to judge.
  """
  @spec gallery_changes(pid() | nil) :: {:ok, map()} | {:error, tool_error()}
  def gallery_changes(nil), do: call_tool(nil, "qa_gallery", %{})

  def gallery_changes(driver) when is_pid(driver) do
    case GenServer.call(driver, :config) do
      %{unavailable: {:error, _reason} = error} -> error
      config -> compare_gallery(driver, config)
    end
  catch
    :exit, _reason -> tool_error("qa_driver_unavailable", "The QA driver for this pass has stopped.")
  end

  @doc """
  The PIDs of the launched apps still running (none has exited or been quit), so the stepped
  pass hands a session only an app it can drive. None when there is no driver.
  """
  @spec running_pids(pid() | nil) :: [pos_integer()]
  def running_pids(nil), do: []

  def running_pids(driver) when is_pid(driver) do
    GenServer.call(driver, :running_pids)
  catch
    :exit, _reason -> []
  end

  @doc """
  What the pass did with the app: `built` when the last `qa_build` produced the app, `launched`
  when `qa_launch_app` started one (even one that has quit since), and `checked` when the last
  `qa_check_app` answer found it healthy. All `false` when there is no driver.
  """
  @spec app_check(pid() | nil) :: %{built: boolean(), launched: boolean(), checked: boolean()}
  def app_check(nil), do: %{built: false, launched: false, checked: false}

  def app_check(driver) when is_pid(driver) do
    GenServer.call(driver, :app_check)
  catch
    :exit, _reason -> app_check(nil)
  end

  @doc """
  The `qa_worker_*` tool error every `qa_*` tool returns when Symphony refused or could not reach
  the QA host, as `{code, message}`; `nil` when the QA host is usable or there is no driver.
  """
  @spec unavailable(pid() | nil) :: {String.t(), String.t()} | nil
  def unavailable(nil), do: nil

  def unavailable(driver) when is_pid(driver) do
    case GenServer.call(driver, :config) do
      %{unavailable: {:error, {:qa_tool, code, message}}} -> {code, message}
      _usable -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @doc """
  The broken part of the QA environment a `qa_*` tool found during the pass, as the cause the
  self-heal lane repairs (`{:qa_host_missing_tool, names}`: a tool the release pair's build
  needs); `nil` when none did or there is no driver.
  """
  @spec environment_fault(pid() | nil) :: {:qa_host_missing_tool, [String.t()]} | nil
  def environment_fault(nil), do: nil

  def environment_fault(driver) when is_pid(driver) do
    GenServer.call(driver, :environment_fault)
  catch
    :exit, _reason -> nil
  end

  @doc "Stops the driver, quitting every app it launched."
  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(driver) when is_pid(driver) do
    GenServer.stop(driver, :normal, 30_000)
  catch
    :exit, _reason -> :ok
  end

  @doc """
  The ports on this host's loopback that the QA agent may serve the app's stubs
  and proxies on, which the app reaches at `http://localhost:<port>` wherever it
  runs. `{:error, reason}` when the tunnel to the QA host could not open.
  """
  @spec host_ports(pid() | nil) :: {:ok, [pos_integer()]} | {:error, String.t()}
  def host_ports(nil), do: {:ok, []}
  def host_ports(driver) when is_pid(driver), do: GenServer.call(driver, :host_ports, 30_000)

  @doc """
  Takes the QA VM for this pass: the lease on the QA host's desktop (`DevServerLease`, key
  `{worker_host, :desktop}`), held by the driver until it stops, so a run's End-to-end tests
  step (`SymphonyElixir.PhaseSteps.EndToEndTests`) never drives windows there during the pass, and the pass
  waits while one does. Then the QA host's own desktop lock (`Remote.hold_desktop/2`), which a
  coding run's desktop jobs on that host take too, also held until the driver stops:
  `{:error, {:qa_host_desktop_busy, reason}}` when it was not free in time. `:ok` at once without
  a driver or when the QA host was refused. `opts`: `:issue_id` and `:ticket` (the pass's ticket,
  which `DevServerLease.waiting/2` names), and `acquire/4`'s `:heartbeat` and `:heartbeat_ms`.
  """
  @spec take_vm(pid() | nil, keyword()) :: :ok | {:error, {:qa_host_desktop_busy, String.t()}}
  def take_vm(nil, _opts), do: :ok

  def take_vm(driver, opts) when is_pid(driver) do
    case GenServer.call(driver, :config) do
      %{host_dir: dir, worker_host: worker_host} = config when is_binary(dir) ->
        holder = %{pid: driver, issue_id: Keyword.get(opts, :issue_id), ticket: Keyword.get(opts, :ticket), use: "QA pass"}
        :ok = DevServerLease.acquire(config.dev_server_lease, {worker_host, :desktop}, holder, opts)
        GenServer.call(driver, :hold_desktop, :infinity)

      _refused ->
        :ok
    end
  end

  @doc """
  Starts the project's dev server on the QA host for this pass (see
  `SymphonyElixir.QaDriver.DevServer`) and returns its URL there. The driver stops it when it
  stops, before the run directory goes. `{:ok, nil}` without a `worker_host`, or when the QA host
  was refused, whose tools then say why.

  It first takes the lease on the QA host's port for the driver (`DevServerLease.acquire/4`),
  waiting while another pass holds it. `opts`: `:issue_id`, the pass's ticket id the orchestrator
  asks `DevServerLease.waiting/2` about, and `acquire/4`'s `:heartbeat` and `:heartbeat_ms`. A
  server that does not start gives the lease back at once.
  """
  @spec start_dev_server(pid(), DevServer.spec(), keyword()) :: {:ok, %{url: String.t(), port: pos_integer()} | nil} | DevServer.failure()
  def start_dev_server(driver, spec, opts \\ []) when is_pid(driver) do
    case GenServer.call(driver, :config) do
      %{host_dir: dir} = config when is_binary(dir) ->
        holder = %{pid: driver, issue_id: Keyword.get(opts, :issue_id), ticket: spec.ticket}
        :ok = DevServerLease.acquire(config.dev_server_lease, {config.worker_host, spec.port}, holder, opts)

        case DevServer.start(config, spec) do
          {:ok, server} ->
            GenServer.call(driver, {:dev_server, server})

            Logger.info(
              "QA dev server started #{config.log_context} worker_host=#{config.worker_host} port=#{server.port} pid=#{server.pid} " <>
                "lease=#{config.worker_host}:#{server.port}"
            )

            {:ok, %{url: server.url, port: server.port}}

          {:error, _cause, _log} = failure ->
            DevServerLease.release(config.dev_server_lease, driver)
            failure
        end

      _refused ->
        {:ok, nil}
    end
  end

  @doc """
  Whether the QA host has every executable the playbook `requires`:
  `{:error, {:qa_host_missing_tool, names}}` names the missing ones, and
  `{:error, {:qa_host_tool_check_failed, reason}}` says the check could not run. `:ok` too
  when the driver refused the QA host, whose tools then fail with `qa_worker_unsafe`.
  """
  @spec host_check(pid() | nil) :: :ok | {:error, host_check_error()}
  def host_check(nil), do: :ok
  def host_check(driver) when is_pid(driver), do: GenServer.call(driver, :host_check, 30_000)

  @doc """
  Runs one `qa_*` tool with the agent's arguments. Returns the tool payload or a
  `{:qa_tool, code, message}` error for the agent.
  """
  @spec call_tool(pid() | nil, String.t(), map()) :: {:ok, map()} | {:error, tool_error()}
  def call_tool(nil, _tool, _args) do
    tool_error(
      "qa_driver_unavailable",
      "The qa_* tools drive a macOS app and are only available when the macos_app playbook runs in this QA pass."
    )
  end

  def call_tool(driver, tool, args) when is_pid(driver) and tool in @tools and is_map(args) do
    case GenServer.call(driver, :config) do
      %{unavailable: {:error, _reason} = error} -> error
      config -> run_tool(tool, driver, config, args)
    end
  catch
    :exit, _reason -> tool_error("qa_driver_unavailable", "The QA driver for this pass has stopped.")
  end

  # -- tools ------------------------------------------------------------------

  defp run_tool("qa_build", driver, config, _args) do
    with :ok <- ensure_clean_worktree(config, GenServer.call(driver, :ignored)),
         {:ok, head} <- worktree_head(config) do
      config |> prebuilt(head, ask_again(driver, head)) |> use_build(driver, config, head, :first)
    end
  end

  defp run_tool("qa_launch_app", driver, config, args) do
    args = target_appearance(args, config)

    case Map.get(args, "release_pair") do
      flag when flag in [nil, false] -> launch_build(driver, config, args)
      true -> launch_pair(driver, config, args)
      _other -> tool_error("invalid_arguments", "`release_pair` must be true or false.")
    end
  end

  defp run_tool("qa_quit_app", driver, _config, args) do
    with {:ok, pid} <- pid_argument(args) do
      GenServer.call(driver, {:quit, pid}, 30_000)
    end
  end

  defp run_tool("qa_build_release_pair", driver, config, _args) do
    with :ok <- ensure_clean_worktree(config, GenServer.call(driver, :ignored)),
         {:ok, source} <- ReleasePair.source(config),
         {:ok, identity} <- ReleasePair.identity(config, source),
         :ok <- ReleasePair.copy_feed_server(config, source),
         :ok <- GenServer.call(driver, :stop_feed, 30_000),
         {:ok, {output, status}} <- config |> ReleasePair.build(source, identity) |> pair_tools_missing(driver) |> rebaseline_on_timeout(driver, config),
         {:ok, ignored, _dirty} <- worktree_status(config) do
      driver
      |> record_pair(config, status, tail(output, @output_limit), ignored_signatures(config, ignored))
      |> identity_installed(identity)
    end
  end

  defp run_tool("qa_relaunched_app", driver, config, args) do
    with {:ok, wait_s} <- optional_integer(args, "wait_seconds", 1, 300),
         {:ok, launches} <- pair_launches(driver),
         {:ok, bundle} <- await_relaunch(config, pair_roots(launches), wait_s || @default_relaunch_wait_s),
         {:ok, info} <- relaunch_info(launches, bundle),
         {:ok, name} <- bundle_executable_name(config, bundle),
         {:ok, payload} <- GenServer.call(driver, {:launch, Path.join([bundle, "Contents", "MacOS", name]), %{info | name: name}}) do
      note = "The update helper asked to start this app again: the update it installed, or the build it rolled back to. Drive it with this PID."
      {:ok, payload |> Map.merge(ReleasePair.bundle_version(config, bundle)) |> Map.merge(%{"bundle" => bundle, "note" => note})}
    end
  end

  defp run_tool("qa_update_feed", driver, config, args) do
    with {:ok, mode} <- feed_mode(Map.get(args, "mode")),
         {:ok, feed} <- running_feed(driver),
         {:ok, _mode} <- if(mode, do: ReleasePair.set_mode(config, feed.port_number, mode), else: {:ok, nil}),
         {:ok, current} <- ReleasePair.mode(config, feed.port_number),
         {:ok, requests} <- ReleasePair.requests(config, feed.log) do
      {:ok, %{"mode" => current, "url" => ReleasePair.latest_url(feed.port_number), "requests" => requests}}
    end
  end

  # Without an entry: what the gallery shows. A picture is drawn at the QA target (its appearance,
  # and its window's width for a screen) unless the call names another.
  defp run_tool("qa_gallery", driver, config, args) do
    with {:ok, arguments} <- Gallery.arguments(args),
         {:ok, gallery} <- gallery(driver, config) do
      case arguments do
        %{entry: nil} ->
          Gallery.listing(config, gallery)

        arguments ->
          {target_width, _height} = config.window_size
          arguments = %{arguments | appearance: arguments.appearance || config.appearance, width: arguments.width || Integer.to_string(target_width)}
          Gallery.shoot(config, gallery, arguments)
      end
    end
  end

  defp run_tool("qa_gallery_open", driver, config, args) do
    with {:ok, launch_args, app_args} <- args |> target_appearance(config) |> Gallery.open(),
         {:ok, _gallery} <- gallery(driver, config) do
      launch_build(driver, config, launch_args, app_args)
    end
  end

  defp run_tool("qa_screenshot", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, name} <- Checks.screenshot_name(Map.get(args, "name")),
         {:ok, window_id} <- optional_integer(args, "window_id", 1, 0xFFFF_FFFF),
         {:ok, helper} <- helper(driver, config),
         :ok <- require_screen_recording(config, helper),
         {:ok, %{"windows" => windows}} <- run_helper(config, helper, ["windows", Integer.to_string(pid)]),
         {:ok, targets} <- screenshot_targets(windows, window_id),
         {:ok, evidence} <- Checks.ensure_evidence_dir(config.worktree) do
      capture(config, helper, pid, targets, name, evidence)
    end
  end

  defp run_tool("qa_ax_tree", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, role} <- optional_string(args, "role", 64),
         {:ok, text} <- optional_string(args, "text", 200),
         {:ok, max_depth} <- optional_integer(args, "max_depth", 1, 40),
         {:ok, max_nodes} <- optional_integer(args, "max_nodes", 1, 1000),
         {:ok, helper} <- helper(driver, config),
         helper_args = [
           "ax-tree",
           Integer.to_string(pid),
           Integer.to_string(max_depth || 12),
           Integer.to_string(max_nodes || 300),
           role || "",
           text || ""
         ],
         {:ok, output} <- run_helper_raw(config, helper, helper_args) do
      if byte_size(output) > @tree_bytes_limit do
        tool_error(
          "qa_ax_tree_too_large",
          "The accessibility tree is over #{@tree_bytes_limit} bytes. Narrow it with `role` or `text`, or lower `max_depth` or `max_nodes`."
        )
      else
        decode_helper_output(output)
      end
    end
  end

  defp run_tool("qa_ax_press", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, path} <- element_path(Map.get(args, "path")),
         {:ok, action} <- press_action(Map.get(args, "action")),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["ax-press", Integer.to_string(pid), path, action])
    end
  end

  defp run_tool("qa_ax_set_value", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, path} <- element_path(Map.get(args, "path")),
         {:ok, value} <- set_value(Map.get(args, "value")),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["ax-set-value", Integer.to_string(pid), path, value])
    end
  end

  defp run_tool("qa_ax_select", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, path} <- element_path(Map.get(args, "path")),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["ax-select", Integer.to_string(pid), path])
    end
  end

  defp run_tool("qa_click", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, target} <- pointer_target(args),
         {:ok, clicks} <- optional_integer(args, "clicks", 1, 2),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["click", Integer.to_string(pid), target, Integer.to_string(clicks || 1)])
    end
  end

  # A real drag, as a mouse makes it: button down at `from`, moves with the button held, button up
  # at `to`, through the system's mouse route.
  defp run_tool("qa_drag", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, from} <- drag_end(args, "from"),
         {:ok, to} <- drag_end(args, "to"),
         {:ok, hold_ms} <- optional_integer(args, "hold_ms", 0, @max_drag_hold_ms),
         {:ok, steps} <- optional_integer(args, "steps", 2, @max_drag_steps),
         {:ok, helper} <- helper(driver, config) do
      drag_args = [Integer.to_string(hold_ms || @default_drag_hold_ms), Integer.to_string(steps || @default_drag_steps)]
      run_helper(config, helper, ["drag", Integer.to_string(pid), from, to | drag_args])
    end
  end

  # The pictures are in the worktree's `qa-evidence/`, on this host, wherever the app runs.
  defp run_tool("qa_crop", _driver, config, args), do: Picture.crop(config.worktree, args)
  defp run_tool("qa_measure", _driver, config, args), do: Picture.measure(config.worktree, args)

  # The wait happens here, inside Symphony, then the same check as `qa_check_app`.
  defp run_tool("qa_wait_check", driver, config, args) do
    with {:ok, pid} <- pid_argument(args),
         {:ok, seconds} <- wait_seconds(Map.get(args, "seconds")),
         {:ok, _page} <- optional_string(args, "page", 200),
         {:ok, _app} <- GenServer.call(driver, {:app, pid}),
         :ok <- config.sleep.(seconds * 1_000),
         {:ok, health} <- run_tool("qa_check_app", driver, config, args) do
      {:ok, Map.put(health, "waited_seconds", seconds)}
    end
  end

  # The helper moves the pointer; the cursor there is the one the app reports in its QA root
  # (`SymphonyElixir.QaDriver.Cursor`), never an image of the system's cursor.
  defp run_tool("qa_hover", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, target} <- pointer_target(args),
         {:ok, helper} <- helper(driver, config),
         {:ok, hovered} <- run_helper(config, helper, ["hover", Integer.to_string(pid), target]),
         {:ok, app} <- GenServer.call(driver, {:app, pid}) do
      {:ok, Map.merge(hovered, Cursor.hover_fields(config, app.qa_root, pid, hovered["hovered"]))}
    end
  end

  defp run_tool("qa_context_menu", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, target} <- pointer_target(args),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["context-menu", Integer.to_string(pid), target])
    end
  end

  defp run_tool("qa_scroll", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, target} <- pointer_target(args),
         {:ok, unit} <- scroll_unit(Map.get(args, "unit")),
         {:ok, amount} <- scroll_amount(args, unit),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["scroll", Integer.to_string(pid), target, amount, unit])
    end
  end

  defp run_tool("qa_key", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, key} <- key_name(Map.get(args, "key")),
         {:ok, modifiers} <- modifiers(Map.get(args, "modifiers")),
         {:ok, helper} <- helper(driver, config) do
      run_helper(config, helper, ["key", Integer.to_string(pid), key, Enum.join(modifiers, ",")])
    end
  end

  defp run_tool("qa_resize_window", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, path} <- optional_element_path(Map.get(args, "path")),
         {:ok, width} <- optional_window_size(args, "width"),
         {:ok, height} <- optional_window_size(args, "height"),
         {:ok, helper} <- helper(driver, config),
         {default_width, default_height} = config.window_size,
         target = {width || default_width, height || default_height},
         size_args = [Integer.to_string(elem(target, 0)), Integer.to_string(elem(target, 1))],
         {:ok, resized} <- run_helper(config, helper, ["ax-resize", Integer.to_string(pid), path | size_args]),
         {:ok, reached} <- reached_size(resized, target) do
      record_resize(driver, pid, target == config.window_size, reached, resized)
    end
  end

  defp run_tool("qa_check_app", driver, config, args) do
    with {:ok, pid} <- pid_argument(args),
         {:ok, page} <- optional_string(args, "page", 200),
         {:ok, app} <- GenServer.call(driver, {:app, pid}),
         {:ok, reports} <- crash_reports(config, app.name),
         {:ok, responding} <- responding(driver, config, pid, app) do
      health = health(pid, page, app, reports -- app.crash_reports, responding)
      GenServer.call(driver, {:checked, health["healthy"]})
      # What the app holds (the page shown, the selected and focused elements) is read from its report.
      {:ok, Map.merge(health, Elements.state_fields(Elements.read(config, app.qa_root, pid)))}
    end
  end

  # The app's element report (`SymphonyElixir.QaDriver.Elements`), in the launch's own QA root.
  defp run_tool("qa_elements", driver, config, args) do
    with {:ok, pid} <- pid_argument(args),
         {:ok, prefix} <- optional_string(args, "prefix", 200),
         {:ok, visible_only} <- optional_boolean(args, "visible_only"),
         {:ok, app} <- GenServer.call(driver, {:app, pid}),
         {:ok, report} <- Elements.read(config, app.qa_root, pid) do
      {:ok, Elements.listing(report, prefix, visible_only == true)}
    end
  end

  defp run_tool("qa_measure_elements", driver, config, args) do
    with {:ok, pid} <- pid_argument(args),
         {:ok, {a, b, within}} <- Elements.measure_arguments(args),
         {:ok, app} <- GenServer.call(driver, {:app, pid}),
         {:ok, report} <- Elements.read(config, app.qa_root, pid) do
      Elements.measure(report, a, b, within)
    end
  end

  # Scrolls with the helper, as `qa_scroll` does, until the app reports the element shown.
  defp run_tool("qa_scroll_to", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, request} <- Elements.scroll_arguments(args),
         {:ok, app} <- GenServer.call(driver, {:app, pid}),
         {:ok, helper} <- helper(driver, config) do
      read = fn -> Elements.read(config, app.qa_root, pid) end
      scroll = fn point, dy -> run_helper(config, helper, ["scroll", Integer.to_string(pid), point, "0,#{dy}", "pixel"]) end
      Elements.scroll_to(request, read, scroll, config.sleep)
    end
  end

  defp run_tool("qa_sample", driver, config, args) do
    with {:ok, pid} <- sample_pid(driver, args),
         {:ok, page} <- optional_string(args, "page", 200),
         {:ok, seconds} <- optional_integer(args, "seconds", 1, @max_sample_seconds),
         {:ok, name} <- sample_name(Map.get(args, "name"), pid),
         {:ok, evidence} <- Checks.ensure_evidence_dir(config.worktree),
         {:ok, report} <- take_sample(driver, config, pid, seconds || @default_sample_seconds),
         :ok <- write_sample(Path.join(evidence, name <> ".txt"), report, name <> ".txt") do
      {:ok, sample_payload(pid, page, seconds || @default_sample_seconds, name <> ".txt", report)}
    end
  end

  # The request goes into the app's own QA root, which a fresh_root launch made.
  defp run_tool("qa_open_status_menu", driver, config, args) do
    with {:ok, pid} <- running_pid(driver, args),
         {:ok, app} <- GenServer.call(driver, {:app, pid}),
         config = %{config | qa_root: app.qa_root},
         {:ok, helper} <- helper(driver, config),
         :ok <- request_status_menu(config, pid) do
      await_status_menu(config, helper, pid, config.status_menu_poll)
    end
  end

  defp run_tool("qa_put_file", _driver, config, args) do
    with {:ok, local_path} <- Checks.fixture_path(Map.get(args, "local_path")),
         {:ok, name} <- put_file_name(Map.get(args, "remote_name"), local_path),
         {:ok, _path, bytes} <- Checks.read_fixture(config.put_roots, config.worktree, local_path, "qa_put_file") do
      put_file(config, bytes, name)
    end
  end

  # Each log is held by the driver as soon as it is taken, so a request a narrowed
  # call leaves out, or a read log that fails after the moves' was taken, is not lost.
  defp run_tool("qa_api_requests", driver, config, args) do
    with {:ok, filter} <- api_request_filter(args),
         {:ok, root, qa_root} <- pass_root(driver, Map.get(args, "root")),
         {:ok, moves} <- take_api_requests(config, qa_root, @api_requests_log),
         :ok <- GenServer.call(driver, {:hold_requests, root, moves}),
         {:ok, reads} <- take_api_requests(config, qa_root, @api_reads_log) do
      :ok = GenServer.call(driver, {:hold_requests, root, reads})
      requests = GenServer.call(driver, {:select_requests, root, filter})
      {:ok, requests |> api_requests() |> Map.put("root", root)}
    end
  end

  defp run_tool("qa_put_checkout", driver, config, args) do
    with {:ok, local_path} <- Checks.fixture_path(Map.get(args, "local_path")),
         {:ok, url, repo} <- github_url(Map.get(args, "remote_url")),
         {:ok, name} <- checkout_name(Map.get(args, "remote_name"), repo),
         {:ok, _path, bytes} <- Checks.read_fixture(config.put_roots, config.worktree, local_path, "qa_put_checkout"),
         {:ok, bundle} <- stage_bundle(config, bytes, name),
         {:ok, path} <- clone_checkout(config, bundle, name, url) do
      GenServer.call(driver, {:checkout, path})
      {:ok, %{"path" => path, "remote_url" => url, "note" => "Pass this path as qa_launch_app's open_panel_dir to open the folder picker in it."}}
    end
  end

  # A pass's first ask for a commit's build tries a build that could not run again, whoever started
  # the pass; a later ask in the same pass takes the record that attempt left.
  defp ask_again(driver, head) do
    if GenServer.call(driver, {:first_ask, head}), do: [ask_again: true], else: []
  end

  defp api_request_filter(args) do
    Enum.reduce_while(["method", "path"], {:ok, %{}}, fn key, {:ok, filter} ->
      case Map.get(args, key) do
        nil -> {:cont, {:ok, filter}}
        value when is_binary(value) and value != "" -> {:cont, {:ok, Map.put(filter, key, value)}}
        _other -> {:halt, tool_error("invalid_arguments", "`#{key}` must be a non-empty string.")}
      end
    end)
  end

  # Only the log in this QA root: an app in another root logs to its own.
  defp take_api_requests(config, qa_root, name) do
    log = Path.join(qa_root, name)
    taken = Path.join(config.host_dir, "#{Path.rootname(name)}-#{System.unique_integer([:positive])}.jsonl")

    # Moved aside before it is read, so a request the app logs meanwhile lands in
    # a fresh log for the next call instead of being lost.
    case config.host.cmd.("/bin/mv", ["-f", log, taken], timeout_ms: @helper_timeout_ms, output_limit: @output_limit) do
      {:ok, {_output, 0}} ->
        read_api_requests(config, taken, name)

      {:ok, {output, _status}} ->
        if output =~ "No such file",
          do: {:ok, []},
          else: tool_error("qa_api_requests_failed", "The app's #{name} could not be taken: #{String.trim(output)}")

      {:error, reason} ->
        tool_error("qa_api_requests_failed", "The app's #{name} could not be taken: #{inspect(reason)}")
    end
  end

  # -- QA roots ---------------------------------------------------------------

  # The QA root a launch runs in: the pass's first root (1) unless `fresh_root`
  # asks for a new, empty one or `root` names one the pass already has.
  defp root_choice(driver, args) do
    case {Map.get(args, "fresh_root"), Map.get(args, "root")} do
      {fresh, _root} when fresh not in [nil, true, false] ->
        tool_error("invalid_arguments", "`fresh_root` must be true or false.")

      {true, nil} ->
        {:ok, :fresh}

      {true, _root} ->
        tool_error("invalid_arguments", "Pass `fresh_root: true` for a new QA root or `root` to reuse one, not both.")

      {_not_fresh, nil} ->
        {:ok, 1}

      {_not_fresh, root} ->
        with {:ok, root, _path} <- pass_root(driver, root), do: {:ok, root}
    end
  end

  # A root this pass has, by number; `nil` is the root of the last launch.
  defp pass_root(driver, root) do
    %{roots: roots, last: last} = GenServer.call(driver, :roots)
    number = if is_nil(root), do: last, else: root

    case Map.fetch(roots, number) do
      {:ok, path} ->
        {:ok, number, path}

      :error ->
        tool_error(
          "qa_unknown_root",
          "QA root #{inspect(root)} is not one of this pass's QA roots (#{roots |> Map.keys() |> Enum.sort() |> Enum.join(", ")}). " <>
            "Launch with fresh_root: true to make a new one."
        )
    end
  end

  # -- launches ---------------------------------------------------------------

  # `extra_args` follow the appearance's on the app's command line (`qa_gallery_open`'s `--open …`).
  defp launch_build(driver, config, args, extra_args \\ []) do
    with {:ok, environment} <- environment(Map.get(args, "environment")),
         {:ok, root} <- root_choice(driver, args),
         {:ok, fixtures} <- api_fixtures(config, args),
         {:ok, built} <- fetch_build(driver),
         {:ok, stand_ins} <- stand_ins(driver, config, args),
         {:ok, opening_env, opened} <- opening(args),
         :ok <- ensure_clean_worktree(config, GenServer.call(driver, :ignored)),
         name = Path.basename(built.executable),
         {:ok, reports} <- crash_reports(config, name),
         {:ok, library_env} <- appearance_library(config, Map.get(args, "appearance")),
         {:ok, fixtures_dir} <- copy_api_fixtures(config, fixtures) do
      app_args = appearance_args(Map.get(args, "appearance")) ++ extra_args
      stand_ins = stand_ins ++ opening_env ++ library_env
      info = %{name: name, crash_reports: reports, api_fixtures: fixtures_dir, stand_ins: stand_ins, args: app_args}
      info = Map.merge(info, %{root: root, environment: environment, opened: opened})
      GenServer.call(driver, {:launch, built.executable, info})
    end
  end

  # N of the release pair, from a fresh copy, with the pair's feed beside it and
  # Symphony's relaunch stand-in as the update helper's `open`.
  defp launch_pair(driver, config, args) do
    with :ok <- pair_feed_argument(args),
         {:ok, environment} <- environment(Map.get(args, "environment")),
         {:ok, root} <- root_choice(driver, args),
         {:ok, fixtures} <- api_fixtures(config, args),
         {:ok, _pair} <- fetch_pair(driver),
         {:ok, stand_ins} <- stand_ins(driver, config, args),
         {:ok, opening_env, opened} <- opening(args),
         {:ok, bundle} <- ReleasePair.copy_n(config),
         {:ok, name} <- bundle_executable_name(config, bundle),
         {:ok, reports} <- crash_reports(config, name),
         {:ok, library_env} <- appearance_library(config, Map.get(args, "appearance")),
         {:ok, relaunch} <- ReleasePair.install_relaunch(config),
         {:ok, feed_port} <- GenServer.call(driver, :ensure_feed, 300_000),
         {:ok, fixtures_dir} <- copy_api_fixtures(config, fixtures) do
      pair_env = [{"SYMPHONY_BAR_UPDATE_URL", ReleasePair.latest_url(feed_port)}, {"SYMPHONY_UPDATE_OPEN", relaunch}]
      stand_ins = stand_ins ++ opening_env ++ library_env ++ pair_env
      info = %{name: name, crash_reports: reports, api_fixtures: fixtures_dir, stand_ins: stand_ins, root: root}
      info = Map.put(info, :opened, opened)
      info = Map.merge(info, %{pair_bundle: bundle, args: appearance_args(Map.get(args, "appearance")), environment: environment})

      with {:ok, payload} <- GenServer.call(driver, {:launch, Path.join([bundle, "Contents", "MacOS", name]), info}) do
        note =
          "Release N of the pair runs from a fresh copy, and its update checks read the pair's feed, which offers N+1 " <>
            "(qa_update_feed switches it and shows its requests). Once N installs N+1 and quits, call qa_relaunched_app."

        {:ok, Map.merge(payload, %{"release_pair" => true, "bundle" => bundle, "note" => note})}
      end
    end
  end

  # -- the Gallery step ---------------------------------------------------------

  defp compare_gallery(driver, config) do
    {width, _height} = config.window_size
    target = %{width: Integer.to_string(width), appearance: config.appearance}

    with {:ok, gallery} <- gallery(driver, config),
         {:ok, base, base_gallery} <- base_gallery(config),
         {:ok, head_drawn} <- Gallery.draw_all(config, gallery, target, "change"),
         {:ok, base_drawn} <- Gallery.draw_all(config, base_gallery, target, "base"),
         {:ok, compared} <- Gallery.compare(config, head_drawn, base_drawn),
         {:ok, %{"files" => files}} <- Gallery.save(config, head_drawn, compared.changed ++ compared.new, compared.pngs) do
      {:ok,
       %{
         "base" => base,
         "appearance" => target.appearance,
         "width" => width,
         "changed" => compared.changed,
         "new" => compared.new,
         "removed" => compared.removed,
         "same" => compared.same,
         "files" => Enum.map(files, & &1["path"])
       }}
    end
  end

  # The gallery of the base's app: the build Symphony stores for the merge-base's tree, asked for
  # as the pass's own build is, and copied out of the store as every build is. The store keeps only
  # its newest trees, so a base's ready build may be gone from the QA host: like the pass's own
  # build, it is then built once more, and an app still unusable fails the step naming the base.
  defp base_gallery(config) do
    with {:ok, base} <- merge_base(config),
         {:ok, record} <- base_build(config, base, []),
         {:ok, built} <- base_app(config, base, record),
         gallery = Gallery.path(built.executable),
         :ok <- Gallery.ensure_present(config, gallery) do
      {:ok, base, gallery}
    end
  end

  defp base_app(config, base, record) do
    with {:error, {:qa_tool, "qa_app_missing", _message}} <- built_app(config, record.app),
         {:ok, rebuilt} <- base_build(config, base, rebuild: true),
         {:error, {:qa_tool, "qa_app_missing", message}} <- built_app(config, rebuilt.app) do
      no_base_build(base, "its app is still not usable after it was built again (#{message})")
    end
  end

  defp merge_base(config) do
    branch = "origin/" <> SymphonyElixir.Config.base_branch(config.repo_key)

    case config.git.(["merge-base", branch, "HEAD"], config.worktree) do
      {output, 0} ->
        {:ok, String.trim(to_string(output))}

      {output, status} ->
        tool_error("qa_gallery_no_base", "The base of the change (the merge-base of HEAD with #{branch}) could not be read: git exited #{status}: #{tail(String.trim(to_string(output)), 500)}")
    end
  end

  # The base is asked for by the ticket's name alone: it is no head of the ticket, so it never
  # replaces the build the ticket's head needs, nor holds the ticket. The pass's own build was
  # asked for the same way, so the ticket is there.
  defp base_build(%{repo_key: repo_key, ticket: %{identifier: identifier}} = config, base, opts) do
    case config.qa_build.fetch(repo_key, base, %{identifier: identifier}, [heartbeat: config.heartbeat] ++ opts) do
      %{status: :ready} = record -> {:ok, record}
      %{status: :failed} = record -> no_base_build(base, "it failed to build (exit #{record.exit_status})")
      %{status: :unavailable} = record -> no_base_build(base, "it could not be built: #{record.reason}")
      _none -> no_base_build(base, "Symphony has no build of it")
    end
  end

  defp no_base_build(base, why) do
    tool_error("qa_gallery_no_base", "The base's app (commit #{String.slice(base, 0, 12)}) has no build to draw its Component Gallery with: #{why}.")
  end

  # -- build and bundle checks ------------------------------------------------

  defp worktree_head(config) do
    case config.git.(["rev-parse", "--verify", "--quiet", "HEAD"], config.worktree) do
      {output, 0} -> {:ok, String.trim(to_string(output))}
      {output, status} -> tool_error("qa_git_failed", "git rev-parse HEAD failed (exit #{status}): #{tail(to_string(output), 500)}")
    end
  end

  # The app Symphony built for the worktree's HEAD (`SymphonyElixir.QaBuild`): the pass never builds
  # it itself. `fetch` asks for the build when nobody did (the head moved after dispatch) and waits
  # while it is queued or runs, telling the run it is working meanwhile. The pass's first ask
  # (`ask_again: true`) tries again a build that could not run.
  defp prebuilt(%{repo_key: repo_key, ticket: %{identifier: identifier} = ticket} = config, head, opts) when is_binary(repo_key) and is_binary(identifier) do
    Logger.info("QA driver takes the app Symphony builds for this commit #{config.log_context} repo_key=#{repo_key} head_sha=#{head}")
    config.qa_build.fetch(repo_key, head, ticket, [heartbeat: config.heartbeat] ++ opts)
  end

  defp prebuilt(_config, _head, _opts), do: nil

  # The stored app becomes the pass's build through the same check and copy every build gets, so
  # every later tool reads it alike. A stored app that is gone from the QA host is built again once.
  defp use_build(%{status: :ready} = record, driver, config, head, attempt) do
    with {:ok, built} <- built_app(config, record.app),
         {:ok, ignored, _dirty} <- worktree_status(config) do
      GenServer.call(driver, {:record_build, built, ignored_signatures(config, ignored)})
      Logger.info("QA driver uses the build Symphony made for the pass #{config.log_context} repo_key=#{config.repo_key} tree=#{record.tree}")
      output = "Symphony built this commit's app on the QA host (tree #{record.tree}); that build is this pass's build."
      {:ok, %{"exit_status" => 0, "output" => output, "app" => config.app, "prebuilt" => true}}
    else
      {:error, {:qa_tool, "qa_app_missing", _message}} when attempt == :first ->
        config |> prebuilt(head, rebuild: true) |> use_build(driver, config, head, :again)

      {:error, _reason} = error ->
        error
    end
  end

  # A build that failed is the tool's result, as the build's own would be.
  defp use_build(%{status: :failed} = record, driver, config, _head, _attempt) do
    with {:ok, ignored, _dirty} <- worktree_status(config) do
      GenServer.call(driver, {:record_build, nil, ignored_signatures(config, ignored)})
      {:ok, %{"exit_status" => record.exit_status, "output" => tail(record.output, @output_limit)}}
    end
  end

  defp use_build(%{status: :unavailable} = record, _driver, _config, _head, _attempt) do
    tool_error("qa_build_unavailable", "Symphony could not build this commit's app on the QA host: #{record.reason}. #{Checks.blocked_hint()}")
  end

  defp use_build(_none, _driver, _config, _head, _attempt) do
    tool_error(
      "qa_build_unavailable",
      "Symphony has no build of this commit's app: its builder is not running, the repository has no macos_app build, or the build " <>
        "was dropped because the PR's head moved. #{Checks.blocked_hint()}"
    )
  end

  # Ignored files are inputs too: the host build reads caches such as SwiftPM's
  # `.build/`, which the sandboxed agent can write. `baseline` holds the ignored
  # files the last build left (empty before the first build); any other ignored
  # file, or one whose signature changed, means the agent touched it.
  defp ensure_clean_worktree(config, baseline) do
    with {:ok, ignored, dirty} <- worktree_status(config) do
      planted =
        config
        |> ignored_signatures(ignored)
        |> Enum.reject(fn {path, signature} -> Map.get(baseline, path) == signature end)
        |> Enum.map(fn {path, _signature} -> path end)
        |> Enum.sort()

      case dirty ++ planted do
        [] -> :ok
        changed -> Checks.worktree_modified(changed, "do not edit files in the worktree, including gitignored ones.")
      end
    end
  end

  # `qa-evidence/` is the agent's to write, and so are new files in the folders
  # Symphony itself writes into the QA agent's workspace, such as
  # `.gradle-daemons/`: the build does not read them.
  defp worktree_status(config) do
    Checks.worktree_status(config.git, config.worktree, ["--untracked-files=all", "--ignored=traditional"])
  end

  # ctime and inode cannot be set back by an unprivileged process, so a rewrite
  # shows even when size and mtime are restored.
  defp ignored_signatures(config, paths) do
    for path <- paths,
        {:ok, stat} <- [File.lstat(Path.join(config.worktree, path), time: :posix)],
        into: %{} do
      {path, {stat.type, stat.size, stat.mtime, stat.ctime, stat.inode}}
    end
  end

  # A pair that timed out is forgotten, but the last build stays.
  defp rebaseline_on_timeout({:error, {:qa_tool, "qa_release_pair_timeout", _message}} = error, driver, config) do
    GenServer.call(driver, {:record_pair, nil})

    with {:ok, ignored, _dirty} <- worktree_status(config) do
      GenServer.call(driver, {:record_ignored, ignored_signatures(config, ignored)})
      error
    end
  end

  defp rebaseline_on_timeout(result, _driver, _config), do: result

  # Only Symphony writes the stored builds on the QA host, so the bundle is
  # checked and copied by one script there.
  # `bundle` is the stored app's path on the QA host; an app it cannot use is named by that path.
  defp built_app(config, bundle) do
    destination = Path.join(config.host_dir, "builds/#{System.unique_integer([:positive])}")
    args = ["-c", @remote_bundle_script, "sh", Path.dirname(bundle), Path.basename(bundle), destination]

    case config.host.cmd.("/bin/sh", args, timeout_ms: @helper_timeout_ms, output_limit: @output_limit) do
      {:ok, {output, 0}} ->
        case Regex.run(~r/^symphony-qa-app:(.+)$/m, output) do
          [_line, executable] -> {:ok, %{executable: executable}}
          nil -> remote_app_missing(bundle, output)
        end

      {:ok, {output, _status}} ->
        remote_app_missing(bundle, output)

      {:error, reason} ->
        remote_app_missing(bundle, inspect(reason))
    end
  end

  defp remote_app_missing(bundle, output) do
    tool_error("qa_app_missing", "The stored app bundle #{bundle} is not a usable .app on the QA host: #{tail(String.trim(output), 500)}")
  end

  defp bundle_executable_name(config, bundle) do
    info_plist = Path.join([bundle, "Contents", "Info.plist"])
    args = ["-extract", "CFBundleExecutable", "raw", "-o", "-", info_plist]

    case config.host.cmd.("/usr/bin/plutil", args, timeout_ms: @helper_timeout_ms, output_limit: @output_limit) do
      {:ok, {output, 0}} ->
        name = String.trim(output)

        if name != "" and not String.contains?(name, ["/", <<0>>]) and name not in [".", ".."] do
          {:ok, name}
        else
          tool_error("qa_app_missing", "#{info_plist} has an invalid CFBundleExecutable.")
        end

      _other ->
        tool_error("qa_app_missing", "Could not read CFBundleExecutable from #{info_plist}.")
    end
  end

  defp fetch_build(driver) do
    case GenServer.call(driver, :build) do
      nil -> tool_error("qa_not_built", "Run qa_build first; qa_launch_app launches only the app the last successful qa_build produced.")
      built -> {:ok, built}
    end
  end

  # The Component Gallery in the bundle the last qa_build produced.
  defp gallery(driver, config) do
    with {:ok, built} <- fetch_build(driver),
         gallery = Gallery.path(built.executable),
         :ok <- Gallery.ensure_present(config, gallery) do
      {:ok, gallery}
    end
  end

  # -- release pair -------------------------------------------------------------

  # Like a build, the pair's outputs in the worktree become the ignored baseline
  # whether or not it succeeded; the last qa_build's app stays launchable.
  defp record_pair(driver, config, 0, output, ignored) do
    GenServer.call(driver, {:record_ignored, ignored})

    case ReleasePair.manifest(config) do
      {:ok, manifest} ->
        GenServer.call(driver, {:record_pair, %{manifest: manifest}})
        note = "Launch release N with qa_launch_app and release_pair: true; its update checks find N+1 in the pair's feed."
        {:ok, %{"exit_status" => 0, "output" => output, "manifest" => manifest, "note" => note}}

      {:error, _reason} = error ->
        GenServer.call(driver, {:record_pair, nil})
        error
    end
  end

  defp record_pair(driver, _config, status, output, ignored) do
    GenServer.call(driver, {:record_ignored, ignored})
    GenServer.call(driver, {:record_pair, nil})
    {:ok, %{"exit_status" => status, "output" => output}}
  end

  # A tool the pair's build needs is missing on the QA host: a broken part of the QA environment,
  # which the driver keeps for the pass's outcome (`environment_fault/1`), so the self-heal lane
  # files its fix ticket rather than asking a person to run QA again.
  defp pair_tools_missing({:error, {:qa_host_missing_tool, names} = fault}, driver) do
    GenServer.call(driver, {:record_pair, nil})
    GenServer.call(driver, {:environment_fault, fault})

    tool_error(
      "qa_host_missing_tool",
      "The QA host has no #{Enum.map_join(names, ", ", &"`#{&1}`")} on the build's PATH, which the release pair's build needs, " <>
        "so nothing was built. #{Checks.blocked_hint()} Symphony files the fix for the QA host (scripts/qa-vm/provision.sh) itself."
    )
  end

  defp pair_tools_missing(result, _driver), do: result

  defp identity_installed({:ok, payload}, %{installed?: true}) do
    note = "Symphony installed the QA host's QA signing identity this pass: the host had none, or did not trust it. Say so in the QA report."
    {:ok, Map.merge(payload, %{"signing_identity_installed" => true, "signing_identity_note" => note})}
  end

  defp identity_installed(result, _identity), do: result

  defp fetch_pair(driver) do
    case GenServer.call(driver, :pair) do
      nil -> tool_error("qa_release_pair_not_built", "Run qa_build_release_pair first; release_pair launches the pair its last successful run built.")
      pair -> {:ok, pair}
    end
  end

  # The pair serves its own feed, which `update_feed_port` would replace.
  defp pair_feed_argument(%{"update_feed_port" => port}) when not is_nil(port),
    do: tool_error("invalid_arguments", "`update_feed_port` cannot be combined with `release_pair`, which serves the pair's own feed.")

  defp pair_feed_argument(_args), do: :ok

  defp pair_launches(driver) do
    case GenServer.call(driver, :pair_launches) do
      launches when map_size(launches) == 0 ->
        tool_error("qa_release_pair_not_launched", "Launch release N with qa_launch_app and release_pair: true first; qa_relaunched_app starts what its update helper asks for.")

      launches ->
        {:ok, launches}
    end
  end

  # The update helper leaves its request in the QA root of the app it updates.
  defp pair_roots(launches), do: launches |> Map.values() |> Enum.map(& &1.qa_root) |> Enum.uniq()

  defp await_relaunch(config, roots, wait_s) do
    attempts = div(wait_s * 1_000 + config.relaunch_poll_ms - 1, config.relaunch_poll_ms)
    await_relaunch(config, roots, wait_s, attempts)
  end

  defp await_relaunch(config, roots, wait_s, attempts) do
    case ReleasePair.take_relaunch(config, roots) do
      {:ok, bundle} when is_binary(bundle) ->
        {:ok, bundle}

      {:ok, nil} when attempts > 1 ->
        Process.sleep(config.relaunch_poll_ms)
        await_relaunch(config, roots, wait_s, attempts - 1)

      {:ok, nil} ->
        tool_error(
          "qa_no_relaunch",
          "The update helper asked to start no app within #{wait_s} s. The update may still be downloading or waiting for " <>
            "the app to quit: check the app with qa_check_app and the feed's requests with qa_update_feed, then call this again."
        )

      {:error, _reason} = error ->
        error
    end
  end

  defp relaunch_info(launches, bundle) do
    case Map.fetch(launches, bundle) do
      {:ok, info} -> {:ok, info}
      :error -> tool_error("qa_relaunch_unknown", "The update helper asked to start #{bundle}, which no release_pair launch in this QA pass started.")
    end
  end

  defp feed_mode(nil), do: {:ok, nil}
  defp feed_mode(mode) when is_binary(mode), do: if(mode in ReleasePair.modes(), do: {:ok, mode}, else: bad_feed_mode())
  defp feed_mode(_mode), do: bad_feed_mode()

  defp bad_feed_mode, do: tool_error("invalid_arguments", "`mode` must be one of #{Enum.join(ReleasePair.modes(), ", ")}.")

  defp running_feed(driver) do
    case GenServer.call(driver, :feed) do
      nil -> tool_error("qa_update_feed_not_running", "The pair's update feed is not running: launch release N with qa_launch_app and release_pair: true.")
      feed -> {:ok, feed}
    end
  end

  # -- fixture files -----------------------------------------------------------

  # The checked bytes travel, not the path, which the agent can still change.
  defp put_file(config, bytes, name) do
    local = Path.join(config.scratch_dir, "put-#{System.unique_integer([:positive])}")
    File.write!(local, bytes, [:exclusive])

    result =
      case config.host.put.(local, config.host_dir, name) do
        {:ok, remote_path} -> {:ok, %{"path" => remote_path, "bytes" => byte_size(bytes)}}
        {:error, reason} -> tool_error("qa_put_file_failed", "The file could not be copied to the QA host: #{reason}")
      end

    File.rm(local)
    result
  end

  # -- API fixtures ------------------------------------------------------------

  defp api_fixtures(_config, %{"api_fixtures" => nil}), do: {:ok, nil}

  defp api_fixtures(config, %{"api_fixtures" => path}) do
    with {:ok, dir, files} <- Checks.read_fixture_dir(config.worktree, path, "api_fixtures", "qa_launch_app"),
         {:ok, base} <- api_fixtures_base(config, dir) do
      {:ok, files ++ base}
    end
  end

  defp api_fixtures(_config, _args), do: {:ok, nil}

  # The shared base beside the fixture directory (`_base`), which answers every read the fixture
  # does not state: shipped inside the copy, under `_base/`, where the app looks for it first.
  defp api_fixtures_base(config, dir) do
    base = Path.join(Path.dirname(dir), @api_fixtures_base)

    if Path.basename(dir) != @api_fixtures_base and File.dir?(base) do
      relative = Path.relative_to(base, config.worktree)

      with {:ok, _base, files} <- Checks.read_fixture_dir(config.worktree, relative, "api_fixtures", "qa_launch_app") do
        {:ok, Enum.map(files, fn {relative, bytes} -> {Path.join(@api_fixtures_base, relative), bytes} end)}
      end
    else
      {:ok, []}
    end
  end

  # Each launch gets its own copy of the checked bytes, so an app still running
  # on an earlier copy keeps it, and later edits in the worktree change nothing.
  defp copy_api_fixtures(_config, nil), do: {:ok, nil}

  defp copy_api_fixtures(config, files) do
    name = "api-fixtures-#{System.unique_integer([:positive])}"
    tar = Path.join(config.scratch_dir, name <> ".tar")
    :ok = :erl_tar.create(String.to_charlist(tar), for({relative, bytes} <- files, do: {String.to_charlist(relative), bytes}))
    dest = Path.join(config.host_dir, name)

    result =
      case config.host.ship.(tar, dest) do
        :ok -> {:ok, dest}
        {:error, reason} -> tool_error("qa_launch_failed", "The api_fixtures directory could not be copied to the QA host: #{reason}")
      end

    File.rm(tar)
    result
  end

  # The taken log is removed whether or not it could be read, so a long pass
  # leaves no copies behind in the run directory.
  defp read_api_requests(config, path, name) do
    result = config.host.read.(path)
    config.host.cmd.("/bin/rm", ["-f", path], timeout_ms: @helper_timeout_ms, output_limit: @output_limit)

    case result do
      {:ok, bytes} ->
        {:ok, bytes |> String.split("\n", trim: true) |> Enum.map(&api_request/1)}

      {:error, reason} ->
        tool_error("qa_api_requests_failed", "The app's #{name} could not be read: #{inspect(reason)}")
    end
  end

  defp api_request(line) do
    case Jason.decode(line) do
      {:ok, request} -> request
      {:error, _reason} -> line
    end
  end

  defp api_requests(requests) do
    dropped = max(length(requests) - @max_api_requests, 0)
    %{"requests" => Enum.drop(requests, dropped), "dropped" => dropped}
  end

  # The held requests and a newly taken log in time order: each is oldest first, and
  # a held request comes first when the two share a second or one has no time.
  defp merge_requests(held, []), do: held
  defp merge_requests([], taken), do: taken

  defp merge_requests([first | rest] = held, [next | later] = taken) do
    if earlier?(next, first),
      do: [next | merge_requests(held, later)],
      else: [first | merge_requests(rest, taken)]
  end

  defp earlier?(%{"at" => at}, %{"at" => than}) when is_binary(at) and is_binary(than), do: at < than
  defp earlier?(_request, _than), do: false

  defp request_matches?(_request, filter) when filter == %{}, do: true

  defp request_matches?(%{} = request, filter) do
    Enum.all?(filter, fn
      {"method", method} -> String.upcase(to_string(request["method"])) == String.upcase(method)
      {"path", path} -> request["path"] == path
    end)
  end

  defp request_matches?(_line, _filter), do: false

  # -- checkouts ---------------------------------------------------------------

  # The bundle goes where the clone runs: the run directory's `files/` on the QA host.
  defp stage_bundle(config, bytes, name) do
    local = Path.join(config.scratch_dir, "checkout-#{System.unique_integer([:positive])}.bundle")
    File.write!(local, bytes, [:exclusive])
    result = config.host.put.(local, config.host_dir, name <> ".bundle")
    File.rm(local)

    case result do
      {:ok, remote_path} -> {:ok, remote_path}
      {:error, reason} -> tool_error("qa_put_checkout_failed", "The bundle could not be copied to the QA host: #{reason}")
    end
  end

  defp clone_checkout(config, bundle, name, url) do
    args = ["-c", @checkout_script, "sh", config.host_dir, bundle, name, url]

    case config.host.cmd.("/bin/sh", args, timeout_ms: @checkout_timeout_ms, output_limit: @output_limit) do
      {:ok, {output, 0}} ->
        case Regex.run(~r/^symphony-qa-checkout:(.+)$/m, output) do
          [_line, path] -> {:ok, path}
          nil -> tool_error("qa_put_checkout_failed", "The checkout was not confirmed: #{tail(output, 1_000)}")
        end

      {:ok, {output, status}} ->
        tool_error("qa_put_checkout_failed", "git could not clone the bundle (exit #{status}): #{tail(output, 1_000)} Make it with `git bundle create <file> --all`.")

      {:error, reason} ->
        tool_error("qa_put_checkout_failed", "git could not clone the bundle: #{inspect(reason)}")
    end
  end

  # -- app stand-ins ------------------------------------------------------------

  # The extra environment `qa_launch_app`'s stand-in arguments give the app.
  defp stand_ins(driver, config, args) do
    %{host_ports: ports, checkouts: checkouts} = GenServer.call(driver, :stand_in_choices)

    with {:ok, gh_port} <- stub_port(args, "gh_stub_port", ports),
         {:ok, linear_port} <- stub_port(args, "linear_stub_port", ports),
         {:ok, panel_dir} <- open_panel_dir(Map.get(args, "open_panel_dir"), checkouts),
         {:ok, feed_port} <- stub_port(args, "update_feed_port", ports),
         {:ok, interval} <- update_check_interval(Map.get(args, "update_check_interval_seconds")),
         {:ok, appearance} <- appearance(Map.get(args, "appearance")),
         {:ok, gh_env} <- gh_env(config, gh_port) do
      linear_env = if linear_port, do: [{"SYMPHONY_QA_LINEAR_URL", "http://localhost:#{linear_port}/graphql"}], else: []
      panel_env = if panel_dir, do: [{"SYMPHONY_BAR_QA_OPEN_PANEL_DIR", panel_dir}], else: []
      feed_env = if feed_port, do: [{"SYMPHONY_BAR_UPDATE_URL", "http://localhost:#{feed_port}/releases/latest"}], else: []
      interval_env = if interval, do: [{"SYMPHONY_BAR_UPDATE_CHECK_INTERVAL", Integer.to_string(interval)}], else: []
      {:ok, gh_env ++ linear_env ++ panel_env ++ feed_env ++ interval_env ++ [{@appearance_env, appearance}]}
    end
  end

  defp stub_port(args, key, ports) do
    case Map.get(args, key) do
      nil -> {:ok, nil}
      port when is_integer(port) -> if port in ports, do: {:ok, port}, else: bad_stub_port(key, ports)
      _other -> bad_stub_port(key, ports)
    end
  end

  defp bad_stub_port(key, ports),
    do: tool_error("invalid_arguments", "`#{key}` must be one of QA_HOST_PORTS (#{Enum.join(ports, ", ")}), where your stub listens.")

  defp open_panel_dir(nil, _checkouts), do: {:ok, nil}

  defp open_panel_dir(path, checkouts) do
    if path in checkouts,
      do: {:ok, path},
      else: tool_error("invalid_arguments", "`open_panel_dir` must be a path qa_put_checkout returned in this QA pass.")
  end

  defp update_check_interval(nil), do: {:ok, nil}
  defp update_check_interval(seconds) when is_integer(seconds) and seconds > 0, do: {:ok, seconds}

  defp update_check_interval(_other),
    do: tool_error("invalid_arguments", "`update_check_interval_seconds` must be a positive whole number of seconds.")

  defp appearance(appearance) when appearance in @appearances, do: {:ok, appearance}
  defp appearance(_other), do: tool_error("invalid_arguments", "`appearance` must be `light` or `dark`.")

  defp appearance_args(appearance), do: Map.get(@appearance_args, appearance, [])

  # Where the app's window opens at launch: a page of the window (`page`), a ticket's page
  # (`ticket`), or both, the ticket's page over the page. The launch result says which.
  defp opening(args) do
    with {:ok, page} <- page_argument(Map.get(args, "page")),
         {:ok, ticket} <- ticket_argument(Map.get(args, "ticket")) do
      env = if(page, do: [{@open_view_env, page.name}], else: []) ++ if(ticket, do: [{@open_ticket_env, ticket}], else: [])
      opened = Map.reject(%{"page" => page && page.title, "ticket" => ticket}, fn {_key, value} -> is_nil(value) end)
      {:ok, env, opened}
    end
  end

  defp page_argument(nil), do: {:ok, nil}

  defp page_argument(page) when is_binary(page) do
    case Pages.named(page) do
      {:ok, page} -> {:ok, page}
      :error -> unknown_page(page)
    end
  end

  defp page_argument(page), do: unknown_page(inspect(page))

  defp unknown_page(page),
    do: tool_error("qa_unknown_page", "The app has no page #{inspect(page)}. Its window's pages, by name or title: #{Pages.listing()}.")

  defp ticket_argument(nil), do: {:ok, nil}

  defp ticket_argument(ticket) do
    if Pages.ticket?(ticket),
      do: {:ok, String.upcase(ticket)},
      else: tool_error("invalid_arguments", "`ticket` must be a ticket identifier, such as TP-12: the app opens on that ticket's page.")
  end

  defp environment(nil), do: {:ok, nil}
  defp environment(environment) when environment in ["live", "fixture"], do: {:ok, environment}
  defp environment(_other), do: tool_error("invalid_arguments", "`environment` must be `live` or `fixture`.")

  # The environment that injects the appearance library, built in the run directory on the QA host.
  defp appearance_library(config, appearance) do
    case config.host.appearance_library.(config.host_dir) do
      {:ok, path} ->
        {:ok, [{"DYLD_INSERT_LIBRARIES", path}]}

      {:error, reason} ->
        tool_error(
          "qa_appearance_unavailable",
          "Symphony could not build the library that draws the app #{appearance}: #{inspect(reason)}. #{Checks.blocked_hint()}"
        )
    end
  end

  defp gh_env(_config, nil), do: {:ok, []}

  defp gh_env(config, port) do
    with {:ok, {output, 0}} <- config.host.cmd.("/bin/sh", ["-c", @install_gh_script, "sh", config.host_dir, @fake_gh], timeout_ms: @helper_timeout_ms),
         [_line, path] <- Regex.run(~r/^symphony-qa-gh:(.+)$/m, output) do
      {:ok, [{"SYMPHONY_BAR_GH", path}, {"SYMPHONY_QA_GH_URL", "http://localhost:#{port}"}]}
    else
      other -> tool_error("qa_launch_failed", "Symphony's fake gh could not be installed for the app: #{inspect(other)}")
    end
  end

  defp github_url(url) when is_binary(url) do
    case Regex.run(@github_url, url) do
      [_url, owner, repo] -> {:ok, "https://github.com/#{owner}/#{repo}.git", repo}
      nil -> bad_github_url()
    end
  end

  defp github_url(_url), do: bad_github_url()

  defp bad_github_url, do: tool_error("invalid_arguments", "`remote_url` must be a GitHub repo URL like https://github.com/acme/widgets.")

  defp checkout_name(nil, repo), do: checkout_name(repo, repo)

  defp checkout_name(name, _repo) do
    if Checks.fixture_name?(name),
      do: {:ok, name},
      else: tool_error("invalid_arguments", "`remote_name` must be 1-128 characters of letters, digits, `.`, `_` or `-`, starting with a letter or digit.")
  end

  # -- argument checks --------------------------------------------------------

  defp pid_argument(%{"pid" => pid}) when is_integer(pid) and pid > 0, do: {:ok, pid}
  defp pid_argument(_args), do: tool_error("invalid_arguments", "`pid` must be the positive integer qa_launch_app returned.")

  defp running_pid(driver, args) do
    with {:ok, pid} <- pid_argument(args) do
      GenServer.call(driver, {:running, pid})
    end
  end

  defp element_path(path) when is_binary(path) do
    if Regex.match?(@element_path, path) do
      {:ok, path}
    else
      tool_error("invalid_arguments", "`path` must be an element path from qa_ax_tree, like `0.2.1`.")
    end
  end

  defp element_path(_path), do: tool_error("invalid_arguments", "`path` is required.")

  defp optional_element_path(nil), do: {:ok, ""}
  defp optional_element_path(path), do: element_path(path)

  # An element path, or a point on screen as the helper takes it: `x,y`.
  defp pointer_target(%{"path" => _path} = args) when is_map_key(args, "x") or is_map_key(args, "y"),
    do: tool_error("invalid_arguments", "Pass an element `path` or a point's `x` and `y`, not both.")

  defp pointer_target(%{"path" => path}), do: element_path(path)

  defp pointer_target(args) do
    with {:ok, x} <- optional_integer(args, "x", -@max_coordinate, @max_coordinate),
         {:ok, y} <- optional_integer(args, "y", -@max_coordinate, @max_coordinate) do
      if x && y,
        do: {:ok, "#{x},#{y}"},
        else: tool_error("invalid_arguments", "Pass an element `path` from qa_ax_tree, or both `x` and `y` of a point on screen.")
    end
  end

  defp drag_end(args, key) do
    case Map.get(args, key) do
      %{} = target ->
        with {:error, {:qa_tool, code, message}} <- pointer_target(target), do: tool_error(code, "`#{key}`: " <> message)

      _other ->
        tool_error("invalid_arguments", "`#{key}` is required: an object with an element `path` from qa_ax_tree, or a point's `x` and `y` on screen.")
    end
  end

  defp wait_seconds(seconds) when is_integer(seconds) and seconds >= 1 and seconds <= @max_wait_seconds, do: {:ok, seconds}

  defp wait_seconds(_seconds),
    do: tool_error("invalid_arguments", "`seconds` must be an integer from 1 to #{@max_wait_seconds}: how long to wait before the check.")

  defp scroll_unit(nil), do: {:ok, "pixel"}
  defp scroll_unit(unit) when is_map_key(@max_scroll, unit), do: {:ok, unit}
  defp scroll_unit(_unit), do: tool_error("invalid_arguments", "`unit` must be pixel or line.")

  # An edge, or a delta as the helper takes it: `dx,dy`.
  defp scroll_amount(%{"edge" => _edge} = args, _unit) when is_map_key(args, "dx") or is_map_key(args, "dy"),
    do: tool_error("invalid_arguments", "Pass an `edge` or a `dx`/`dy` delta, not both.")

  defp scroll_amount(%{"edge" => edge}, _unit) when edge in @scroll_edges, do: {:ok, edge}
  defp scroll_amount(%{"edge" => _edge}, _unit), do: tool_error("invalid_arguments", "`edge` must be one of #{Enum.join(@scroll_edges, ", ")}.")

  defp scroll_amount(args, unit) do
    max = @max_scroll[unit]

    with {:ok, dx} <- optional_integer(args, "dx", -max, max),
         {:ok, dy} <- optional_integer(args, "dy", -max, max) do
      case {dx || 0, dy || 0} do
        {0, 0} -> tool_error("invalid_arguments", "Pass an `edge` (top, bottom, left, right) or a non-zero `dx` or `dy`.")
        {x, y} -> {:ok, "#{x},#{y}"}
      end
    end
  end

  defp press_action(nil), do: {:ok, "AXPress"}
  defp press_action(action) when action in @press_actions, do: {:ok, action}
  defp press_action(_action), do: tool_error("invalid_arguments", "`action` must be one of #{Enum.join(@press_actions, ", ")}.")

  defp key_name(key) when key in @named_keys or key in @character_keys, do: {:ok, key}

  defp key_name(_key) do
    tool_error(
      "invalid_arguments",
      "`key` must be one of #{Enum.join(@named_keys, ", ")}, or one lowercase letter, digit or one of #{Enum.join(Enum.drop(@character_keys, 36), " ")}."
    )
  end

  defp modifiers(nil), do: {:ok, []}

  defp modifiers(list) when is_list(list) do
    if Enum.all?(list, &(&1 in @modifiers)) and Enum.uniq(list) == list,
      do: {:ok, list},
      else: tool_error("invalid_arguments", "`modifiers` must list each of #{Enum.join(@modifiers, ", ")} at most once.")
  end

  defp modifiers(_list), do: tool_error("invalid_arguments", "`modifiers` must be a list such as [\"command\"].")

  defp set_value(value) when is_binary(value) and byte_size(value) <= @value_limit do
    if String.contains?(value, <<0>>), do: tool_error("invalid_arguments", "`value` must not contain NUL bytes."), else: {:ok, value}
  end

  defp set_value(_value), do: tool_error("invalid_arguments", "`value` must be a string of at most #{@value_limit} bytes.")

  defp put_file_name(nil, local_path), do: put_file_name(Path.basename(local_path), local_path)

  defp put_file_name(name, _local_path) do
    if Checks.fixture_name?(name) do
      {:ok, name}
    else
      tool_error("invalid_arguments", "`remote_name` must be 1-128 characters of letters, digits, `.`, `_` or `-`, starting with a letter or digit.")
    end
  end

  defp optional_string(args, key, limit) do
    case Map.get(args, key) do
      nil -> {:ok, nil}
      "" -> {:ok, nil}
      value when is_binary(value) and byte_size(value) <= limit -> {:ok, value}
      _value -> tool_error("invalid_arguments", "`#{key}` must be a string of at most #{limit} bytes.")
    end
  end

  defp optional_boolean(args, key) do
    case Map.get(args, key) do
      value when is_boolean(value) or is_nil(value) -> {:ok, value}
      _value -> tool_error("invalid_arguments", "`#{key}` must be true or false.")
    end
  end

  defp optional_window_size(args, key),
    do: optional_integer(args, key, PlaybookSettings.min_window_size(), PlaybookSettings.max_window_size())

  defp optional_integer(args, key, min, max) do
    case Map.get(args, key) do
      nil -> {:ok, nil}
      value when is_integer(value) and value >= min and value <= max -> {:ok, value}
      _value -> tool_error("invalid_arguments", "`#{key}` must be an integer from #{min} to #{max}.")
    end
  end

  # -- window sizes -------------------------------------------------------------

  # The playbook's QA target appearance, for a launch that names none.
  defp target_appearance(args, config) do
    if is_nil(Map.get(args, "appearance")), do: Map.put(args, "appearance", config.appearance), else: args
  end

  # Every resize sets the window `qa_check_app` names; one to the QA target is remembered as the
  # pass's target resize, which says whether the QA screen held the target.
  defp record_resize(driver, pid, true = _target?, reached, resized) do
    GenServer.call(driver, {:resized, pid, reached.window, reached})
    {:ok, Map.merge(resized, %{"target" => true, "limited" => reached.limited, "note" => resize_note(reached)})}
  end

  defp record_resize(driver, pid, false = _target?, reached, resized) do
    GenServer.call(driver, {:resized, pid, reached.window, nil})
    {:ok, Map.merge(resized, %{"target" => false, "note" => resize_note(%{reached | limited: false})})}
  end

  # A screen smaller than the size asked for limits it: the window fills the screen's usable
  # area, which the menu bar and the Dock always make a little smaller than the screen.
  defp reached_size(resized, {needed_width, needed_height} = target) do
    with {:ok, window} <- size_of(resized, "window"),
         {:ok, {sw, sh} = screen} <- size_of(resized, "screen"),
         {:ok, visible} <- size_of(resized, "visible") do
      limited = sw < needed_width or sh < needed_height
      {:ok, %{window: window, screen: screen, visible: visible, target: target, needed: target, limited: limited}}
    else
      :error -> tool_error("qa_helper_failed", "The QA helper returned no window size: #{inspect(resized)}")
    end
  end

  defp size_of(resized, key) do
    case resized do
      %{^key => %{"w" => w, "h" => h}} when is_integer(w) and is_integer(h) -> {:ok, {w, h}}
      _other -> :error
    end
  end

  defp resize_note(%{limited: true} = reached) do
    "The QA screen is #{size(reached.screen)} with #{size(reached.visible)} usable, under the #{size(reached.needed)} " <>
      "QA target, so the window is #{size(reached.window)}. Run the step at this size, report the screen size, and mark it " <>
      "`blocked` as limited: Symphony reports a pass whose target window the QA screen could not hold as `blocked`."
  end

  defp resize_note(reached) do
    if short_of_target?(reached),
      do:
        "The app kept its window at #{size(reached.window)}, not the #{size(reached.target)} asked for, on a #{size(reached.screen)} " <>
          "screen: the window has a maximum size or ignored the resize. Resize the app's main window (pass its `path`), and name " <>
          "the size you got in each step.",
      else: "The window is #{size(reached.window)} on a #{size(reached.screen)} screen. Run every step at this size unless the step names another."
  end

  # The window is short of the size asked for, or of the usable area when that is smaller.
  defp short_of_target?(%{window: {w, h}, target: {tw, th}, visible: {vw, vh}}), do: w < min(tw, vw) or h < min(th, vh)

  defp size({w, h}), do: "#{w}×#{h} pt"

  defp crash_reports(config, name) do
    case config.host.cmd.("/bin/sh", ["-c", @crash_reports_script, "sh", name], timeout_ms: @helper_timeout_ms, output_limit: @tree_bytes_limit) do
      {:ok, {output, 0}} ->
        {:ok, String.split(output, "\n", trim: true)}

      {:ok, {output, status}} ->
        tool_error("qa_crash_reports_failed", "Listing the app's crash reports failed (exit #{status}): #{tail(output, 500)}")

      {:error, reason} ->
        tool_error("qa_crash_reports_failed", "Listing the app's crash reports failed: #{inspect(reason)}")
    end
  end

  # An app that exited answers nothing; a helper that gave up waiting on the app
  # means it is hung too.
  defp responding(_driver, _config, _pid, %{exit_status: status}) when is_integer(status), do: {:ok, nil}

  defp responding(driver, config, pid, _app) do
    with {:ok, helper} <- helper(driver, config) do
      case run_helper(config, helper, ["ax-ping", Integer.to_string(pid)]) do
        {:ok, _reply} -> {:ok, true}
        {:error, {:qa_tool, code, _message}} when code in ["qa_app_not_responding", "qa_helper_timeout"] -> {:ok, false}
        {:error, _reason} = error -> error
      end
    end
  end

  defp health(pid, page, app, new_reports, responding) do
    where = where(page, app.window)

    problems =
      Enum.reject(
        [
          app.exit_status && "The app exited with status #{app.exit_status}#{where}. Last output: #{tail(app.output, 2_000)}",
          responding == false && "The app did not answer accessibility requests for 10 seconds#{where}: it is hung.",
          new_reports != [] &&
            "New crash report#{where} in ~/Library/Logs/DiagnosticReports on the QA host: #{Enum.join(new_reports, ", ")}."
        ],
        &(&1 in [nil, false])
      )

    %{
      "pid" => pid,
      "root" => app.root,
      "page" => page,
      "window" => window_payload(app.window),
      "running" => app.exit_status == nil,
      "responding" => responding,
      "crash_reports" => new_reports,
      "healthy" => problems == [],
      "problems" => problems
    }
  end

  defp where(page, window) do
    case Enum.reject([page && "page #{inspect(page)}", window && "window #{size(window)}"], &is_nil/1) do
      [] -> ""
      parts -> " (" <> Enum.join(parts, ", ") <> ")"
    end
  end

  defp window_payload(nil), do: nil
  defp window_payload({w, h}), do: %{"w" => w, "h" => h}

  # -- helper -----------------------------------------------------------------

  # Each pass gets its own helper in its run directory on the QA host; the driver
  # remembers the path so later calls skip the round trip.
  defp helper(driver, config) do
    case GenServer.call(driver, :helper) do
      nil -> build_helper(driver, config)
      path -> {:ok, path}
    end
  end

  defp build_helper(driver, config) do
    case config.host.helper.(config.host_dir) do
      {:ok, path} ->
        GenServer.call(driver, {:helper, path})
        {:ok, path}

      {:error, reason} ->
        tool_error("qa_helper_unavailable", "Symphony could not find or build its macOS QA helper: #{inspect(reason)}")
    end
  end

  defp require_screen_recording(config, helper) do
    case run_helper(config, helper, ["permissions"]) do
      {:ok, %{"screen_recording" => true}} -> :ok
      {:ok, _permissions} -> permission_missing("Screen Recording")
      {:error, _reason} = error -> error
    end
  end

  defp run_helper(config, helper, args) do
    with {:ok, output} <- run_helper_raw(config, helper, args) do
      decode_helper_output(output)
    end
  end

  defp run_helper_raw(config, helper, args) do
    case config.host.call_helper.(helper, args, timeout_ms: @helper_timeout_ms, output_limit: @tree_bytes_limit + 1) do
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, {output, _status}} -> helper_error(output)
      {:error, :timeout} -> tool_error("qa_helper_timeout", "The app did not answer the accessibility request within #{@helper_timeout_ms} ms.")
      {:error, reason} -> tool_error("qa_helper_failed", "The QA helper could not run: #{inspect(reason)}")
    end
  end

  defp decode_helper_output(output) do
    case Jason.decode(output) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      _other -> tool_error("qa_helper_failed", "The QA helper returned unreadable output: #{tail(output, 500)}")
    end
  end

  defp helper_error(output) do
    case Jason.decode(output) do
      {:ok, %{"error" => %{"code" => "accessibility_permission_missing"}}} ->
        permission_missing("Accessibility")

      {:ok, %{"error" => %{"code" => code, "message" => message}}} when is_binary(code) and is_binary(message) ->
        tool_error("qa_" <> code, message)

      _other ->
        tool_error("qa_helper_failed", "The QA helper failed: #{tail(output, 500)}")
    end
  end

  defp permission_missing(grant) do
    tool_error(
      "qa_permission_missing",
      "SSH on the QA host has no #{grant} permission, so QA cannot see the app. " <>
        "#{Checks.blocked_hint()} An operator grants Screen Recording and Accessibility to " <>
        "/usr/libexec/sshd-keygen-wrapper on the QA host once in System Settings > Privacy & Security " <>
        "(see docs/configuration.md, macOS app QA)."
    )
  end

  # -- status-bar menu ---------------------------------------------------------

  defp request_status_menu(config, pid) do
    args = ["-c", @status_menu_script, "sh", config.qa_root, Integer.to_string(pid)]

    case config.host.cmd.("/bin/sh", args, timeout_ms: @helper_timeout_ms, output_limit: @output_limit) do
      {:ok, {_output, 0}} -> :ok
      other -> tool_error("qa_status_menu_failed", "The request to open the status-bar menu could not be written: #{inspect(other)}")
    end
  end

  defp await_status_menu(config, helper, pid, {attempts, interval_ms}) do
    case run_helper(config, helper, ["windows", Integer.to_string(pid)]) do
      {:ok, %{"windows" => windows}} when is_list(windows) ->
        case Enum.find(windows, &status_menu?/1) do
          %{} = menu ->
            {:ok, status_menu_payload(pid, menu)}

          nil when attempts > 1 ->
            Process.sleep(interval_ms)
            await_status_menu(config, helper, pid, {attempts - 1, interval_ms})

          nil ->
            cancel_status_menu(config, pid)

            tool_error(
              "qa_status_menu_not_opened",
              "The app did not open its status-bar menu within #{status_menu_wait(config)} of the request (its window list showed no menu). " <>
                "Check it is still responding with qa_check_app; an app built before qa_open_status_menu existed ignores the request."
            )
        end

      {:ok, other} ->
        cancel_status_menu(config, pid)
        tool_error("qa_helper_failed", "The QA helper returned no window list: #{inspect(other)}")

      {:error, _reason} = error ->
        cancel_status_menu(config, pid)
        error
    end
  end

  # A request the app never took would open the menu later, in the middle of
  # another step.
  defp cancel_status_menu(config, pid) do
    path = Path.join([config.qa_root, "status-menu", "open-#{pid}"])
    config.host.cmd.("/bin/rm", ["-f", path], timeout_ms: @helper_timeout_ms, output_limit: @output_limit)
  end

  defp status_menu_wait(%{status_menu_poll: {attempts, interval_ms}}), do: "#{Float.round(attempts * interval_ms / 1000, 1)} s"

  defp status_menu?(window), do: window["layer"] == @menu_layer and window["onscreen"] == true and visible?(window)

  defp status_menu_payload(pid, menu) do
    %{
      "pid" => pid,
      "window_id" => menu["id"],
      "frame" => menu["frame"],
      "note" => "The menu is open. Screenshot it with qa_screenshot and this window_id; qa_key with key `escape` closes it."
    }
  end

  # -- main-thread sample -----------------------------------------------------

  # A PID the pass did not launch, or whose app has exited, has nothing to sample.
  defp sample_pid(driver, args) do
    with {:ok, pid} <- pid_argument(args) do
      case GenServer.call(driver, {:running, pid}) do
        {:ok, pid} -> {:ok, pid}
        {:error, {:qa_tool, _code, message}} -> no_app(message)
      end
    end
  end

  defp sample_name(nil, pid), do: {:ok, "sample-#{pid}-#{System.os_time(:millisecond)}"}

  defp sample_name(name, _pid) when is_binary(name) do
    Checks.screenshot_name(String.replace_suffix(name, ".txt", ""))
  end

  defp sample_name(_name, _pid), do: tool_error("invalid_arguments", "`name` must be a string.")

  # `sample` writes the report on the QA host; the host's `read` copies it back
  # and removes it there. `-mayDie` keeps what it gathered when the app dies
  # during the sample.
  defp take_sample(driver, config, pid, seconds) do
    file = Path.join(config.host_dir, "sample-#{pid}-#{System.unique_integer([:positive])}.txt")
    args = [Integer.to_string(pid), Integer.to_string(seconds), "-mayDie", "-file", file]

    case config.host.cmd.(@sample_command, args, timeout_ms: seconds * 1_000 + @sample_overhead_ms, output_limit: @output_limit) do
      {:ok, {_output, 0}} ->
        case config.host.read.(file) do
          {:ok, report} -> {:ok, report}
          {:error, reason} -> tool_error("qa_sample_failed", "sample ran but its report could not be read from the QA host: #{inspect(reason)}.")
        end

      {:ok, {output, status}} ->
        config.host.cmd.("/bin/rm", ["-f", file], timeout_ms: @helper_timeout_ms, output_limit: @output_limit)
        sample_failed(driver, pid, "sample exited with status #{status}: #{tail(output, 500)}")

      {:error, reason} ->
        config.host.cmd.("/bin/rm", ["-f", file], timeout_ms: @helper_timeout_ms, output_limit: @output_limit)
        sample_failed(driver, pid, "sample could not run on the QA host: #{inspect(reason)}")
    end
  end

  # The app may have exited while `sample` ran, or before it attached.
  defp sample_failed(driver, pid, detail) do
    case GenServer.call(driver, {:running, pid}) do
      {:ok, _pid} ->
        if detail =~ ~r/does not exist|no such process/i,
          do: no_app("The app with PID #{pid} is gone: #{detail}"),
          else: tool_error("qa_sample_failed", detail <> ".")

      {:error, {:qa_tool, _code, message}} ->
        no_app(message)
    end
  end

  defp no_app(detail) do
    tool_error(
      "qa_no_app",
      "There is no running app to sample: #{detail} Launch it with qa_launch_app, or check it with qa_check_app."
    )
  end

  defp write_sample(destination, report, file) do
    case File.write(destination, report, [:exclusive]) do
      :ok -> :ok
      {:error, :eexist} -> tool_error("qa_sample_exists", "#{@evidence_dir}/#{file} already exists. Give each sample a new name.")
      {:error, reason} -> tool_error("qa_sample_failed", "Could not save #{@evidence_dir}/#{file}: #{inspect(reason)}.")
    end
  end

  defp sample_payload(pid, page, seconds, file, report) do
    {thread, stack} = main_thread_stack(report)

    %{
      "pid" => pid,
      "page" => page,
      "seconds" => seconds,
      "file" => Path.join(@evidence_dir, file),
      "thread" => thread,
      "stack" => stack,
      "note" =>
        if(stack == [],
          do: "No main-thread call graph was found in the report; read #{@evidence_dir}/#{file}.",
          else:
            "`stack` is the main thread's heaviest path in the call graph, outermost frame first, each with its sample count. " <>
              "Quote it in the finding and attach #{@evidence_dir}/#{file} with linear_attach_file."
        )
    }
  end

  # The main thread's heaviest path in a `sample` report's call graph: its
  # header line and the frames from the outermost in. `sample` lists each
  # node's children heaviest first, depth first, so the heaviest path is the
  # lines under the thread's header while each sits deeper than the one before.
  defp main_thread_stack(report) do
    lines =
      report
      |> String.split("\n")
      |> Enum.drop_while(&(not String.starts_with?(&1, "Call graph:")))
      |> Enum.drop(1)
      |> Enum.take_while(&(String.trim(&1) != ""))

    threads = Enum.filter(lines, &thread_line?/1)
    header = Enum.find(threads, &(&1 =~ "com.apple.main-thread")) || List.first(threads)

    case header do
      nil ->
        {nil, []}

      header ->
        frames =
          lines
          |> Enum.drop_while(&(&1 != header))
          |> Enum.drop(1)
          |> Enum.map(&frame_depth/1)
          |> heaviest_path(frame_depth(header) |> elem(0), [])

        {String.trim(header), Enum.take(frames, @max_sample_frames)}
    end
  end

  defp thread_line?(line), do: line =~ ~r/\A\s*\d+\s+Thread_/

  # A frame's depth is the width of the tree's drawing before its sample count.
  defp frame_depth(line) do
    [_line, prefix, frame] = Regex.run(~r/\A([\s+!:|]*)(.*)\z/, line)
    {byte_size(prefix), String.trim_trailing(frame)}
  end

  defp heaviest_path([{depth, frame} | rest], parent, acc) when depth > parent, do: heaviest_path(rest, depth, [frame | acc])
  defp heaviest_path(_lines, _parent, acc), do: Enum.reverse(acc)

  # -- screenshots ------------------------------------------------------------

  defp screenshot_targets(windows, nil) do
    case Enum.filter(windows, &(&1["onscreen"] == true and &1["layer"] == 0 and visible?(&1))) do
      [] -> tool_error("qa_no_window", "The app has no window on screen. Open one first, or pass `window_id` for a menu or panel.")
      targets -> {:ok, Enum.take(targets, @max_screenshots)}
    end
  end

  defp screenshot_targets(windows, window_id) do
    case Enum.find(windows, &(&1["id"] == window_id)) do
      nil -> tool_error("qa_window_not_found", "Window #{window_id} does not belong to the launched app.")
      window -> {:ok, [window]}
    end
  end

  defp visible?(%{"frame" => %{"w" => width, "h" => height}}), do: width > 1 and height > 1
  defp visible?(_window), do: false

  defp capture(config, helper, pid, targets, name, evidence) do
    numbered = length(targets) > 1

    targets
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {window, index}, {:ok, files} ->
      file = if numbered, do: "#{name}-#{index}.png", else: "#{name}.png"

      case capture_window(config, helper, pid, window, evidence, file) do
        :ok ->
          entry = %{"path" => Path.join(@evidence_dir, file), "window_id" => window["id"], "title" => window["title"], "frame" => window["frame"]}
          {:cont, {:ok, [entry | files]}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, files} -> {:ok, %{"files" => Enum.reverse(files)}}
      error -> error
    end
  end

  # The host's `read` removes the capture, so a later capture of the same window
  # never finds a stale file.
  defp capture_window(config, helper, pid, window, evidence, file) do
    scratch = Path.join(config.host_dir, "window-#{window["id"]}.png")
    args = ["screenshot", Integer.to_string(pid), Integer.to_string(window["id"]), scratch]

    with {:ok, {_output, 0}} <- config.host.call_helper.(helper, args, timeout_ms: @screenshot_timeout_ms, output_limit: @output_limit),
         {:ok, png} <- config.host.read.(scratch) do
      Checks.write_evidence(Path.join(evidence, file), png, file)
    else
      _failure -> tool_error("qa_screenshot_failed", "screencapture could not capture window #{window["id"]}.")
    end
  end

  defp tool_error(code, message), do: {:error, {:qa_tool, code, message}}

  defp tail(output, limit) when byte_size(output) > limit do
    "…" <> binary_part(output, byte_size(output) - limit, limit)
  end

  defp tail(output, _limit), do: output

  # -- server -----------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    playbook = Keyword.fetch!(opts, :playbook)
    {:ok, worktree} = PathSafety.canonicalize(Keyword.fetch!(opts, :worktree))
    worker_host = Keyword.get(opts, :worker_host)
    base_host = if worker_host, do: Remote.host(worker_host), else: %{}

    config = %{
      worktree: worktree,
      build: Map.fetch!(playbook, :build),
      app: Map.fetch!(playbook, :app),
      requires: Map.get(playbook, :requires, []),
      scratch_dir: Checks.private_dir("qa-driver"),
      put_roots: Checks.fixture_roots(worktree, Keyword.get(opts, :tmp_dir)),
      worker_host: worker_host,
      repo_key: Keyword.get(opts, :repo_key),
      log_context: Keyword.get(opts, :log_context),
      host: Map.merge(base_host, Map.new(Keyword.get(opts, :host, %{}))),
      local_uuid: Keyword.get(opts, :local_uuid, &Machine.local_uuid/0),
      git: Keyword.get(opts, :git, &default_git/2),
      start_stub: Keyword.get(opts, :start_stub, &OpenRouter.Stub.start_link/0),
      status_menu_poll: Keyword.get(opts, :status_menu_poll, @status_menu_poll),
      release_pair_timeout_ms: Keyword.get(opts, :release_pair_timeout_ms, @default_release_pair_timeout_ms),
      relaunch_poll_ms: Keyword.get(opts, :relaunch_poll_ms, @relaunch_poll_ms),
      feed_poll: Keyword.get(opts, :feed_poll, @feed_poll),
      launch_env: PlaybookSettings.launch_env(playbook),
      window_size: Map.get(playbook, :window_size) || PlaybookSettings.default_window_size(),
      appearance: Map.get(playbook, :appearance) || PlaybookSettings.default_appearance(),
      dev_server_lease: Keyword.get(opts, :dev_server_lease, DevServerLease),
      qa_build: Keyword.get(opts, :qa_build, QaBuild),
      ticket: Keyword.get(opts, :ticket),
      heartbeat: Keyword.get(opts, :heartbeat, fn -> :ok end),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
    }

    state = %{config: host_dirs(config, worker_host), build: nil, ignored: %{}, apps: %{}, helper: nil, stub: nil}
    state = Map.merge(state, %{target_resize: nil, launched_app?: false, checked_app?: false, host_ports: pick_host_ports(), tunnel: nil, tunnel_error: nil, checkouts: [], desktop: nil})
    state = Map.merge(state, %{pair: nil, pair_launches: %{}, feed: nil, dev_server: nil, environment_fault: nil})
    # QA roots by number: 1 is the pass's first, and each fresh_root launch adds the next.
    state = Map.merge(state, %{roots: %{1 => Map.get(state.config, :qa_root)}, last_root: 1})
    # Requests taken from each root's logs that no qa_api_requests call returned yet.
    state = Map.put(state, :held_requests, %{})
    # The commits whose build this pass asked for: only its first ask tries again.
    state = Map.put(state, :asked, MapSet.new())
    state = Map.put(state, :host_check, check_tools(state.config))
    {:ok, open_tunnel(state, @tunnel_attempts)}
  end

  # After the credentials check, so a refused QA host runs nothing more. The check runs in the
  # build's shell and environment, so a tool it finds is one the build finds.
  defp check_tools(%{unavailable: _error}), do: :ok
  defp check_tools(%{requires: []}), do: :ok

  defp check_tools(config) do
    opts = [env: AgentEnv.build_with(%{}), remote_env: [], timeout_ms: @helper_timeout_ms, output_limit: @output_limit]

    case config.host.cmd.("/bin/sh", ["-c", @tool_check_script, "sh" | config.requires], opts) do
      {:ok, {output, 0}} -> tool_check_result(output)
      {:ok, {output, status}} -> {:error, {:qa_host_tool_check_failed, "exit status #{status}: #{tail(String.trim(output), 500)}"}}
      {:error, reason} -> {:error, {:qa_host_tool_check_failed, inspect(reason)}}
    end
  end

  defp tool_check_result(output) do
    lines = String.split(output, "\n", trim: true)

    case {"symphony-qa-tools:checked" in lines, for("symphony-qa-missing-tool:" <> name <- lines, do: name)} do
      {false, _missing} -> {:error, {:qa_host_tool_check_failed, "no answer: #{tail(String.trim(output), 500)}"}}
      {true, []} -> :ok
      {true, missing} -> {:error, {:qa_host_missing_tool, missing}}
    end
  end

  # Held open together, so the ports differ; the agent binds them later.
  defp pick_host_ports do
    sockets =
      for _index <- 1..@host_port_count do
        {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
        socket
      end

    ports = for socket <- sockets, do: elem(:inet.port(socket), 1)
    Enum.each(sockets, &:gen_tcp.close/1)
    ports
  end

  # A QA host Symphony refused, or none at all, runs no app.
  defp open_tunnel(%{config: %{unavailable: _error}} = state, _attempts), do: state

  defp open_tunnel(state, attempts) do
    case state.config.host.tunnel.(state.host_ports) do
      {:ok, tunnel} ->
        Logger.info("QA driver forwards host ports=#{Enum.join(state.host_ports, ",")} to the QA host")
        %{state | tunnel: tunnel, tunnel_error: nil}

      {:error, {:port_taken, message}} when attempts > 1 ->
        Logger.info("QA driver retries the host-port tunnel on fresh ports: #{message}")
        open_tunnel(%{state | host_ports: pick_host_ports()}, attempts - 1)

      {:error, {_kind, message}} ->
        Logger.warning("QA driver could not open the host-port tunnel ports=#{Enum.join(state.host_ports, ",")}: #{message}")
        %{state | tunnel_error: message}
    end
  end

  # `host_dir` is the pass's run directory on the QA host: bundle copies,
  # screenshot staging and the app's QA root.
  # PR code never runs on the Symphony host, so without a QA host that passes
  # `SafeHost.open/3` nothing runs.
  defp host_dirs(config, worker_host) do
    case SafeHost.open(config.host, worker_host, local_uuid: config.local_uuid, scratch_dir: config.scratch_dir) do
      {:ok, dir} -> Map.merge(config, %{host_dir: dir, qa_root: Path.join(dir, "app-root")})
      {:error, {code, message}} -> unavailable(config, code, message)
    end
  end

  defp unavailable(config, code, message), do: Map.merge(config, %{host_dir: nil, unavailable: tool_error(code, message)})

  @impl true
  def handle_call(:config, _from, state), do: {:reply, state.config, state}

  # Asked only with a QA host, whose functions hold it.
  def handle_call(:hold_desktop, _from, %{desktop: nil} = state) do
    case state.config.host.hold_desktop.() do
      {:ok, desktop} -> {:reply, :ok, %{state | desktop: desktop}}
      {:error, reason} -> {:reply, {:error, {:qa_host_desktop_busy, reason}}, state}
    end
  end

  def handle_call(:hold_desktop, _from, state), do: {:reply, :ok, state}

  def handle_call(:host_ports, _from, %{tunnel_error: nil} = state), do: {:reply, {:ok, state.host_ports}, state}
  def handle_call(:host_ports, _from, state), do: {:reply, {:error, state.tunnel_error}, state}
  def handle_call(:host_check, _from, state), do: {:reply, state.host_check, state}
  def handle_call(:build, _from, state), do: {:reply, state.build, state}
  def handle_call(:ignored, _from, state), do: {:reply, state.ignored, state}
  def handle_call(:helper, _from, state), do: {:reply, state.helper, state}
  def handle_call(:target_resize, _from, state), do: {:reply, state.target_resize, state}
  def handle_call(:launched_app?, _from, state), do: {:reply, state.launched_app?, state}
  def handle_call(:launched_pids, _from, state), do: {:reply, state.apps |> Map.keys() |> Enum.sort(), state}

  def handle_call(:running_pids, _from, state),
    do: {:reply, for({pid, %{exit_status: nil}} <- state.apps, do: pid) |> Enum.sort(), state}

  def handle_call(:roots, _from, state), do: {:reply, %{roots: state.roots, last: state.last_root}, state}

  def handle_call({:hold_requests, root, taken}, _from, state) do
    held = merge_requests(Map.get(state.held_requests, root, []), taken)
    {:reply, :ok, %{state | held_requests: Map.put(state.held_requests, root, held)}}
  end

  def handle_call({:select_requests, root, filter}, _from, state) do
    {selected, kept} = state.held_requests |> Map.get(root, []) |> Enum.split_with(&request_matches?(&1, filter))
    {:reply, selected, %{state | held_requests: Map.put(state.held_requests, root, kept)}}
  end

  def handle_call(:app_check, _from, state),
    do: {:reply, %{built: state.build != nil, launched: state.launched_app?, checked: state.checked_app?}, state}

  def handle_call({:checked, healthy}, _from, state), do: {:reply, :ok, %{state | checked_app?: healthy}}
  def handle_call({:helper, path}, _from, state), do: {:reply, :ok, %{state | helper: path}}

  def handle_call({:record_build, built, ignored}, _from, state),
    do: {:reply, :ok, %{state | build: built, ignored: ignored}}

  def handle_call({:first_ask, head}, _from, state),
    do: {:reply, not MapSet.member?(state.asked, head), %{state | asked: MapSet.put(state.asked, head)}}

  def handle_call({:record_ignored, ignored}, _from, state), do: {:reply, :ok, %{state | ignored: ignored}}
  def handle_call({:record_pair, pair}, _from, state), do: {:reply, :ok, %{state | pair: pair}}
  def handle_call({:environment_fault, fault}, _from, state), do: {:reply, :ok, %{state | environment_fault: fault}}
  def handle_call(:environment_fault, _from, state), do: {:reply, state.environment_fault, state}
  def handle_call(:pair, _from, state), do: {:reply, state.pair, state}
  def handle_call(:pair_launches, _from, state), do: {:reply, state.pair_launches, state}
  def handle_call(:feed, _from, state), do: {:reply, state.feed, state}

  # The feed serves the pair's folder, which a new build replaces.
  def handle_call(:stop_feed, _from, state) do
    stop_feed(state)
    {:reply, :ok, %{state | feed: nil}}
  end

  def handle_call(:ensure_feed, _from, state) do
    case start_feed(state, @feed_attempts) do
      {:ok, state} -> {:reply, {:ok, state.feed.port_number}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:stand_in_choices, _from, state), do: {:reply, %{host_ports: state.host_ports, checkouts: state.checkouts}, state}
  def handle_call({:checkout, path}, _from, state), do: {:reply, :ok, %{state | checkouts: [path | state.checkouts]}}
  def handle_call({:dev_server, server}, _from, state), do: {:reply, :ok, %{state | dev_server: server}}

  def handle_call({:launch, executable, info}, _from, state) do
    running = Enum.count(state.apps, fn {_pid, app} -> app.exit_status == nil end)

    cond do
      running >= @max_running_apps ->
        {:reply, tool_error("qa_too_many_apps", "#{running} launched apps are still running; quit one with qa_quit_app first."), state}

      reopen_tunnel?(state) ->
        case open_tunnel(state, 1) do
          %{tunnel_error: nil} = state -> launch(executable, info, state)
          state -> {:reply, tunnel_closed_error(state), state}
        end

      true ->
        launch(executable, info, state)
    end
  end

  def handle_call({:app, pid}, _from, state) do
    case Map.fetch(state.apps, pid) do
      {:ok, app} -> {:reply, {:ok, app}, state}
      :error -> {:reply, not_launched_error(pid), state}
    end
  end

  # The app may have quit since the resize; the pass's target resize still counts.
  def handle_call({:resized, pid, window, target_resize}, _from, state) do
    state = update_in(state.apps, &Map.replace_lazy(&1, pid, fn app -> %{app | window: window} end))
    {:reply, :ok, if(target_resize, do: %{state | target_resize: target_resize}, else: state)}
  end

  def handle_call({:running, pid}, _from, state) do
    reply =
      case Map.fetch(state.apps, pid) do
        {:ok, %{exit_status: nil}} -> {:ok, pid}
        {:ok, app} -> exited_error(pid, app)
        :error -> not_launched_error(pid)
      end

    {:reply, reply, state}
  end

  def handle_call({:quit, pid}, _from, state) do
    case Map.fetch(state.apps, pid) do
      {:ok, app} ->
        if app.exit_status == nil, do: state.config.host.kill.(pid)
        payload = %{"pid" => pid, "quit" => true, "output" => tail(app.output, @output_limit)}
        payload = if app.exit_status, do: Map.put(payload, "exit_status", app.exit_status), else: payload
        {:reply, {:ok, payload}, %{state | apps: Map.delete(state.apps, pid)}}

      :error ->
        {:reply, not_launched_error(pid), state}
    end
  end

  @impl true
  def handle_info({port, {:data, data}}, state) when is_port(port) do
    {:noreply, update_app(state, port, fn app -> %{app | output: tail(app.output <> data, @app_output_limit)} end)}
  end

  # The tunnel closed during the pass: the next launch reopens it on the same ports.
  # Its output (`ssh` warnings) matches no app above and is dropped.
  def handle_info({port, {:exit_status, status}}, %{tunnel: port} = state) do
    Logger.warning("QA driver host-port tunnel closed status=#{status}")
    {:noreply, %{state | tunnel: nil}}
  end

  # The desktop lock's session ended during the pass (the QA host went away): nothing to give back.
  def handle_info({port, {:exit_status, status}}, %{desktop: port} = state) do
    Logger.warning("QA driver lost the QA host's desktop lock status=#{status}")
    {:noreply, %{state | desktop: nil}}
  end

  # The feed stopped during the pass: the next release_pair launch starts it again.
  def handle_info({port, {:exit_status, status}}, %{feed: %{port: port}} = state) do
    Logger.warning("QA driver update feed exited status=#{status}")
    {:noreply, %{state | feed: nil}}
  end

  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    {:noreply, update_app(state, port, fn app -> %{app | exit_status: status} end)}
  end

  # A stub that died is started again at the next launch.
  def handle_info({:EXIT, pid, _reason}, %{stub: %{pid: pid}} = state), do: {:noreply, %{state | stub: nil}}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {pid, %{exit_status: nil}} <- state.apps, do: state.config.host.kill.(pid)
    stop_dev_server(state)
    stop_feed(state)
    if state.pair_launches != %{}, do: stop_strays(state.config)
    if state.stub, do: OpenRouter.Stub.stop(state.stub.pid)
    if state.tunnel && Port.info(state.tunnel), do: Port.close(state.tunnel)
    if state.desktop && Port.info(state.desktop), do: Port.close(state.desktop)
    if state.config.host_dir, do: state.config.host.cleanup.(state.config.host_dir)
    File.rm_rf(state.config.scratch_dir)
    :ok
  end

  # After the apps, which talk to it, and before the run directory goes. The port's lease goes to
  # the next pass once the server stopped.
  defp stop_dev_server(%{dev_server: nil}), do: :ok

  defp stop_dev_server(%{dev_server: server, config: config}) do
    outcome = DevServer.stop(config, server)
    Logger.info("QA dev server stopped #{config.log_context} worker_host=#{config.worker_host} port=#{server.port} pid=#{server.pid} outcome=#{inspect(outcome)}")
    DevServerLease.release(config.dev_server_lease, self())
  end

  defp launch(executable, info, state) do
    with {:ok, state} <- ensure_stub(state),
         {:ok, playbook_env} <- playbook_env(state.config),
         {:ok, server_env} <- server_launch_env(state, Map.get(info, :environment)),
         {:ok, root, state} <- launch_root(state, info.root) do
      start_app(executable, Map.merge(info, %{root: root, live: server_env != []}), playbook_env ++ server_env, state)
    else
      {:error, {:qa_tool, _code, _message}} = error -> {:reply, error, state}
    end
  end

  # A fresh root is kept once it exists, even when the app then fails to start,
  # so the next fresh root gets the next number.
  defp start_app(executable, info, playbook_env, state) do
    qa_root = Map.fetch!(state.roots, info.root)
    info = Map.put(info, :qa_root, qa_root)
    {stub_url, forwards} = stub_route(state.stub.port)
    env = launch_env(qa_root, stub_url, app_env(info), playbook_env)

    case state.config.host.launch.(executable, cd: qa_root, env: env, args: info.args, reverse_forwards: forwards) do
      {:ok, port, pid} ->
        Logger.info("QA driver launched app pid=#{pid} executable=#{executable} root=#{info.root} openrouter_stub=#{stub_url}")
        app = Map.merge(info, %{port: port, output: "", exit_status: nil, window: nil})
        payload = Map.merge(%{"pid" => pid, "qa_mode" => true, "root" => info.root, "note" => launch_note(state.config)}, Map.get(info, :opened, %{}))
        payload = if info.api_fixtures, do: Map.put(payload, "api_fixtures", info.api_fixtures), else: payload
        payload = environment_payload(payload, state, info)
        state = if info[:pair_bundle], do: put_in(state.pair_launches[info.pair_bundle], info), else: state
        {:reply, {:ok, payload}, %{state | apps: Map.put(state.apps, pid, app), launched_app?: true, last_root: info.root}}

      {:error, reason} ->
        {:reply, tool_error("qa_launch_failed", "The app could not start: #{inspect(reason)}"), state}
    end
  end

  defp launch_note(config) do
    "Wait for the window to settle, then call `qa_resize_window` with no size: it sets the main window to the QA target, " <>
      "#{size(config.window_size)}, the size every walkthrough step, screenshot and design check runs at unless the step's setting names another " <>
      "(then pass its `width` and `height`)."
  end

  # A fresh root is a new, empty folder beside the first, where the app runs: no
  # settings, no first-run record, no request log.
  defp launch_root(state, :fresh) do
    root = map_size(state.roots) + 1
    path = Path.join(state.config.host_dir, "qa-root-#{root}")

    with :ok <- make_root(state.config, path) do
      Logger.info("QA driver made a fresh QA root root=#{root} path=#{path}")
      {:ok, root, %{state | roots: Map.put(state.roots, root, path)}}
    end
  end

  defp launch_root(state, root), do: {:ok, root, state}

  defp make_root(config, path) do
    case config.host.cmd.("/bin/mkdir", [path], timeout_ms: @helper_timeout_ms, output_limit: @output_limit) do
      {:ok, {_output, 0}} -> :ok
      other -> tool_error("qa_launch_failed", "A fresh QA root could not be made on the QA host at #{path}: #{inspect(other)}")
    end
  end

  defp reopen_tunnel?(state),
    do: state.tunnel == nil and not Map.has_key?(state.config, :unavailable)

  defp tunnel_closed_error(state) do
    tool_error(
      "qa_host_tunnel_failed",
      "The tunnel that forwards QA_HOST_PORTS (#{Enum.join(state.host_ports, ", ")}) from the QA host closed and could not reopen: " <>
        "#{state.tunnel_error}. #{Checks.blocked_hint()}"
    )
  end

  # -- update feed --------------------------------------------------------------

  # The feed runs where the app does, on the QA host, on a fresh port each
  # attempt, and is ready once it answers its mode.
  defp start_feed(%{feed: %{}} = state, _attempts), do: {:ok, state}

  defp start_feed(state, attempts) do
    config = state.config
    number = Enum.random(@stub_remote_ports)
    {executable, args, log} = ReleasePair.feed_command(config, number)

    case config.host.launch.(executable, cd: ReleasePair.feed_dir(config), env: [], args: args) do
      {:ok, port, os_pid} ->
        feed = %{port: port, os_pid: os_pid, port_number: number, log: log}

        case await_feed(config, feed, config.feed_poll, "") do
          :ok ->
            Logger.info("QA driver started the update feed port=#{number}")
            {:ok, %{state | feed: feed}}

          {:error, why} when attempts > 1 ->
            stop_feed(%{state | feed: feed})
            Logger.info("QA driver retries the update feed on a fresh port: #{why}")
            start_feed(state, attempts - 1)

          {:error, why} ->
            stop_feed(%{state | feed: feed})
            tool_error("qa_update_feed_failed", "The pair's update feed did not start: #{why}")
        end

      {:error, reason} ->
        tool_error("qa_update_feed_failed", "The pair's update feed could not start: #{inspect(reason)}")
    end
  end

  defp await_feed(config, feed, {attempts, interval_ms}, output) do
    port = feed.port

    receive do
      {^port, {:data, data}} ->
        await_feed(config, feed, {attempts, interval_ms}, tail(output <> data, 2_000))

      {^port, {:exit_status, status}} ->
        {:error, "it exited with status #{status}: #{String.trim(output)}"}
    after
      0 ->
        case ReleasePair.mode(config, feed.port_number, 1) do
          {:ok, _mode} ->
            :ok

          {:error, _reason} when attempts > 1 ->
            Process.sleep(interval_ms)
            await_feed(config, feed, {attempts - 1, interval_ms}, output)

          {:error, {:qa_tool, _code, message}} ->
            {:error, "it never answered on port #{feed.port_number}. #{message} #{String.trim(output)}"}
        end
    end
  end

  defp stop_feed(%{feed: nil}), do: :ok

  defp stop_feed(%{feed: feed, config: config}) do
    config.host.kill.(feed.os_pid)
    if Port.info(feed.port), do: Port.close(feed.port)
    :ok
  end

  # An app a pair launch started can leave its update helper behind, and a
  # relaunch request the pass never took leaves an app nobody started.
  defp stop_strays(config) do
    case ReleasePair.strays(config) do
      [] -> :ok
      pids -> config.host.cmd.("/bin/kill", ["-TERM" | Enum.map(pids, &Integer.to_string/1)], timeout_ms: @helper_timeout_ms, output_limit: @output_limit)
    end

    :ok
  end

  defp ensure_stub(%{stub: %{}} = state), do: {:ok, state}

  defp ensure_stub(state) do
    case state.config.start_stub.() do
      {:ok, pid, port} ->
        Logger.info("QA driver started the OpenRouter stub port=#{port}")
        {:ok, %{state | stub: %{pid: pid, port: port}}}

      {:error, reason} ->
        tool_error("qa_launch_failed", "The OpenRouter stub the app talks to in QA could not start: #{inspect(reason)}")
    end
  end

  # The app's SSH session forwards a loopback port on the QA host back to the
  # stub; a port already taken fails that launch, and the next one picks another.
  defp stub_route(port) do
    remote_port = Enum.random(@stub_remote_ports)
    {OpenRouter.Stub.url(remote_port), [{"127.0.0.1:#{remote_port}", "127.0.0.1:#{port}"}]}
  end

  # The QA host has its own login environment; only the QA root, the stub's URL,
  # the launch's own variables (the API fixtures' copy, the stand-ins), then the
  # playbook's `launch_env` and the running dev server's own variables cross over.
  defp launch_env(qa_root, stub_url, app_env, playbook_env),
    do: [{@qa_root_env, qa_root}, {OpenRouter.qa_url_env(), stub_url} | app_env] ++ playbook_env

  # A running dev server's own variables for the app (a `live` server's control URL and token),
  # unless the launch asks for the fixtures.
  # Which environment the app reads, said only on a pass that runs a live server.
  defp environment_payload(payload, state, info) do
    cond do
      not match?({:ok, [_ | _]}, server_launch_env(state, nil)) -> payload
      info.live -> Map.put(payload, "environment", "live")
      true -> Map.put(payload, "environment", "fixture")
    end
  end

  defp server_launch_env(_state, "fixture"), do: {:ok, []}
  defp server_launch_env(%{dev_server: %{launch_env: [_ | _] = env}}, _environment), do: {:ok, env}
  defp server_launch_env(_state, nil), do: {:ok, []}

  defp server_launch_env(_state, "live") do
    tool_error(
      "qa_live_server_missing",
      "This pass runs no live server, so the app can only read its state fixtures: launch it without `environment`, or with `fixture`."
    )
  end

  # The config check refuses these names already; a driver started without it refuses them too.
  defp playbook_env(%{launch_env: {:ok, env}}), do: {:ok, env}

  defp playbook_env(%{launch_env: {:error, name}}) do
    tool_error(
      "qa_launch_env_refused",
      "The playbook's launch_env sets #{name}, which Symphony or the system sets on the app itself, so no app was launched. #{Checks.blocked_hint()}"
    )
  end

  defp app_env(%{api_fixtures: nil, stand_ins: stand_ins}), do: stand_ins
  defp app_env(%{api_fixtures: dir, stand_ins: stand_ins}), do: [{@api_fixtures_env, dir} | stand_ins]

  defp update_app(state, port, fun) do
    case Enum.find(state.apps, fn {_pid, app} -> app.port == port end) do
      {pid, app} -> %{state | apps: Map.put(state.apps, pid, fun.(app))}
      nil -> state
    end
  end

  defp exited_error(pid, app) do
    tool_error("qa_app_exited", "The app with PID #{pid} exited with status #{app.exit_status}. Last output: #{tail(app.output, 2_000)}")
  end

  defp not_launched_error(pid) do
    tool_error("qa_pid_not_launched", "PID #{pid} was not launched by qa_launch_app in this QA pass; the qa_* tools only drive apps QA launched.")
  end

  defp default_git(args, cwd), do: Workspace.safe_git(["-C", cwd | args], stderr_to_stdout: true)
end
