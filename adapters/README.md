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
| `bin/adapter` | The executable Symphony starts. It speaks the protocol on stdin and stdout: JSON-RPC 2.0, one object per line. Pictures and reports are files it writes under `$UI_EVIDENCE_DIR`, named by a path relative to it. Its stderr is not read. |
| `bin/adapter.mjs` | The program `bin/adapter` runs (`entry` in `registry.yml`). |
| `package.json`, `package-lock.json` | The adapter's packages, every version pinned, the driver's included (Playwright with its browser build, the Appium server with its driver). |
| `capabilities.json` | What the adapter can do (`priv/ui_driver/capabilities.schema.json`). |
| `conformance.json` | Its fixture hookup: the `target` the conformance fixture app starts from, and the `views` `home` and `other`. |

Change `adapter` in `capabilities.json` and `name` in `package.json` to the new name, then add its line
to `registry.yml`.

## What the adapter gets

- Of Symphony's environment, only `PATH`, `HOME`, `TMPDIR`, `LANG`, `LC_*` and `UI_EVIDENCE_DIR`. No
  token or secret ever reaches it; it needs none.
- `start {target}`: the product's `ui.target` (`base_url`, `bundle_id`, `app_package`, …). On the web,
  `target.test_id_attribute` (default `data-testid`) is the attribute `find {test_id}` reads.
- Every call is bounded by Symphony. The adapter answers each one, once, in order.

## What it answers

- Elements in the protocol's element model: a role from the closed list (mapped from the platform's,
  ARIA as the reference), name, test id, text, value, states, frame in screen points, and a handle.
- A handle is valid for one view. After the view changes, the old handle answers `stale`.
- Errors from the closed list only: `stale`, `not_found`, `timeout`, `gap`, `environment_fault`,
  `app_crashed`, `invalid_params`, `adapter_fault`. The driver's own error text goes in
  `data.detail`, never as a type or a code.
- A missing OS permission grant answers `environment_fault` with `data.grant` naming it (and is listed
  in `requires` as `<what>-grant`). It never hangs, loops or fails a test.

## Capabilities

Declare every tool and variant: `supported`, `limited` with the `limit`, or `unsupported` with the
`reason`. The core tools must be `supported`. A tool declared `unsupported` answers `gap` with its
reason. Declare only what the conformance suite proves; never guess.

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

The template passes `hello` and fails on the core verbs: the suite catches an empty adapter. The
adapter is done when the whole suite passes.

`macos-appium`'s fixture is QaFixture's conformance pad (`macos/UITests/QaFixture/ConformancePad.swift`,
`qa-fixture://home` and `qa-fixture://other`), built and registered with Launch Services on a Mac
provisioned by `scripts/qa-vm/provision.sh --appium-mac2` (WebDriverAgentMac at
`/opt/symphony/wda-mac/<version>` signed with the host's own certificate, Automation Mode without a
password, the Accessibility and Screen Recording grants), on
the desktop it holds for the suite (`ui-adapters-ci.yml` shows the steps).

`android-appium`'s fixture is a small app built without Gradle
(`test/ui_adapters/fixtures/android/build.sh`, package `com.tonypine.symphony.qafixture`,
`qa-fixture://home` and `qa-fixture://other`), installed on an emulator booted first with
`node adapters/android-appium/bin/emulator.mjs boot` and `install <apk>`. The suite needs KVM, so it
runs only in CI (`ui adapters (android: appium)`), never on a laptop or a host.

## An emulator adapter on a host

`android-appium` (`requires: {"android-emulator": true}`) needs no desktop: it runs in the run's
sandbox as the sandbox's user, and boots the sandbox's own emulator there, kept warm for the
sandbox's life (`$HOME/.symphony-android`), on its own ports and its own adb server. It finds the
Android SDK from `adb` on `PATH` and uses the one system image installed under it; nothing is
downloaded. A Linux host offers `android-emulator: kvm` when `/dev/kvm` opens (the run image carries
the SDK, the Docker driver passes the device in); a Mac offers `hvf` when the Hypervisor framework
is there and the SDK is provisioned at `/opt/symphony/android-sdk`. A run of an Android product
tries, in order: a Windows host's Linux VM (Hyper-V), an OrbStack Linux VM, then a Mac
(`RepoManifest.placement/2`, `RemoteRuns.Placement.pick_in_order/3`); with none, it is refused
with "No host with android-emulator". Frames are in the screen's pixels, the picture's own.

## A desktop adapter on a host

An adapter that drives a desktop (`requires.desktop`) runs on a macOS host as that desktop's user,
`symphony-desktop`, in a long-lived desktop session (`host_agent/internal/desktop`): refused while
anyone else is at the console, holding the desktop lock for the QA pass (`pass_id`, shared by the
pass's sessions) until its last session closes, crashes or the run stops. What it writes under
`UI_EVIDENCE_DIR` stays on the host, and the runner reads it back through the relay
(`GET /run/ui-session/evidence`). The host offers each OS grant provisioning recorded as given in
`/var/db/symphony-agent/grants.json` as a capability (`accessibility-grant`), so placement sends the
run only where its adapter's grants are. A grant provisioning could not read (the TCC database
behind SIP) is recorded as unknown and not offered; once given by hand in System Settings, it is
recorded with `scripts/qa-vm/provision.sh --record-grant <grant> <host>`.

## Ship it

- CI: add a job `ui adapters (<platform>: <tool>)` to `.github/workflows/ui-adapters-ci.yml`, filtered
  on the adapter's folder, the protocol and the conformance suite. The `ui-adapters-ci` gate counts it.
- Build: `scripts/build-adapter.sh <name> <platform>` packs the folder, its packages installed, per
  tree hash. The release workflow publishes it as `ghcr.io/tonypine/symphony-ui-adapter-<name>:<tree>`.
