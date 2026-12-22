defmodule SymphonyElixir.AgentSandboxConfigTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.{AgentSandboxConfig, Paths, PathSafety, StateSecrets}
  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.Config.{Schema, SystemSchema}
  alias SymphonyElixir.Config.Schema.Workspace.Sandbox
  alias SymphonyElixir.Verification.DevServerSandbox

  # Mirror of AgentSandboxConfig.expand_home_paths/1 for asserting against
  # the dual-form (tilde + Path.expand) deny lists emitted by sandbox settings.
  defp expand_home_paths(paths) do
    paths
    |> Enum.flat_map(fn
      "~/" <> _ = path -> [path, Path.expand(path)]
      other -> [other]
    end)
    |> Enum.uniq()
  end

  @persistence_deny_write_paths [
    "~/.zshrc",
    "~/.zshenv",
    "~/.zprofile",
    "~/.bashrc",
    "~/.bash_profile",
    "~/.profile",
    "~/.gitconfig",
    "~/Library/LaunchAgents",
    "~/Library/LaunchDaemons"
  ]

  test "Claude filesystem settings expose the default deny lists" do
    assert AgentSandboxConfig.deny_read_paths() == [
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

    refute "~/.codex" in AgentSandboxConfig.deny_read_paths()
    refute "~/.claude" in AgentSandboxConfig.deny_read_paths()

    assert AgentSandboxConfig.deny_write_paths() == [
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
             "./.github",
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

    for path <- @persistence_deny_write_paths do
      assert path in AgentSandboxConfig.deny_write_paths()
    end

    assert "/Volumes" in AgentSandboxConfig.deny_read_paths()
    assert "~/Library/Keychains" in AgentSandboxConfig.deny_read_paths()
    assert "~/Library/Preferences" in AgentSandboxConfig.deny_read_paths()
    refute "~/.config/gh" in AgentSandboxConfig.deny_write_paths()

    assert AgentSandboxConfig.claude_filesystem_settings() == %{
             "denyRead" => expand_home_paths(AgentSandboxConfig.deny_read_paths()) ++ AgentSandboxConfig.state_secret_paths(),
             "denyWrite" => expand_home_paths(AgentSandboxConfig.deny_write_paths())
           }
  end

  test "workspace protected paths are the repo-relative deny-write paths without .git" do
    assert AgentSandboxConfig.workspace_protected_paths() == [
             "WORKFLOW.md",
             "symphony.yml",
             "symphony.local.yml",
             ".claude/settings.json",
             ".claude/settings.local.json",
             ".claude/CLAUDE.md",
             ".claude/agents",
             ".claude/commands",
             ".claude/hooks",
             ".agents/skills",
             ".claude/skills",
             ".codex/skills",
             "mise.toml",
             ".tool-versions",
             ".github",
             "config/settings_ui_exempt.yml"
           ]
  end

  test "every runtime's sandbox denies writes under .github, the CI workflows included" do
    assert "./.github" in AgentSandboxConfig.claude_filesystem_settings()["denyWrite"]
    assert "Edit(./.github)" in AgentSandboxConfig.claude_edit_deny_rules()

    workspace = "/repo/workspace"
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [], workspace: workspace)
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    assert filesystem =~ ~s("#{Path.join(workspace, ".github")}"="read")

    assert {:ok, %{"filesystem" => %{"denyWrite" => srt_deny}}} = AgentSandboxConfig.srt_settings("allowlist", [], [])
    assert "./.github" in srt_deny
  end

  test "a grant may name the .github folder or one clean path inside it, and nothing else outside the list" do
    assert AgentSandboxConfig.file_grant_folders() == [".github"]

    for path <- [".github", "./.github/workflows/backend-ci.yml", ".github/workflows", "WORKFLOW.md", ".claude/skills"] do
      assert AgentSandboxConfig.grantable?(path), path
    end

    for path <- [".github/", ".github/../lib/app.ex", ".github/./x", ".github/workflows/*.yml", ".github//x", ".githubx/y", "lib/app.ex", ".git", 3] do
      refute AgentSandboxConfig.grantable?(path), inspect(path)
    end
  end

  test "a grant of one path in .github lifts that path alone" do
    grant = ["./.github/workflows/backend-ci.yml", ".github/workflows/backend-ci.yml", ".github/../WORKFLOW.md", "lib/app.ex"]

    assert AgentSandboxConfig.granted_sub_paths(grant) == [".github/workflows/backend-ci.yml"]
    assert AgentSandboxConfig.granted_sub_paths(:none) == []
    # The whole folder unlocked too: no single path is left to single out.
    assert AgentSandboxConfig.granted_sub_paths([".github", ".github/workflows/backend-ci.yml"]) == []

    # The plain list leaves the folder out (the workspace's own list denies the rest of it) ...
    refute "./.github" in AgentSandboxConfig.deny_write_paths(grant)
    assert "./WORKFLOW.md" in AgentSandboxConfig.deny_write_paths(grant)
    # ... and the push tools still read it as protected.
    assert ".github" in AgentSandboxConfig.workspace_protected_paths(grant)
    refute ".github" in AgentSandboxConfig.workspace_protected_paths([".github"])

    assert AgentSandboxConfig.granted_sub_path?(".github/workflows/backend-ci.yml", [".github/workflows"])
    refute AgentSandboxConfig.granted_sub_path?(".github/workflows-old/x.yml", [".github/workflows"])
  end

  test "a local workspace denies by name everything in .github but the granted path" do
    workspace = Path.join(System.tmp_dir!(), "agent-sandbox-github-grant-#{System.unique_integer([:positive])}")

    try do
      for file <- [".github/workflows/backend-ci.yml", ".github/workflows/release.yml", ".github/workflows/protected-paths-check.yml", ".github/CODEOWNERS", ".github/actions/setup/action.yml"] do
        path = Path.join(workspace, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "x\n")
      end

      # No grant: the plain list's `.github` covers it, nothing more is named.
      assert AgentSandboxConfig.workspace_deny_write_paths(workspace) == []

      assert AgentSandboxConfig.workspace_deny_write_paths(workspace, [".github/workflows/backend-ci.yml"]) == [
               ".github/CODEOWNERS",
               ".github/actions",
               ".github/workflows/protected-paths-check.yml",
               ".github/workflows/release.yml"
             ]

      # A granted path that doesn't exist yet may be made; a file where it needs a folder stays denied.
      assert AgentSandboxConfig.workspace_deny_write_paths(workspace, [".github/actions/new/action.yml", ".github/CODEOWNERS/x"]) == [
               ".github/CODEOWNERS",
               ".github/actions/setup",
               ".github/workflows"
             ]

      # A workspace without the folder has nothing more to name.
      assert AgentSandboxConfig.workspace_deny_write_paths(Path.join(workspace, "missing"), [".github/workflows/backend-ci.yml"]) == []

      # The run's Claude settings deny the rest and not the granted file.
      deny = for path <- AgentSandboxConfig.workspace_deny_write_paths(workspace, [".github/workflows/backend-ci.yml"]), do: "./" <> path
      settings = AgentSandboxConfig.claude_filesystem_settings([], [], deny, [".github/workflows/backend-ci.yml"])
      assert "./.github/workflows/release.yml" in settings["denyWrite"]
      refute "./.github" in settings["denyWrite"]
      refute Enum.any?(settings["denyWrite"], &String.ends_with?(&1, "backend-ci.yml"))
    after
      File.rm_rf(workspace)
    end
  end

  test "workspace link targets follow symlinks in protected paths to the workspace files behind them" do
    workspace = Path.join(System.tmp_dir!(), "agent-sandbox-link-targets-#{System.unique_integer([:positive])}")

    try do
      for dir <- [".agents/skills/push", ".agents/skills/empty", ".claude", "priv/skills/pull", "lib"], do: File.mkdir_p!(Path.join(workspace, dir))
      File.write!(Path.join(workspace, ".agents/skills/push/SKILL.md"), "push\n")
      File.write!(Path.join(workspace, "priv/skills/pull/SKILL.md"), "pull\n")

      for {link, target} <- [
            {".claude/skills", "../.agents/skills"},
            {".agents/skills/pull", "../../priv/skills/pull"},
            # A link inside a link target is followed too.
            {"priv/skills/pull/scripts", "../../../lib/./scripts"},
            {".agents/skills/outside", "../../../outside"},
            {".agents/skills/absolute", "/etc"},
            {".agents/skills/root", "../.."},
            {".agents/skills/git", "../../.git/hooks"}
          ] do
        File.ln_s!(target, Path.join(workspace, link))
      end

      assert AgentSandboxConfig.workspace_link_targets(workspace) == ["priv/skills/pull", "lib/scripts"]
      # A person unlocked the skills for the run: the links in them are not followed.
      assert AgentSandboxConfig.workspace_link_targets(workspace, [".agents/skills", ".claude/skills"]) == []
      assert AgentSandboxConfig.workspace_link_targets(Path.join(workspace, "missing")) == []
    after
      File.rm_rf(workspace)
    end
  end

  test "link targets stop at the first error listing links" do
    assert AgentSandboxConfig.link_targets([".agents/skills"], fn _paths -> {:error, :boom} end) == {:error, :boom}
  end

  test "sandbox settings deny writes to extra workspace paths such as skill link targets" do
    assert "./priv/skills/pull" in AgentSandboxConfig.claude_filesystem_settings([], [], ["./priv/skills/pull"])["denyWrite"]

    workspace = "/repo/workspace"
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [], workspace: workspace, deny_write_paths: ["priv/skills/pull"])
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    assert filesystem =~ ~s("#{Path.join(workspace, "priv/skills/pull")}"="read")
  end

  test "git metadata deny paths cover each git dir's config, hooks and attributes but not its objects" do
    assert AgentSandboxConfig.git_metadata_deny_write_paths(["/repo/.git", "/repo/.git/worktrees/MT-1", "/workspaces/MT-1", :not_a_path, "/repo/.git"]) ==
             [
               "/repo/.git/config",
               "/repo/.git/config.worktree",
               "/repo/.git/hooks",
               "/repo/.git/info",
               "/repo/.git/packed-refs",
               "/repo/.git/worktrees/*/config",
               "/repo/.git/worktrees/*/config.worktree",
               "/repo/.git/modules/**/config",
               "/repo/.git/worktrees/MT-1/config",
               "/repo/.git/worktrees/MT-1/config.worktree",
               "/repo/.git/worktrees/MT-1/hooks",
               "/repo/.git/worktrees/MT-1/info",
               "/repo/.git/worktrees/MT-1/packed-refs",
               "/repo/.git/worktrees/MT-1/worktrees/*/config",
               "/repo/.git/worktrees/MT-1/worktrees/*/config.worktree",
               "/repo/.git/worktrees/MT-1/modules/**/config"
             ]
  end

  test "literal paths expand globs to the files on disk and keep plain paths" do
    root = Path.join(System.tmp_dir!(), "symphony-literal-paths-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)

    for path <- ["worktrees/MT-1/config.worktree", "worktrees/.hidden/config.worktree", "modules/a/config", "modules/a/modules/b/config"] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), "")
    end

    paths = [Path.join(root, "config"), Path.join(root, "worktrees/*/config.worktree"), Path.join(root, "modules/**/config"), Path.join(root, "hooks/*")]

    assert Enum.sort(AgentSandboxConfig.literal_paths(paths)) ==
             Enum.sort(
               Enum.map(
                 ["config", "worktrees/MT-1/config.worktree", "worktrees/.hidden/config.worktree", "modules/a/config", "modules/a/modules/b/config"],
                 &Path.join(root, &1)
               )
             )
  end

  test "Codex permission profile write-protects absolute extra deny paths once" do
    overrides =
      AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [],
        workspace: "/repo/workspace",
        deny_write_paths: ["/repo/.git/config", "/repo/.git/config", "priv/skills/pull"]
      )

    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    assert length(String.split(filesystem, ~s("/repo/.git/config"="read"))) == 2
    assert filesystem =~ ~s("/repo/workspace/priv/skills/pull"="read")
    refute filesystem =~ ~s("/repo/workspace/repo/.git/config")
  end

  test "Claude filesystem settings deny writes to Claude Code persistence files (auto-loaded across sessions)" do
    settings = AgentSandboxConfig.claude_filesystem_settings()

    # User-scope: a poisoned ~/.claude/CLAUDE.md / agents / commands / hooks would be
    # silently re-loaded by every future Claude Code session on the host (cross-session,
    # cross-issue persistence). Both tilde and Path.expand forms are emitted as
    # defense-in-depth.
    for path <- [
          "~/.claude/CLAUDE.md",
          "~/.claude/settings.json",
          "~/.claude/settings.local.json",
          "~/.claude/agents",
          "~/.claude/commands",
          "~/.claude/hooks",
          "~/.claude/plugins",
          "~/.claude/skills",
          "~/.mcp.json"
        ] do
      assert path in settings["denyWrite"], "expected #{path} in claude denyWrite"
      assert Path.expand(path) in settings["denyWrite"], "expected expanded #{path} in claude denyWrite"
    end

    # Workspace-local: project-scoped Claude memory/agents/hooks would persist across
    # turns in the same worktree. Symmetric to the existing ./.claude/settings.json
    # protection.
    for path <- [
          "./.claude/settings.local.json",
          "./.claude/CLAUDE.md",
          "./.claude/agents",
          "./.claude/commands",
          "./.claude/hooks"
        ] do
      assert path in settings["denyWrite"], "expected #{path} in claude denyWrite"
    end
  end

  test "Claude filesystem settings deny reads of operator-authored Claude prompts" do
    settings = AgentSandboxConfig.claude_filesystem_settings()

    # Prevent prompt-injected agent from exfiltrating operator-authored memory /
    # subagent / command / hook definitions. Parent ~/.claude/ stays readable so
    # SDK directory listing still works (asserted elsewhere via refute).
    for path <- [
          "~/.claude/CLAUDE.md",
          "~/.claude/agents",
          "~/.claude/commands",
          "~/.claude/hooks"
        ] do
      assert path in settings["denyRead"], "expected #{path} in claude denyRead"
      assert Path.expand(path) in settings["denyRead"], "expected expanded #{path} in claude denyRead"
    end
  end

  test "Claude filesystem settings include both tilde and absolute forms of home-relative deny paths (defense-in-depth)" do
    settings = AgentSandboxConfig.claude_filesystem_settings()

    expected_ssh_absolute = Path.expand("~/.ssh")
    expected_zshrc_absolute = Path.expand("~/.zshrc")

    # Tilde forms remain (downstream tools that expand `~` continue to work).
    assert "~/.ssh" in settings["denyRead"]
    assert "~/.zshrc" in settings["denyWrite"]

    # Absolute forms also present so the deny list still matches if a downstream
    # path comparison is ever performed against an already-expanded absolute path
    # (regression guard against silent tilde-not-expanded failures).
    assert expected_ssh_absolute in settings["denyRead"]
    assert "~/.zshrc" in settings["denyRead"]
    assert expected_zshrc_absolute in settings["denyRead"]
    assert expected_zshrc_absolute in settings["denyWrite"]
  end

  test "Claude filesystem settings drop operator allow_read_paths from denyRead" do
    settings = AgentSandboxConfig.claude_filesystem_settings(["~/.npmrc", "~/.cargo/credentials", "~/.claude/projects"])

    refute "~/.npmrc" in settings["denyRead"]
    refute "~/.cargo/credentials" in settings["denyRead"]
    refute "~/.claude/projects" in settings["denyRead"]
    assert "~/.ssh" in settings["denyRead"]
    assert "~/.claude/.credentials.json" in settings["denyRead"]
    assert settings["denyWrite"] == expand_home_paths(AgentSandboxConfig.deny_write_paths())
  end

  test "Claude filesystem settings normalize malformed operator allow_read_paths" do
    settings = AgentSandboxConfig.claude_filesystem_settings(["", " ~/.npmrc ", "~/.npmrc", :bad])
    refute "~/.npmrc" in settings["denyRead"]

    defaults = AgentSandboxConfig.claude_filesystem_settings(:bad)
    assert "~/.npmrc" in defaults["denyRead"]
  end

  test "Claude filesystem settings emit allowWrite when operator allow_write_paths supplied" do
    settings = AgentSandboxConfig.claude_filesystem_settings([], ["/private/tmp/symphony-mcp", "/opt/cache"])

    assert settings["allowWrite"] == ["/private/tmp/symphony-mcp", "/opt/cache"]
    assert settings["denyWrite"] == expand_home_paths(AgentSandboxConfig.deny_write_paths())
  end

  test "Claude filesystem settings expand home-relative operator allow_write_paths" do
    settings =
      AgentSandboxConfig.claude_filesystem_settings([], [
        "~/symphony-cache",
        "./local-cache",
        "/opt/cache",
        "relative/cache"
      ])

    assert settings["allowWrite"] == [
             "~/symphony-cache",
             Path.expand("~/symphony-cache"),
             "./local-cache",
             "/opt/cache",
             "relative/cache"
           ]
  end

  test "Claude Edit deny rules cover every write-protected path in the form Claude Code matches" do
    rules = AgentSandboxConfig.claude_edit_deny_rules()

    assert rules == Enum.map(AgentSandboxConfig.deny_write_paths(), &"Edit(#{&1})")
    assert "Edit(./WORKFLOW.md)" in rules
    assert "Edit(./.claude/hooks)" in rules
    assert "Edit(~/.claude/settings.json)" in rules
  end

  describe "Symphony's own secrets" do
    # A state root reached through a link, as /tmp is on a Mac: both of its names are denied.
    setup do
      root = Path.join(System.tmp_dir!(), "symphony-secrets-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "real"))
      link = Path.join(root, "link")
      File.ln_s!(Path.join(root, "real"), link)
      before = System.get_env("SYMPHONY_STATE_ROOT")
      override = Application.get_env(:symphony_elixir, :state_root_override)
      Application.delete_env(:symphony_elixir, :state_root_override)
      System.put_env("SYMPHONY_STATE_ROOT", link)

      on_exit(fn ->
        if override, do: Application.put_env(:symphony_elixir, :state_root_override, override)
        if before, do: System.put_env("SYMPHONY_STATE_ROOT", before), else: System.delete_env("SYMPHONY_STATE_ROOT")
        File.rm_rf!(root)
      end)

      {:ok, real} = PathSafety.canonicalize(link)
      names = ~w(control_token erlang_cookie secret_key_base github_webhook_secret operator-ssh hosts-tls infrastructure machine-agent/state)
      default = Path.join([System.user_home!(), "Library", "Application Support", "symphony"])
      platform = Application.get_env(:symphony_elixir, :paths_platform)
      as_release = Application.fetch_env(:symphony_elixir, :running_as_release)
      configured = Application.get_env(:symphony_elixir, :state_root)
      Application.put_env(:symphony_elixir, :paths_platform, :darwin)

      on_exit(fn ->
        if platform,
          do: Application.put_env(:symphony_elixir, :paths_platform, platform),
          else: Application.delete_env(:symphony_elixir, :paths_platform)

        if configured, do: Application.put_env(:symphony_elixir, :state_root, configured)

        case as_release do
          {:ok, value} -> Application.put_env(:symphony_elixir, :running_as_release, value)
          :error -> Application.delete_env(:symphony_elixir, :running_as_release)
        end
      end)

      under = fn roots -> for root <- roots, name <- names, do: Path.join(root, name) end
      defaults = under.([default, Path.join(default, "release")]) ++ [Path.join(default, "release/secrets.json")]
      %{link: link, default: default, defaults: defaults, secrets: under.([link, real]) ++ defaults}
    end

    test "are every credential under the state root in use and the default ones, each once, and nothing else", %{link: link, secrets: secrets} do
      assert Enum.sort(AgentSandboxConfig.state_secret_paths()) == Enum.sort(secrets)
      refute link in AgentSandboxConfig.claude_filesystem_settings()["denyRead"]
    end

    # The release and a Symphony started from source each have a default root: a run of either reads neither's.
    test "an engine on a default root denies the other default root's too", %{default: default, defaults: defaults} do
      System.delete_env("SYMPHONY_STATE_ROOT")
      Application.delete_env(:symphony_elixir, :state_root)

      for {as_release, root} <- [{false, default}, {true, Path.join(default, "release")}] do
        Application.put_env(:symphony_elixir, :running_as_release, as_release)
        assert Paths.state_root() == root
        rules = AppServer.build_claude_settings(%Schema.Execution.NetworkAccess{mode: "block"}, [], [])["permissions"]["deny"]
        for path <- defaults, tool <- ["Read", "Edit"], do: assert(Enum.count(rules, &(&1 == "#{tool}(/#{path})")) == 1)
        {:ok, srt} = AgentSandboxConfig.srt_settings("allowlist", [], [])
        assert defaults -- srt["filesystem"]["denyRead"] == []
        filesystem = AgentSandboxConfig.codex_config_overrides("allowlist", []) |> Enum.find(&(&1 =~ ".filesystem="))
        for path <- defaults, do: assert(length(String.split(filesystem, ~s("#{path}"="none"))) == 2)
      end
    end

    test "an operator's entry that a secret keeps closed is logged once, with why", %{link: link} do
      in_secret = Path.join(link, "operator-ssh/id_ed25519")

      log =
        capture_log(fn ->
          for _session <- 1..2 do
            {:ok, _srt} = AgentSandboxConfig.srt_settings("allowlist", [], [], [link, in_secret, "~/.npmrc"])
            AgentSandboxConfig.codex_config_overrides("allowlist", [], [link, in_secret, "~/.npmrc"])
          end
        end)

      assert [holding, inside] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "allow_read_paths entry ignored")) |> Enum.sort_by(&(&1 =~ in_secret))
      assert holding =~ ~s(path="#{link}" reason="it holds Symphony's own credentials)
      assert inside =~ ~s(path="#{in_secret}" reason="no setting opens Symphony's own credentials")
    end

    test "Claude reads them by neither its shell nor its file tools, whatever the operator allows", %{link: link, secrets: secrets} do
      for allowed <- [[], secrets, [link]] do
        settings = AppServer.build_claude_settings(%Schema.Execution.NetworkAccess{mode: "block"}, allowed, [])

        for path <- secrets do
          assert path in settings["sandbox"]["filesystem"]["denyRead"]
          # `//` is an absolute path in a rule; `/` would be relative to the settings file.
          assert "Read(/#{path})" in settings["permissions"]["deny"]
          assert "Edit(/#{path})" in settings["permissions"]["deny"]
        end
      end
    end

    test "Codex's profile and SRT deny them, whatever the operator allows", %{link: link, secrets: secrets} do
      for allowed <- [[], secrets, [link], [Path.join(hd(secrets), "id_ed25519")]] do
        filesystem = AgentSandboxConfig.codex_config_overrides("allowlist", [], allowed) |> Enum.find(&(&1 =~ ".filesystem="))
        {:ok, srt} = AgentSandboxConfig.srt_settings("allowlist", [], [], allowed)
        assert srt["filesystem"]["allowRead"] == []
        refute filesystem =~ "id_ed25519"

        for path <- secrets do
          assert filesystem =~ ~s("#{path}"="none")
          refute filesystem =~ ~s("#{path}"="read")
          assert path in srt["filesystem"]["denyRead"]
        end
      end
    end

    # The sandbox of a run's tests, which is all of an OpenCode turn's too, its file tools included.
    test "the dev server's sandbox denies them on macOS and covers them on Linux", %{link: link, secrets: secrets} do
      {folders, files} = StateSecrets.paths() |> Enum.filter(&String.starts_with?(&1, link)) |> Enum.split_with(&(Path.basename(&1) in ~w(operator-ssh hosts-tls infrastructure state)))
      for folder <- folders, do: File.mkdir_p!(folder)
      for file <- files, do: File.write!(file, "x")
      workspace = Path.join(Path.dirname(link), "workspace")
      File.mkdir_p!(workspace)
      profile = DevServerSandbox.profile(workspace, [workspace], [], socket_dir: workspace)
      for path <- secrets, do: assert(profile =~ ~s{(subpath "#{path}")})

      {args, _placeholders} = DevServerSandbox.bwrap_args(workspace, [workspace], [])
      real = fn path -> path |> PathSafety.canonicalize() |> elem(1) end
      for folder <- folders, do: assert(["--tmpfs", real.(folder)] in Enum.chunk_every(args, 2, 1))
      for file <- files, do: assert(["--ro-bind", "/dev/null", real.(file)] in Enum.chunk_every(args, 3, 1))
    end
  end

  test "Claude Read deny rules refuse the file tools every path the shell's denyRead refuses" do
    rules = AgentSandboxConfig.claude_read_deny_rules()

    assert length(rules) == length(AgentSandboxConfig.deny_read_paths())

    for path <- AgentSandboxConfig.deny_read_paths() do
      rule = if String.starts_with?(path, "/"), do: "Read(/#{path})", else: "Read(#{path})"
      assert Enum.count(rules, &(&1 == rule)) == 1
      assert path in AgentSandboxConfig.claude_filesystem_settings()["denyRead"]
    end

    for rule <- [
          "Read(//Volumes)",
          "Read(//var/root)",
          "Read(//etc/sudoers)",
          "Read(~/.ssh)",
          "Read(~/Library/Application Support)",
          "Read(~/Library/CloudStorage)"
        ] do
      assert rule in rules
    end
  end

  test "Claude Read deny rules refuse other sessions' files by refusing ~/.claude/projects whole" do
    # The settings are written before the session has an id, and a deny rule beats an allow rule,
    # so no rule can leave this session's own saved output open: the folder is refused whole.
    rules = AgentSandboxConfig.claude_read_deny_rules()

    assert "Read(~/.claude/projects)" in rules
    refute Enum.any?(rules, &String.starts_with?(&1, "Read(~/.claude/projects/"))
  end

  test "an allow_read_paths entry lifts its own Claude Read rule and no other" do
    full = AgentSandboxConfig.claude_read_deny_rules()

    for allowed <- ["~/.ssh", " ~/.ssh ", "/var/root"] do
      rule = "Read(#{if String.starts_with?(String.trim(allowed), "/"), do: "/", else: ""}#{String.trim(allowed)})"
      assert AgentSandboxConfig.claude_read_deny_rules([allowed, :bad]) == full -- [rule]
    end

    assert AgentSandboxConfig.claude_read_deny_rules(:bad) == full
  end

  test "host sessions keep only the cloud-synced folders' Claude Read rules" do
    assert AgentSandboxConfig.claude_cloud_read_deny_rules() == ["Read(~/Library/CloudStorage)", "Read(~/Library/Mobile Documents)"]

    assert AgentSandboxConfig.claude_cloud_read_deny_rules([" ~/Library/CloudStorage ", :bad]) == ["Read(~/Library/Mobile Documents)"]
    assert AgentSandboxConfig.claude_cloud_read_deny_rules(:bad) == AgentSandboxConfig.claude_cloud_read_deny_rules()

    for path <- ["~/Library/CloudStorage", "~/Library/Mobile Documents"] do
      assert path in AgentSandboxConfig.claude_filesystem_settings()["denyRead"]
      refute path in AgentSandboxConfig.claude_filesystem_settings([path])["denyRead"]
    end
  end

  test "Claude Edit deny rules add extra paths such as skill link targets, absolute ones with //" do
    rules = AgentSandboxConfig.claude_edit_deny_rules([" ./priv/skills/pull ", "/opt/protected", "", :bad, "./WORKFLOW.md"])

    assert rules -- AgentSandboxConfig.claude_edit_deny_rules() == ["Edit(./priv/skills/pull)", "Edit(//opt/protected)"]
    assert AgentSandboxConfig.claude_edit_deny_rules(:bad) == AgentSandboxConfig.claude_edit_deny_rules()
  end

  test "Claude filesystem settings omit allowWrite when allow_write_paths empty" do
    settings = AgentSandboxConfig.claude_filesystem_settings()

    refute Map.has_key?(settings, "allowWrite")
  end

  test "Claude filesystem settings normalize malformed operator allow_write_paths" do
    settings = AgentSandboxConfig.claude_filesystem_settings([], ["", " /tmp/x ", "/tmp/x", :bad])

    assert settings["allowWrite"] == ["/tmp/x"]

    defaults = AgentSandboxConfig.claude_filesystem_settings([], :bad)
    refute Map.has_key?(defaults, "allowWrite")
  end

  test "Codex allowlist config denies sensitive reads and protects workflow files from writes" do
    workspace = "/repo/workspace"
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", ["github.com", "api.openai.com"], [], [], workspace: workspace)

    assert ~s(default_permissions="workspace_write") in overrides
    assert "tool_output_token_limit=4096" in overrides
    assert filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    refute filesystem =~ ~s(":project_roots")
    assert filesystem =~ ~s("#{workspace}"="write")
    assert filesystem =~ ~s("#{Path.join(workspace, "WORKFLOW.md")}"="read")
    assert filesystem =~ ~s("#{Path.join(workspace, ".claude/settings.json")}"="read")
    assert filesystem =~ ~s("#{Path.join(workspace, ".git")}"="read")
    # An agent must not rewrite its own skills; `github_sync_base` merges the base branch's changes.
    assert filesystem =~ ~s("#{Path.join(workspace, ".agents/skills")}"="read")
    assert filesystem =~ ~s("#{Path.join(workspace, ".codex/skills")}"="read")
    assert filesystem =~ ~s("/Volumes"="none")
    assert filesystem =~ ~s("~/.ssh"="none")
    assert filesystem =~ ~s("~/.claude/.credentials.json"="none")
    assert filesystem =~ ~s("~/.claude/projects"="none")
    assert filesystem =~ ~s("~/.claude/file-history"="none")
    assert filesystem =~ ~s("~/.netrc"="none")
    assert filesystem =~ ~s("~/.npmrc"="none")
    assert filesystem =~ ~s("/etc/sudoers"="none")
    assert filesystem =~ ~s("/private/etc/sudoers"="none")
    assert filesystem =~ ~s("/var/root"="none")
    assert filesystem =~ ~s("~/Library/Application Support"="none")
    assert filesystem =~ ~s("~/Library/Keychains"="none")
    assert filesystem =~ ~s("~/Library/Preferences"="none")
    assert filesystem =~ ~s("~/.zshrc"="none")
    refute filesystem =~ ~s("~/.zshrc"="read")
    assert filesystem =~ ~s("~/Library/LaunchAgents"="read")
    assert filesystem =~ ~s("~/.codex/auth.json"="none")
    assert filesystem =~ ~s("~/.codex/config.toml"="none")
    assert filesystem =~ ~s("~/.codex/AGENTS.md"="none")
    assert filesystem =~ ~s("~/.codex/cloud-requirements-cache.json"="none")
    refute filesystem =~ "~/.codex/sessions"
    refute filesystem =~ ~s("~/.claude"=)

    assert ~s(permissions.workspace_write.network={"enabled"=true,"mode"="limited"}) in overrides
    assert domains = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.network.domains="))
    assert domains =~ ~s("api.openai.com"="allow")
    assert domains =~ ~s("github.com"="allow")
    refute domains =~ "evil.example.com"
  end

  test "Codex filesystem config emits read-denied paths once with `none`, not as duplicate `read` entries" do
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [])
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    # Paths in BOTH @deny_read_paths and @deny_write_paths (e.g. ~/.claude/CLAUDE.md)
    # must serialise to `"path"="none"` only — never also `"path"="read"`, which would
    # be a duplicate TOML key whose later value silently downgrades the protection.
    for path <- [
          "~/.claude/CLAUDE.md",
          "~/.claude/agents",
          "~/.claude/commands",
          "~/.claude/hooks",
          Path.expand("~/.claude/CLAUDE.md"),
          Path.expand("~/.claude/agents")
        ] do
      assert filesystem =~ ~s("#{path}"="none"), "expected #{path} to be none-denied"
      refute filesystem =~ ~s("#{path}"="read"), "expected #{path} NOT to be re-emitted as read"
    end
  end

  test "Codex filesystem config read-denies generated CODEX_HOME auth and config paths" do
    codex_home = Path.join(System.tmp_dir!(), "symphony-codex-home-test")

    overrides =
      AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [
        Path.join(codex_home, "auth.json"),
        Path.join(codex_home, "config.toml"),
        Path.join(codex_home, "cloud-requirements-cache.json")
      ])

    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    assert filesystem =~ ~s("#{Path.join(codex_home, "auth.json")}"="none")
    assert filesystem =~ ~s("#{Path.join(codex_home, "config.toml")}"="none")
    assert filesystem =~ ~s("#{Path.join(codex_home, "cloud-requirements-cache.json")}"="none")
  end

  test "Codex allowlist config emits both tilde and absolute forms of home-relative deny paths (defense-in-depth)" do
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [])
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    expected_ssh_absolute = Path.expand("~/.ssh")
    expected_zshrc_absolute = Path.expand("~/.zshrc")

    # Tilde forms still emitted for downstream tools that expand `~`.
    assert filesystem =~ ~s("~/.ssh"="none")
    assert filesystem =~ ~s("~/.zshrc"="none")

    # Absolute forms also emitted as defense-in-depth against any downstream
    # path comparison that does not re-expand `~`.
    assert filesystem =~ ~s("#{expected_ssh_absolute}"="none")
    assert filesystem =~ ~s("#{expected_zshrc_absolute}"="none")
  end

  test "Codex project-root filesystem entries use the runtime workspace for current CLI validation" do
    workspace = "/repo/workspace"
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [], workspace: workspace)
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    refute filesystem =~ ~s(":project_roots")
    assert filesystem =~ ~s("#{workspace}"="write")
    assert filesystem =~ ~s("#{Path.join(workspace, "WORKFLOW.md")}"="read")
    assert filesystem =~ ~s("#{Path.join(workspace, ".git")}"="read")
    refute filesystem =~ ~s("#{Path.join(workspace, ".zshrc")}"="read")
    refute filesystem =~ ~s("#{Path.join(Path.dirname(workspace), "WORKFLOW.md")}"="read")
  end

  test "Codex project-root filesystem entries accept home-relative runtime workspaces" do
    workspace = "~/repo/workspace"
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [], workspace: workspace)
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    refute filesystem =~ ~s(":project_roots")
    assert filesystem =~ ~s("#{workspace}"="write")
    assert filesystem =~ ~s("#{Path.join(workspace, "WORKFLOW.md")}"="read")
  end

  test "Codex project-root filesystem entries fall back for unresolved relative workspaces" do
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], [], [], workspace: "relative/workspace")
    filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))

    assert filesystem =~ ~s(":project_roots"={)
    assert filesystem =~ ~s("."="write")
    assert filesystem =~ ~s("WORKFLOW.md"="read")
  end

  test "Codex open mode keeps full network mode without domain narrowing" do
    overrides = AgentSandboxConfig.codex_config_overrides("open", ["github.com"])

    assert ~s(permissions.workspace_write.network={"enabled"=true,"mode"="full"}) in overrides
    assert "permissions.workspace_write.network.domains={}" in overrides
  end

  test "Codex block mode disables network outright instead of relying on empty domains" do
    overrides = AgentSandboxConfig.codex_config_overrides("block", ["github.com"])

    assert ~s(permissions.workspace_write.network={"enabled"=false}) in overrides
    assert "permissions.workspace_write.network.domains={}" in overrides
  end

  test "srt settings render network and filesystem guardrails" do
    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings(
               "allowlist",
               ["GitHub.com", "api.openai.com", "github.com"],
               [" API.GitHub.com "],
               ["~/.npmrc"]
             )

    assert settings["network"] == %{
             "allowedDomains" => ["github.com", "api.openai.com"],
             "deniedDomains" => ["api.github.com"],
             "allowLocalBinding" => true
           }

    assert settings["filesystem"]["allowRead"] == ["~/.npmrc"]
    assert "." in settings["filesystem"]["allowWrite"]
    assert System.tmp_dir!() in settings["filesystem"]["allowWrite"]
    assert "~/.codex" in settings["filesystem"]["allowWrite"]
    assert "/Volumes" in settings["filesystem"]["denyRead"]
    refute "~/.npmrc" in settings["filesystem"]["denyRead"]
    assert "~/.ssh" in settings["filesystem"]["denyRead"]
    assert "~/.claude/.credentials.json" in settings["filesystem"]["denyRead"]
    assert "~/.claude/projects" in settings["filesystem"]["denyRead"]
    assert "~/.claude/file-history" in settings["filesystem"]["denyRead"]
    assert "~/.zshrc" in settings["filesystem"]["denyRead"]
    assert "~/.bash_profile" in settings["filesystem"]["denyRead"]
    assert "/private/etc/sudoers" in settings["filesystem"]["denyRead"]
    assert "/var/root" in settings["filesystem"]["denyRead"]
    refute "~/.codex/auth.json" in settings["filesystem"]["denyRead"]
    refute "~/.codex/config.toml" in settings["filesystem"]["denyRead"]
    refute "~/.codex/AGENTS.md" in settings["filesystem"]["denyRead"]
    assert "./WORKFLOW.md" in settings["filesystem"]["denyWrite"]
    assert "./.git" in settings["filesystem"]["denyWrite"]
    refute "/Volumes" in settings["filesystem"]["denyWrite"]

    for path <- @persistence_deny_write_paths do
      assert path in settings["filesystem"]["denyWrite"]
    end

    assert "~/.codex/auth.json" in settings["filesystem"]["denyWrite"]
    assert "~/.codex/config.toml" in settings["filesystem"]["denyWrite"]
    assert "~/.codex/AGENTS.md" in settings["filesystem"]["denyWrite"]
    refute "~/.codex/skills" in settings["filesystem"]["denyWrite"]
    assert settings["enableWeakerNestedSandbox"] == true
    assert settings["enableWeakerNetworkIsolation"] == false
  end

  test "srt settings include canonical equivalents for absolute write roots" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-srt-canonical-write-root-#{System.unique_integer([:positive])}"
      )

    target = Path.join(test_root, "target")
    link = Path.join(test_root, "link")

    on_exit(fn -> File.rm_rf(test_root) end)

    File.mkdir_p!(target)
    :ok = File.ln_s(target, link)

    assert {:ok, canonical_tmp_dir} = PathSafety.canonicalize(System.tmp_dir!())
    assert {:ok, canonical_link} = PathSafety.canonicalize(link)

    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings(
               "allowlist",
               [],
               [],
               [],
               allow_write_paths: [link]
             )

    allow_write = settings["filesystem"]["allowWrite"]

    assert System.tmp_dir!() in allow_write
    assert canonical_tmp_dir in allow_write
    assert link in allow_write
    assert canonical_link in allow_write
  end

  test "srt settings expand home-relative operator allow_write_paths" do
    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings(
               "allowlist",
               [],
               [],
               [],
               allow_write_paths: [
                 "~/symphony-cache",
                 "./local-cache",
                 "/opt/cache",
                 "relative/cache"
               ]
             )

    allow_write = settings["filesystem"]["allowWrite"]

    assert "~/symphony-cache" in allow_write
    assert Path.expand("~/symphony-cache") in allow_write
    assert "./local-cache" in allow_write
    assert "/opt/cache" in allow_write
    assert "./relative/cache" in allow_write
  end

  test "srt settings keep absolute write roots when canonicalization fails" do
    # Force a non-:enoent lstat error by traversing through a regular file as
    # if it were a directory (yields :enotdir on every POSIX kernel). A simply
    # non-existent path won't do: canonicalize treats :enoent as a successful
    # match and returns {:ok, path}.
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-srt-canonicalize-fail-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(test_root) end)

    File.mkdir_p!(test_root)
    blocker = Path.join(test_root, "blocker")
    File.touch!(blocker)
    missing_path = Path.join(blocker, "child")

    assert {:error, _reason} = PathSafety.canonicalize(missing_path)

    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings(
               "allowlist",
               [],
               [],
               [],
               allow_write_paths: [missing_path]
             )

    assert missing_path in settings["filesystem"]["allowWrite"]
  end

  test "srt settings never opt into extra mach services, so the window server stays unreachable" do
    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings("allowlist", ["github.com"], [], ["~/.npmrc"],
               allow_unix_socket_paths: ["/tmp/symphony-mcp/sock"],
               allow_write_paths: ["/opt/cache"]
             )

    refute Map.has_key?(settings["network"], "allowMachLookup")
    refute Map.has_key?(settings, "allowMachLookup")
  end

  test "srt settings emit both tilde and absolute forms of home-relative deny paths (defense-in-depth)" do
    assert {:ok, settings} = AgentSandboxConfig.srt_settings("allowlist", ["github.com"], [])

    expected_ssh_absolute = Path.expand("~/.ssh")
    expected_zshrc_absolute = Path.expand("~/.zshrc")

    # Tilde forms still emitted.
    assert "~/.ssh" in settings["filesystem"]["denyRead"]
    assert "~/.zshrc" in settings["filesystem"]["denyRead"]
    assert "~/.zshrc" in settings["filesystem"]["denyWrite"]

    # Absolute forms also emitted as defense-in-depth.
    assert expected_ssh_absolute in settings["filesystem"]["denyRead"]
    assert expected_zshrc_absolute in settings["filesystem"]["denyRead"]
    assert expected_zshrc_absolute in settings["filesystem"]["denyWrite"]
  end

  test "srt settings accept extra read and write paths for runtime-managed roots" do
    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings(
               "allowlist",
               [],
               [],
               ["~/.ssh/known_hosts"],
               allow_write_paths: ["/repo/.git/worktrees/MT-1", "relative/git"],
               deny_write_paths: ["/repo/.git/hooks"],
               allow_unix_socket_paths: ["/tmp/symphony-mcp-session", " /tmp/symphony-mcp-session ", ""]
             )

    assert settings["network"]["allowUnixSockets"] == ["/tmp/symphony-mcp-session"]
    assert "~/.ssh" in settings["filesystem"]["denyRead"]
    assert "~/.ssh/known_hosts" in settings["filesystem"]["allowRead"]
    assert "/repo/.git/worktrees/MT-1" in settings["filesystem"]["allowWrite"]
    assert "./relative/git" in settings["filesystem"]["allowWrite"]
    assert "/repo/.git/hooks" in settings["filesystem"]["denyWrite"]
  end

  test "srt settings normalize malformed domain and sandbox path inputs" do
    assert {:ok, settings} =
             AgentSandboxConfig.srt_settings(
               "allowlist",
               :bad_allowed_domains,
               :bad_denied_domains,
               :bad_allow_read_paths,
               allow_write_paths: :bad_allow_write_paths,
               deny_write_paths: :bad_deny_write_paths
             )

    assert settings["network"]["allowedDomains"] == []
    assert settings["network"]["deniedDomains"] == []
    assert settings["filesystem"]["allowRead"] == []
    assert "." in settings["filesystem"]["allowWrite"]
    assert "~/.codex" in settings["filesystem"]["allowWrite"]

    assert settings["filesystem"]["denyWrite"] ==
             expand_home_paths(
               AgentSandboxConfig.deny_write_paths() ++
                 ["~/.codex/auth.json", "~/.codex/config.toml", "~/.codex/AGENTS.md"]
             )
  end

  test "srt settings map open and block network modes" do
    assert {:error, :srt_open_network_unsupported} = AgentSandboxConfig.srt_settings("open", ["github.com"], [])
    assert {:ok, %{"network" => %{"allowedDomains" => []}}} = AgentSandboxConfig.srt_settings("block", ["github.com"], [])
  end

  test "srt settings normalize malformed domains and relative temp dirs" do
    relative_tmp = "symphony-relative-tmp-#{System.unique_integer([:positive])}"
    previous_tmpdir = System.get_env("TMPDIR")

    on_exit(fn ->
      restore_env("TMPDIR", previous_tmpdir)
      File.rm_rf(relative_tmp)
    end)

    File.mkdir_p!(relative_tmp)
    System.put_env("TMPDIR", relative_tmp)

    assert {:ok, settings} = AgentSandboxConfig.srt_settings("allowlist", :bad, :bad)
    assert settings["network"]["allowedDomains"] == []
    assert settings["network"]["deniedDomains"] == []
    assert "./#{relative_tmp}" in settings["filesystem"]["allowWrite"]
  end

  test "Codex filesystem config allows operator overrides for default read denies" do
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], ["~/.npmrc", "~/.cargo/credentials", "~/.claude/projects"])

    assert filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    assert filesystem =~ ~s("~/.npmrc"="read")
    assert filesystem =~ ~s("~/.cargo/credentials"="read")
    assert filesystem =~ ~s("~/.claude/projects"="read")
    refute filesystem =~ ~s("~/.npmrc"="none")
    refute filesystem =~ ~s("~/.cargo/credentials"="none")
    refute filesystem =~ ~s("~/.claude/projects"="none")
  end

  test "Codex filesystem config does not allow operator overrides for runtime auth reads" do
    overrides =
      AgentSandboxConfig.codex_config_overrides("allowlist", [], [
        "~/.codex",
        "~/.codex/auth.json",
        "~/.codex/config.toml",
        "~/.codex/AGENTS.md",
        "~/.codex/cloud-requirements-cache.json"
      ])

    assert filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    assert filesystem =~ ~s("~/.codex/auth.json"="none")
    assert filesystem =~ ~s("~/.codex/config.toml"="none")
    assert filesystem =~ ~s("~/.codex/AGENTS.md"="none")
    assert filesystem =~ ~s("~/.codex/cloud-requirements-cache.json"="none")
    refute filesystem =~ ~s("~/.codex"="read")
    refute filesystem =~ ~s("~/.codex/auth.json"="read")
    refute filesystem =~ ~s("~/.codex/config.toml"="read")
    refute filesystem =~ ~s("~/.codex/AGENTS.md"="read")
    refute filesystem =~ ~s("~/.codex/cloud-requirements-cache.json"="read")
  end

  test "Codex filesystem config normalizes malformed operator allow_read_paths" do
    overrides = AgentSandboxConfig.codex_config_overrides("allowlist", [], ["", " ~/.npmrc ", "~/.npmrc", :bad])

    assert filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    assert filesystem =~ ~s("~/.npmrc"="read")
    refute filesystem =~ ~s("~/.npmrc"="none")

    defaults = AgentSandboxConfig.codex_config_overrides("allowlist", [], :bad)
    assert default_filesystem = Enum.find(defaults, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    assert default_filesystem =~ ~s("~/.npmrc"="none")
  end

  test "operator workspace sandbox allow_read_paths flows into rendered Codex deny list" do
    assert {:ok, system_config} =
             SystemSchema.parse(%{
               "repositories" => [%{"key" => "default"}],
               "runs" => %{"default" => %{"harness" => "codex", "provider" => "openai", "model" => "gpt-test"}},
               "execution" => %{
                 "harnesses" => %{"codex" => %{"command" => "codex app-server"}},
                 "permissions" => %{
                   "filesystem" => %{
                     "allow_read_paths" => ["~/.npmrc", "~/.claude/projects"]
                   }
                 }
               }
             })

    assert {:ok, settings} = system_config |> SystemSchema.to_config_map() |> Schema.parse()
    assert settings.workspace.sandbox.allow_read_paths == ["~/.npmrc", "~/.claude/projects"]

    overrides =
      AgentSandboxConfig.codex_config_overrides(
        settings.execution.network_access.mode,
        Schema.codex_effective_network_allowed_domains(settings),
        settings.workspace.sandbox.allow_read_paths
      )

    assert filesystem = Enum.find(overrides, &String.starts_with?(&1, "permissions.workspace_write.filesystem="))
    assert filesystem =~ ~s("~/.npmrc"="read")
    assert filesystem =~ ~s("~/.claude/projects"="read")
    refute filesystem =~ ~s("~/.npmrc"="none")
    refute filesystem =~ ~s("~/.claude/projects"="none")
    assert filesystem =~ ~s("~/.netrc"="none")
    assert filesystem =~ ~s("~/.claude/.credentials.json"="none")

    claude_settings = AgentSandboxConfig.claude_filesystem_settings(settings.workspace.sandbox.allow_read_paths)
    refute "~/.npmrc" in claude_settings["denyRead"]
    refute "~/.claude/projects" in claude_settings["denyRead"]
    assert "~/.netrc" in claude_settings["denyRead"]
    assert "~/.claude/.credentials.json" in claude_settings["denyRead"]
  end

  test "workspace sandbox allow_read_paths defaults to an empty list" do
    sandbox =
      %Sandbox{}
      |> Sandbox.changeset(%{allow_read_paths: nil})
      |> Ecto.Changeset.apply_changes()

    assert sandbox.allow_read_paths == []
  end

  test "operator workspace sandbox allow_write_paths flows into rendered Claude allowWrite" do
    assert {:ok, system_config} =
             SystemSchema.parse(%{
               "repositories" => [%{"key" => "default"}],
               "runs" => %{"default" => %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-test"}},
               "execution" => %{
                 "harnesses" => %{"claude" => %{"command" => "claude --dangerously-skip-permissions", "small_model" => %{"anthropic" => "small-test"}}},
                 "permissions" => %{
                   "filesystem" => %{
                     "allow_write_paths" => ["/private/tmp/symphony-mcp", " /opt/cache "]
                   }
                 }
               }
             })

    assert {:ok, settings} = system_config |> SystemSchema.to_config_map() |> Schema.parse()
    assert settings.workspace.sandbox.allow_write_paths == ["/private/tmp/symphony-mcp", "/opt/cache"]

    claude_settings =
      AgentSandboxConfig.claude_filesystem_settings(
        settings.workspace.sandbox.allow_read_paths,
        settings.workspace.sandbox.allow_write_paths
      )

    assert claude_settings["allowWrite"] == ["/private/tmp/symphony-mcp", "/opt/cache"]
  end

  test "workspace sandbox allow_write_paths defaults to an empty list" do
    sandbox =
      %Sandbox{}
      |> Sandbox.changeset(%{allow_write_paths: nil})
      |> Ecto.Changeset.apply_changes()

    assert sandbox.allow_write_paths == []
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
