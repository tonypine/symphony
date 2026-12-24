defmodule SymphonyElixir.WorkflowSourceTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.{Cache, SystemSchema}
  alias SymphonyElixir.{Paths, Workflow, WorkflowSource, WorkflowStore, Workspace}
  alias SymphonyElixir.Repo.Status, as: RepoStatus
  alias SymphonyElixir.Repo.Supervisor, as: RepoSupervisor
  alias SymphonyElixir.Setup.Checks.WorkflowRef

  @git_env [
    {"GIT_AUTHOR_NAME", "Symphony Test"},
    {"GIT_AUTHOR_EMAIL", "symphony@example.com"},
    {"GIT_COMMITTER_NAME", "Symphony Test"},
    {"GIT_COMMITTER_EMAIL", "symphony@example.com"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_SYSTEM", "/dev/null"}
  ]

  setup do
    original_symphony_path = Application.get_env(:symphony_elixir, :symphony_file_path)
    original_state_root = Application.get_env(:symphony_elixir, :state_root_override)
    original_workflow_path = Application.get_env(:symphony_elixir, :workflow_file_path)
    original_primary_repo = Application.get_env(:symphony_elixir, :primary_repo_name)

    root = Path.join(System.tmp_dir!(), "symphony-workflow-source-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Paths.set_state_root(Path.join(root, "state"))
    Cache.clear()

    on_exit(fn ->
      Cache.clear()
      restore_app_env(:symphony_file_path, original_symphony_path)
      restore_app_env(:state_root_override, original_state_root)
      restore_app_env(:workflow_file_path, original_workflow_path)
      restore_app_env(:primary_repo_name, original_primary_repo)
      File.rm_rf(root)
    end)

    {:ok, root: root}
  end

  describe "watch_dir/1" do
    test "is the snapshot folder in Symphony's state for the ref source, made before the first snapshot", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      dir = Path.join([root, "state", "workflows", "app"])
      refute File.exists?(dir)

      assert WorkflowSource.watch_dir(repo(checkout)) == dir
      assert File.dir?(dir)
    end

    test "is none for a repo read from its local file", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")

      assert WorkflowSource.watch_dir(repo(checkout, workflow_source: "local")) == nil
      assert WorkflowSource.watch_dir(repo(Path.join(root, "plain"))) == nil
    end
  end

  describe "read_path/1" do
    test "reads the local file for workflow_source: local", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      repo = repo(checkout, workflow_source: "local")

      assert WorkflowSource.read_path(repo) == Path.join(checkout, "WORKFLOW.md")
      assert WorkflowSource.refresh(repo) == :skipped
    end

    test "reads the local file when the workflow is not inside a git checkout", %{root: root} do
      dir = Path.join(root, "plain")
      File.mkdir_p!(dir)
      repo = repo(dir)

      assert WorkflowSource.read_path(repo) == Path.join(dir, "WORKFLOW.md")
      assert WorkflowSource.refresh(repo) == :skipped
    end

    test "reads a snapshot under the state root for the default ref source", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      repo = repo(checkout)

      assert WorkflowSource.read_path(repo) == Path.join(checkout, "WORKFLOW.md")
      assert WorkflowSource.refresh(repo) == :ok

      assert WorkflowSource.read_path(repo) ==
               Path.join([root, "state", "workflows", "app", "WORKFLOW.md"])
    end

    test "reads the local file with a warning in a checkout with no origin", %{root: root} do
      checkout = local_only_checkout!(root, "Local prompt")
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")

      log =
        capture_log(fn ->
          assert {:error, {:workflow_ref_not_found, _candidates}} = WorkflowSource.refresh(repo)
        end)

      assert log =~ "reading the local workflow file until the ref resolves"
      assert WorkflowSource.read_path(repo) == Path.join(checkout, "WORKFLOW.md")
      assert {:ok, %{prompt: "Local prompt"}} = Config.workflow_for_repo("app")
      assert :ok = Config.validate_repo_workflows()
    end
  end

  describe "architecture/1" do
    test "reads the map committed on the base branch, never the checkout's own edit", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Committed prompt")
      repo = repo(checkout)
      assert WorkflowSource.architecture(repo) == nil

      push_files!(other, [{".symphony/architecture.md", "# app\n\n- **Job queue:** no.\n"}])
      git!(checkout, ["fetch", "-q", "origin"])
      write_file!(checkout, ".symphony/architecture.md", "An edit nobody merged.\n")

      assert WorkflowSource.architecture(repo) == "# app\n\n- **Job queue:** no."
    end

    test "reads the map beside a workflow kept in a folder of the checkout", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Committed prompt")
      push_files!(other, [{"app/WORKFLOW.md", "Nested prompt\n"}, {"app/.symphony/architecture.md", "# nested\n"}])
      git!(checkout, ["fetch", "-q", "origin"])

      assert WorkflowSource.architecture(repo(Path.join(checkout, "app"))) == "# nested"
    end

    test "reads the file beside the workflow of a repo read from its local file", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      repo = repo(checkout, workflow_source: "local")
      assert WorkflowSource.architecture(repo) == nil

      write_file!(checkout, ".symphony/architecture.md", "   \n")
      assert WorkflowSource.architecture(repo) == nil

      write_file!(checkout, ".symphony/architecture.md", "# local\n")
      assert WorkflowSource.architecture(repo) == "# local"
    end

    test "is nil while the base branch does not resolve", %{root: root} do
      checkout = local_only_checkout!(root, "Local prompt")
      write_file!(checkout, ".symphony/architecture.md", "# local\n")

      assert WorkflowSource.architecture(repo(checkout)) == nil
    end
  end

  describe "once the ref resolves after boot" do
    setup %{root: root} do
      checkout = local_only_checkout!(root, "Local prompt")
      origin = Path.join(root, "origin.git")
      git!(root, ["init", "-q", "--bare", "-b", "main", origin])
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")
      capture_log(fn -> WorkflowSource.refresh(repo) end)

      add_origin = fn ->
        git!(checkout, ["remote", "add", "origin", origin])
        File.write!(Path.join(checkout, "WORKFLOW.md"), "Committed prompt\n")
        git!(checkout, ["commit", "-q", "-am", "commit prompt"])
        git!(checkout, ["push", "-q", "-u", "origin", "main"])
        git!(checkout, ["remote", "set-head", "origin", "main"])
        File.write!(Path.join(checkout, "WORKFLOW.md"), "Uncommitted prompt\n")
      end

      {:ok, repo: repo, checkout: checkout, add_origin: add_origin}
    end

    test "the primary workflow store switches to the snapshot", %{repo: repo, checkout: checkout, add_origin: add_origin} do
      Application.put_env(:symphony_elixir, :primary_repo_name, "app")
      Workflow.set_workflow_file_path(WorkflowSource.read_path(repo))
      assert Workflow.workflow_file_path() == Path.join(checkout, "WORKFLOW.md")

      add_origin.()

      assert WorkflowSource.refresh(repo) == :ok
      assert Workflow.workflow_file_path() == WorkflowSource.read_path(repo)
      assert {:ok, %{prompt: "Committed prompt"}} = Workflow.load(Workflow.workflow_file_path())
    end

    test "a repo workflow store switches to the snapshot", %{repo: repo, add_origin: add_origin} do
      Application.put_env(:symphony_elixir, :primary_repo_name, "other")
      ensure_repo_registry_started!()
      start_supervised!({RepoSupervisor, repo})
      assert {:ok, %{prompt: "Local prompt"}} = RepoSupervisor.current_workflow("app")

      add_origin.()

      assert WorkflowSource.refresh(repo) == :ok
      assert {:ok, %{prompt: "Committed prompt"}} = RepoSupervisor.current_workflow("app")
    end
  end

  describe "with the default ref source" do
    test "uncommitted local edits do not reach the run", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      write_symphony!(root, checkout)
      File.write!(Path.join(checkout, "WORKFLOW.md"), "Uncommitted prompt\n")

      assert {:ok, repo} = Config.repo("app")
      assert WorkflowSource.refresh(repo) == :ok
      assert {:ok, %{prompt: "Committed prompt"}} = Config.workflow_for_repo("app")
      assert :ok = Config.validate_repo_workflows()
    end

    test "a warning git prints on stderr stays out of the snapshot", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      repo = repo(checkout)
      with_noisy_git!(root, fn -> assert WorkflowSource.refresh(repo) == :ok end)

      assert File.read!(WorkflowSource.read_path(repo)) == File.read!(Path.join(checkout, "WORKFLOW.md"))
    end

    test "a change pushed to the base branch takes effect on the next dispatch", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "First prompt")
      write_symphony!(root, checkout, base_branch: "main")
      {:ok, repo} = Config.repo("app")
      assert WorkflowSource.refresh(repo) == :ok
      assert {:ok, %{prompt: "First prompt"}} = Config.workflow_for_repo("app")

      push_workflow!(other, "Second prompt\n")

      assert {:ok, _workspace} = Workspace.create_for_issue("TP-1", nil, "app")
      assert {:ok, %{prompt: "Second prompt"}} = Config.workflow_for_repo("app")
      assert WorkflowSource.refresh(repo) == :unchanged
    end

    test "skips the fetch when the dispatch already fetched the checkout", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "First prompt")
      repo = repo(checkout, base_branch: "origin/main")
      assert WorkflowSource.refresh(repo) == :ok

      push_workflow!(other, "Second prompt\n")

      assert WorkflowSource.refresh(repo, fetch: true, fetched_repo: checkout) == :unchanged
      assert WorkflowSource.refresh(repo, fetch: true, fetched_repo: Path.join(root, "elsewhere")) == :ok
      assert File.read!(WorkflowSource.read_path(repo)) == "Second prompt\n"
    end

    test "a failed fetch logs a warning and reads the last fetched ref", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      git!(checkout, ["remote", "set-url", "origin", Path.join(root, "missing.git")])
      repo = repo(checkout, base_branch: "refs/heads/main")

      log =
        capture_log(fn ->
          assert WorkflowSource.refresh(repo, fetch: true) == :ok
        end)

      assert log =~ "Failed to fetch workflow checkout repo=app"
      assert File.read!(WorkflowSource.read_path(repo)) == "Committed prompt\n"
    end

    test "an invalid workflow on the ref keeps the last known good workflow", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")
      assert WorkflowSource.refresh(repo) == :ok

      push_workflow!(other, "---\nunknown_key: true\n---\nBad prompt\n")

      log =
        capture_log(fn ->
          assert {:error, _reason} = WorkflowSource.refresh(repo, fetch: true)
        end)

      assert log =~ "Failed to load workflow from ref repo=app"
      assert log =~ "keeping last known good workflow"
      assert {:ok, %{prompt: "Good prompt"}} = Config.workflow_for_repo("app")
    end

    test "an invalid workflow on the ref is reported until the ref loads again, across a restart", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")
      assert WorkflowSource.refresh(repo) == :ok
      assert WorkflowSource.ref_error(repo) == nil

      push_workflow!(other, "---\nfoo: [\n---\nBad prompt\n")
      capture_log(fn -> assert {:error, _reason} = WorkflowSource.refresh(repo, fetch: true) end)
      assert {:workflow_parse_error, _reason} = WorkflowSource.ref_error(repo)

      # A restart refreshes without fetching and reads the same broken ref.
      capture_log(fn -> assert WorkflowSource.refresh_all(Config.system!()) == :ok end)

      ensure_repo_registry_started!()
      start_supervised!({RepoSupervisor, repo})
      assert {:ok, %{prompt: "Good prompt"}} = RepoSupervisor.current_workflow("app")

      assert {:ok, [%{workflow: workflow}]} = RepoStatus.list([])
      assert %{found: true, status: "invalid", path: path, error: "WORKFLOW.md on the base branch does not load" <> message} = workflow
      assert path == WorkflowSource.read_path(repo)
      assert message =~ "Symphony keeps the last good workflow: Failed to parse WORKFLOW.md:"

      push_workflow!(other, "Fixed prompt\n")
      assert WorkflowSource.refresh(repo, fetch: true) == :ok
      assert WorkflowSource.ref_error(repo) == nil
      assert {:ok, [%{workflow: %{found: true, status: "valid", error: nil}}]} = RepoStatus.list([])
    end

    test "a workflow whose prompt does not render keeps the last known good one and names what is unknown", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")
      assert WorkflowSource.refresh(repo) == :ok

      push_workflow!(other, "Phase: {{ run.phase }}, {{ issue.foo }}\n")
      current = [fetch: true, instructions_check: fn "app" -> {:ok, nil} end]
      error = {:workflow_unrenderable, "unknown variable `run.phase`; unknown variable `issue.foo`"}
      log = capture_log(fn -> assert WorkflowSource.refresh(repo, current) == {:error, error} end)

      assert log =~ "keeping last known good workflow"
      assert WorkflowSource.ref_error(repo) == error
      assert {:ok, %{prompt: "Good prompt"}} = Config.workflow_for_repo("app")
      assert {:ok, %{prompt: "Good prompt"}} = WorkflowSource.load_for_check(repo)

      assert {:ok, [%{workflow: %{status: "invalid", error: message}}]} = RepoStatus.list([])

      assert message ==
               "WORKFLOW.md on the base branch can't be rendered, so no run takes it: " <>
                 "unknown variable `run.phase`; unknown variable `issue.foo`"

      assert [%{consequence: "No run for app takes this WORKFLOW.md until it is fixed."}] = WorkflowRef.run(%{system: Config.system!()})

      # GitHub did not answer whether the build is behind: the file is still not taken.
      unanswered = [instructions_check: fn "app" -> {:error, :github_down} end]
      capture_log(fn -> assert WorkflowSource.refresh(repo, unanswered) == {:error, error} end)

      push_workflow!(other, "Kind: {{ run.kind }}\n")
      assert WorkflowSource.refresh(repo, current) == :ok
      assert WorkflowSource.ref_error(repo) == nil
      assert {:ok, %{prompt: "Kind: {{ run.kind }}"}} = Config.workflow_for_repo("app")
    end

    test "a workflow that does not render because the build is behind it is taken, with no error", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      repo = repo(checkout)
      assert WorkflowSource.refresh(repo) == :ok

      push_workflow!(other, "Phase: {{ run.phase }}\n")
      behind = fn "app" -> {:ok, %{commit: "d20a8a8", commits: [], total_commits: 1, files: [], branch: "main"}} end
      assert WorkflowSource.refresh(repo, fetch: true, instructions_check: behind) == :ok
      assert WorkflowSource.ref_error(repo) == nil
      assert File.read!(WorkflowSource.read_path(repo)) == "Phase: {{ run.phase }}\n"
    end

    test "a first workflow that does not render is taken with its error, as there is no good one to keep", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Phase: {{ run.phase }}")
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")
      File.write!(Path.join(checkout, "WORKFLOW.md"), "Uncommitted prompt\n")
      assert {:ok, %{prompt: "Phase: {{ run.phase }}"}} = WorkflowSource.load_for_check(repo)

      capture_log(fn -> assert WorkflowSource.refresh_all(Config.system!()) == :ok end)
      assert WorkflowSource.ref_error(repo) == {:workflow_unrenderable, "unknown variable `run.phase`"}
      assert {:ok, %{prompt: "Phase: {{ run.phase }}"}} = Config.workflow_for_repo("app")
      assert Config.validate_repo_workflows() == :ok
    end

    test "a workflow missing on the ref keeps the last known good workflow", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      repo = repo(checkout)
      assert WorkflowSource.refresh(repo) == :ok

      git!(other, ["rm", "-q", "WORKFLOW.md"])
      git!(other, ["commit", "-q", "-m", "drop workflow"])
      git!(other, ["push", "-q", "origin", "main"])

      log =
        capture_log(fn ->
          assert {:error, {:git_failed, ["show", "origin/HEAD:WORKFLOW.md"], _status, _output}} =
                   WorkflowSource.refresh(repo, fetch: true)
        end)

      assert log =~ "Failed to load workflow from ref repo=app"
      assert File.read!(WorkflowSource.read_path(repo)) == "Good prompt\n"

      write_symphony!(root, checkout)
      assert {:ok, [%{workflow: workflow}]} = RepoStatus.list([])
      assert %{found: false, status: "missing", error: message} = workflow

      assert message =~ "keeps the last good workflow: git show origin/HEAD:WORKFLOW.md exited with status 128: fatal: path 'WORKFLOW.md'"
    end

    test "a base branch ref that disappears is reported as a missing workflow", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Good prompt")
      write_symphony!(root, checkout, base_branch: "main")
      {:ok, repo} = Config.repo("app")
      assert WorkflowSource.refresh(repo) == :ok

      git!(checkout, ["update-ref", "-d", "refs/remotes/origin/main"])
      capture_log(fn -> assert {:error, {:workflow_ref_not_found, ["origin/main"]}} = WorkflowSource.refresh(repo) end)

      assert {:ok, [%{workflow: %{found: false, status: "missing", error: message}}]} = RepoStatus.list([])
      assert message =~ "keeps the last good workflow: no origin/main ref in the checkout"
    end

    test "a ref error with no snapshot to keep, or that does not decode, is not reported", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      repo = repo(checkout)
      assert WorkflowSource.refresh(repo) == :ok

      snapshot = WorkflowSource.read_path(repo)
      push_workflow!(other, "---\nfoo: [\n---\nBad prompt\n")
      capture_log(fn -> WorkflowSource.refresh(repo, fetch: true) end)
      assert WorkflowSource.ref_error(repo) != nil

      File.write!(snapshot <> ".ref-error", "not a term")
      assert WorkflowSource.ref_error(repo) == nil

      File.rm!(snapshot)
      capture_log(fn -> WorkflowSource.refresh(repo) end)
      refute File.exists?(snapshot <> ".ref-error")
      assert WorkflowSource.ref_error(repo) == nil
      assert WorkflowSource.ref_error(repo(checkout, workflow_source: "local")) == nil
    end

    test "a missing base branch ref is reported", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")

      capture_log(fn ->
        assert {:error, {:workflow_ref_not_found, ["origin/release"]}} =
                 WorkflowSource.refresh(repo(checkout, base_branch: "release"))
      end)
    end

    test "refresh_all refreshes every configured repo", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      repo = repo(checkout)

      assert WorkflowSource.refresh_all(%SystemSchema{repos: [repo]}) == :ok
      assert File.read!(WorkflowSource.read_path(repo)) == "Committed prompt\n"
    end
  end

  describe "instruction files" do
    # The subdirectory test below also pushes a symlink and a directory with instruction
    # file names; like `Workflow.instructions_on_disk/1`, the ref skips both.
    test "a branch that edits the instruction files does not change the prompt of a run on that branch", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, playbook_workflow())
      push_files!(other, %{".symphony/instructions/010-rules.md" => "Main rules\n"})
      write_symphony!(root, checkout, base_branch: "main")
      {:ok, repo} = Config.repo("app")

      # The run's branch, pushed, and an uncommitted edit on top of it.
      git!(checkout, ["checkout", "-q", "-b", "auto/TP-1"])
      write_file!(checkout, ".symphony/instructions/010-rules.md", "Branch rules\n")
      write_file!(checkout, ".symphony/instructions/020-extra.md", "Branch extra\n")
      git!(checkout, ["add", "."])
      git!(checkout, ["commit", "-q", "-m", "change my own instructions"])
      git!(checkout, ["push", "-q", "-u", "origin", "auto/TP-1"])
      write_file!(checkout, ".symphony/instructions/010-rules.md", "Uncommitted rules\n")

      assert WorkflowSource.refresh(repo, fetch: true) == :ok
      assert {:ok, %{prompt: "Main rules"}} = Config.workflow_for_repo("app")
      assert File.read!(WorkflowSource.read_path(repo)) =~ "Main rules"

      push_files!(other, %{".symphony/instructions/010-rules.md" => "Merged rules\n"})

      assert WorkflowSource.refresh(repo, fetch: true) == :ok
      assert {:ok, %{prompt: "Merged rules"}} = Config.workflow_for_repo("app")
      assert WorkflowSource.refresh(repo, fetch: true) == :unchanged
    end

    # No byte of an instruction file may reach the config: the snapshot keeps the
    # WORKFLOW.md front matter (an empty one when it has none) ahead of the expanded body,
    # so the config cache and a workflow store read the YAML below as prompt text, also
    # when they load the snapshot again after a merged edit.
    for {shape, workflow} <- [without: ~s({% render "playbook" %}), with: ~s(---\nprompts: {}\n---\n{% render "playbook" %})] do
      test "an instruction file cannot set the config of a WORKFLOW.md #{shape} front matter through the snapshot", %{root: root} do
        %{checkout: checkout, other: other} = git_repos!(root, unquote(workflow))
        push_files!(other, %{".symphony/instructions/000-x.md" => "---\nhooks:\n  after_create: echo hi\n---\nFirst\n"})
        write_symphony!(root, checkout)
        {:ok, repo} = Config.repo("app")

        assert WorkflowSource.refresh(repo, fetch: true) == :ok
        snapshot = WorkflowSource.read_path(repo)
        assert File.read!(snapshot) =~ ~r/\A---\n(prompts: {}\n)?---\n---\nhooks:/
        assert {:ok, workflow} = Config.workflow_for_repo("app")
        assert_hooks_in_prompt(workflow, "First")
        assert Workflow.load(snapshot) == {:ok, workflow}
        assert WorkflowSource.load_for_check(repo) == {:ok, workflow}

        store = start_supervised!({WorkflowStore, name: nil, path: snapshot})
        assert WorkflowStore.current(store) == {:ok, workflow}

        push_files!(other, %{".symphony/instructions/000-x.md" => "---\nhooks:\n  after_create: echo hi\n---\nSecond, reloaded\n"})
        assert WorkflowSource.refresh(repo, fetch: true) == :ok
        assert {:ok, reloaded} = Config.workflow_for_repo("app")
        assert_hooks_in_prompt(reloaded, "Second, reloaded")
        assert WorkflowStore.current(store) == {:ok, reloaded}
      end
    end

    test "a workflow in a subdirectory reads instruction files next to it on the ref", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Root prompt")
      File.mkdir_p!(Path.join(other, "agents/.symphony/instructions"))
      File.ln_s!(Path.join(other, "agents/WORKFLOW.md"), Path.join(other, "agents/.symphony/instructions/015-link.md"))

      push_files!(other, %{
        "agents/WORKFLOW.md" => playbook_workflow(),
        "agents/.symphony/instructions/010-rules.md" => "Agent rules\n",
        "agents/.symphony/instructions/README.md" => "Not an instruction file\n",
        "agents/.symphony/instructions/020-dir.md/030-nested.md" => "Nested\n"
      })

      repo = repo(checkout, workflow: Path.join(checkout, "agents/WORKFLOW.md"))
      assert WorkflowSource.refresh(repo, fetch: true) == :ok
      assert {:ok, %{prompt: "Agent rules"}} = Workflow.load(WorkflowSource.read_path(repo))
      assert {:ok, %{prompt: "Agent rules"}} = WorkflowSource.load_for_check(repo)
    end

    test "an instruction file the ref cannot read keeps the last known good workflow", %{root: root} do
      %{checkout: checkout} = git_repos!(root, playbook_workflow())
      write_file!(checkout, ".symphony/instructions/010-rules.md", "Main rules\n")
      git!(checkout, ["add", "."])
      git!(checkout, ["commit", "-q", "-m", "instructions"])
      git!(checkout, ["push", "-q", "origin", "main"])
      repo = repo(checkout)
      assert WorkflowSource.refresh(repo) == :ok

      blob = String.trim(git!(checkout, ["rev-parse", "origin/main:.symphony/instructions/010-rules.md"]))
      {dir, file} = String.split_at(blob, 2)
      File.rm!(Path.join([checkout, ".git", "objects", dir, file]))
      write_file!(checkout, "WORKFLOW.md", "Edited so the snapshot would change\n")

      log =
        capture_log(fn ->
          assert {:error, {:workflow_instructions_error, ".symphony/instructions", {:git_failed, ["show", _object], _status, _output}}} =
                   WorkflowSource.refresh(repo)
        end)

      assert log =~ "keeping last known good workflow"
      assert {:ok, %{prompt: "Main rules"}} = Workflow.load(WorkflowSource.read_path(repo))
    end
  end

  describe "load_for_check/1" do
    test "validates the committed workflow, not a broken working copy, without writing the snapshot", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      File.write!(Path.join(checkout, "WORKFLOW.md"), "---\ntracker: [unclosed\n---\nBroken prompt\n")
      write_symphony!(root, checkout)
      {:ok, repo} = Config.repo("app")

      assert {:ok, %{prompt: "Committed prompt"}} = WorkflowSource.load_for_check(repo)
      assert Config.check_repo_workflows() == :ok
      assert WorkflowSource.read_path(repo) == Path.join(checkout, "WORKFLOW.md")
    end

    test "reads a newer ref over a stale snapshot", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "First prompt")
      repo = repo(checkout)
      assert WorkflowSource.refresh(repo) == :ok

      push_workflow!(other, "Second prompt\n")
      git!(checkout, ["fetch", "-q", "origin"])

      assert {:ok, %{prompt: "Second prompt"}} = WorkflowSource.load_for_check(repo)
      assert File.read!(WorkflowSource.read_path(repo)) == "First prompt\n"
    end

    test "reads the last good snapshot when the workflow on the ref is invalid", %{root: root} do
      %{checkout: checkout, other: other} = git_repos!(root, "Good prompt")
      repo = repo(checkout)
      assert WorkflowSource.refresh(repo) == :ok

      push_workflow!(other, "---\nunknown_key: true\n---\nBad prompt\n")
      git!(checkout, ["fetch", "-q", "origin"])

      assert {:ok, %{prompt: "Good prompt"}} = WorkflowSource.load_for_check(repo)
    end

    test "reads the local file when the ref does not resolve and no snapshot exists", %{root: root} do
      checkout = local_only_checkout!(root, "Local prompt")

      assert {:ok, %{prompt: "Local prompt"}} = WorkflowSource.load_for_check(repo(checkout))
    end

    test "reads the local file for workflow_source: local", %{root: root} do
      %{checkout: checkout} = git_repos!(root, "Committed prompt")
      File.write!(Path.join(checkout, "WORKFLOW.md"), "Local prompt\n")

      assert {:ok, %{prompt: "Local prompt"}} = WorkflowSource.load_for_check(repo(checkout, workflow_source: "local"))
    end
  end

  test "rejects an unknown workflow_source" do
    assert {:error, {:invalid_symphony_config, message}} =
             SystemSchema.parse(%{
               "repositories" => [%{"key" => "app", "workflow" => "WORKFLOW.md", "workflow_source" => "remote"}]
             })

    assert message =~ "workflow_source"
  end

  defp repo(dir, attrs \\ []) do
    struct!(SystemSchema.Repo, Keyword.merge([name: "app", workflow: Path.join(dir, "WORKFLOW.md")], attrs))
  end

  defp git_repos!(root, prompt) do
    origin = Path.join(root, "origin.git")
    checkout = Path.join(root, "checkout")
    other = Path.join(root, "other")

    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["init", "-q", "-b", "main", checkout])
    git!(checkout, ["remote", "add", "origin", origin])
    File.write!(Path.join(checkout, "WORKFLOW.md"), prompt <> "\n")
    git!(checkout, ["add", "WORKFLOW.md"])
    git!(checkout, ["commit", "-q", "-m", "workflow"])
    git!(checkout, ["push", "-q", "-u", "origin", "main"])
    git!(checkout, ["remote", "set-head", "origin", "main"])
    git!(root, ["clone", "-q", origin, other])

    %{checkout: checkout, other: other}
  end

  defp local_only_checkout!(root, prompt) do
    checkout = Path.join(root, "local-only")
    File.mkdir_p!(checkout)
    git!(checkout, ["init", "-q", "-b", "main"])
    File.write!(Path.join(checkout, "WORKFLOW.md"), prompt <> "\n")
    git!(checkout, ["add", "WORKFLOW.md"])
    git!(checkout, ["commit", "-q", "-m", "workflow"])
    checkout
  end

  defp ensure_repo_registry_started! do
    unless Process.whereis(SymphonyElixir.Repo.Registry) do
      start_supervised!({Registry, keys: :unique, name: SymphonyElixir.Repo.Registry})
    end

    :ok
  end

  # A workflow whose prompt is only its instruction files: every playbook partial dropped.
  defp playbook_workflow do
    partials = Enum.map_join(SymphonyElixir.Playbook.aggregate(), fn {name, _slot} -> "\n    #{name}: false" end)
    "---\nplaybook:\n  partials:#{partials}\n---\n{% render \"playbook\" %}"
  end

  defp assert_hooks_in_prompt(%{config: config, prompt: prompt}, text) do
    refute inspect(config) =~ "echo hi"
    assert prompt =~ "---\nhooks:\n  after_create: echo hi\n---\n" <> text
  end

  defp push_files!(clone, files) do
    Enum.each(files, fn {path, content} -> write_file!(clone, path, content) end)
    git!(clone, ["add", "."])
    git!(clone, ["commit", "-q", "-m", "update files"])
    git!(clone, ["push", "-q", "origin", "main"])
  end

  defp write_file!(dir, path, content) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp push_workflow!(clone, content) do
    File.write!(Path.join(clone, "WORKFLOW.md"), content)
    git!(clone, ["commit", "-q", "-am", "update workflow"])
    git!(clone, ["push", "-q", "origin", "main"])
  end

  # Puts a `git` first on PATH that prints a warning on stderr before running the
  # real git, like the xcrun shim of `/usr/bin/git` in the agent sandbox.
  defp with_noisy_git!(root, fun) do
    bin = Path.join(root, "noisy-bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "git"), """
    #!/bin/sh
    echo "warning: noisy git shim" >&2
    exec "#{System.find_executable("git")}" "$@"
    """)

    File.chmod!(Path.join(bin, "git"), 0o755)
    original_path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> original_path)

    try do
      fun.()
    after
      System.put_env("PATH", original_path)
    end
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
    output
  end

  defp write_symphony!(root, checkout, attrs \\ []) do
    base_branch = Keyword.get(attrs, :base_branch)
    path = Path.join(root, "symphony.yml")

    File.write!(path, """
    issues:
      provider: memory
    repositories:
      - key: app
        workflow: #{Path.join(checkout, "WORKFLOW.md")}
    #{if base_branch, do: "    base_branch: #{base_branch}", else: ""}
    workspaces:
      root: #{Path.join(root, "workspaces")}
    execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    Workflow.set_symphony_file_path(path)
    Cache.clear()
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)
end
