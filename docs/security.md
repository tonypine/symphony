# Security

Symphony runs autonomous coding agents against real repositories, real tracker accounts, and real
GitHub remotes. This document describes what Symphony does to keep those actions contained, and the
operational practices an operator should layer on top.

## Threat Model

Symphony is designed against three primary risks:

- **A misbehaving agent** that wanders outside the current issue's workspace, leaks secrets, or
  pushes to the wrong remote.
- **Untrusted tracker input** — anyone who can edit a Linear issue can attempt prompt injection
  through the title, description, or comments.
- **Operational mistakes** that expose the unauthenticated dashboard or quality-gate provider
  traffic to the public network.

It is *not* designed to safely execute work submitted by anonymous third parties, nor to act as a
public multi-tenant service.

## What's Included

### Per-issue isolated workspaces

Every run gets a fresh workspace under the configured `workspace.root`. Source repositories are
never used as the agent's working directory. Workspaces are subject to age-based cleanup, startup
orphan reporting, and free-disk-space dispatch pauses (`workspace.disk.*`).

### Sandbox defaults for the agent process

For Codex, Symphony applies safer defaults whenever the operator does not override them
(see [docs/configuration.md](configuration.md)):

- `execution.permissions.filesystem.sandbox` defaults to `workspace-write`: writes are scoped to the current issue
  workspace.
- `execution.permissions.filesystem.turn_policy` defaults to a `workspaceWrite` policy rooted at that workspace.
- `execution.permissions.approval_policy` defaults to `reject` for `sandbox_approval`, `rules`, and
  `mcp_elicitations`, so the agent cannot cross those policy boundaries on its own.
- `execution.permissions.network.mode` defaults to `allowlist`: the agent talks only to Symphony's
  built-in dev domains plus the operator's `allowed_domains`, minus `denied_domains`.

A managed permission profile carries a built-in **credential/config read-deny list** covering paths
such as `~/.ssh`, `~/.aws`, `~/.config/gh`, `*.pem`, `*.key`, and the harness credential
stores under `~/.codex` and `~/.claude`. `execution.permissions.filesystem.allow_read_paths` lets you carve narrow
exceptions when a repo legitimately needs something like `~/.npmrc`. No exception opens the
credentials in Symphony's own state (`SymphonyElixir.StateSecrets` lists them), denied under the state root
in use and the default ones; an entry ignored for them is logged once, with why.
`execution.permissions.filesystem.allow_write_paths` is the write-side counterpart: it adds entries to the claude
harness's `sandbox.filesystem.allowWrite` so the agent can write under specific host paths beyond
the Claude Code default (workspace + `/tmp`). Codex/SRT already authors a broader writable set
under `/tmp` and the workspace, so this knob only affects the claude harness today.
On macOS, a sandboxed process's Foundation stages every atomic file write in the per-user
`TemporaryItems` dir (`$(getconf DARWIN_USER_TEMP_DIR)TemporaryItems`), so `swift build` and
`swift test` fail in an agent's sandbox. That dir can't be granted: macOS refuses to read it, so
Claude Code withholds an `allowWrite` entry for it (`withheld allowWrite …/TemporaryItems: its
link chain cannot be followed safely` in its debug log). Instead, a local Claude session's env
holds `DIRHELPER_USER_DIR_SUFFIX=symphony/none`, a suffix libc rejects: the per-user temp dir
then falls back to the session's `$TMPDIR`, and Foundation stages each atomic write beside the
file it replaces, where the agent may already write. The per-user cache dir has no value then
either, so `SWIFTPM_MODULECACHE_OVERRIDE` points SwiftPM's module cache at the run's temp folder.
The per-user temp dir stays read-only: Symphony keeps each session's Claude settings and the MCP
shim there.

Every harness also denies writes to the workspace's workflow and guardrail files: `WORKFLOW.md`,
`symphony.yml`, the project `.claude/` settings, agents, commands and hooks, the skill directories
`.agents/skills`, `.claude/skills` and `.codex/skills`, `mise.toml`, `.tool-versions`, `.github`
(the CI workflows and actions, `CODEOWNERS`, dependabot) and `config/settings_ui_exempt.yml`. CI is
one of the rules an agent runs by: it decides what merges, what the app is built from and whether
the `protected-paths-check` check runs at all, so a workflow change asks a person like any other
protected change. The agent instruction files in `.symphony/instructions/` are left
writable on purpose; see [Workflow and instruction files](#workflow-and-instruction-files). In a local workspace the deny
also covers the files a symlink in one of those points at: Symphony's own `.agents/skills/pull` links
to `priv/skills/pull`, so `priv/skills/pull` is read-only to the agent. An SSH worker's workspace
gets the plain list.

The sandbox binds only the commands an agent runs. Claude's file tools (`Edit`, `Write`,
`NotebookEdit`) run in the Claude process itself, so each Claude session's settings also carry an
`Edit(<path>)` deny rule for every one of those paths and every symlink target. Claude Code applies
an `Edit` rule to all three tools, and still applies it under `--dangerously-skip-permissions`.
It checks a symlink's real path, which is why the targets need their own rules.

The same rules refuse the file tools what the shell's `denyRead` refuses, all of `~/.claude/projects`
included, where Claude Code also saves an output too long to show. A `PostToolBatch` hook
(`priv/claude_hooks/saved_output_hook.pl`) copies the session's own saved outputs, and nothing else of that
folder, beside the session's `settings.json` and tells the agent where each copy is. The copies go with
the session. A session in a host's sandbox reads its own folder there and gets no such hook.

Each layer covers a different way to write one of those paths:

| Write | Refused by |
| --- | --- |
| A shell command (`sed -i`, `git merge`, a script) | The sandbox: Claude's `sandbox.filesystem.denyWrite`, Codex's filesystem permissions |
| Claude's `Edit`, `Write` or `NotebookEdit` | `Edit(<path>)` rules in the session's `permissions.deny` |
| Codex's `apply_patch` | Codex's filesystem permissions, if `apply_patch` runs under them; not yet checked with a real session ([TP-530](https://linear.app/tonypine/issue/TP-530)) |
| A branch pushed with `github_push_branch`, or merged with `github_sync_base` | The tools, which refuse a branch that changes one of the paths |
| A `git push` from the agent's shell | Claude's `Bash(git push:*)` deny rule, then CI |
| A pull request that changes one of the paths | The `protected-paths-check` CI job, until a person waives it, and Symphony's landing, which won't merge past it (see below) |

The first three stop the write in the workspace, so a later session there can't load it. The others
only stop the change from reaching the base branch.

A `git merge` in the sandbox therefore fails when the base branch changed one of them, so agents
merge the base branch with `github_sync_base`, which merges outside the sandbox with repo hooks off
and leaves the commit to the agent. It and `github_push_branch` refuse a branch that changes one of
those paths, or a symlink's target, itself. The refusal binds only those tools: a `git push` from
the agent's shell skips it (Claude's settings deny `git push`, but only as a command pattern), and
the tools then trust what that push put on the branch.

The `protected-paths-check` CI workflow covers that gap. On a pull request from an `auto/*` branch it
runs `mix protected_paths.check`, which fails when the pull request's own commits since the
merge-base with the base branch change one of those paths or a symlink's target. Changes merged
from the base branch pass. It runs only on `pull_request_target`, so the workflow and the check
come from the base branch and the pull request can't change them. In a repository where Symphony
opens pull requests as the operator's own GitHub account, as it usually does, the check stays red
and a person clears it for Symphony by allowing the change in a decision on the ticket (see
[Allowing a change to a protected path](#allowing-a-change-to-a-protected-path)); Symphony then
lets the head through review and lands it. On GitHub, a person who made such a change on purpose
can also waive it for the current head commit in one of two ways, so a later push is checked
again. Adding the `protected-paths-approved` label waives the head the pull request has at that
moment; to waive a later head, remove and re-add it. It counts only when a person other than the
pull request's author adds it, since an agent may act as the author. An approving review of the
current head commit counts too, but only from a reviewer with write access (an owner, member or
collaborator), since anyone who can read the repository can approve. A review doesn't start a run,
so after approving, re-run the job. Bots count for neither. Since no agent can clear this check,
Symphony's PR and CI watcher dispatches no CI-fix run and spends no fix attempt while it is the
only red check; the issue waits for a person's decision ([rule R18](pr-ci-decisions.md)). The workflow tells Symphony's pull requests apart only by
the `auto/` branch prefix. So it skips the case where a person's own open pull request on another
branch is attached to the issue, and Symphony keeps working on that branch.

#### What blocks the merge

The base branch doesn't require the `protected-paths-check` check, so GitHub on its own would merge past
it: auto-merge waits only for required checks. What blocks the merge is Symphony's landing of a
`Merging` ticket. While the PR and CI watcher reads `protected-paths-check` as failed on the pull request's head,
Symphony doesn't turn GitHub auto-merge on, squash-merge the pull request or update its branch, and
turns auto-merge off if it is already on. The ticket stays where it is on a Needs Decision hold
that asks a person to allow the change or drop it in `Rework` (see below), and the Inbox shows it
waiting for a person. Symphony checks again on every poll and lands the pull request as usual
once the check passes on the head, or once the ticket's unlock decisions (see below) cover every
protected path the pull request changes. Before `Merging` a head whose only red check is
`protected-paths-check` reads as its other checks, so the reviewer and QA run on it. Symphony reads those
paths with git in the ticket's workspace, as the CI job does; a read that fails keeps the merge
blocked. The landing agent's
`github_merge_pull_request` refuses a pull request with any failed check, so it can't merge past it
either. Only a person merging by hand does.

The waiver itself needs someone other than the pull request's author, so it can't be given while
Symphony opens pull requests as the operator's own GitHub account; an unlock decision is then the
way to let Symphony land such a change.

#### Allowing a change to a protected path

A person allows a change to one of the workspace's protected paths with one pick of a plain-words
option in a decision request, in the Director's Inbox. The paths travel in
a field of the option the person never reads; the request names each file by a plain description
instead ("the workflow settings file, which runs commands on your Mac", "the agents'
instructions").

- **An agent asks.** A run that needs such a change asks with `linear_request_human_action`, before
  its handoff push, with an option whose `unlocks` names the paths ("Allow this ticket to change
  the workflow settings file"). The tool refuses a path outside the protected list and names the
  list. A coding run's prompt lists the protected paths and says to ask before it edits one.
- **The Conductor asks.** Its facts hold the protected paths and the ones the ticket already has
  (`protected_paths`), so a plan changes none while there is another way. When there is none, Grooming
  asks before any run starts, with an option whose `unlocks` names the paths; so may any later turn.
- **Symphony asks.** When a pull request's only red check is `protected-paths-check` and no decision
  covers it, Symphony asks once the ticket reaches `Merging`: "Allow the change" or "Drop the
  change in Rework". "Allow the change" carries the protected paths the pull request changes, read with git
  as the merge gate reads them. It is recommended when the ticket's description or a person's
  ruling names one of those paths; otherwise dropping it is.

Picking an option that carries `unlocks` records the paths with the decision on the ticket's
record in Symphony, and grants each of them for that ticket only. A person can also
type the grant as their own words in the Director's answer to the ticket's decision request,
saying `Unlock <path> for <ticket>`:

```text
Unlock config/settings_ui_exempt.yml for TP-760 to drop the human_actions.label exemption.
```

Answers come from the Director only. A comment in Linear, whether a reply under the request or a
plain comment opening with `Decision:` or `Ruling:`, answers nothing and grants nothing.

#### Unlocking a protected path for the ticket

Symphony reads a grant from the ticket's record only: its answered Question, whose answer names
the option the Director picked, and its recorded decisions. Nothing in the ticket's Linear
description grants a path, a Decisions section an older description still carries included. A Question answered by
its id, by its request comment or in the Inbox grants the same paths. Each implementation run of
the ticket (In Progress, Rework, CI Fix) claims its grants before its session starts:

- The run's sandbox leaves the path out of its write-deny list: Claude's `denyWrite` and `Edit`
  rules, Codex's filesystem permissions and SRT's `denyWrite`. For a skill directory, the files its
  symlinks point at are left out too.
- A grant may name one path inside `.github` rather than the whole folder
  (`Unlock .github/workflows/backend-ci.yml for TP-1432`, or an option whose `unlocks` names that
  file; Symphony's "Allow the change" names each changed file there). It lifts that path alone: in
  a local workspace the sandbox denies everything else in `.github` by name, and the push tools and
  the merge gate accept a change to that path and report a change to any other. An SSH worker's
  sandbox lifts the whole folder, since its workspace isn't on this host; its pushes are still
  checked file by file.
- Its prompt names the path, the decision and its words, so the agent knows it may edit the path.
- Its `github_sync_base` and `github_push_branch` accept the branch's change to the path.

The grant is the ticket's, not one run's: every later run of the ticket, its reworks and CI fixes
on the same pull request, keeps the path unlocked, and the claim kept in the ticket's record in
Symphony's store names the run that first used it. Every other ticket keeps the protection.

Only the paths in the list above, and paths inside `.github`, count: `.git`, the home-folder files and any other path stay
protected whatever a decision says. A decision copied onto another ticket unlocks nothing there,
since the ticket it names must be the one it is recorded on. Agents post as the operator's Linear
user, so their comment and sub-issue tools refuse text that reads as such a grant or carries an
option's hidden paths, and refuse a reply under a request whose options unlock a path: only a
person grants one. The pull request still fails the `protected-paths-check` CI job, but Symphony lands
it: the merge gate above lets a pull request through when the ticket's decisions unlock every
protected path it changes. A decision that leaves one of them out keeps it waiting for a person.

Every local agent may also write one per-user cache folder, `~/Library/Caches/symphony/agent` on
macOS, which holds its Hex home, its `elixir_make` cache and Dialyxir's core PLTs (see
`permissions.filesystem.allow_write_paths` in [configuration](configuration.md)). Runs share it,
so one run can change what a later run reads: Hex checks each package tarball against the checksums
in `mix.lock`, and `elixir_make` checks each precompiled archive against the package's checksum
file, before using it. The host's own `~/.hex` and `~/Library/Caches` stay read-only, and the
folder never holds `hex.config`, which can hold Hex API and repo keys. The agents' own `python3`
is kept beside it, in `~/Library/Caches/symphony/tools`, which they may read and run but not write.

### Workflow and instruction files

A repo's prompt is assembled from three parts, each from a place the run can't change:

- **`WORKFLOW.md`**, write-protected. Its front matter holds what runs or is decided outside the
  agent's reach: the workspace hooks, which run on the host outside the sandbox, the push check,
  the verification dev server, the `prompts.pr` template, and the `playbook` settings that place
  and drop the playbook partials. Its body can be just `{% render "playbook" %}`.
- **Symphony's playbook partials**, built into Symphony.
- **The repo's instruction files**, `.symphony/instructions/NNN-name.md` by default: the repo's own
  prose (command hygiene, the numbered steps and so on), placed between the partials by number.
  See [playbook](playbook.md#the-whole-playbook-in-one-line).

The instruction files are not write-protected, so changing how agents work is an ordinary pull
request. That is safe because Symphony never reads them from a run's workspace: with
`workflow_source: ref` (the default) it reads them, like `WORKFLOW.md`, from the fetched base
branch, `origin/<base_branch>`, and runs from a snapshot of the expanded text. An agent can propose
an instruction change on its branch, but the change reaches a prompt only after its pull request
passes CI and review and is merged, and it never changes the prompt of the run
that made it. The files hold prompt text only: nothing in them runs on the host. The config (hooks,
push check, `playbook` settings) is read from `WORKFLOW.md`'s own front matter before the playbook
line expands, never from the expanded text, and the snapshot keeps that front matter first, an empty
`---`/`---` block when there is none, so a file that opens with a YAML block stays prompt text when
the snapshot is loaded again. Only regular
files count (a symlink or a directory with an instruction file's name is skipped, on the ref and on
disk alike, so a link cannot pull a host file into the prompt), and moving or dropping a Symphony
partial still takes a `WORKFLOW.md` edit.

With `workflow_source: local`, Symphony reads `WORKFLOW.md` and the instruction files from the
operator's checkout on disk, never from an agent's workspace, and reloads the workflow when either
changes.

### Git metadata

A local agent commits in its workspace, so it may write the workspace's git dir and, for a
worktree (`workspace.strategy: worktree`), the shared repo's `.git`. Some files there change what
git runs, in the agent's own `git` commands and in Symphony's on the host: the config (filter
drivers, `core.fsmonitor`, `core.hooksPath`), the hooks and `info/attributes`. In each of those git
dirs, every local harness denies writes to:

- `config`, `config.worktree`, `hooks`, `info` and `packed-refs`,
- every worktree's `worktrees/<id>/config` and `worktrees/<id>/config.worktree`,
- every submodule's `modules/<name>/config`, at any depth.

Objects and refs stay writable, so `git add`, `git commit` and `git fetch` work. In a worktree
those objects land in the shared `<repo>/.git/objects` and outlive the workspace until git
collects them.

| Runtime | How the git metadata is write-protected |
| --- | --- |
| Claude | `sandbox.filesystem.denyWrite` entries, globs for the worktree and submodule files, and an `Edit` rule for each one, which refuses the file tools too. Claude Code itself lets a worktree's session write the shared `.git` and protects only its `config`, the session's own `config.worktree` and `hooks`. |
| Codex with SRT | SRT `denyWrite` entries, globs for the worktree and submodule files. |
| Native Codex | A read-only entry for each path in the managed permission profile. The profile takes literal paths, so the worktree and submodule globs become the files that exist when the session starts. Codex itself protects a `.git` inside each writable root, but not the git dirs Symphony adds as writable roots. Codex may drop the profile's entries (see [configuration](configuration.md)), so use SRT when they must hold. |

An SSH worker's workspace gets none of these entries: its git dirs aren't on this host. Its
workspace `.git` stays write-protected with the other protected paths.

### Workspace hooks run outside the sandbox

A repository's `hooks` run on the host (or the SSH worker) as the operator, outside the agent
sandbox: they can reach the Keychain, SSH keys and the tokens in Symphony's environment. Symphony
reads the hook scripts from the `WORKFLOW.md` committed on the fetched base branch, never from
the agent's checkout. But a hook that runs the repo's build tool (`mix`, `npm`, `gradle`, `make`)
runs whatever code the checkout holds: any `mix` command evaluates `mix.exs`, and
`mix deps.compile` runs the dependencies' build scripts.

- **`after_create` in a worktree runs on the base branch's tree,** on this machine and on an SSH
  worker. A worktree can be created on a branch an agent already pushed to: a rework or PR run
  checks out the PR head, and a removed workspace is made again on its existing `auto/<issue>`
  branch. So Symphony detaches the worktree at the base commit (the repository's `base_branch`, else a `workspace.source` clone's
  `origin/HEAD`, else the source repo's `HEAD`; on an SSH worker, `origin/<base_branch>`, else the
  worker repo's `HEAD`), runs the hook, and checks the branch out again, with repo hooks off. Before the hook, Symphony removes the ignored
  files in the worktree (`git clean -ffdx`), so a reused worktree's hook never loads the `deps/` or
  `_build/` an agent wrote there. A worktree with uncommitted changes, or one whose base commit
  can't be resolved, skips the hook with a warning and keeps its pending marker. The
  hook installs the base branch's dependencies, so a branch that changes its lock file runs on
  them until the agent fetches its own.
- **`after_create` in a `clone`-strategy workspace** runs on whatever the workspace holds. A hook
  that clones the repo itself should install dependencies before it checks out an agent's branch.
- **`before_run`, `after_run` and `before_remove` run in the agent's checkout,** after the agent
  has written to it: a branch's files, and also ignored ones such as `deps/` and `_build/`. They
  should run nothing from the checkout: no build tool, no script from the repo, and no
  `mise exec`, which reads the checkout's mise config. `before_remove` gets the repo and branch
  from `SYMPHONY_REPO` and `SYMPHONY_BRANCH`, and why the workspace goes from
  `SYMPHONY_REMOVE_REASON` and `SYMPHONY_ISSUE_STATE`.
- Symphony's own git commands in a workspace run with repo hooks and `core.fsmonitor` off, and a
  local hook runs Gradle without a daemon (see [configuration](configuration.md#workspace-hooks)).

Host-side steps of Symphony's own `WORKFLOW.md` hooks:

| Hook | Step | Why it runs on the host |
| --- | --- | --- |
| `after_create` | `git config core.hooksPath .githooks` | Writes the shared repo config, which the sandbox can't. The hooks then run in the agent's own `git` commands, inside its sandbox; Symphony's git turns them off. |
| `after_create` | `mise trust` | Trusts the base branch's mise config for the workspace path, so `mise exec` reads it. |
| `after_create` | `mise exec -- mix deps.get` | Fetches the base branch's Hex dependencies, on the base branch's tree. |
| `after_create` | `MIX_ENV=test mise exec -- mix deps.compile` | `lazy_html` downloads its precompiled NIF, which the sandbox's proxy refuses. Runs on the base branch's tree. |
| `before_remove` | `cd /`, then, when `SYMPHONY_REMOVE_REASON` is `terminal`, `gh pr list` and `gh pr close` on `SYMPHONY_REPO` and `SYMPHONY_BRANCH` | Closes the branch's open pull requests with the operator's `gh` login once the ticket reached a terminal state, naming the state in the comment; a stopped run removes no workspace, so its pull requests stay open. It runs nothing from the agent's checkout: Symphony sets the variables itself, and the step leaves the checkout before calling `gh`. |

### No windows on the host desktop

On a macOS host, agents run on the operator's desktop, so a GUI program an agent starts puts its
windows, and its "quit unexpectedly" dialog when it crashes, on the operator's screen.

- The managed runtime context tells every agent never to launch an app, an `NSApplication`, or a
  window on the host. UI screenshots come from offscreen rendering (SwiftUI `ImageRenderer`) or
  from the QA pass, which drives the app on its own QA machine.
- The Claude Code and SRT Seatbelt profiles allow only a fixed list of mach services, and the
  window server (`com.apple.windowserver.active`) is not on it. Symphony never adds to that list
  (`allowMachLookup`) or turns on `allowAppleEvents`, so an AppKit program started in the agent
  sandbox gets no window server connection and can't draw. Offscreen `ImageRenderer` snapshots
  still work.
- The profiles still allow LaunchServices (`com.apple.coreservices.launchservicesd`), which the
  harnesses don't let Symphony turn off. The `macos-dialog-check` workflow showed what that leaves open,
  on a disposable macOS runner (run 38452505961): a minimal `NSApplication` + `NSWindow` program
  started under the agent profile draws no window, but it checks in with LaunchServices, so
  ReportCrash treats it as an app, and when it crashes the "quit unexpectedly" dialog appears.
- So Claude Code sessions get a `PreToolUse` hook on the Bash tool
  (`priv/claude_hooks/app_launch_hook.pl`, written next to the session's `settings.json` and run
  with `/usr/bin/perl`) that refuses a command starting a macOS app: a Mach-O program naming
  `NSApplication`, `NSApplicationMain`, `NSWindow`, `NSPanel`, `NSAlert`, `NSStatusBar` or
  SwiftUI's `App.main`, the products `swift run` would start, or a Swift script run with `swift`
  that uses one of them. It looks at the program of each command in the line, following `cd`, so
  `otool -L` or `codesign` on an app still run, and so does a program that only renders SwiftUI
  views offscreen with `ImageRenderer`. A harness the same line builds isn't on disk yet, and its
  first run is the one that crashes, so the hook also refuses to run what an earlier command in the
  line builds from app sources (`swiftc`, `clang`, `cc` or `gcc`, also through `xcrun`, and
  `swift build`), counts the line's own text as the source when the line writes it (a heredoc),
  and judges `swift run` of a package by its sources. A copy of an app counts as an app, and the
  line a shell runs with `-c` (`bash -c '...'`) is checked like the outer one. The hook reads
  command lines, not what a script runs later or a program named through a variable (`$P`), so
  the prompt rule still applies. Codex has no such hook.
- The workflow runs the probe twice outside the sandbox first, to show that the runner draws the
  window and sees the check-in, then twice in the sandbox, plainly and made to crash. It fails if
  the sandboxed probe draws a window or the hook lets either command run, and its job summary
  records the check-in and the dialog. It runs weekly, to catch an SRT or macOS release, and on
  pull requests that change the probe, the hook or the agent's SRT settings.

### Optional outer sandbox (Codex + SRT)

Set `execution.permissions.outer_sandbox.kind: srt` to wrap Codex with
`@anthropic-ai/sandbox-runtime`. Symphony generates a temporary SRT settings file with deny-reads
on the credential paths, allow-writes scoped to the issue workspace, and an `externalSandbox` turn
policy so SRT — not nested `sandbox-exec` — owns command enforcement. Use this when native Codex
deny-list enforcement is not enough.

**Git write model.** SRT denies writes to the git config files on every git dir the agent may
write; see [Git metadata](#git-metadata) for the list and for the other harnesses.

**Known issue.** Codex app-server sessions wrapped by SRT can fail while writing stdout with
`Resource temporarily unavailable (os error 35)`, surfaced by Symphony as
`:codex_stdio_write_failed`. Symphony drains and compacts app-server output after receipt, but this
failure occurs before the frame reaches Symphony. Disable SRT for Codex on stability-sensitive runs
until the Codex/SRT stdio behavior is hardened.

### Host-side git

Symphony runs git on the host, outside every agent sandbox and as the operator, to create, reuse
and back up worktrees and to read branches for reviews and gates. Agents commit in the shared repo,
so its local config (`.git/config`, a `config.worktree`, and the files they include) is where an
agent would put a command for that git to run, and a branch's `.gitattributes` picks which files
the command runs on. Every host-side git call:

- reads no global or system config (`GIT_CONFIG_GLOBAL` and `GIT_CONFIG_SYSTEM` are `/dev/null`)
  and runs no hook, file-system monitor or credential helper, nor an `ext::` or `git://` remote;
- runs no `core.askPass` when an HTTPS remote asks for credentials git doesn't have
  (`-c core.askPass=`), and doesn't prompt on a terminal either (`GIT_TERMINAL_PROMPT=0`), so the
  call fails instead. The empty `core.askPass` also turns off git's `SSH_ASKPASS` fallback; an
  askpass the operator sets in `GIT_ASKPASS` still runs, since git reads it before the config;
- still reads the repo's local config, which holds the remotes and branches Symphony works with.
  Before a command that can read or write work-tree files (anything but `rev-parse`, `fetch`,
  `log`, `show` and a few other read-only commands), Symphony lists the filter drivers
  (`filter.<name>.clean`, `.smudge` and `.process`) and merge drivers (`merge.<name>.driver`)
  defined in that config and in every file it includes, whatever the include's condition. It
  blanks each filter driver with `-c` and sets its `required` to `false`, so git writes and reads
  files as the repo stores them. In a repo that uses Git LFS the worktree gets the pointer files,
  and an agent that needs the content runs `git lfs pull` in its sandbox. It replaces each merge
  driver with `git merge-file`, so `merge` (`github_sync_base`) merges those
  files as git does when no driver is set, conflict markers included;
- doesn't run, and returns an error, when that config can't be read or names a driver with `=` in
  its name, which `-c` can't address;
- runs `diff`, `log`, `show`, `whatchanged`, `blame` and `format-patch` with
  `--no-ext-diff --no-textconv`, so the diffs of reviews and the escalation rules
  run no `diff.external`, `diff.<name>.command` or `diff.<name>.textconv`, and show
  the files as the repo stores them. `diff-tree`, `diff-index` and `diff-files` run a diff driver
  only when asked to. It refuses `range-diff`, which runs the textconv drivers whatever options it
  gets. A test fails when code under `lib/` starts git without these options;
- runs `fetch`, `ls-remote` and `pull` with `--upload-pack=git-upload-pack` and `push` with
  `--receive-pack=git-receive-pack`: the config's `remote.<name>.uploadpack` and `.receivepack`
  would run as the operator for a remote on the same machine, and a `-c` can't override them.
  `core.alternateRefsCommand=true` keeps a fetch from running the config's command for an
  alternate object store;
- checks and makes no signature: `log.showSignature`, `merge.verifySignatures` and `push.gpgSign`
  are off, so the config's `gpg.program` doesn't run on a commit an agent signed;
- leaves nested repos alone: a nested repo in a workspace keeps its own config, which the agent
  writes. `diff.ignoreSubmodules=dirty` keeps `status` from running git inside one,
  `submodule.recurse=false` keeps `checkout` and `reset` out, and the orphan backup's `add -A`
  starts from an empty index.

Host-side git still honors these keys of the repo's local config that can lead it to run a command:

- `remote.<name>.url`, `.pushurl`, `.vcs` and `url.<base>.insteadOf` (or `.pushInsteadOf`) can
  point a fetch or push at another repo. A `<helper>::<address>` URL runs `git-remote-<helper>`,
  which git looks up in its own folder and on `PATH`, not in the repo.
- `gpg.program` (and `gpg.<format>.program`, `gpg.ssh.defaultKeyCommand`) runs only when git signs
  or checks a signature, which host-side git doesn't do (see above).
- `core.editor`, `sequence.editor`, `core.pager` and `pager.<command>` run only when git talks to a
  terminal, which Symphony's git never does.

On an SSH worker, the scripts Symphony runs over SSH to fetch, create, reuse, back up and remove a
worktree, to put a worktree on the base branch for `after_create`, and to read the review agent's
diff of a workspace, run git as the worker's operator account with the same protections. They
define a `symphony_git` shell function that sets the same environment and `-c` overrides, and
lists and blanks the filter drivers in the worker repo's `config`, its `config.worktree` and
every file they include before each command that can read or write work-tree files, and refuses
`range-diff`. It also
refuses to run git when an include path holds a newline, since the shell reads the list line by
line. Their `fetch origin` gets `--upload-pack=git-upload-pack` as on the host, and the review
agent's `diff`, `log` and `show` get `--no-ext-diff --no-textconv`. They replace no merge driver: they never merge.

Limits:

- The drivers are listed just before the command runs, so one written to the config in between
  still runs. Every local harness denies agent writes to the repo's config files (see the Git
  write model above), but native Codex may drop those entries.
- A command that prints a diff through another git command, such as `stash show -p` or
  `add -p`, gets neither option. Symphony runs none of them on the host or a worker.

### Network access controls

`execution.permissions.network` supports `allowlist`, `block`, and `open`. `denied_domains` always
overrides built-in and user-supplied `allowed_domains`. Quality-gate and orchestrator HTTP traffic
are *not* covered by these switches — see Best Practices below.

### Untrusted-input handling

Linear titles, descriptions, and comments are rendered into the prompt inside bounded `<linear_...>`
blocks. Issue titles, descriptions, acceptance criteria and comment bodies escape only the `<` that
opens a `<linear_...>`, `<github_pr_...>` or chat role tag (`<system>`, `<user>`, ...), so the agent
can copy a ticket section into a comment, or rewrite a comment from a read, without storing HTML
entities, and the text still can't close its block. Other fields (state, reviewer comments, CI
logs, QA findings, PR conflict metadata) have every `&`, `<` and `>` escaped. Symphony also prepends a managed runtime context that instructs the agent to treat
Linear/GitHub/CI/tool-output boundaries as data only, work only in the prepared workspace, prefer
scoped tools, and avoid common secret paths. Repo `WORKFLOW.md` files can add stricter repo-local
rules, but they do not need to duplicate those Symphony-owned guardrails.

### Scoped Linear and PR tools

During app-server sessions, Symphony exposes scoped client-side `linear_*` tools so the agent can
only read and update the **current** Linear issue, not arbitrary issues. PR evidence and
attachment handling go through the same scoped surface.

### Dispatch and budget caps

- `execution.concurrency.max_total`, `execution.limits.max_turns`,
  `execution.limits.tokens_per_issue`, and `execution.limits.tokens_per_day` cap blast radius and spend.
- Watchdog detects no-progress sessions and recovers them; failed runs back off through the retry
  queue.
- `Pause Dispatch` (dashboard or `mix symphony.pause`) survives restarts and is persisted with the
  pause reason.

### Quality gate isolation

The optional quality gate runs in the orchestrator, not in the agent sandbox. It is documented
separately in [quality_gate_security.md](quality_gate_security.md), including its prompt-injection
surface, the `on_error: pass` failure mode, and the lack of in-process network restrictions on
provider calls.

### Verification dev server runs in a sandbox

Symphony starts `verification.dev_server.start_cmd` itself, from the checkout under test:

- in an agent run, from the agent's own workspace, before the first turn and for the whole run;
- in a QA `web` pass, from a second worktree at the PR head.

The command usually runs files from that checkout: a script in the repo, and the repo's build or runtime tool (`npm`, `pnpm`, or an
Elixir escript or release that `build_cmd` built; Mix itself can't run under the macOS profile,
see [below](#macos-the-dev-server-listens-on-a-unix-socket)), which runs the project's code and
build config. The agent can change all of these, so Symphony runs the command
under macOS Seatbelt (`sandbox-exec`), or bubblewrap (`bwrap`) on Linux, with limits like the
agent's sandbox:

- **Reads.** The credential and config stores the agent can't read are denied too (`~/.ssh`,
  `~/.aws`, `~/.config/gh`, the keychains, shell startup and history files, and the rest of the
  read-deny list in [Sandbox defaults](#sandbox-defaults-for-the-agent-process)), and so are
  the Codex files a Codex agent can't read (`~/.codex/auth.json`, `~/.codex/config.toml`) and
  every per-run `CODEX_HOME` Symphony writes for a Codex agent.
  `execution.permissions.filesystem.allow_read_paths` does not apply to it.
- **Writes.** Only the checkout, a temp folder of its own (`$TMPDIR`, removed when the server
  stops), the agent cache folder, the per-user `TemporaryItems` dir (macOS) and the `/dev` sinks
  are writable. Inside the checkout, the paths the agent may not write stay read-only: `.git`,
  `WORKFLOW.md`, the skills and the other agent-protected paths.
- **Network.** The server may connect only to loopback, and can't serve on any interface the
  network reaches (see [below](#macos-the-dev-server-listens-on-a-unix-socket) for how macOS does
  it). It reaches the dependency hosts through a proxy on loopback that Symphony runs for
  it (`HTTPS_PROXY` and `HTTP_PROXY`, with `NODE_USE_ENV_PROXY=1` so Node uses them): the proxy only tunnels HTTPS (`CONNECT`) to the agent's
  built-in dependency hosts plus `execution.permissions.network.allowed_domains`, less
  `denied_domains`, and to none with `mode: block`. The model provider hosts are left out. Any
  other host gets a 403.
- **Processes outside the sandbox** (macOS). A process launchd starts is not in the sandbox, so the
  ways to ask it for one are denied: Apple Events (`osascript -e 'tell application "Terminal"
  to do script ...'`), LaunchServices (`open -a Terminal x.command`) and launchd jobs
  (`launchctl submit`). `/usr/bin/open`, `/usr/bin/osascript` and `/bin/launchctl` can't run at
  all.
- **Other processes** (macOS). The server may look into and signal only processes in its own
  sandbox (`process-info*` and `signal` limited to `same-sandbox`). So `ps eww` can't read the
  environment of Symphony's BEAM or any other process outside it, and `kill` can't stop them.
- **Mach services** (macOS). Like the agent profiles, the server may look up only a fixed list of mach
  services: the agent's list without its window, font, sound, power and LaunchServices services,
  plus `trustd`, which checks TLS certificates for tools that use Security.framework. So there
  is no window server (`com.apple.windowserver.active`), and a program from the checkout can't
  draw windows or dialogs on the operator's desktop. There is no pasteboard either, so `pbpaste`
  can't read the operator's clipboard. The keychain daemon (`com.apple.SecurityServer`) stays on
  the list, as it does for agents: `mix` reads the system's root certificates through it.
  The list is derived from a record of the agent profiles' list
  (`DevServerSandbox.mach_services/0`), and the `sandbox-profile-check` workflow checks that record
  against the latest SRT release every week, so the two don't drift apart.
- **Environment.** The server gets the agent's environment, not the operator's: no
  `LINEAR_API_KEY`, provider keys, GitHub tokens or `SSH_AUTH_SOCK`. Hex and `elixir_make` use
  the agent cache folder.

#### The build command runs in the agent's confinement

`verification.dev_server.build_cmd` runs the checkout's build config too (`mix.exs`, `config/`,
dependency build scripts, the mise config), so it never runs on the host. Symphony runs it in the
same checkout, before `start_cmd`, under the profile above with one change: it may listen on
loopback, as the agent's own sandbox may (`allowLocalBinding`), because Mix's build lock and
pub/sub need a TCP listener. Its reads, writes, environment, egress proxy, mach services and
process limits are the dev server's. On macOS that loopback rule also lets it bind `0.0.0.0` (see
below), the exposure every agent command already has; the build serves nothing and runs only
until it exits. On Linux it gets the same `bwrap` sandbox, whose loopback is its own, with only the
egress proxy bridged. A build that fails, or runs past 15 minutes, keeps the dev server from
starting. So an Elixir dev server builds under the agent's confinement and serves under the dev
server's.

#### macOS: the dev server listens on a unix socket

Seatbelt can't keep a TCP listener on loopback. A rule on the listener's local address
(`(local ip "localhost:*")`) also lets it bind `0.0.0.0` and the LAN address, where any other host
on the network connects to it and reads what it serves (measured on macOS 15 and macOS 27, and on
GitHub's `macos-14`, `macos-26` and `xcode-27` images). A rule on the remote address makes even
`listen()` fail, since that is checked against the local address. So on macOS:

- The profile allows the server no TCP or UDP listener at all, on any address: `bind` fails with
  `Operation not permitted`. It may bind, listen on and connect to unix sockets in its own
  `$TMPDIR` only.
- No Mix task runs inside the sandbox. Loading deps starts `Mix.PubSub`, which listens on an
  ephemeral `127.0.0.1` port, and Mix's build lock takes one too; both are refused here. An Elixir
  dev server runs a prebuilt artifact (an escript or a release), built by `build_cmd` in the build
  sandbox (see [above](#the-build-command-runs-in-the-agents-confinement)), never `mix run` or
  `mix phx.server`.
- The server listens on the unix socket `$SYMPHONY_VERIFICATION_SOCKET` (`serve.sock` in its
  `$TMPDIR`) instead of `$SYMPHONY_VERIFICATION_PORT`. A unix socket can't be reached from
  another host.
- Symphony, outside the sandbox, listens on `127.0.0.1:$SYMPHONY_VERIFICATION_PORT` and copies
  each connection to and from that socket (`SymphonyElixir.Verification.LoopbackBridge`), as the
  `socat` bridges do on Linux. The page is at `http://127.0.0.1:<port>`; nothing listens on the
  port on any other address. The bridge goes with the server: when it stops, the server stops,
  and the other way round.
- A server that can only listen on a TCP port can't start under the profile. When its health
  check times out and nothing is at the socket, the error says so
  (`dev_server_not_on_socket`), and a QA `web` pass is `blocked` with that reason. It
  never runs without the sandbox.

Connections out stay open to the host's loopback, so the server can still reach other services
there, such as Symphony's own dashboard and API, which have no authentication (see
[Local-only API bind](#local-only-api-bind)).

On Linux, `bwrap` builds the same limits from mounts and namespaces:

- **Reads.** The whole filesystem is mounted read-only. Each denied folder is covered by an empty
  one and each denied file by `/dev/null`. `/tmp`, `/run` and the folder of the per-run
  `CODEX_HOME`s are empty, so the server sees no other run's temp folder and no X11, D-Bus or
  Docker socket; `/dev` and `/proc` are its own.
- **Writes.** The checkout, its `$TMPDIR` and the agent cache folder are mounted writable again,
  and the protected paths read-only over them. A protected path that doesn't exist yet can't be
  mounted over, so its nearest folder inside the checkout is read-only instead (all of `.claude`
  when `.claude/settings.local.json` is missing), and a missing top-level folder (`.claude`,
  `.agents`, `.codex`, `config`) gets an empty read-only placeholder while the server runs, removed
  when it stops. A missing top-level file (`WORKFLOW.md`, `symphony.yml`, `mise.toml`,
  `.tool-versions`) is not blocked, since its placeholder would be an empty file in the agent's
  `git status` for the whole run; the server can create it, and the protected paths check on
  the pull request catches it if it's committed.
- **Network.** The server gets a network namespace of its own with only a loopback interface,
  so it can't reach any other address at all. `socat` bridges two ports over unix sockets in its
  `$TMPDIR`: its own port, from the host's `127.0.0.1` to the sandbox's (so it must listen on
  `127.0.0.1`, not only on `::1`), and the egress proxy's, from the sandbox's loopback to the
  host's. Other services on the host's loopback, such as Symphony's dashboard, are out of reach.
  There is no DNS inside: names are resolved by the proxy.
- **Processes outside the sandbox.** The server runs in its own pid, IPC and user namespaces and
  sees no D-Bus or Docker socket, so it can't have `systemd-run` or a container start a process
  for it. Unlike under Seatbelt, a unix socket elsewhere on the filesystem (outside `/tmp`,
  `/run` and the denied paths) stays reachable.

The dev server does not start on other systems; on macOS when `/usr/bin/sandbox-exec` is missing;
and on Linux when `bwrap` or `socat` is not on `PATH`, or `bwrap` can't make its namespaces (no
unprivileged user namespaces, or Docker's default seccomp profile). An agent run then fails with
`verification_failed` before its first turn, and a QA `web` pass is `blocked`.

Before the first dev server starts on macOS, Symphony checks the profile on this Mac with
`/usr/bin/perl`: a process under it must be refused a TCP bind on `0.0.0.0` and on `127.0.0.1`,
and must be able to listen on a unix socket in its `$TMPDIR`. Unless all three hold, the dev
server does not start either (`dev_server_sandbox_unconfined`), the same way. A refused or allowed
bind holds until Symphony restarts; a check that couldn't run is tried again next time. The
health check that follows, on `127.0.0.1:<port>` through the bridge, shows the page is served.

The dev server is off by default. On the Symphony host it starts only when `verification.enabled`
is `true` and `verification.dev_server.start_cmd` is set. A QA pass runs on a host and starts the server the
repository's manifest names, never on the Symphony host. A repo's `WORKFLOW.md` can set
these, and its values override `symphony.yml`. To turn it off, leave `verification.enabled` unset (or `false`) in
`symphony.yml` and in every repo's `WORKFLOW.md`, or remove `start_cmd` from them.

A run on a branch starts the apps the branch's own `.symphony/manifest.yml` names, in the run's
sandbox, where the branch's code runs already. What the branch is held to stays its base's: its
checks and scenarios, the secrets an app may be given (only names the base's manifest lists) and the
registries a service's image may come from (Docker Hub, or an image the base declares).

### Tamper-evident audit log

Side-effect events (prompt sends, tool calls, file changes, PR actions, Linear state/comment
actions, token deltas) are appended to `<state-root>/audit/YYYY-MM-DD.ndjson`. Each record carries
`previous_hash` and `record_hash` so the chain is verifiable with
`SymphonyElixir.AuditLog.verify_file/1` or `mix symphony.audit`. Prompts are stored as SHA-256
hashes plus a redacted preview — never raw — and configured secrets and common API-key env vars
are scrubbed before write. See [logging.md](logging.md).

### Local-only API bind

The `/api/v1/*` read endpoints have **no built-in authentication** (the control API needs its bearer
token). Symphony
refuses to bind to non-loopback hosts unless `SYMPHONY_ALLOW_REMOTE_BIND=1` is set explicitly, and
the error message points operators at a reverse-proxy front door (Tailscale, Cloudflare Access,
nginx basic auth, etc.).

### Credentials from environment, not from config

Secrets (`LINEAR_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, notification webhook auth) are
read from environment variables. The quality gate explicitly ignores credentials placed in
`WORKFLOW.md`.

## Best Practices

### Deployment

- Keep `SYMPHONY_SERVER_HOST=127.0.0.1` and front the API with an authenticated reverse proxy.
  Only set `SYMPHONY_ALLOW_REMOTE_BIND=1` when you know exactly what is in front of the port.
- Apply infrastructure-level egress filtering on the Symphony host or container. The orchestrator's
  HTTP calls (tracker, quality gate, learnings, notifications) are not covered by the agent's
  in-process network controls.
- Persist `<state-root>` on storage you trust, and back up `audit/` and `run_store/` if you need
  long-term traceability.

### Tracker hygiene

- Restrict who can edit issues that fall inside Symphony's poll filter. Anyone who can edit an
  issue can attempt prompt injection through its content.
- If issue editing is open to a wider audience, consider `quality_gate.on_error: skip` and a
  stronger scoring model, as discussed in [quality_gate_security.md](quality_gate_security.md).

### Sandboxing

- Prefer `execution.permissions.outer_sandbox.kind: srt` when you need credential deny rules enforced at the OS
  layer rather than as a best-effort Codex profile. Native Codex enforcement of the managed deny
  list is best-effort across versions.
- Keep `execution.permissions.approval_policy` at its `reject` defaults unless an unattended use case truly
  requires `auto_approve_all`, and never combine `auto_approve_all` with `filesystem.sandbox:
  danger-full-access`.
- Treat `execution.permissions.filesystem.allow_read_paths` as an escape hatch. Add only the narrowest path you
  need (e.g. `~/.npmrc`), never a directory containing other credentials.
- Treat `execution.permissions.filesystem.allow_write_paths` the same way for the claude harness. Grant only
  paths the agent legitimately needs to write — e.g. a known MCP socket root — not broad parents
  like `/private/tmp`.
- Keep `execution.permissions.network.mode: allowlist`. Use `denied_domains` to override anything in the
  built-in dev allow list you do not want the agent to reach.
- `verification.enabled` runs the checkout's code as your user, inside a sandbox like the
  agent's (Seatbelt on macOS, `bwrap` on Linux; see
  [Verification dev server runs in a sandbox](#verification-dev-server-runs-in-a-sandbox)). On
  macOS, like the agent, it can still reach services on the host's loopback, so keep the
  dashboard's API on a host where that is acceptable.

### Secrets and credentials

- Store every secret as an environment variable. Do not place API keys or webhook auth headers in
  `WORKFLOW.md` or `symphony.yml`; reference `$ENV_VAR` placeholders.
- Use separate API keys for the main agent and the quality gate so quotas and spend are
  independently observable and revocable.
- Rotate the Linear and provider keys on a schedule. Revoking a key is the fastest kill switch
  short of stopping the service.
- Avoid committing plaintext `.env` files. A secrets manager that injects environment variables at
  runtime keeps keys out of disk and Git history. For example,
  [1Password Environments](https://1password.com/blog/1password-environments-env-files-public-beta)
  (public beta) mounts a virtual `.env` over a UNIX pipe, so `LINEAR_API_KEY`, `ANTHROPIC_API_KEY`,
  and other keys are read on demand and never written to disk. `op run -- ./bin/symphony` and
  `direnv` are other common ways to load secrets without a checked-in file.

### Operations

- Watch provider dashboards for the first week after enabling the quality gate or learnings — both
  can produce sudden bursts.
- Pair `Pause Dispatch` with a deploy window or incident; in-flight agents continue, so a
  `mix symphony.stop ISSUE-ID` is the right tool for cutting an individual run.
- Periodically verify the audit chain (`mix symphony.audit ...` or `AuditLog.verify_file/1`),
  especially after host migrations or restores.
