defmodule SymphonyElixir.AgentSandboxConfig do
  require Logger

  @moduledoc """
  Shared sandbox defaults for agent runtimes.

  Produces Claude Code `sandbox.filesystem` settings, Claude Code `Edit(<path>)` and `Read(<path>)`
  deny rules for its file tools (on the Mac, `Read`, `Grep` and `Glob` are refused the same
  `denyRead` list as the shell, `claude_read_deny_rules/1`), and Codex `permissions.workspace_write.*`
  `--config` overrides from a single deny list so both adapters stay in sync. Operator-supplied
  `workspace.sandbox.allow_read_paths` entries are subtracted from the
  shared `denyRead` set for both runtimes. Operator-supplied
  `workspace.sandbox.allow_write_paths` entries are emitted as
  `sandbox.filesystem.allowWrite` for the Claude runtime to broaden the
  default writable set (workspace + `/tmp`).

  Currently covered credential / config stores (read-deny):

    * `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.docker`
    * `~/.config/gh`, `~/.config/op`, `~/.config/gcloud`, `~/.azure`, `~/.kube`
    * `~/.netrc`, `~/.git-credentials`, `~/.npmrc`, `~/.cargo/credentials`
    * `~/.claude/.credentials.json` (Claude Code credentials)
    * `~/.claude/projects`, `~/.claude/file-history` (Claude Code session state)
    * `~/.claude/CLAUDE.md`, `~/.claude/agents`, `~/.claude/commands`, `~/.claude/hooks`
      (operator-authored Claude Code prompts / subagents / hooks)
    * `/etc/sudoers`, `/private/etc/sudoers`, `/var/root` (macOS admin/root state)
    * `~/Library/Application Support`, `~/Library/Keychains`, `~/Library/Preferences` (macOS app data)
    * `~/Library/CloudStorage` (Google Drive, Dropbox, OneDrive) and `~/Library/Mobile Documents`
      (iCloud Drive): cloud-synced personal files, where an agent's read also makes macOS ask the
      operator to let Symphony access them
    * shell startup files (e.g. `~/.zshrc`, `~/.bash_profile`) and shell/REPL history files

  The credentials in Symphony's own state (`SymphonyElixir.StateSecrets`, the one list of them) are
  denied wherever the state root is (`state_secret_paths/0`). No operator setting opens them.

  Codex command sandboxing additionally denies reads of selected runtime
  files under `~/.codex` while leaving the parent Codex process able to
  authenticate before the tool sandbox applies.

  Workflow guardrail files and user persistence paths protected from writes:

    * `WORKFLOW.md`, `symphony.yml`, `symphony.local.yml`
    * `.git`, `mise.toml`, `.tool-versions`
    * `.github` (CI workflows and actions, `CODEOWNERS`, dependabot): CI decides what merges, what
      the app is built from and whether the protected-paths-check runs at all
    * project-local `.claude/{settings.json,settings.local.json,CLAUDE.md,agents,commands,hooks}`
      and user-scope `~/.claude/{CLAUDE.md,settings.json,settings.local.json,agents,commands,`
      `hooks,plugins,skills}` plus `~/.mcp.json` (auto-loaded on next Claude Code session;
      writes to these would silently persist prompt-injection across runs)
    * project-local skills `.agents/skills`, `.claude/skills`, `.codex/skills` (an agent must not
      rewrite its own instructions; `github_sync_base` merges the base branch's changes to them),
      and for a local workspace the files a symlink in a protected path points at
      (`workspace_link_targets/1`)
    * shell startup files, `~/.gitconfig`, and macOS launch agent roots
    * in each git dir the agent may write (the shared repo's common dir for a worktree), the
      files that change what git runs: `config`, `config.worktree`, `hooks`, `info`,
      `packed-refs`, every worktree's `config(.worktree)` and every submodule's `config`
      (`git_metadata_deny_write_paths/1`)

  A person can lift one of the workspace paths for one run of one ticket
  (`SymphonyElixir.PathUnlock`): each builder takes the run's `unlocked_paths` and leaves just
  those out. A path outside `workspace_protected_paths/0` is never lifted. In a folder whose files
  are granted one by one (`.github`, `file_grant_folders/0`) a grant may also name one path in it
  (`.github/workflows/backend-ci.yml`), which lifts only that path: the folder leaves the plain list
  and, in a local workspace, everything else in it is denied by name (`workspace_deny_write_paths/2`),
  while the push tools and the merge gate accept a change to that path alone
  (`granted_sub_paths/1`).

  Some protected folders are reached under more than one name: the shared skills live in
  `.agents/skills`, and `.claude/skills` and `.codex/skills` are symlinks to it (`aliases/0`). The
  sandboxes match real paths, so a name stays denied as long as any of its other names is. A grant
  is resolved to the real folder (`real_path/1`) and lifts the folder under every name.
  """

  alias SymphonyElixir.StateSecrets

  @codex_profile "workspace_write"
  @codex_tool_output_token_limit 4096

  @deny_read_paths [
    "/Volumes",
    "~/.ssh",
    "~/.config/gh",
    "~/.claude/.credentials.json",
    "~/.claude/projects",
    "~/.claude/file-history",
    "~/.claude/CLAUDE.md",
    "~/.claude/agents",
    "~/.claude/commands",
    "~/.claude/hooks",
    "/etc/sudoers",
    "/etc/sudoers.d",
    "/private/etc/sudoers",
    "/private/etc/sudoers.d",
    "/var/root",
    "~/.aws",
    "~/.gnupg",
    "~/Library/Application Support",
    "~/Library/Keychains",
    "~/Library/Preferences",
    "~/Library/CloudStorage",
    "~/Library/Mobile Documents",
    "~/.docker",
    "~/.netrc",
    "~/.git-credentials",
    "~/.npmrc",
    "~/.cargo/credentials",
    "~/.config/op",
    "~/.config/gcloud",
    "~/.azure",
    "~/.kube",
    "~/.zshrc",
    "~/.zshenv",
    "~/.zprofile",
    "~/.bashrc",
    "~/.bash_profile",
    "~/.profile",
    "~/.bash_history",
    "~/.zsh_history",
    "~/.history",
    "~/.python_history",
    "~/.node_repl_history"
  ]

  # The file-tool `Read` rules of a host session (`claude_cloud_read_deny_rules/1`): the host's
  # sandbox bounds its file tools, and these keep a Grep or Glob over the home folder from making
  # macOS ask the operator to let Symphony into their cloud drives.
  @claude_read_deny_paths [
    "~/Library/CloudStorage",
    "~/Library/Mobile Documents"
  ]

  @deny_write_paths [
    "./WORKFLOW.md",
    "./symphony.yml",
    "./symphony.local.yml",
    "./.claude/settings.json",
    "./.claude/settings.local.json",
    "./.claude/CLAUDE.md",
    "./.claude/agents",
    "./.claude/commands",
    "./.claude/hooks",
    "./.agents/skills",
    "./.claude/skills",
    "./.codex/skills",
    "./.git",
    "./mise.toml",
    "./.tool-versions",
    # CI decides what merges and how the app is built, and runs the protected-paths-check itself.
    "./.github",
    # Only a person exempts a symphony.yml setting from having a control in the macOS app.
    "./config/settings_ui_exempt.yml",
    "~/.zshrc",
    "~/.zshenv",
    "~/.zprofile",
    "~/.bashrc",
    "~/.bash_profile",
    "~/.profile",
    "~/.gitconfig",
    "~/Library/LaunchAgents",
    "~/Library/LaunchDaemons",
    "~/.claude/CLAUDE.md",
    "~/.claude/settings.json",
    "~/.claude/settings.local.json",
    "~/.claude/agents",
    "~/.claude/commands",
    "~/.claude/hooks",
    "~/.claude/plugins",
    "~/.claude/skills",
    "~/.mcp.json"
  ]

  # Each protected real folder, relative to the workspace root, and the symlinks that reach it.
  @aliases %{".agents/skills" => [".claude/skills", ".codex/skills"]}

  # Protected folders a grant may lift one path of, rather than the whole folder.
  @file_grant_folders [".github"]

  # Relative to a git dir. The agent writes objects and refs there to commit, but these change
  # what git runs, the agent's and Symphony's host-side git alike: config (filter drivers,
  # `core.fsmonitor`, `core.hooksPath`), hooks and `info/attributes`.
  @git_metadata_deny_write_entries [
    "config",
    "config.worktree",
    "hooks",
    "info",
    "packed-refs",
    "worktrees/*/config",
    "worktrees/*/config.worktree",
    "modules/**/config"
  ]

  @srt_codex_runtime_write_paths [
    "~/.codex"
  ]

  @srt_codex_runtime_deny_write_paths [
    "~/.codex/auth.json",
    "~/.codex/config.toml",
    "~/.codex/AGENTS.md"
  ]

  # Codex reads these before tool sandboxing applies. Shell/tool commands should
  # not be able to read them through the workspace_write permission profile.
  @codex_runtime_deny_read_paths [
    "~/.codex/auth.json",
    "~/.codex/config.toml",
    "~/.codex/AGENTS.md",
    "~/.codex/cloud-requirements-cache.json"
  ]

  @doc false
  @spec deny_read_paths() :: [String.t()]
  def deny_read_paths, do: @deny_read_paths

  @doc """
  What an agent may never read of Symphony's own state: `SymphonyElixir.StateSecrets.paths/0`, under
  the state root in use (`SYMPHONY_STATE_ROOT` included) and the default ones. Each is named as configured and, where links lead elsewhere, by its real path too.
  """
  @spec state_secret_paths() :: [Path.t()]
  def state_secret_paths do
    for path <- StateSecrets.paths(),
        form <- [path | canonical_absolute_path_variants(path)],
        uniq: true,
        do: form
  end

  # The operator's `allow_read_paths` without those that are, or sit in, one of Symphony's own secrets:
  # no harness opens them.
  defp reject_in_state_secret(allow_read_paths) do
    secrets = state_secret_paths()

    reject_read_paths(
      allow_read_paths,
      fn path -> Enum.any?(secrets, &within?(Path.expand(path), &1)) end,
      "no setting opens Symphony's own credentials"
    )
  end

  # And without those that hold one, for SRT.
  defp reject_holding_state_secret(allow_read_paths) do
    secrets = state_secret_paths()

    reject_read_paths(
      allow_read_paths,
      fn path -> Enum.any?(secrets, &within?(&1, Path.expand(path))) end,
      "it holds Symphony's own credentials, which SRT's allowRead would open; it stays closed if a folder above it is read-denied"
    )
  end

  defp reject_read_paths(allow_read_paths, reject?, reason) do
    Enum.reject(allow_read_paths, fn path ->
      rejected? = reject?.(path)
      if rejected?, do: warn_once("Sandbox allow_read_paths entry ignored path=#{inspect(path)} reason=#{inspect(reason)}")
      rejected?
    end)
  end

  # A sandbox is built for every session and test run; the setting is the same in each.
  defp warn_once(message) do
    key = {__MODULE__, :warned_once, message}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Logger.warning(message)
    end
  end

  defp within?(path, folder), do: path == folder or String.starts_with?(path, String.trim_trailing(folder, "/") <> "/")

  @doc false
  @spec codex_runtime_deny_read_paths() :: [String.t()]
  def codex_runtime_deny_read_paths, do: @codex_runtime_deny_read_paths

  @doc """
  The write-deny list, without the workspace paths in `unlocked_paths` (`unlocked_entries/1`).
  """
  @spec deny_write_paths([String.t()]) :: [String.t()]
  def deny_write_paths(unlocked_paths \\ []) do
    unlocked = unlocked_entries(unlocked_paths)
    partly = for folder <- partly_unlocked_folders(unlocked_paths), do: "./" <> folder
    Enum.reject(@deny_write_paths, &(&1 in unlocked or &1 in partly))
  end

  @doc """
  The write-protected paths inside a workspace, relative to its root, without `.git` and without
  the paths in `unlocked_paths`. A folder only one path of which is unlocked (`granted_sub_paths/1`)
  stays on the list.
  """
  @spec workspace_protected_paths([String.t()]) :: [String.t()]
  def workspace_protected_paths(unlocked_paths \\ []) do
    unlocked = unlocked_entries(unlocked_paths)
    for "./" <> path = entry <- @deny_write_paths, path != ".git", entry not in unlocked, do: path
  end

  @doc "The protected folders a grant may lift one path of (`.github`), relative to the workspace root."
  @spec file_grant_folders() :: [String.t()]
  def file_grant_folders, do: @file_grant_folders

  @doc """
  Whether a grant may name `path`: a workspace-protected path (`workspace_protected_paths/0`, an
  alias named by its real folder), or a path inside a folder whose files are granted one by one
  (`file_grant_folders/0`), such as `.github/workflows/backend-ci.yml`. A path with an empty, `.` or
  `..` segment, or a glob, names nothing.
  """
  @spec grantable?(String.t() | term()) :: boolean()
  def grantable?(path) when is_binary(path) do
    path = real_path(path)
    path in workspace_protected_paths() or file_grant_folder(path) != nil
  end

  def grantable?(_path), do: false

  @doc """
  The paths in `unlocked_paths` that name one path inside a folder whose files are granted one by
  one (`file_grant_folders/0`), each once and without a leading `./`, unless the whole folder is
  unlocked too. A change to one of them, or to a file under it, passes the push tools and the
  merge gate; the rest of the folder stays protected.
  """
  @spec granted_sub_paths([String.t()] | term()) :: [String.t()]
  def granted_sub_paths(unlocked_paths) do
    unlocked = unlocked_entries(unlocked_paths)

    for path <- normalize_sandbox_paths(unlocked_paths),
        path = real_path(path),
        folder = file_grant_folder(path),
        folder != nil,
        ("./" <> folder) not in unlocked,
        uniq: true,
        do: path
  end

  @doc "Whether `file` is, or sits in, one of `sub_paths` (`granted_sub_paths/1`)."
  @spec granted_sub_path?(String.t(), [String.t()]) :: boolean()
  def granted_sub_path?(file, sub_paths), do: Enum.any?(sub_paths, &(file == &1 or String.starts_with?(file, &1 <> "/")))

  defp partly_unlocked_folders(unlocked_paths),
    do: unlocked_paths |> granted_sub_paths() |> Enum.map(&file_grant_folder/1) |> Enum.uniq()

  # The folder whose files are granted one by one that `path` sits strictly in, or nil.
  defp file_grant_folder(path) do
    segments = String.split(path, "/")

    if Enum.any?(segments, &(&1 in ["", ".", ".."] or String.contains?(&1, "*"))),
      do: nil,
      else: Enum.find(@file_grant_folders, &String.starts_with?(path, &1 <> "/"))
  end

  @doc """
  The workspace paths a local run's sandbox denies on top of the plain list (`deny_write_paths/1`),
  relative to the workspace root: the files a symlink in a protected path points at
  (`workspace_link_targets/2`), and, for a folder only some paths of which `unlocked_paths` grants
  (`granted_sub_paths/1`), everything else in it on disk: for `.github/workflows/backend-ci.yml`, the
  other files in `.github/workflows` and the other entries of `.github`. A granted path that doesn't
  exist yet may be created, and so may another new file beside it; the push tools still refuse
  that one.
  """
  @spec workspace_deny_write_paths(Path.t(), [String.t()]) :: [String.t()]
  def workspace_deny_write_paths(workspace, unlocked_paths \\ []) do
    granted = granted_sub_paths(unlocked_paths)

    rest =
      for folder <- partly_unlocked_folders(unlocked_paths),
          path <- ungranted_entries(workspace, folder, granted),
          do: path

    workspace_link_targets(workspace, unlocked_paths) ++ rest
  end

  # The entries of `dir` on disk that hold no granted path, and the same inside each one that holds
  # one without being granted itself.
  defp ungranted_entries(workspace, dir, granted) do
    case File.ls(Path.join(workspace, dir)) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.flat_map(&ungranted_entry(workspace, Path.join(dir, &1), granted))

      # A file where a granted path needs a folder: deny it rather than leave it writable.
      {:error, :enotdir} ->
        [dir]

      {:error, _missing} ->
        []
    end
  end

  defp ungranted_entry(workspace, path, granted) do
    cond do
      path in granted -> []
      Enum.any?(granted, &String.starts_with?(&1, path <> "/")) -> ungranted_entries(workspace, path, granted)
      true -> [path]
    end
  end

  @doc """
  The entries of `unlocked_paths` that name a workspace-protected path, as the deny list writes
  them (`./config/settings_ui_exempt.yml`). Anything else, `.git` and home paths included, is
  dropped, so it stays denied.
  """
  @spec unlocked_entries([String.t()] | term()) :: [String.t()]
  def unlocked_entries(unlocked_paths) do
    protected = for "./" <> path = entry <- @deny_write_paths, path != ".git", into: %{}, do: {path, entry}

    unlocked_paths
    |> normalize_sandbox_paths()
    |> Enum.map(&real_path/1)
    |> Enum.flat_map(&[&1 | aliases(&1)])
    |> Enum.flat_map(&List.wrap(Map.get(protected, &1)))
    |> Enum.uniq()
  end

  @doc """
  Each protected real folder with the symlinks that reach it, relative to the workspace root:
  `%{".agents/skills" => [".claude/skills", ".codex/skills"]}`.
  """
  @spec aliases() :: %{String.t() => [String.t()]}
  def aliases, do: @aliases

  @doc "The other names of the real folder `path` (`aliases/0`), or `[]`."
  @spec aliases(String.t()) :: [String.t()]
  def aliases(path), do: Map.get(@aliases, path, [])

  @doc """
  `path`, relative to the workspace root and without a leading `./`, with an alias of a protected
  folder (`aliases/0`) replaced by the real folder: `.claude/skills/linear/SKILL.md` is
  `.agents/skills/linear/SKILL.md`. Any other path is returned as it is.
  """
  @spec real_path(String.t()) :: String.t()
  def real_path(path) do
    path = path |> String.trim() |> String.trim_leading("./")
    Enum.find_value(@aliases, path, fn {real, aliases} -> Enum.find_value(aliases, &alias_of(path, &1, real)) end)
  end

  defp alias_of(path, path, real), do: real
  defp alias_of(path, name, real), do: if(String.starts_with?(path, name <> "/"), do: real <> String.trim_leading(path, name))

  @doc """
  Workspace paths that a symlink inside a write-protected path points at, relative to the
  workspace root: `priv/skills/pull` for `.agents/skills/pull -> ../../priv/skills/pull`.

  Sandboxes match real paths, so denying `.agents/skills` leaves a linked skill's own files writable.
  Reads the links on disk; returns `[]` when the workspace has none. A path in `unlocked_paths` is
  not followed.
  """
  @spec workspace_link_targets(Path.t(), [String.t()]) :: [String.t()]
  def workspace_link_targets(workspace, unlocked_paths \\ []) do
    list_links = fn paths -> {:ok, Enum.flat_map(paths, &disk_links(workspace, &1))} end
    {:ok, targets} = link_targets(workspace_protected_paths(unlocked_paths), list_links)
    targets
  end

  @doc """
  Follows the symlinks `list_links` finds under `paths`, then under each target in turn, and
  returns the targets. `list_links` returns `{link, target}` pairs, paths relative to the
  workspace root. Targets outside the workspace, the workspace root itself and `.git` are left
  out.
  """
  @spec link_targets([String.t()], ([String.t()] -> {:ok, [{String.t(), String.t()}]} | {:error, term()})) ::
          {:ok, [String.t()]} | {:error, term()}
  def link_targets(paths, list_links), do: follow_links(paths, list_links, MapSet.new(paths), [])

  defp follow_links([], _list_links, _seen, targets), do: {:ok, Enum.reverse(targets)}

  defp follow_links(paths, list_links, seen, targets) do
    with {:ok, links} <- list_links.(paths) do
      new =
        links
        |> Enum.flat_map(fn {link, target} -> resolve_link(link, target) end)
        |> Enum.uniq()
        |> Enum.reject(&MapSet.member?(seen, &1))

      follow_links(new, list_links, MapSet.union(seen, MapSet.new(new)), Enum.reverse(new, targets))
    end
  end

  defp resolve_link(_link, "/" <> _absolute), do: []

  defp resolve_link(link, target) do
    segments = String.split(Path.dirname(link), "/") ++ String.split(target, "/")

    case Enum.reduce_while(segments, [], &resolve_segment/2) do
      :outside -> []
      reversed -> reversed |> Enum.reverse() |> workspace_link_target()
    end
  end

  defp workspace_link_target([]), do: []
  defp workspace_link_target([".git" | _rest]), do: []
  defp workspace_link_target(segments), do: [Path.join(segments)]

  defp resolve_segment(segment, acc) when segment in [".", ""], do: {:cont, acc}
  defp resolve_segment("..", []), do: {:halt, :outside}
  defp resolve_segment("..", [_parent | acc]), do: {:cont, acc}
  defp resolve_segment(segment, acc), do: {:cont, [segment | acc]}

  defp disk_links(workspace, path) do
    full_path = Path.join(workspace, path)

    case File.read_link(full_path) do
      {:ok, target} ->
        [{path, target}]

      {:error, _not_a_link} ->
        case File.ls(full_path) do
          {:ok, entries} -> Enum.flat_map(entries, &disk_links(workspace, Path.join(path, &1)))
          {:error, _not_a_directory} -> []
        end
    end
  end

  @doc """
  The write-protected git metadata under each git dir in `git_dirs`, such as the git dir and
  the shared common dir of a linked worktree. Paths without a `.git` segment are skipped.

  Some entries are globs (`worktrees/*/config`, `modules/**/config`), which the Claude Code and
  SRT sandboxes match; `literal_paths/1` expands them for a runtime that takes literal paths.
  """
  @spec git_metadata_deny_write_paths([Path.t()]) :: [Path.t()]
  def git_metadata_deny_write_paths(git_dirs) do
    for git_dir <- git_dirs,
        is_binary(git_dir),
        ".git" in Path.split(git_dir),
        entry <- @git_metadata_deny_write_entries,
        uniq: true,
        do: Path.join(git_dir, entry)
  end

  @doc """
  Replaces each glob in `paths` with the files on disk it matches now, and keeps the others.
  """
  @spec literal_paths([Path.t()]) :: [Path.t()]
  def literal_paths(paths) do
    Enum.flat_map(paths, fn path ->
      if String.contains?(path, "*"), do: Path.wildcard(path, match_dot: true), else: [path]
    end)
  end

  @doc false
  @spec claude_filesystem_settings([String.t()], [String.t()], [String.t()], [String.t()]) :: map()
  def claude_filesystem_settings(allow_read_paths \\ [], allow_write_paths \\ [], extra_deny_write_paths \\ [], unlocked_paths \\ []) do
    allow_read_paths = normalize_allow_read_paths(allow_read_paths)
    allow_write_paths = allow_write_paths |> normalize_allow_read_paths() |> expand_home_paths()

    base = %{
      "denyRead" => (@deny_read_paths |> Enum.reject(&(&1 in allow_read_paths)) |> expand_home_paths()) ++ state_secret_paths(),
      "denyWrite" => expand_home_paths(deny_write_paths(unlocked_paths) ++ normalize_sandbox_paths(extra_deny_write_paths))
    }

    case allow_write_paths do
      [] -> base
      paths -> Map.put(base, "allowWrite", paths)
    end
  end

  @doc """
  Claude Code `permissions.deny` rules that refuse its file tools on every write-protected path.

  `sandbox.filesystem.denyWrite` binds shell commands only; `Edit`, `Write` and `NotebookEdit`
  run in the Claude process. Claude Code applies an `Edit(<path>)` rule to all three and
  ignores a `Write(<path>)` or `NotebookEdit(<path>)` rule (checked with Claude Code 2.1.289).
  A directory rule covers the files under it. Claude matches a symlink's real path, so the
  link targets in `extra_deny_write_paths` need their own rules. `./` is relative to the
  session's working directory and `~/` to the home directory; an absolute path needs `//`. The
  paths in `unlocked_paths` get no rule.
  """
  @spec claude_edit_deny_rules([String.t()], [String.t()]) :: [String.t()]
  def claude_edit_deny_rules(extra_deny_write_paths \\ [], unlocked_paths \\ []) do
    (deny_write_paths(unlocked_paths) ++ normalize_sandbox_paths(extra_deny_write_paths))
    |> Enum.uniq()
    |> Enum.map(&"Edit(#{claude_rule_path(&1)})")
  end

  @doc """
  Claude Code `permissions.deny` rules that refuse its file tools every path the shell's
  `denyRead` refuses (`deny_read_paths/0`), but the ones an operator's `allow_read_paths` opens.

  Claude Code applies a `Read(<path>)` rule to `Read`, `Grep` and `Glob`, which run in the Claude
  process and so outside `sandbox.filesystem.denyRead`: without these rules a session on the Mac
  could open with `Read` the keys, sign-ins and other sessions' history its shell is refused.
  `~/.claude/projects` is refused whole, the session's own folder included: a deny rule beats an
  allow rule, and the settings are written before the session has an id, so no rule can tell this
  session's saved long outputs apart from earlier sessions' files. The agent reads the copies a hook
  makes of its own (`SymphonyElixir.ClaudeCode.SavedOutputHook`). An absolute path takes the `//` form, a `~/` one stays as written.
  """
  @spec claude_read_deny_rules([String.t()]) :: [String.t()]
  def claude_read_deny_rules(allow_read_paths \\ []) do
    allow_read_paths = normalize_allow_read_paths(allow_read_paths)

    for path <- @deny_read_paths, path not in allow_read_paths, do: "Read(#{claude_rule_path(path)})"
  end

  @doc """
  The file-tool `Read` rules of a session the host's sandbox bounds (`sandbox: :host_provided`):
  only the cloud-synced folders, but the ones an operator's `allow_read_paths` opens. There Claude
  and its file tools run inside the host's sandbox, which keeps them from the host's keys as it
  keeps the shell, and `~/.claude/projects` is the sandbox user's own session folder.
  """
  @spec claude_cloud_read_deny_rules([String.t()]) :: [String.t()]
  def claude_cloud_read_deny_rules(allow_read_paths \\ []) do
    allow_read_paths = normalize_allow_read_paths(allow_read_paths)

    for path <- @claude_read_deny_paths, path not in allow_read_paths, do: "Read(#{path})"
  end

  @doc """
  Claude Code `permissions.deny` rules that refuse its file tools on Symphony's own secrets
  (`state_secret_paths/0`): `Read` for `Read`, `Grep` and `Glob`, and `Edit` for the tools that
  change a file, which answer with the lines around the change.
  """
  @spec claude_state_secret_deny_rules() :: [String.t()]
  def claude_state_secret_deny_rules do
    for tool <- ["Read", "Edit"], path <- state_secret_paths(), do: "#{tool}(#{claude_rule_path(path)})"
  end

  defp claude_rule_path("/" <> _absolute = path), do: "/" <> path
  defp claude_rule_path(path), do: path

  @doc false
  @spec codex_config_overrides(String.t(), [String.t()], [String.t()], [String.t()], keyword()) :: [String.t()]
  def codex_config_overrides(network_mode, allowed_domains, allow_read_paths \\ [], extra_deny_read_paths \\ [], opts \\ []) do
    [
      "tool_output_token_limit=#{@codex_tool_output_token_limit}",
      ~s(default_permissions="#{@codex_profile}"),
      "permissions.#{@codex_profile}.filesystem=#{codex_filesystem_policy(allow_read_paths, extra_deny_read_paths, opts)}",
      "permissions.#{@codex_profile}.network=#{codex_network_policy(network_mode)}",
      "permissions.#{@codex_profile}.network.domains=#{codex_network_domains(network_mode, allowed_domains)}"
    ]
  end

  @doc false
  @spec srt_settings(String.t(), [String.t()], [String.t()]) :: {:ok, map()} | {:error, term()}
  def srt_settings(network_mode, allowed_domains, denied_domains),
    do: srt_settings(network_mode, allowed_domains, denied_domains, [], [])

  @doc false
  @spec srt_settings(String.t(), [String.t()], [String.t()], [String.t()]) :: {:ok, map()} | {:error, term()}
  def srt_settings(network_mode, allowed_domains, denied_domains, allow_read_paths),
    do: srt_settings(network_mode, allowed_domains, denied_domains, allow_read_paths, [])

  @doc false
  @spec srt_settings(String.t(), [String.t()], [String.t()], [String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def srt_settings("open", _allowed_domains, _denied_domains, _allow_read_paths, _opts),
    do: {:error, :srt_open_network_unsupported}

  def srt_settings(network_mode, allowed_domains, denied_domains, allow_read_paths, opts) do
    allow_read_paths = normalize_allow_read_paths(allow_read_paths)

    # `allowLocalBinding: true` permits bind/listen on 127.0.0.0/8 only.
    # Mix 1.19+ `Mix.Sync.PubSub` opens an ephemeral loopback socket on every
    # mix subcommand; outbound allowlist and credential deny-reads are unaffected.
    network =
      %{
        "allowedDomains" => srt_allowed_domains(network_mode, allowed_domains),
        "deniedDomains" => normalize_domains(denied_domains),
        "allowLocalBinding" => true
      }
      |> maybe_put_srt_allow_unix_sockets(Keyword.get(opts, :allow_unix_socket_paths, []))

    {:ok,
     %{
       "network" => network,
       "filesystem" => %{
         "denyRead" => (@deny_read_paths |> Enum.reject(&(&1 in allow_read_paths)) |> expand_home_paths()) ++ state_secret_paths(),
         # SRT lets `allowRead` win over `denyRead`, so an entry that holds a secret would open the
         # secret and is left out. One that is itself a default deny is still off `denyRead` above, so
         # the rest of it is readable; one under a folder that stays denied is not readable at all.
         "allowRead" => allow_read_paths |> reject_in_state_secret() |> reject_holding_state_secret(),
         "allowWrite" => srt_allow_write_paths(Keyword.get(opts, :allow_write_paths, [])),
         "denyWrite" => srt_deny_write_paths(Keyword.get(opts, :deny_write_paths, []), Keyword.get(opts, :unlocked_paths, []))
       },
       "enableWeakerNestedSandbox" => true,
       "enableWeakerNetworkIsolation" => Keyword.get(opts, :enable_weaker_network_isolation, false)
     }}
  end

  defp codex_filesystem_policy(allow_read_paths, extra_deny_read_paths, opts) do
    allow_read_paths = normalize_allow_read_paths(allow_read_paths)
    extra_deny_read_paths = normalize_sandbox_paths(extra_deny_read_paths)
    operator_allow_read_paths = allow_read_paths |> Enum.reject(&codex_runtime_read_override_path?/1) |> reject_in_state_secret()

    deny_read_paths =
      @deny_read_paths
      |> Enum.reject(fn path -> path in operator_allow_read_paths end)
      |> Kernel.++(@codex_runtime_deny_read_paths)
      |> Kernel.++(extra_deny_read_paths)
      |> Kernel.++(state_secret_paths())
      |> expand_home_paths()

    deny_read_set = MapSet.new(deny_read_paths)

    # Paths that are read-denied already imply no write; emitting them again as
    # "read" here would create a duplicate TOML key whose later value silently
    # downgrades the protection to read-allowed.
    deny_write_paths = deny_write_paths(Keyword.get(opts, :unlocked_paths, []))

    external_write_protect_entries =
      (deny_write_paths ++ normalize_sandbox_paths(Keyword.get(opts, :deny_write_paths, [])))
      |> Enum.reject(&project_relative_sandbox_path?/1)
      |> expand_home_paths()
      |> Enum.reject(&MapSet.member?(deny_read_set, &1))
      |> Enum.uniq()
      |> Enum.map(&{&1, "read"})

    deny_read_paths
    |> Enum.map(&{&1, "none"})
    |> Kernel.++(codex_project_entries(Keyword.get(opts, :workspace), deny_write_paths, Keyword.get(opts, :deny_write_paths, [])))
    |> Kernel.++(external_write_protect_entries)
    |> Kernel.++(Enum.map(operator_allow_read_paths, &{&1, "read"}))
    |> toml_inline_table()
  end

  defp codex_project_entries(workspace, deny_write_paths, extra_deny_write_paths) when is_binary(workspace) do
    workspace = String.trim(workspace)

    if codex_workspace_path?(workspace) do
      [{workspace, "write"}] ++
        ((deny_write_paths ++ normalize_sandbox_paths(extra_deny_write_paths))
         |> Enum.filter(&project_relative_sandbox_path?/1)
         |> Enum.map(fn path ->
           {Path.join(workspace, String.trim_leading(path, "./")), "read"}
         end)
         |> Enum.uniq())
    else
      legacy_codex_project_entries(deny_write_paths)
    end
  end

  # Fallback for direct unit-level callers that do not have a resolved runtime
  # workspace. AppServer launch paths pass the validated workspace so current
  # Codex versions do not have to rely on this legacy special path.
  defp codex_project_entries(_workspace, deny_write_paths, _extra_deny_write_paths), do: legacy_codex_project_entries(deny_write_paths)

  defp codex_workspace_path?("/" <> _rest), do: true
  defp codex_workspace_path?("~/" <> _rest), do: true
  defp codex_workspace_path?(_workspace), do: false

  defp legacy_codex_project_entries(deny_write_paths) do
    [
      {":project_roots",
       [{".", "write"}] ++
         (deny_write_paths
          |> Enum.filter(&project_relative_sandbox_path?/1)
          |> Enum.map(fn path ->
            {String.trim_leading(path, "./"), "read"}
          end))}
    ]
  end

  defp project_relative_sandbox_path?(path) do
    not (String.starts_with?(path, "~/") or String.starts_with?(path, "/"))
  end

  defp codex_runtime_read_override_path?(path) do
    Enum.any?(@codex_runtime_deny_read_paths, fn denied_path ->
      path == denied_path or String.starts_with?(denied_path, path <> "/")
    end)
  end

  defp normalize_allow_read_paths(paths) when is_list(paths) do
    paths
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_allow_read_paths(_paths), do: []

  # Defense-in-depth: emit each home-relative deny entry in BOTH tilde form
  # and its `Path.expand`-resolved absolute form, so the deny list still
  # matches if a downstream sandbox layer ever compares against an already-
  # expanded path without re-expanding `~` itself. Non-tilde entries
  # (`./...`, `/...`) are left untouched.
  defp expand_home_paths(paths) do
    paths
    |> Enum.flat_map(fn
      "~/" <> _ = path -> [path, Path.expand(path)]
      other -> [other]
    end)
    |> Enum.uniq()
  end

  defp normalize_domains(domains) when is_list(domains) do
    domains
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_domains(_domains), do: []

  defp srt_allowed_domains("block", _allowed_domains), do: []
  defp srt_allowed_domains(_mode, allowed_domains), do: normalize_domains(allowed_domains)

  defp maybe_put_srt_allow_unix_sockets(network, paths) do
    case paths |> normalize_sandbox_paths() |> Enum.uniq() do
      [] -> network
      paths -> Map.put(network, "allowUnixSockets", paths)
    end
  end

  defp srt_allow_write_paths(extra_paths) do
    ([".", "/tmp", System.tmp_dir!()] ++ @srt_codex_runtime_write_paths ++ normalize_sandbox_paths(extra_paths))
    |> expand_home_paths()
    |> Enum.flat_map(&srt_allow_write_path_variants/1)
    |> Enum.uniq()
  end

  defp srt_allow_write_path_variants(path) do
    path = normalize_srt_allow_write_path(path)

    case path do
      "/" <> _rest -> [path | canonical_absolute_path_variants(path)]
      _path -> [path]
    end
  end

  defp normalize_srt_allow_write_path("."), do: "."
  defp normalize_srt_allow_write_path("./" <> _rest = path), do: path
  defp normalize_srt_allow_write_path("~/" <> _rest = path), do: path
  defp normalize_srt_allow_write_path("/" <> _rest = path), do: path
  defp normalize_srt_allow_write_path(path), do: "./#{path}"

  defp canonical_absolute_path_variants(path) do
    case SymphonyElixir.PathSafety.canonicalize(path) do
      {:ok, canonical_path} when canonical_path != path ->
        [canonical_path]

      {:ok, _canonical_path} ->
        []

      {:error, reason} ->
        Logger.warning("Sandbox path canonicalization failed; using original path only path=#{path} reason=#{inspect(reason)}")

        []
    end
  end

  defp srt_deny_write_paths(extra_paths, unlocked_paths),
    do:
      (deny_write_paths(unlocked_paths) ++ @srt_codex_runtime_deny_write_paths ++ normalize_sandbox_paths(extra_paths))
      |> expand_home_paths()

  defp normalize_sandbox_paths(paths) when is_list(paths) do
    paths
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_sandbox_paths(_paths), do: []

  defp codex_network_policy("open"), do: toml_inline_table(enabled: true, mode: "full")
  defp codex_network_policy("block"), do: toml_inline_table(enabled: false)
  defp codex_network_policy(_mode), do: toml_inline_table(enabled: true, mode: "limited")

  defp codex_network_domains("open", _allowed_domains), do: toml_inline_table([])

  defp codex_network_domains("block", _allowed_domains), do: toml_inline_table([])

  defp codex_network_domains(_mode, allowed_domains) do
    allowed_domains
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{&1, "allow"})
    |> toml_inline_table()
  end

  defp toml_inline_table(entries) do
    entries
    |> Enum.map_join(",", fn {key, value} ->
      toml_string(to_string(key)) <> "=" <> toml_value(value)
    end)
    |> then(&("{" <> &1 <> "}"))
  end

  defp toml_value(value) when is_binary(value), do: toml_string(value)
  defp toml_value(value) when is_boolean(value), do: to_string(value)
  defp toml_value(value) when is_list(value), do: toml_inline_table(value)

  defp toml_string(value) when is_binary(value), do: Jason.encode!(value)
end
