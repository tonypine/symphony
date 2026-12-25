# Releasing

Symphony ships as `Symphony.app`, the macOS menu bar app with the self-contained
Symphony release (`mix release`, Erlang runtime included) inside at
`Contents/Resources/symphony-release` and its launcher at `Contents/Resources/symphony`. The [`release` workflow](../.github/workflows/release.yml)
builds and publishes it as a GitHub Release on every push to `main`, on every
pushed `v*` tag, and when run by hand (**Actions → release → Run workflow**).
Only macOS arm64 is built.

## Versioning

Every release has a monotonic, machine-comparable version:

| Field | Value | Example |
| --- | --- | --- |
| `CFBundleVersion`, `version.json` `build` | the workflow run number | `42` |
| `CFBundleShortVersionString`, `version.json` `version` | `<mix.exs version>.<run number>` | `0.0.1.42` |
| Release tag | `v<short version>` | `v0.0.1.42` |
| Elixir release version (`SYMPHONY_BUILD_NUMBER`) | `<mix.exs version>-<run number>` | `0.0.1-42` |

The binary also records the commit and repository it is built from
(`SYMPHONY_BUILD_SHA`, `SYMPHONY_BUILD_REPO`); `/api/v1/state` reports them as
`build: {version, sha}`. A ticket blocked by a fix merged in that repository stays
held until the running app includes the fix's merge commit, and the menu bar
shows "Update to unblock N tickets" while any are held. A build without them, such
as one from a checkout, holds nothing.

A pushed `v*` tag is released under its own name with the same versions.
Compare `build` to tell which release is newer. Bump `@version` in `mix.exs`
for a new major, minor or patch version.

The app carries the release in `Contents/Resources/symphony-release` and runs it
in place, so nothing is unpacked outside the signed bundle. `make release`
appends `SYMPHONY_BUILD_NUMBER` to the `mix.exs` version (`0.0.1-42`); without
it the release version is the plain `mix.exs` version.

## Release assets

| Asset | What it is |
| --- | --- |
| `Symphony-<version>.zip` | `Symphony.app`, zipped with `ditto -c -k --keepParent` |
| `Symphony-<version>.zip.sha256` | its SHA-256, checked with `shasum -a 256 -c` |
| `Symphony-<version>.zip.minisig` | its minisign signature, only when the minisign key is configured |
| `version.json` | `version`, `build`, `sha256`, `commit`, `published_at`, `signed`, `zip`, `minisig` (asset name or `null`), `changes`, `settings_migrations` (the settings keys this build rewrites by itself, from `symphony config migrations`) |

The release notes list the commit subjects since the previous `v*` tag, headed
"N changes since v…". Releases are not marked prerelease, so
`releases/latest` returns the newest one. The assets are made by
[`scripts/release/package.sh`](../scripts/release/package.sh), which you can run
locally on a built app.

The host agent in the release changes only with its source, so hosts update theirs only then: `make host-agent`
builds with one exact Go (`HOST_AGENT_GO` in the `Makefile`, which `go` fetches when another is installed) and puts no
build number, commit or time in it. Raising that version makes every host update once.

## Signing

The workflow signs every Mach-O in the embedded release first (ERTS's executables,
NIFs and port programs), then the app bundle, without the hardened runtime, and
checks the app with `codesign --verify --strict --deep`. The host agent for Macs is signed without
the time of signing, which would make it another program in every release. Two sets of repository secrets are
optional; without them the release still publishes:

- `MACOS_SIGNING_P12_BASE64`, `MACOS_SIGNING_P12_PASSWORD`, `MACOS_SIGNING_IDENTITY`:
  the code-signing certificate. The workflow imports it into a temporary
  keychain, signs with `MACOS_SIGNING_IDENTITY`, and deletes the keychain at the
  end of the job. Without them the app is signed ad hoc, and `version.json` has
  `"signed": false`.
- `MINISIGN_SECRET_KEY`, `MINISIGN_PASSWORD`: the minisign key for the `.minisig`
  asset. Without them there is no `.minisig`, and `version.json` has
  `"minisig": null`.

One repository variable (**Settings → Secrets and variables → Actions → Variables**)
is optional too:

- `MINISIGN_PUBLIC_KEY`: the key line of the matching `minisign.pub` (the line
  after `untrusted comment:`). `make bundle` writes it into the app's
  `Info.plist` as `SymphonyUpdatePublicKey`, and the menu bar app verifies
  updates against it. Without it the app's **Update to vX** item is off. The app
  also refuses releases without a `.minisig`, and, while the app is signed ad
  hoc, every update. The release notes quote it in their `minisign` command.

The app is not notarized by Apple, so Gatekeeper warns on first launch of a
downloaded copy. The release notes point users at
[`scripts/install-macos.sh`](../scripts/install-macos.sh), which verifies the
zip and clears the quarantine flag, and show the manual steps
(`xattr -dr com.apple.quarantine`, or Open Anyway in System Settings → Privacy &
Security). The install script carries the public key too, as its default
`SYMPHONY_MINISIGN_PUBLIC_KEY`, so update it there if you rotate the key. See
[Install](../macos/README.md#install).

## Verify a release

```bash
shasum -a 256 -c Symphony-<version>.zip.sha256
minisign -Vm Symphony-<version>.zip -P RWThT600NSBP4TROh1cvUt5N37/c3BctbnE3Qe+VO0A81t6IikB2BPMp
ditto -x -k Symphony-<version>.zip .
codesign --verify --strict Symphony.app    # CSSMERR_TP_NOT_TRUSTED where the Symphony certificate isn't trusted
codesign --verify --strict --deep Symphony.app
codesign -dvv Symphony.app    # Authority=… once the certificate is configured
./Symphony.app/Contents/Resources/symphony check
```

## Build the app locally

```bash
SYMPHONY_BUILD_NUMBER=1 make release   # writes _build/prod/rel/symphony
cd macos
make bundle SYMPHONY_RELEASE=../_build/prod/rel/symphony SHORT_VERSION=0.0.1.1 BUILD_NUMBER=1
```

`make bundle` copies the release to `Contents/Resources/symphony-release`, installs its
launcher (`bin/symphony-app`) as `Contents/Resources/symphony`, signs every Mach-O in the
release and then the app, and checks the app with `codesign --verify --strict --deep`. It
signs ad hoc unless you pass `SIGNING_IDENTITY`, and embeds the update key when you pass
`MINISIGN_PUBLIC_KEY`.

The release workflow smoke-tests the app's Symphony after signing; run the
same check locally (cwd is `macos/`, after the commands above):

```bash
../scripts/release/smoke_test.sh build/Symphony.app/Contents/Resources/symphony "$PWD/../symphony.yml"
```

The release workflow runs only on pushes to `main`, so pull request CI (`backend-ci`'s `build`
job) runs the same script on the escript, without the service step only the release
needs. Locally, `make smoke` does the same. A pull request that changes how the release is
built or started (`rel/`, `mix.exs`, `mix.lock`, `mise.toml`, the `Makefile`, `config/`'s
`config.exs` and `runtime.exs`, `ReleaseNode`, `ReleaseCookie`, the `CLI` entry point and
`Paths`, `scripts/release/`, the pinned Xcode, the sample `symphony.yml`, or the `release`
workflow) also runs the Mac checks' `smoke` group (`scripts/ci/mac-check-groups.sh`,
[`macos-checks.yml`](../.github/workflows/macos-checks.yml)): on the self-hosted runner it builds the
release and the app as `release` does and runs the whole script on the app's launcher, service
step included. Every merge to `main` runs it again in the release gate.

The script gives each run a fresh `HOME` and creates an empty git repo there at every
`repo: ~/...` path the config names, since `symphony check` rejects a `strategy: worktree`
repo that doesn't exist.

## The release run

A merge to `main` starts one `release` run. It has two phases:

1. **The gate** ([`release-checks.yml`](../.github/workflows/release-checks.yml)), with the Linux
   runners' builds beside it. A newer merge cancels the whole gate of the run before it, and its own
   starts as soon as the cancelled jobs cleaned up. The cancelled run publishes nothing; the newer one
   carries its commits, and reads what to test from the last published release.
2. **Publishing** ([`release-publish.yml`](../.github/workflows/release-publish.yml)), once the gate
   passed: everything that pushes or signs (the UI adapters' artifacts, the run image, the app).
   Nothing cancels it. One run publishes at a time, in the order they reach it, which is not always the
   order of their builds. A release is made the latest only when no newer build is
   ([`is-newest-build.sh`](../scripts/release/is-newest-build.sh)), so `releases/latest` is always the
   newest build published.

A release published by hand without a `version.json` stops every later one if it becomes the latest: the
publish job can't tell which build is newer, fails at "Read whether this is the newest build" and names the
release. To recover, make the last release that has one the latest again
(`gh release edit <its tag> --latest`), or delete the one published by hand, then rerun the failed
jobs of the newest `release` run. Publish one by hand with `--latest=false` to avoid it.

A merge never cancels the release of a `v*` tag, one started by hand or one run again, and none of them
cancels a merge's. GitHub runs a release again for 30 days, and the runners' artifacts are kept as long.
Symphony reads a cancelled run as replaced by the newer one: it asks nothing, files no ticket, reruns
nothing, and the tickets held for it wait for the newer build. Two merges seconds apart may join the
gate's group in either order; when the older one cancels the newer, Symphony reruns the newer.

The gate runs what the merged pull request did not already prove. `main` takes only branches that are up to date, so
the tree a merge leaves there is the one its pull request's checks passed on: `release gate / checks left`
([`mac-checks-left.sh`](../scripts/ci/mac-checks-left.sh)) reads the changes since the last published release, and
leaves out the groups of Mac checks nothing in them reaches and the ones the pull request passed on the same tree
([`proved-by-pull-request.sh`](../scripts/ci/proved-by-pull-request.sh)). The changes of an earlier merge whose release
failed or was cancelled are among them, so their checks still run. The smoke test and the install script always run.
The update test is skipped for now, on pull requests and in the gate (both workflows pass `update: false`, with the
line that turns it on again beside it); switched on, it runs in the gate unless the pull request ran it. On a `v*` tag, on a release started by hand or run again, and when any of
it cannot be read, every group runs. The UI adapters' conformance follows the same rule, and so do `backend-ci` and
`linux-host-e2e` on `main`, where `backend-ci` then only saves the builds and the coverage baseline pull requests start from.

What runs is built from nothing, in three jobs at most that start together (TP-1591):

- `release gate / macos / macos checks (app)`, on one self-hosted runner: the script tests that need a Mac,
  the app's clean release build, the release smoke test, the app's end-to-end tests, the update test and the install script.
  The smoke test builds the Symphony release for this run's build number from nothing, and the run
  keeps it with the app's executable as its `tested-build` artifact; the update test's two releases compile on top of it in the same job.
- `release gate / macos / macos checks (tests)`, on the other runner: the Swift tests from a clean debug
  build, the gallery on that build, the agent-sandbox build and the QA driver's tests.
- `release gate / macos / macos checks (scripts)`, on Linux: the Xcode selection script, the shared test
  helpers and the macOS end-to-end test's scripts.

Two more parts of the gate start with them: the UI adapters' conformance (`release gate / ui
adapters`) and the macOS end-to-end test (`release gate / macos e2e`, below).

Publishing needs all of it, so a red gate publishes nothing. The `release` job takes that artifact
([`tested-build.sh`](../scripts/ci/tested-build.sh)), refuses one whose SHA-256, commit or build number is not the gate's,
and builds nothing itself. It signs, smoke-tests the signed app, packages and publishes.

## Which Macs the jobs run on

Every Mac job, the macOS end-to-end test among them, asks for `["self-hosted","symphony-macos"]`: a Mac whose GitHub jobs
Symphony runs ([GitHub jobs](../lib/symphony_elixir/infrastructure/README.md#github-jobs)), in a slot of the repository's job VM.
The repository variable `MACOS_RUNNER`, a JSON list of labels, sends them to other runners while it is set: the way to release
a fix when the Symphony that is installed can't run its own jobs. A pull request from a fork gets no variables. The jobs of one repository are not kept apart there: they run as one administrator user, so a release job,
which holds the signing secrets, would run in the same job VM as the repository's other jobs, and they can read what it has.
A fork's code is kept off those Macs by GitHub's approval for outside contributors: Symphony starts no runner for a repository
whose settings let their workflows run without a person's approval, and a job a person approved on GitHub runs as the
repository's own, in the same job VM and on the same cache disk as the release job. Approve a fork's run only after reading
it. On top of that, a queued job whose code is not known to be the repository's own gets no runner, and a fork's job that
Symphony finds still running on a runner has that runner stopped, and its job VM and the repository's cache disk deleted once
none of the job VM's runners is left. A fork's job that ended before Symphony read whose code it ran gets no such stop: its job
VM and cache disk stay in use.

A step that needs the screen, or changes the login session, runs through
[`desktop-step.sh`](../scripts/ci/desktop-step.sh), which works on both. In a job VM the job runs as the desktop's user, logged in
at the VM's desktop, and the jobs of its other slots share that session, so the step runs under
[`desktop-lock.sh`](../scripts/ci/desktop-lock.sh) with its whole environment, one such step at a time.

## The macOS end-to-end test

[`macos-e2e`](../.github/workflows/macos-e2e.yml) runs a real ticket on a real Mac host: this tree's
host agent, installed on the self-hosted Mac, takes the run from a headless Symphony. It is
expensive, so it runs at two moments only:

- **In a release**, as `release gate / macos e2e`. On a merge to `main` it runs when the changes since
  the last published release reach the architecture map's `macos-e2e` scenario
  (`mix manifest.reached_scenarios`), and is skipped otherwise. A commit whose release failed or was
  cancelled by a newer merge is still counted by the next one. On a `v*` tag, on a release started by hand, and when
  the last release or the map cannot be read, it runs. Failed or cancelled, it publishes nothing, and
  a failure files the gate's fix ticket.
- **By hand**: **Actions → macos-e2e → Run workflow**, or `gh workflow run macos-e2e.yml --ref <branch>`,
  to prove a branch before its merge. It always runs then.

One runs at a time, since two host agents cannot share a Mac; one that waits holds no runner, and a
run by hand never cancels a release's. The steps that use the screen share the Mac's desktop lock
with the other jobs, each with a time limit. No pull request shows this test, so none waits for it.

## Going back to an older release

A release from before deploys (its manifest has no `deploys`) runs beside a site a newer one deployed or took over:
the host's agent takes nothing down for it and refuses the older agent it serves. See
[Rollback](../macos/README.md#rollback). An older agent installed on the host by hand would take the site down.

Go back to a release from before sites moved between hosts only with no move running: it would leave the old site
without its writes.

Going back to a release from before several VMs per machine ends a person's Stop of a host VM at the VM's next
report: that release knows no `stopped_by`. Going forward again keeps it ended
(`SymphonyElixir.Infrastructure.VmRecordsMigration`), so the VM can be restarted. Stop the VM again after going forward.

## When a workflow fails on main

Symphony reads every workflow's runs on `main` from GitHub's `workflow_run` delivery
(`SymphonyElixir.MainWorkflows`): the release gate, `backend-ci` on every merge, `sandbox-ci` on the
merges that touch its paths, and the scheduled ones such as `sandbox-profile-check` and `macos-dialog-check`.
A run that fails there, whatever started it, files one Urgent fix ticket for that workflow, in
Todo, through Symphony's record, with the commit, the workflow, job and step that failed, the first
error line and the end of the step's log, and what done means. A later failure of the same
workflow is added to that ticket while it is open, as a comment and on its history, and a plan not
yet written is drafted again with it; another workflow's failure files its own. A
cancelled run, a run no machine took, and a pull request's run file nothing. Nor does a job that failed
for its Symphony runner (the runner broke, or its disk was full): Symphony runs it again itself, once, and
the Journal says when that attempt fails for its runner too. A release gate that failed only for its
runner files none either: Symphony reruns the build once, and asks you when that attempt fails so too.

A fix ticket holds nothing back: every other ticket is dispatched as usual. It is filed at the top
of the dispatch queue, and moved back there when a later failure reuses it, so it starts first.
No app-update hold waits on it, since the build it would wait for publishes only once its fix lands.

A merge to `main` whose release gate fails publishes nothing, and a ticket held for a build whose
gate failed waits for the later build that carries its commit; its line names that build, never
the failed one.

A workflow is red from its failure until a later run of it passes on `main` (for the release gate,
a later build or a rerun of the run that failed; every poll also compares the gate with the builds
Symphony keeps, in case GitHub's delivery was missed), or until its fix ticket is closed. While it
is red, `/api/v1/state` lists it under `red_workflows` with its fix ticket.

A run that passes with the fix ticket still open (the check passed with no fix merged) adds a
comment to the ticket: a check that fails at random is a defect in the check, and the ticket still
asks for it. The fix ticket is not closed or moved; it runs on as an ordinary ticket.
