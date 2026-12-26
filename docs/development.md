# Development

Notes for contributors and operators building, testing, or packaging Symphony.

See also [AGENTS.md](../AGENTS.md) for conventions when working on this repo with coding agents,
and [SPEC.md](../SPEC.md) for the behavior reference for the current service.

## Toolchain

- Elixir `1.19.x` (OTP 28) installed via `mise`.
- `mix setup` to install dependencies.

```bash
mise trust
mise install
mise exec -- mix setup
```

### Xcode

`.xcode-version` at the repo root pins the one Xcode every macOS workflow on `macos-26` builds
the Mac app with (`macos-checks.yml`, `release-publish.yml`), so CI and the release compile with the same
Swift. The policy is the newest Xcode installed on GitHub's `macos-26` runner image.
`scripts/ci/xcode-developer-dir.sh` prints its `/Applications/Xcode_<version>.app/Contents/Developer`
for `DEVELOPER_DIR` and fails, naming the wanted version and the Xcodes found, when the runner
lacks it; it never falls back to another version.

To bump it when the image adds an Xcode, read the Xcode table in the
[runner-images `macos-26` readme](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md),
write the newest version exactly as its `/Applications/Xcode_<version>.app` name spells it, and
fix any new Swift errors in `macos/` in the same pull request. The release workflows use it too.

## Pre-push hook

`make setup` runs `git config core.hooksPath .githooks`, which turns on
`.githooks/pre-push` for the clone and all its worktrees (Symphony workspaces get it from
`WORKFLOW.md`'s `after_create`). On every `git push` that changes an Elixir file, the hook runs
`mix format --check-formatted`, `mix compile --warnings-as-errors` and
`mix credo --strict <changed files>`, and rejects the push with the fixing command when one
fails. A push that changes no Elixir file skips the checks. Tests, coverage and Dialyzer stay in
CI. Don't bypass it with `git push --no-verify`; fix what it reports and push again.

`.githooks/pre-push --head` runs the same checks on everything `HEAD` adds since its merge-base
with `origin/main` and records the result in `tmp/push-check`. Symphony's `github_push_branch`
tool skips repo hooks, so it reads that file instead (`push_check` in `WORKFLOW.md`): an agent
runs the command in its sandbox after its last commit. Uncommitted Elixir changes fail this mode,
since the result would not describe `HEAD`.

## Testing

CI fails a push when any module is below 100% line coverage. Before pushing, check the `lib/`
modules your branch changes:

```bash
mix cover.changed
```

When the change touches code many tests depend on, run every Elixir test in that same pass:

```bash
mix cover.changed --all        # every test file, in 8 processes at once, and the changed modules' coverage
```

To run every Elixir test without the coverage check, use the script, not a bare `mix test`:

```bash
scripts/test-parts.sh          # all tests, in 8 processes at once
scripts/test-parts.sh -n 4     # in 4
```

Most test files run one test at a time, because their tests share the app's one config, run store
and named processes, so a single `mix test` leaves most cores idle (about 9 minutes). The script
spreads the test files over the parts by how long each took (`test/support/test_weights.tsv`,
heaviest first onto the lightest part) and runs each part as its own `mix test` (under 2 minutes
on a 12-core Mac; more than 8 parts is no faster there). It also makes a fix quick to check:

- The tests that failed in the last run (`_build/test/parts/failed.txt`) run first, alone. While
  one still fails the script stops there, in seconds.
- Each part stops after 10 failures (`TEST_MAX_FAILURES`), so a broken build is reported at once.
- Each part runs 2 tests at a time (`TEST_MAX_CASES`). ExUnit's default, 2 per core in every
  part, keeps every core so busy that the tests that measure time fail.
- A test that failed runs once more, alone. One that passes then is named in the summary as
  unsteady and does not fail the run; one that fails twice does, and runs first next time.
- A part that stopped at its 10 failures, or in which a `setup_all` failed, left tests that never
  ran. The run then fails and names the part, also when every failed test passes alone.
- When it fails it prints each failure as ExUnit does, a part that ended without its tests (a compile
  error) as one more at the file that stopped it, the test files that ran whole and one summary line of
  all the parts: `run_tests` and the step list read it as they read `mix test`. A test that failed beside
  the others and whose run alone did not get to its end (a crash, `--max-failures`) stays failed.
- It prints the failures and one summary line; each part's whole output is in
  `_build/test/parts/part-<n>.log`.

`scripts/test-parts.sh --record` rewrites the weights file from a passing run; do that after
adding or moving slow tests, so the parts stay even. A test file the weights don't list counts as
an average one. A part holds whole files, so it can't be shorter than its longest file: split a
test file by subject when its weight passes about 15 s, and move what the new files share to a
module under `test/support/` (`test/test_helper.exs` loads it, `mix.exs`'s `test_ignore_filters`
names it).

In the test env the run store asks the disk for no flush after a write
(`run_store_sync_log: false` in `config/config.exs`): the stores are temp folders, and the flushes
of several test processes at once queue on the one disk. A wait for a message uses ExUnit's
`assert_receive` with the suite default (1 s) or longer, never a shorter one: a passing assertion
returns when its message arrives, and a short wait fails on a busy machine.

The suite gives the same result on every machine, whatever the shell exports:

- Every test runs on the memory ticket system. A test of the Linear adapter opts in with
  `linear_tracker/1` from `test/support/test_support.exs`: Linear, a token, and an endpoint on
  127.0.0.1.
- No test reaches the network. In the test env Req's default adapter is
  `SymphonyElixir.OutboundGuard` (`config/config.exs`): a request to any host but 127.0.0.1,
  localhost or ::1 raises `OutboundConnectionInTestError`, naming the host and the module that sent it.
  Stub a request with Req's `plug:` or `adapter:` option, or a stub server on 127.0.0.1.
- The test config clears the secrets Symphony reads from the environment (`LINEAR_API_KEY`,
  `LINEAR_ASSIGNEE`, `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GH_TOKEN`,
  `GITHUB_TOKEN` and the Slack and webhook URLs) before the app boots. A test that needs one sets it.

It runs the changed test files, the `test/<path>_test.exs` of each changed `lib/<path>.ex` and the
test files that name a changed module, once, then prints each changed module's
coverage with its uncovered lines and fails when a test fails or a module is below 100%. Changes count from the
merge-base with `origin/main` (`--base <ref>` for another branch), uncommitted and untracked files
included. Modules in `mix.exs`'s `test_coverage` `ignore_modules` are skipped, as in CI. When the
tests that cover a module don't name it, map its `lib/` file to them in `mix.exs`'s `cover_changed`
`covering_tests` (below), so they run whenever it changes; `mix cover.changed <test files>` runs
them once by hand. A module below 100% says both.

A test file names a module when the module's full name stands in its source as a whole token
(`SymphonyElixir.Foo`, `SymphonyElixir.Foo.run()`, `alias SymphonyElixir.Foo`), or as a member of
a multi-alias (`alias SymphonyElixir.{Bar, Foo}`). A longer name that starts with it
(`SymphonyElixir.Foo.Helper`, `SymphonyElixir.FooBar`) does not name it, and neither does the head
of a multi-alias: `alias SymphonyElixir.{Bar, Foo}` names `SymphonyElixir.Bar` and
`SymphonyElixir.Foo`, not `SymphonyElixir`. The source is read as text, so a name in a string or
a comment counts. `mix.exs`'s `cover_changed` `covering_tests` lists, for a `lib/` file, the test
files that cover its modules without naming them; they run whenever that file changes.

That one run is both the test run and the coverage run, so no `mix test` of the changed test files
goes before it (the run's `Tests and coverage` step is `mix cover.changed $SYMPHONY_CHANGED_TEST_FILES`):

- The test files run in several `mix test` processes at once, spread by how long each took
  (`test/support/test_weights.tsv`, heaviest first onto the lightest part, as `scripts/test-parts.sh`
  does). A part runs its files one after the other, so the run ends no sooner than its heaviest
  file: the number of parts is the tests' total time over half the heaviest file's, so the other
  parts end before it, and over 5 s when no file takes 10 s (a part pays about 3 s for its own
  start), at most 8 and the number of cores. `--parts N` sets it. With several parts, each runs 2
  tests at a time (`TEST_MAX_CASES`).
- Each part cover-compiles only the modules under check, not the whole app (about 8 s a process),
  and exports their coverage (`cover/cover_changed_<part>.coverdata`); the report reads all the
  parts' exports together. `mix.exs` picks that coverage tool
  (`SymphonyElixir.ChangedCoverage.Runner`) for a process that has `SYMPHONY_COVER_MODULES` set;
  every other `mix test --cover` uses Mix's own.
- The tests that failed in the last run (`_build/test/cover_changed/failed.txt`) run first, alone
  and without coverage. While one still fails the run stops there.
- A test that fails beside the others runs once more, alone. One that passes then is named as
  unsteady and does not fail the run, and its coverage counts; one that fails twice does, and runs
  first next time. A part that stopped at 10 failures, in which a `setup_all` failed, or that
  never ran its tests, left tests unrun: no test is run again, its failures are printed and the
  run fails naming the part, as `scripts/test-parts.sh` does.
- It prints the failures as ExUnit printed them, one line of counts, then each module's coverage.
  Each process's whole output is in `_build/test/cover_changed/<part>.log`.
- With no module to check (a change to test files only, or to ignored modules), the changed test
  files and the tests of the changed `lib/` files still run, without coverage.
- `--all` runs every test file of the suite (`test/**/*_test.exs`, the files `scripts/test-parts.sh`
  runs) in place of the ones picked for the change, in 8 parts (at most the number of cores;
  `--parts N` sets it), and reads the changed modules' coverage from that one pass. Everything
  else is the same: last time's failures first, a failed test once more alone, the parts that
  left tests unrun. It takes what the script takes (only the modules under check are
  cover-compiled), so a run that needs the whole suite uses it in place of `mix cover.changed`
  followed by the script. With no module to check it runs every test without coverage.

CI runs the suite on four machines, two parts side by side on each (`scripts/ci/coverage-parts.sh`), and its
`coverage report` job merges the parts' coverage with `mix coverage.report`.
It prints every module below 100% with its file and uncovered line numbers, and annotates the
check with them. On a pull request, a module below 100% fails the gate when the pull request
touches it (changes its file, or changes or deletes a test file that names it) or when main's last
green report didn't have it at 100%. A module the pull request doesn't touch and main had at 100%
is a warning instead: the merge or a flaky test lost its lines, and it gets its own ticket. On main
every module below 100% fails, and a green report saves the baseline pull requests compare against.
To read the lines of an exported run locally: `mix test --cover --export-coverage <name> <files>`,
then `MIX_ENV=test mix coverage.report`.

CI's `dialyzer` job caches Dialyxir's PLTs (the Erlang and Elixir ones in `MIX_HOME` and the deps
one in `_build/dev`). Dialyzer refuses a PLT that another Dialyzer version built ("Old PLT file"),
and `mise.toml` pins Erlang to its major release only, so a runner image or mise update can change
the Erlang patch release under a cached PLT. The cache key therefore names the Erlang/OTP, Elixir
and Dialyzer versions installed on the runner, then the hash of `mix.lock`, `mix.exs` and
`mise.toml`; the restore prefix keeps the versions, so a toolchain change misses the cache and
builds the PLTs afresh. If Dialyzer still rejects a restored PLT as old, the job deletes the PLTs
and runs `mix dialyzer` once more, so a stale cache costs one slow run, not a red check.

CI installs Ubuntu packages (the coverage partitions' `bubblewrap` and `socat`) through
`scripts/ci/apt-install.sh <packages>`, never a bare `apt-get`. It retries `apt-get update` and
`apt-get install -y` together up to 5 times, 10 seconds apart, printing each attempt, and fails only
after the last one, so a mirror or DNS outage of a few minutes is absorbed inside the step instead
of turning the check red and sending the ticket to CI Fix. The retry lives in the script, not the
workflow: add a package or a new apt step by calling the script. Its test,
`sh scripts/ci/apt-install-test.sh`, runs it against a stub `apt-get` (first-try success, success on
the third try, failure after five) and runs in the coverage job before the install.

The images our own builds start from are listed in `images/base/images.txt`, each with its digests.
`.github/workflows/base-images.yml` keeps a copy of each in the package
`ghcr.io/tonypine/symphony-base-images`, and the scripts and workflows read them with
`scripts/base-image.sh`, never from Docker Hub by name. It reads Docker Hub, by the same digest, only
when ghcr.io does not give the copy: on a machine with no ghcr.io login, so a local build needs none,
and for a version not copied yet. On a GitHub run that is a warning on the run.

To change a version, change its line in the list (and `BASE` in `images/run/Dockerfile` for
`debian`): the push of that branch makes the copy. A GitHub job that reads them needs
`packages: read` and a login to ghcr.io. `bash scripts/ci/base-image-test.sh` tests the script
against a stub `docker`.

An agent's own Python and Pillow are pinned in three places, which tests hold together: the run image
(`images/run/Dockerfile`), a Mac VM's set-up (`host_agent/internal/sandbox/macuser/vmsetup.go`) and
Symphony's own machine (`lib/symphony_elixir/agent_python.ex`). To change a version, change it in all
three with its SHA-256 for each platform: Python's from python-build-standalone's release, Pillow's
from `https://pypi.org/pypi/pillow/<version>/json`. Pillow's wheel is of one minor version of Python
(`cp315`), so a new minor version of Python changes both. ImageMagick has no pin of its own: the run
image has Debian bookworm's (version 6: `montage`, `convert`, `identify`), a Mac VM Homebrew's.

Use the fast local gate while iterating:

```bash
make check
```

`make check` runs the format check, lint, escript build, and plain `mix test`. It does not run
coverage or Dialyzer, so treat it as a confidence check rather than a replacement for CI.

When CPU pressure matters, lower local test concurrency and BEAM scheduler usage:

```bash
make check TEST_MAX_CASES=2 BEAM_SCHEDULERS=2
```

Before pushing, run the full gate:

```bash
make all
```

`make all` also runs `make audit` (`mix hex.audit`), which fails when a locked dependency is
retired or has a security advisory. Update the package with `mix deps.update <package>` rather
than ignoring the advisory. Only when no fixed release exists yet may `mix.exs` list the
advisory under `hex: [ignore_advisories: [...]]`, and then only after the vulnerable code path is
turned off in Symphony, with a comment saying how, and a ticket to drop the entry once the fix is
released.

To find slow validation work before optimizing tests, use the profiling targets:

```bash
make test-profile
make coverage-profile
make dialyzer-profile
```

Inside Symphony's agent sandboxes (Claude Code or SRT-wrapped Codex), plain `make all` runs
green without extra setup:

- Symphony passes the host's `MIX_HOME` and `MIX_ARCHIVES` through to the agent, so sandboxed
  `mix` uses the Hex and Rebar already installed for the host (for example in the per-version
  `MIX_HOME` that `mise` exports).
- The sandbox can't write `~/.hex`, `~/Library/Caches/elixir_make` or the core PLTs in `MIX_HOME`,
  so a local agent gets a cache folder it may write, `~/Library/Caches/symphony/agent`:
  `HEX_HOME` and `ELIXIR_MAKE_CACHE_DIR` point into it, and `mix.exs` keeps Dialyxir's core PLTs
  in it through `SYMPHONY_AGENT_CACHE_DIR`. Symphony copies the host's Hex packages, Hex registry
  cache and `elixir_make` archives into it first (see `SymphonyElixir.AgentCaches`).
- The `after_create` hook compiles the test deps on the host, because `elixir_make` can't
  download `lazy_html`'s precompiled NIF through the sandbox's proxy.
- `test/test_helper.exs` keeps MCP socket dirs under `TMPDIR` when it is short (for example
  Claude Code's `/tmp/claude-501`), under `/tmp` otherwise, and under a long `TMPDIR` (such as a
  run's own `/tmp/symphony-run-<hash>/claude-501`) when `/tmp` is not writable, where sessions
  name their socket dirs after a short hash. If none is writable, set
  `SYMPHONY_MCP_SOCKET_ROOT` to a short writable path; the resulting
  `<root>/symphony-mcp-<id>/sock` must fit the 104-byte Unix `sun_path` limit.
- `bin/symphony` itself needs no setting there: when it cannot write to `/tmp`, it keeps MCP
  socket dirs under `TMPDIR` and logs `MCP socket root=<path>` at startup.
- Workspace hooks keep running under a login shell (`sh -lc`) on the unsandboxed host, where they
  rely on profile-provided `PATH` setup such as `mise`. When tests start login shells inside the
  sandbox, `~/.profile: Operation not permitted` on stderr is expected and harmless.

## Seatbelt tests

The tests tagged `:seatbelt` run commands under the verification dev server's real
`sandbox-exec` profile (see [security.md](security.md)). `test/test_helper.exs` skips them where
`sandbox-exec` can't run: on Linux and inside an agent's sandbox, since Seatbelt can't nest. Run
them on a Mac outside any sandbox with:

```bash
mix test --only seatbelt
```

The tests that serve a page start a dev server that listens on its unix socket, and check the page
on `127.0.0.1:<port>` through Symphony's loopback bridge, and that a connection to the Mac's own
non-loopback addresses on that port is refused. For the manual check from another host on the
network, start one under the real sandbox and connect from that host to `<this Mac's LAN
address>:<port>`: it must be refused, while `curl http://127.0.0.1:<port>/` on the Mac gets the
page.

The tests tagged `:unix_socket` listen on a unix socket in the temp folder, as the dev server does
on macOS. The agent sandbox refuses that bind, so `test/test_helper.exs` skips them there too; CI
runs them.

The [`sandbox-ci` workflow](../.github/workflows/sandbox-ci.yml) runs the same command on the newest
macOS runner image, on pull requests and pushes to `main` that change `lib/symphony_elixir/verification/`,
`lib/symphony_elixir/agent_sandbox_config.ex`, `lib/symphony_elixir/http_server.ex`, the
dashboard scripts (`scripts/qa-dashboard-server.sh`, `scripts/qa-dashboard-build.sh`), the code
that answers `GET /api/v1/health` (the e2e test's health check, which gives each request 250 ms)
and `GET /api/v1/state` (which the test asks next) or the tests themselves. It is not a required
check.

The test tagged `:appkit_dialog` runs a minimal AppKit program under the agent profile, checks
that it draws no window and that the Bash hook refuses to start it, and records whether it checks
in with LaunchServices and shows a crash dialog (see [security](security.md#no-windows-on-the-host-desktop)).
It puts windows and dialogs on screen itself, so never run it on your Mac: the
[`macos-dialog-check` workflow](../.github/workflows/macos-dialog-check.yml) runs it on a disposable macOS
runner, weekly and on pull requests that change the probe, the test, the hook or
`lib/symphony_elixir/agent_sandbox_config.ex`. It is not a required check.

## Required checks

`main` requires the `backend-ci`, `macos-ci` and `pr-description-check` checks; `ui-adapters-ci`
(the UI adapters' conformance, [adapters/README.md](../adapters/README.md)) and `linux-host-e2e` (a
remote run end to end on a Linux host, in three parts at once, a machine each: `scripts/ci/linux-host-e2e.sh --part`) are ready to be required the same way. The macOS end-to-end
test, `macos-e2e`, is no check of a pull request: it gates releases and runs by hand
([Releasing](releasing.md#the-macos-end-to-end-test)).

Symphony's landing and GitHub's auto-merge wait on the required checks only: a head lands once
every required check passed, while checks the branch doesn't require still run. So an end-to-end
scenario's workflow that must hold a merge (`scenarios[].workflow` in
`.symphony/manifest.yml`) is a required check, under its gate job's name. It runs on every pull
request and push to `main`, and which changes its end-to-end job runs for comes from the
architecture map, not from globs in the workflow: its `changes` job runs the
[`reached-scenarios` action](../.github/actions/reached-scenarios/action.yml), which prints what
`mix manifest.reached_scenarios --base HEAD^1` reads (a JSON list of the scenarios the change
reaches: one covering a part the change reaches through code, or a connection with such a part at
an end, or whose own `test_files` or `workflow` file changed, and every one when the manifest
changed), and the end-to-end job runs only when its scenario's id is in the list. A push to `main`
is read the same way, on the pushed commit: branch protection is strict, so the pull request
already ran the job on the tree `main` now holds. Run by hand (`workflow_dispatch`), it always
runs. A map that cannot be read fails the gate; it never skips. The host end-to-end jobs cover the map's `remote-runs` part
(a run on a host: `lib/symphony_elixir/remote_runs/`, the Run API and git endpoint), its
`infrastructure` part (hosts, enrolment, the agent channel, Symphony's address), the runner and the
host agent, so a change to the rest of the server reaches neither, unless the runner's code calls the
changed file directly: the runner's `reach: direct_calls` has the task read that from the compiled
code (`mix xref graph`) and fail when it cannot.

A required check
must report on every pull request: a check that never runs blocks the PR, and GitHub auto-merge
waits on it forever. Don't put a `paths` filter on the trigger of a workflow that holds a
required check. Run it on every pull request, decide in a first job whether anything relevant
changed, skip the expensive jobs when nothing did, and end with a gate job under the required
name that passes when they passed or were skipped. Give the gate job `if: ${{ !cancelled() }}`,
not `always()`: a run cancelled by a newer push then leaves the gate cancelled instead of failed,
so the PR watcher doesn't rerun it or send the ticket to CI Fix. The Linux host end-to-end gate
decides with `scripts/ci/host-e2e-gate.sh`: a job that reads cancelled while its run is not (it never
got a runner, or ran and timed out or was stopped) fails the gate. The [`macos-ci` workflow](../.github/workflows/macos-ci.yml)
does this, and only builds the app when `macos/`, `scripts/install-macos.sh` or the workflow
itself changed.

## Packaging

The packaged build is the plain `mix release`, Erlang runtime included:

```bash
make release
```

It writes `_build/prod/rel/symphony`. Releases ship it inside `Symphony.app`, in
`Contents/Resources/symphony-release`, and run it in place through the launcher at
`Contents/Resources/symphony`; see [Releasing](releasing.md). Notarization and a Homebrew tap are not wired yet.

## Why Elixir?

Elixir is built on Erlang/BEAM/OTP, which is a good fit for supervising long-running processes. It
has an active ecosystem of tools and libraries, and it supports hot code reloading without stopping
actively running subagents during development.
